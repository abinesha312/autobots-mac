"""
LLM Streaming API Routes
Server-Sent Events (SSE) endpoint for streaming LLM responses.
"""
import json
import logging
from typing import List, Literal, Optional

from fastapi import APIRouter, Depends
from fastapi.responses import StreamingResponse, JSONResponse
from pydantic import BaseModel, Field

from config import settings
from security import auth_handler
from services.context_service import is_behavioral_mode, mode_prompt_with_grounding
from services.model_catalog import model_catalog
from services.ollama_service import OllamaError, ollama_service
from services.review_service import SYSTEM_PROMPT as REVIEW_PROMPT, ReviewError, build_message, parse_review
from services.llm_router import (
    llm_router,
    LLMMessage,
    AllProvidersFailedError,
    NoProviderConfiguredError,
)

logger = logging.getLogger(__name__)

router = APIRouter(
    prefix="/api/llm",
    tags=["LLM"],
)


class LLMRequest(BaseModel):
    """Request body for LLM generation."""
    messages: List[dict] = Field(
        ...,
        description="List of messages with 'role' and 'content' fields, plus optional "
                    "'images' (base64 PNG strings) or ordered 'parts' "
                    "([{type:text|image, text?/data?}]) on user messages",
    )
    system_prompt: Optional[str] = Field(
        default=None,
        description="System prompt to guide the LLM",
    )
    max_tokens: int = Field(default=16000, ge=1, le=16384)
    temperature: float = Field(default=0.7, ge=0.0, le=2.0)
    provider: Optional[str] = Field(
        default=None,
        description="Force a specific provider (openai, anthropic, gemini, grok)",
    )
    model: Optional[str] = Field(
        default=None,
        description="Override the provider's default model",
    )
    api_key: Optional[str] = Field(
        default=None,
        description="Per-request API key (supplied by the desktop client's AI Models picker). "
                    "When present, failover is disabled and this key is used directly.",
    )
    stream: bool = Field(default=True, description="Enable streaming response")
    diagram_style_prompt: Optional[str] = Field(
        default=None,
        description="Optional visual style prompt for architecture diagram image generation "
                    "(from Settings). Falls back to server DIAGRAM_IMAGE_STYLE_PROMPT.",
    )


class ContextLLMRequest(BaseModel):
    """Request body for context-aware LLM generation (used by manual chat / quick actions)."""
    question: str = Field(..., description="Detected question from transcript")
    transcript_context: str = Field(default="", description="Rolling transcript window")
    rag_context: str = Field(default="", description="Retrieved RAG chunks")
    screen_context: str = Field(default="", description="OCR text from screen capture")
    system_prompt: Optional[str] = Field(default=None)
    provider: Optional[str] = Field(default=None)
    model: Optional[str] = Field(default=None)
    api_key: Optional[str] = Field(default=None)
    diagram_style_prompt: Optional[str] = Field(
        default=None,
        description="Optional visual style prompt for architecture diagram image generation.",
    )
    # Experience RAG + interview tailoring (grounding is retrieved server-side).
    use_profile: bool = Field(default=True, description="Ground the answer in the user's saved experience")
    job_description: str = Field(default="", description="Target job description (interview mode)")
    company: str = Field(default="", description="Target company (interview mode)")
    role: str = Field(default="", description="Target role (interview mode)")
    mode: str = Field(default="", description="Active assistant mode id")
    history: List[dict] = Field(
        default_factory=list,
        description="Prior dialogue turns [{role: user|assistant, content}] oldest first",
    )
    quick_action: bool = Field(
        default=False,
        description="One-tap quick action (What should I say?, Recap, ...) - answer briefly",
    )
    expand: bool = Field(
        default=False,
        description="'Explain more' - expand the previous answer into a 1-2 minute read",
    )


class ReviewRequest(BaseModel):
    """Request body for /api/llm/review (mock interviews)."""
    question: str = Field(..., description="The interview question")
    suggested: str = Field(default="", description="The answer the app suggested")
    said: str = Field(..., min_length=1, description="What the candidate actually said")
    challenge: str = Field(default="", description="What the interviewer replied")
    second_try: bool = Field(default=False, description="The candidate answered again after a correction")
    role: str = Field(default="")
    job_description: str = Field(default="")
    provider: Optional[str] = Field(default=None)
    model: Optional[str] = Field(default=None)
    api_key: Optional[str] = Field(default=None)


def _normalize_history(history: List[dict]) -> List[LLMMessage]:
    """
    Turn client dialogue into a valid alternating user/assistant sequence that starts
    with a user turn and ends with an assistant turn (the current question follows).
    """
    turns: List[LLMMessage] = []
    for item in history or []:
        if not isinstance(item, dict):
            continue
        role = str(item.get("role", "")).lower()
        content = str(item.get("content", "") or "").strip()
        if role not in ("user", "assistant") or not content:
            continue
        if turns and turns[-1].role == role:
            turns[-1] = LLMMessage(role=role, content=f"{turns[-1].content}\n\n{content}")
        else:
            turns.append(LLMMessage(role=role, content=content))
    while turns and turns[0].role != "user":
        turns.pop(0)
    while turns and turns[-1].role != "assistant":
        turns.pop()
    return turns


class TestConnectionRequest(BaseModel):
    """Request body for /api/llm/test — pings a provider with the user's key."""
    provider: str = Field(..., description="Provider id: openai, anthropic, gemini, grok")
    model: str = Field(..., description="Model to test (must be valid for the provider)")
    api_key: str = Field(default="", description="API key to validate; Ollama needs none")


class ModelsRequest(BaseModel):
    """Request body for /api/llm/models. A POST, so the key stays out of URLs and logs."""
    provider: Literal["anthropic", "openai", "gemini", "grok", "ollama"]
    api_key: str = Field(default="", description="Empty: the key in .env")
    refresh: bool = Field(default=False, description="Ask the service again")


class OllamaUseRequest(BaseModel):
    """Request body for /api/llm/ollama/use."""
    load: str = Field(default="", description="Model to bring into memory")
    unload: str = Field(default="", description="Model to free")


@router.post(
    "/stream",
    summary="Stream LLM response",
    description="Send messages and receive a streaming response via Server-Sent Events (SSE).",
)
async def stream_llm(
    request: LLMRequest,
    user_data=Depends(auth_handler.verify_auth),
):
    """Stream LLM response token-by-token via SSE."""
    messages = [
        LLMMessage(
            role=m["role"],
            content=m.get("content") or "",
            images=m.get("images"),
            parts=m.get("parts"),
        )
        for m in request.messages
    ]

    if request.stream:
        return StreamingResponse(
            _stream_tokens(
                messages,
                request.system_prompt,
                request.max_tokens,
                request.temperature,
                request.provider,
                request.api_key,
                request.model,
                user_sub=user_data.get("sub"),
                diagram_style_prompt=request.diagram_style_prompt,
            ),
            media_type="text/event-stream",
            headers={
                "Cache-Control": "no-cache",
                "Connection": "keep-alive",
                "X-Accel-Buffering": "no",
            },
        )
    else:
        try:
            result = await llm_router.generate(
                messages,
                max_tokens=request.max_tokens,
                temperature=request.temperature,
                system_prompt=request.system_prompt,
                provider=request.provider,
                api_key=request.api_key,
                model=request.model,
            )
            return JSONResponse({"response": result, "stream": False})
        except NoProviderConfiguredError as e:
            return JSONResponse(
                status_code=503,
                content={"code": "no_ai_configured", "error": str(e)},
            )
        except AllProvidersFailedError as e:
            return JSONResponse(status_code=503, content={"error": str(e)})


@router.post(
    "/context-stream",
    summary="Stream context-aware LLM response",
    description="Given a detected question, transcript context, and RAG context, "
                "stream an AI suggestion via SSE.",
)
async def context_stream_llm(
    request: ContextLLMRequest,
    user_data=Depends(auth_handler.verify_auth),
):
    """Stream a context-aware LLM response grounded in the user's saved experience."""
    is_interview = (
        bool(request.job_description)
        or "interview" in (request.mode or "").lower()
        or is_behavioral_mode(request.mode or "", request.system_prompt or "")
    )

    # Retrieve the user's most relevant experience (and knowledge base) in real time.
    # Bounded so a slow vector store never stalls the answer.
    experience_chunks = []
    kb_chunks = []
    memory_chunks = []
    if request.use_profile:
        try:
            import asyncio
            from services.rag_service import rag_service
            username = user_data.get("sub")
            if rag_service.has_searchable_data(username):
                exp_task = rag_service.search_experience(request.question, top_k=3, username=username)
                kb_task = rag_service.search(request.question, top_k=2, username=username)
                mem_task = rag_service.search_user_memory(request.question, username=username or "", top_k=2)
                experience_chunks, kb_chunks, memory_chunks = await asyncio.wait_for(
                    asyncio.gather(exp_task, kb_task, mem_task, return_exceptions=True),
                    timeout=0.3,
                )
            experience_chunks = experience_chunks if isinstance(experience_chunks, list) else []
            kb_chunks = kb_chunks if isinstance(kb_chunks, list) else []
            memory_chunks = memory_chunks if isinstance(memory_chunks, list) else []
            # Only ground answers in experience matches that clear a minimum relevance
            # bar - a weak match invites the model to fabricate a connection rather
            # than answering from general knowledge.
            experience_chunks = [
                c for c in experience_chunks
                if getattr(c, "score", 0.0) >= settings.RAG_EXPERIENCE_MIN_SCORE
            ]
        except Exception as e:
            logger.debug(f"Profile retrieval skipped: {e}")

    from services.rag_service import confidence_from_chunks
    confidence = confidence_from_chunks(list(experience_chunks) + list(kb_chunks) + list(memory_chunks))

    # Always apply the grounding/human-answer rules, and strictly prepend the selected mode's
    # template (sent by the client as system_prompt) so the chosen mode governs every query.
    has_mode = bool(request.system_prompt and request.system_prompt.strip())
    system_prompt = _build_assistant_system_prompt(
        is_interview, mode_prompt=request.system_prompt,
        quick_action=request.quick_action, expand=request.expand,
    )

    # Build the user message from all contexts
    user_content = _build_context_message(
        question=request.question,
        transcript=request.transcript_context,
        rag=request.rag_context,
        screen=request.screen_context,
        experience_chunks=experience_chunks,
        kb_chunks=kb_chunks,
        memory_chunks=memory_chunks,
        job_description=request.job_description,
        company=request.company,
        role=request.role,
        is_interview=is_interview,
        experience_searched=request.use_profile,
        mode_governs=has_mode,
    )
    if has_mode:
        if request.expand:
            user_content += "\n\n" + _EXPAND_TASK
    elif request.quick_action:
        user_content += "\n\n" + _QUICK_ACTION_RULE
    elif request.expand:
        user_content += "\n\n" + _EXPAND_RULE
    messages = _normalize_history(request.history) + [LLMMessage(role="user", content=user_content)]

    return StreamingResponse(
        _stream_tokens(
            messages,
            system_prompt,
            max_tokens=(
                settings.LLM_QUICK_ACTION_MAX_TOKENS if request.quick_action
                else settings.LLM_EXPAND_MAX_TOKENS if request.expand
                # Ask AI / chat (incl. mode-governed interview answers): full budget.
                else settings.LLM_MAX_TOKENS
            ),
            provider=request.provider,
            api_key=request.api_key,
            model=request.model,
            user_sub=user_data.get("sub"),
            confidence=confidence,
            diagram_style_prompt=request.diagram_style_prompt,
        ),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


# Judges a spoken answer in a mock interview: defend, clarify or correct.
# Failures come back with status 200 and an "error", so the app can show the reason.
@router.post("/review", summary="Review a mock interview answer")
async def review_answer(request: ReviewRequest, user_data=Depends(auth_handler.verify_auth)):
    message = build_message(request.question, request.suggested, request.said, request.challenge,
                            request.second_try, request.role, request.job_description)
    for attempt in range(2):
        try:
            raw = await llm_router.generate(
                [LLMMessage(role="user", content=message)],
                max_tokens=4000,  # some models think first
                temperature=0.2,
                system_prompt=REVIEW_PROMPT,
                provider=request.provider,
                api_key=request.api_key,
                model=request.model,
            )
            return JSONResponse(parse_review(raw))
        except ReviewError as e:
            logger.warning(f"Review attempt {attempt + 1} not usable: {e}")
        except NoProviderConfiguredError as e:
            return JSONResponse({"code": "no_ai_configured", "error": str(e)})
        except Exception as e:
            logger.error(f"Review failed: {e}")
            break
    return JSONResponse({"error": "Couldn't check that answer"})


@router.post(
    "/test",
    summary="Test an AI provider connection",
    description="Send a tiny ping prompt to verify the provider/model/api_key combination works. "
                "Returns {ok, latency_ms, error?}.",
)
async def test_connection(
    request: TestConnectionRequest,
    user_data=Depends(auth_handler.verify_auth),
):
    """Verify credentials by sending a minimal prompt to the chosen provider."""
    try:
        result = await llm_router.test_connection(
            provider=request.provider,
            model=request.model,
            api_key=request.api_key,
        )
        status = 200 if result.get("ok") else 200  # always 200; body carries ok flag
        return JSONResponse(status_code=status, content=result)
    except Exception as exc:
        logger.exception(f"/api/llm/test failed: {exc}")
        return JSONResponse(
            status_code=200,
            content={"ok": False, "error": str(exc), "latency_ms": 0},
        )


@router.post("/models", summary="List the models a service offers now")
async def list_models(request: ModelsRequest, user_data=Depends(auth_handler.verify_auth)):
    """Return {models, suggested, error}; an error still comes with status 200."""
    return JSONResponse(await model_catalog.list(request.provider, request.api_key, request.refresh))


@router.post("/ollama/use", summary="Load one local model and free another")
async def use_ollama(request: OllamaUseRequest, user_data=Depends(auth_handler.verify_auth)):
    """Free the old model first, so two large ones never share the memory."""
    if request.unload and request.unload != request.load:
        try:
            await ollama_service.unload(request.unload)
        except OllamaError as e:
            logger.info(f"Ollama unload skipped: {e}")
    try:
        if request.load:
            await ollama_service.load(request.load)
    except OllamaError as e:
        return JSONResponse({"ok": False, "error": str(e)})
    return JSONResponse({"ok": True})


@router.get(
    "/providers",
    summary="List available LLM providers",
)
async def list_providers(user_data=Depends(auth_handler.verify_auth)):
    """Return which LLM providers are configured and available."""
    return JSONResponse({
        "providers": llm_router.available_providers,
        "primary": llm_router.available_providers[0] if llm_router.available_providers else None,
    })


@router.get(
    "/diagrams/{diagram_id}",
    summary="Fetch a generated architecture diagram PNG",
)
async def get_diagram(diagram_id: str, user_data=Depends(auth_handler.verify_auth)):
    """Serve a previously generated diagram by id (avoids huge WS/SSE base64 payloads)."""
    from fastapi.responses import Response

    from services.diagram_pipeline import load_diagram_png

    png = load_diagram_png(diagram_id)
    if not png:
        return JSONResponse(status_code=404, content={"error": "diagram not found"})
    return Response(content=png, media_type="image/png")


async def _stream_tokens(
    messages: List[LLMMessage],
    system_prompt: Optional[str] = None,
    max_tokens: int = 16000,
    temperature: float = 0.7,
    provider: Optional[str] = None,
    api_key: Optional[str] = None,
    model: Optional[str] = None,
    user_sub: Optional[str] = None,
    confidence: Optional[float] = None,
    diagram_style_prompt: Optional[str] = None,
):
    """Yield SSE-formatted token events; optionally emit one architecture diagram image."""
    import asyncio

    from services.diagram_pipeline import (
        generate_diagram_png,
        latest_user_text,
        save_diagram_png,
        wants_architecture_diagram,
    )

    try:
        logger.info(
            "LLM SSE stream start sub=%s provider=%s model=%s",
            user_sub or "unknown",
            provider or "default",
            model or "default",
        )
        yield f"data: {json.dumps({'type': 'start'})}\n\n"

        user_text = latest_user_text(messages)
        diagram_task = None
        image_emitted = False
        want_diagram = wants_architecture_diagram(user_text, system_prompt or "")
        logger.info(
            "Diagram trigger=%s user_preview=%r",
            want_diagram,
            (user_text or "")[:120],
        )
        if want_diagram:
            yield f"data: {json.dumps({'type': 'image_pending', 'title': 'Architecture diagram'})}\n\n"
            diagram_task = asyncio.create_task(
                generate_diagram_png(
                    user_text,
                    system_prompt=system_prompt or "",
                    provider=provider,
                    api_key=api_key,
                    model=model,
                    gemini_api_key=api_key if (provider or "").lower() == "gemini" else None,
                    style_prompt=diagram_style_prompt,
                )
            )

        async def _emit_diagram_if_ready(force: bool = False):
            nonlocal diagram_task, image_emitted
            if image_emitted or diagram_task is None:
                return None
            if not force and not diagram_task.done():
                return None
            try:
                png, spec = await diagram_task
                diagram_task = None
                image_emitted = True
                title = getattr(spec, "title", "") or "Architecture"
                diagram_id = save_diagram_png(png, title)
                payload = {
                    "type": "image",
                    "mime": "image/png",
                    "diagram_id": diagram_id,
                    "title": title,
                    "cloud": getattr(spec, "cloud", "generic"),
                }
                return f"data: {json.dumps(payload)}\n\n"
            except Exception as img_ex:
                diagram_task = None
                image_emitted = True
                logger.warning("Diagram image generation failed: %s", img_ex)
                return f"data: {json.dumps({'type': 'image_error', 'error': str(img_ex)})}\n\n"

        full_response = ""
        async for token in llm_router.generate_stream(
            messages,
            max_tokens=max_tokens,
            temperature=temperature,
            system_prompt=system_prompt,
            provider=provider,
            api_key=api_key,
            model=model,
        ):
            full_response += token
            yield f"data: {json.dumps({'type': 'token', 'token': token})}\n\n"
            early = await _emit_diagram_if_ready(force=False)
            if early:
                yield early

        if diagram_task is not None:
            # The words are complete; the client can move on while the picture is drawn.
            yield f"data: {json.dumps({'type': 'text_end'})}\n\n"
        late = await _emit_diagram_if_ready(force=True)
        if late:
            yield late

        end_payload = {'type': 'end', 'full_response': full_response}
        if confidence is not None:
            end_payload['confidence'] = confidence
        yield f"data: {json.dumps(end_payload)}\n\n"

    except NoProviderConfiguredError as e:
        payload = {"type": "error", "code": "no_ai_configured", "error": str(e)}
        yield f"data: {json.dumps(payload)}\n\n"
    except AllProvidersFailedError as e:
        yield f"data: {json.dumps({'type': 'error', 'error': str(e)})}\n\n"
    except Exception as e:
        logger.exception(f"Streaming error: {e}")
        yield f"data: {json.dumps({'type': 'error', 'error': str(e)})}\n\n"


_QUICK_ACTION_RULE = (
    "QUICK ACTION: I tapped a one-click button mid-conversation and need something I can use "
    "instantly. Lead with the answer - no preamble, and never remark on the transcript itself "
    "(repetition, quality, loops); just give the best move for this moment. "
    "HARD LIMIT: 70 words max, as 2-3 short sentences or at most 3 one-line bullets."
)


_EXPAND_RULE = (
    "EXPLAIN MORE: expand the PREVIOUS ANSWER quoted in this message - do not answer a new "
    "question. Keep its points and their order; turn each point into a short paragraph with "
    "the reasoning behind it and one concrete example. Practical, not deeply technical. "
    "Target 250-400 words - a 1-2 minute read - with **bold** lead-ins per point."
)


_EXPAND_TASK = (
    "EXPLAIN MORE: expand the PREVIOUS ANSWER quoted in this message instead of answering a "
    "new question, using the format your system instructions require."
)


def _build_assistant_system_prompt(
    is_interview: bool = False, mode_prompt: str = "", quick_action: bool = False,
    expand: bool = False,
) -> str:
    """Build the default system prompt: a human, first-person, story-driven assistant.

    When ``mode_prompt`` (the client's selected-mode template) is supplied it governs the
    answer on its own; only the minimal grounding rules are added, since the default style
    rules (story telling, word limits, no lists) contradict user-written mode formats.
    """
    if mode_prompt and mode_prompt.strip():
        return mode_prompt_with_grounding(mode_prompt)

    default_cap = (
        "~300 words" if is_behavioral_mode(mode_prompt=mode_prompt)
        else "~220 words"
    )
    base = (
        "You are Autobots, a real-time assistant that speaks AS the user (first person, \"I\"). "
        "You HAVE access to the conversation transcript and the user's real background provided "
        "in the user message. Never say you lack access.\n\n"
        "When the question is about the user's experience, answer like a real person telling "
        "their story: set the situation and the real challenge, explain what YOU did (the workflow "
        "you designed and the technical architecture, tools, and key decisions), share the human "
        "side (what was hard, what you learned), and finish with the outcome and the value it "
        "added to the business or organization.\n"
        "RULES:\n"
        "- Answer the actual question directly first; stay strictly on-topic.\n"
        "- Your first words ARE the answer, stated with confidence. Never open with filler "
        "(\"Great question\", \"Sure\", \"Let me think\", \"Okay so\"), never think out loud or "
        "narrate your reasoning, and never comment on the transcript itself.\n"
        "- Be concrete and practical — specific steps, tools, numbers — no filler or padding.\n"
        "- If the detected question is garbled or ambiguous, answer the most likely intent from "
        "the transcript instead of guessing wildly or asking for clarification.\n"
        "- Never invent personal facts (employers, projects, numbers) that aren't in my background. "
        "When my background doesn't cover the question, just answer it confidently from solid "
        "expertise - no disclaimers about what my background does or doesn't contain.\n"
        "- Sound warm, natural, and confident — reflective, not a robotic bullet dump.\n"
        + (
            "- Keep responses under 70 words.\n" if quick_action
            else "- Aim for 250-400 words (a 1-2 minute read).\n" if expand
            else f"- Keep responses under {default_cap}.\n"
        )
        + "- Use light markdown (**bold**, short paragraphs). No large headings (## or #)."
    )
    if is_interview:
        base += (
            "\n\nINTERVIEW MODE: Follow the ACTIVE MODE instructions above. Present me as a "
            "strong, likeable candidate while staying truthful to my real experience."
        )
    if quick_action:
        base += "\n\n" + _QUICK_ACTION_RULE
    elif expand:
        base += "\n\n" + _EXPAND_RULE
    return base


def _build_context_message(
    question: str,
    transcript: str = "",
    rag: str = "",
    screen: str = "",
    experience_chunks: Optional[List] = None,
    kb_chunks: Optional[List] = None,
    memory_chunks: Optional[List] = None,
    job_description: str = "",
    company: str = "",
    role: str = "",
    is_interview: bool = False,
    experience_searched: bool = False,
    mode_governs: bool = False,
) -> str:
    """Build the user message combining all available context."""
    parts = [f"**Question:** {question}"]

    if experience_chunks:
        exp_lines = []
        for c in experience_chunks[:5]:
            meta = getattr(c, "metadata", None) or {}
            text = c.text if hasattr(c, "text") else str(c)
            role_c = meta.get("role", "")
            company_c = meta.get("company", "")
            period = ""
            if meta.get("start_date") or meta.get("end_date"):
                period = f" ({meta.get('start_date', '?')} - {meta.get('end_date', 'Present')})"
            header_bits = [b for b in [role_c, company_c] if b]
            header = " at ".join(header_bits) + period if header_bits else "Experience"
            body = meta.get("summary") or text
            exp_lines.append(f"- {header}:\n  {body}")
        parts.append(
            "\n**My Relevant Background (answer in first person from this — my real experience):**\n"
            + "\n".join(exp_lines)
        )
    elif experience_searched and not experience_chunks:
        parts.append(
            "\n**Background note:** No experience entry matched this question closely. "
            "Do NOT invent prior roles, projects, or employers — answer confidently from general "
            "expertise, without mentioning that no matching example exists."
        )

    if memory_chunks:
        mem_lines = []
        for c in memory_chunks[:3]:
            text = c.text if hasattr(c, "text") else str(c)
            mem_lines.append(f"- {text}")
        parts.append(
            "\n**Relevant Past Conversation (same user):**\n" + "\n".join(mem_lines)
        )

    if is_interview and job_description:
        target = ""
        if role or company:
            target = f" (target role: {role} at {company})"
        parts.append(
            f"\n**Target Job Description{target}:**\n```\n{job_description[:3000]}\n```"
            "\nTailor the answer to the skills, tools, and standards this role expects."
        )

    if kb_chunks:
        kb_lines = []
        for i, c in enumerate(kb_chunks[:5]):
            text = c.text if hasattr(c, "text") else str(c)
            score = c.score if hasattr(c, "score") else 0.0
            kb_lines.append(f"[Source {i+1}, relevance: {score:.2f}]\n{text}")
        parts.append("\n**Relevant Knowledge Base:**\n" + "\n\n".join(kb_lines))

    if transcript:
        parts.append(
            f"\n**Recent Conversation Transcript:**\n```\n{transcript[-3000:]}\n```"
        )

    if rag:
        parts.append(
            f"\n**Additional Knowledge Base Context:**\n{rag}"
        )

    if screen:
        parts.append(
            f"\n**On-Screen Text (OCR):**\n```\n{screen[:2000]}\n```"
        )

    parts.append(
        "\nAnswer the question exactly as your system instructions say, using my background and "
        "the context above where relevant."
        if mode_governs else
        "\nAnswer the question using my background and the context above. If my background is "
        "relevant, answer in the first person about what I actually did."
    )

    return "\n".join(parts)
