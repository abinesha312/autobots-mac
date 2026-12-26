"""
Tool calling for every AI service, behind one shape. History is kept neutral, and each
service's own reply is kept beside it, because some need their exact words back.
"""
import asyncio
import json
import logging
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional

import httpx

from config import settings

logger = logging.getLogger(__name__)


class ModelError(Exception):
    """Why the AI didn't answer, in words for the user."""


@dataclass
class Call:
    id: str
    name: str
    args: Dict[str, Any]


@dataclass
class Reply:
    text: str = ""
    calls: List[Call] = field(default_factory=list)
    raw: Any = None
    tokens: int = 0
    cut: bool = False


# History entries:
#   {"role": "user", "text": str, "images": [base64 png]}
#   {"role": "assistant", "reply": Reply}
#   {"role": "tools", "results": [{"id", "name", "text", "image"}]}


def _args(raw: Any) -> Dict[str, Any]:
    """Tool arguments as a dictionary. Broken JSON is passed on so the model can be told."""
    if isinstance(raw, dict):
        return raw
    try:
        value = json.loads(raw or "{}")
        return value if isinstance(value, dict) else {"_broken": str(raw)[:200]}
    except ValueError:
        return {"_broken": str(raw)[:200]}


def _kind(data: str) -> str:
    """The app sends JPEG where speed matters and PNG elsewhere."""
    return "image/jpeg" if data.startswith("/9j/") else "image/png"


_clients: Dict[tuple, Any] = {}


def _openai(key: str, **options: Any) -> Any:
    """One client per key, so its connection stays open and the next task starts faster."""
    from openai import AsyncOpenAI
    place = (id(asyncio.get_running_loop()), key, options.get("base_url"))
    if place not in _clients:
        _clients[place] = AsyncOpenAI(api_key=key, max_retries=3, timeout=240, **options)
    return _clients[place]


class Anthropic:
    append_only = True

    def __init__(self, key: str, model: str):
        from anthropic import AsyncAnthropic
        self.client, self.model = AsyncAnthropic(api_key=key, max_retries=3, timeout=240), model
        self.drops_thoughts = False

    async def ask(self, system: str, history: List[dict], tools: List[dict], limit: int) -> Reply:
        """One turn with Claude. The unchanged start of the chat is cached, which makes long tasks cheaper."""
        def picture(data):
            return {"type": "image", "source": {"type": "base64", "media_type": _kind(data), "data": data}}
        messages = []
        for item in history:
            if item["role"] == "user":
                messages.append({"role": "user", "content": [picture(i) for i in item.get("images") or []]
                                 + [{"type": "text", "text": item["text"]}]})
            elif item["role"] == "assistant":
                messages.append({"role": "assistant", "content": item["reply"].raw})
            else:
                messages.append({"role": "user", "content": [
                    {"type": "tool_result", "tool_use_id": r["id"],
                     "content": [{"type": "text", "text": r["text"] or "(empty)"}] + ([picture(r["image"])] if r.get("image") else [])}
                    for r in item["results"]]})
        # Two user turns in a row are joined, since a tool result must come first in its turn.
        joined: List[dict] = []
        for m in messages:
            if joined and joined[-1]["role"] == m["role"] == "user":
                joined[-1]["content"] = joined[-1]["content"] + m["content"]
            else:
                joined.append(m)
        last = dict(joined[-1]["content"][-1], cache_control={"type": "ephemeral"})
        joined[-1] = {"role": "user", "content": joined[-1]["content"][:-1] + [last]}
        request = dict(
            model=self.model, max_tokens=limit, messages=joined,
            system=[{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}],
            tools=[{"name": t["name"], "description": t["description"], "input_schema": t["parameters"]} for t in tools])
        reply = await self._send(request)
        raw = [b.model_dump(exclude_none=True) for b in reply.content]
        used = reply.usage
        return Reply(
            text="".join(b.text for b in reply.content if b.type == "text"),
            calls=[Call(b.id, b.name, _args(b.input)) for b in reply.content if b.type == "tool_use"],
            raw=raw or [{"type": "text", "text": "(no words)"}],
            tokens=used.input_tokens + used.output_tokens + (used.cache_creation_input_tokens or 0)
            + (used.cache_read_input_tokens or 0) // 10,
            cut=reply.stop_reason == "max_tokens")


    async def _send(self, request: dict):
        """
        Send one turn. After an old part of the chat was cut, Claude refuses the thoughts that
        came after it; from then on this chat is sent with permission to drop those.
        """
        from anthropic import BadRequestError
        if not self.drops_thoughts:
            try:
                return await self.client.messages.create(**request)
            except BadRequestError as e:
                if "bound to a different conversation" not in str(e):
                    raise
                logger.info("An old part of the chat was cut, so earlier thoughts are dropped")
                self.drops_thoughts = True
        return await self.client.beta.messages.create(
            **request, betas=["thinking-binding-controls-2026-08-01"],
            thinking={"type": "adaptive", "block_binding": {"prefix_mismatch_behavior": "drop_block"}})


class OpenAI:
    _plain = set()  # models that don't take the reasoning settings

    def __init__(self, key: str, model: str):
        self.key, self.model = key, model
        self.effort, self.fast = "", False

    async def ask(self, system: str, history: List[dict], tools: List[dict], limit: int) -> Reply:
        """One turn through OpenAI's Responses API. Nothing is stored on their side."""
        from openai import BadRequestError

        def picture(data):
            return {"type": "input_image", "image_url": f"data:{_kind(data)};base64,{data}", "detail": "high"}
        items: List[Any] = []
        for item in history:
            if item["role"] == "user":
                items.append({"role": "user", "content": [{"type": "input_text", "text": item["text"]}]
                              + [picture(i) for i in item.get("images") or []]})
            elif item["role"] == "assistant":
                items += item["reply"].raw
            else:
                for r in item["results"]:
                    items.append({"type": "function_call_output", "call_id": r["id"], "output": r["text"] or "(empty)"})
                shown = [picture(r["image"]) for r in item["results"] if r.get("image")]
                if shown:
                    items.append({"role": "user", "content": shown})
        body: Dict[str, Any] = dict(
            model=self.model, instructions=system, input=items, max_output_tokens=limit, store=False,
            tools=[{"type": "function", "name": t["name"], "description": t["description"],
                    "parameters": t["parameters"], "strict": False} for t in tools])
        client = _openai(self.key)
        if self.effort:
            body["reasoning"] = {"effort": self.effort}
        if self.fast:
            body["service_tier"] = "priority"
        if self.model not in self._plain:
            body["include"] = ["reasoning.encrypted_content"]
        try:
            reply = await client.responses.create(**body)
        except BadRequestError as e:
            if "include" not in body or "ncrypted" not in str(e):
                raise
            self._plain.add(self.model)
            del body["include"]
            reply = await client.responses.create(**body)
        raw = [o.model_dump(exclude_none=True) for o in reply.output]
        for o in raw:
            o.pop("status", None)
        return Reply(text=reply.output_text or "",
                     calls=[Call(o.call_id, o.name, _args(o.arguments)) for o in reply.output if o.type == "function_call"],
                     raw=raw, tokens=reply.usage.total_tokens if reply.usage else 0,
                     cut=reply.status == "incomplete")


class Grok:
    def __init__(self, key: str, model: str):
        from openai import AsyncOpenAI
        self.client = AsyncOpenAI(api_key=key, base_url=settings.XAI_BASE_URL, max_retries=3, timeout=240)
        self.model = model

    async def ask(self, system: str, history: List[dict], tools: List[dict], limit: int) -> Reply:
        """One turn through xAI's chat endpoint, which follows OpenAI's older format."""
        def user(text, images):
            return {"role": "user", "content": [{"type": "text", "text": text}] + [
                {"type": "image_url", "image_url": {"url": f"data:{_kind(i)};base64,{i}"}} for i in images]}
        messages: List[dict] = [{"role": "system", "content": system}]
        for item in history:
            if item["role"] == "user":
                messages.append(user(item["text"], item.get("images") or []))
            elif item["role"] == "assistant":
                messages.append(item["reply"].raw)
            else:
                messages += [{"role": "tool", "tool_call_id": r["id"], "content": r["text"] or "(empty)"} for r in item["results"]]
                shown = [r["image"] for r in item["results"] if r.get("image")]
                if shown:
                    messages.append(user("The screen:", shown))
        reply = await self.client.chat.completions.create(
            model=self.model, messages=messages, max_tokens=limit,
            tools=[{"type": "function", "function": {"name": t["name"], "description": t["description"],
                                                     "parameters": t["parameters"]}} for t in tools])
        message = reply.choices[0].message
        return Reply(text=message.content or "",
                     calls=[Call(c.id, c.function.name, _args(c.function.arguments)) for c in message.tool_calls or []],
                     raw=message.model_dump(exclude_none=True), tokens=reply.usage.total_tokens if reply.usage else 0,
                     cut=reply.choices[0].finish_reason == "length")


class Gemini:
    def __init__(self, key: str, model: str):
        self.key, self.model = key, model

    async def ask(self, system: str, history: List[dict], tools: List[dict], limit: int) -> Reply:
        """One turn with Gemini over plain HTTP, so its signed parts can be sent back untouched."""
        def picture(data):
            return {"inlineData": {"mimeType": _kind(data), "data": data}}
        contents = []
        for item in history:
            if item["role"] == "user":
                contents.append({"role": "user", "parts": [{"text": item["text"]}] + [picture(i) for i in item.get("images") or []]})
            elif item["role"] == "assistant":
                contents.append(item["reply"].raw)
            else:
                parts: List[dict] = [{"functionResponse": {"name": r["name"], "response": {"result": r["text"]}}} for r in item["results"]]
                contents.append({"role": "user", "parts": parts + [picture(r["image"]) for r in item["results"] if r.get("image")]})
        body = {"contents": contents, "systemInstruction": {"parts": [{"text": system}]},
                "tools": [{"functionDeclarations": tools}], "generationConfig": {"maxOutputTokens": limit}}
        data = await _post(f"https://generativelanguage.googleapis.com/v1beta/models/{self.model}:generateContent",
                           body, {"x-goog-api-key": self.key})
        found = (data.get("candidates") or [{}])[0]
        content = found.get("content") or {}
        parts = content.get("parts") or []
        return Reply(text="".join(p["text"] for p in parts if p.get("text") and not p.get("thought")),
                     calls=[Call(f"g{len(history)}-{n}", p["functionCall"]["name"], _args(p["functionCall"].get("args")))
                            for n, p in enumerate(parts) if "functionCall" in p],
                     raw={"role": "model", "parts": parts or [{"text": "(no words)"}]},
                     tokens=(data.get("usageMetadata") or {}).get("totalTokenCount", 0),
                     cut=found.get("finishReason") == "MAX_TOKENS")


class Ollama:
    def __init__(self, key: str, model: str):
        self.model = model

    async def ask(self, system: str, history: List[dict], tools: List[dict], limit: int) -> Reply:
        """One turn with a model on this Mac. Needs one that can call tools."""
        messages: List[dict] = [{"role": "system", "content": system}]
        for item in history:
            if item["role"] == "user":
                messages.append({"role": "user", "content": item["text"], "images": item.get("images") or []})
            elif item["role"] == "assistant":
                messages.append(item["reply"].raw)
            else:
                messages += [{"role": "tool", "tool_name": r["name"], "content": r["text"]} for r in item["results"]]
                shown = [r["image"] for r in item["results"] if r.get("image")]
                if shown:
                    messages.append({"role": "user", "content": "The screen:", "images": shown})
        data = await _post(f"{settings.OLLAMA_BASE_URL}/api/chat", {
            "model": self.model, "messages": messages, "stream": False,
            "tools": [{"type": "function", "function": t} for t in tools],
            "options": {"num_ctx": max(settings.OLLAMA_CONTEXT, 32768), "num_predict": limit}}, {}, timeout=900)
        message = data.get("message") or {}
        return Reply(text=message.get("content") or "",
                     calls=[Call(f"o{len(history)}-{n}", c["function"]["name"], _args(c["function"].get("arguments")))
                            for n, c in enumerate(message.get("tool_calls") or [])],
                     raw=message, tokens=data.get("prompt_eval_count", 0) + data.get("eval_count", 0),
                     cut=data.get("done_reason") == "length")


async def _post(url: str, body: dict, headers: dict, timeout: float = 240) -> dict:
    """Send JSON and return JSON, trying again when the service is busy."""
    async with httpx.AsyncClient(timeout=timeout) as client:
        for attempt in range(4):
            reply = await client.post(url, json=body, headers=headers)
            if reply.status_code in (429, 500, 502, 503, 504) and attempt < 3:
                await asyncio.sleep(2 ** attempt * 1.5)
                continue
            if reply.status_code != 200:
                try:
                    said = reply.json()["error"]
                    said = said.get("message") if isinstance(said, dict) else said
                except (ValueError, KeyError):
                    said = f"error {reply.status_code}"
                raise ModelError(str(said)[:300])
            return reply.json()
    raise ModelError("The AI service is busy")


_SERVICES = {
    "anthropic": (Anthropic, "ANTHROPIC_API_KEY", "ANTHROPIC_MODEL"), "openai": (OpenAI, "OPENAI_API_KEY", "OPENAI_MODEL"),
    "gemini": (Gemini, "GEMINI_API_KEY", "GEMINI_MODEL"), "grok": (Grok, "XAI_API_KEY", "XAI_MODEL"), "ollama": (Ollama, "", ""),
}


class Model:
    """The picked model, with errors turned into words."""

    def __init__(self, provider: str = "", model: str = "", key: str = "", effort: str = "", fast: bool = False):
        if not provider:
            provider, model = settings.AGENT_PROVIDER, settings.AGENT_MODEL
            key_name = _SERVICES.get(provider, ("", "", ""))[1]
            if key_name and not getattr(settings, key_name) and settings.OPENAI_API_KEY:
                provider, model = "openai", settings.AGENT_SCREEN_MODEL  # one key is enough
        if provider not in _SERVICES:
            raise ModelError(f"Unknown AI service: {provider}")
        cls, key_name, model_name = _SERVICES[provider]
        key = key or (getattr(settings, key_name) if key_name else "")
        model = model or (getattr(settings, model_name) if model_name else "")
        if key_name and not key:
            raise ModelError(f"No API key for {provider}. Add one in Settings › Environment.")
        if not model:
            raise ModelError("No model is set")
        self.name, self.service = f"{provider}/{model}", cls(key, model)
        if provider == "openai":
            self.service.effort, self.service.fast = effort, fast
        self.tokens = 0

    async def ask(self, system: str, history: List[dict], tools: List[dict], limit: int = 16000) -> Reply:
        """One turn. Counts tokens, and raises ModelError for anything that goes wrong."""
        try:
            reply = await self.service.ask(system, history, tools, limit)
        except (ModelError, asyncio.CancelledError):
            raise
        except Exception as e:
            logger.warning(f"{self.name} failed: {type(e).__name__}: {e}")
            body = getattr(e, "body", None)
            said = body.get("message") or (body.get("error") or {}).get("message") if isinstance(body, dict) else None
            raise ModelError(f"{self.name}: {said or type(e).__name__}"[:300])
        self.tokens += reply.tokens
        return reply

    async def pick(self, system: str, text: str, tool: dict, images: Optional[List[str]] = None, limit: int = 4000) -> Dict[str, Any]:
        """Ask for exactly one tool call and return its arguments. Asks again once if it only talked."""
        history: List[dict] = [{"role": "user", "text": text, "images": images or []}]
        for _ in range(2):
            reply = await self.ask(system, history, [tool], limit)
            for call in reply.calls:
                if call.name == tool["name"] and "_broken" not in call.args:
                    return call.args
            history = [{"role": "user", "text": f"{text}\n\nReply only by calling the tool {tool['name']}.", "images": images or []}]
        raise ModelError(f"{self.name} didn't use the tool it was given.")
