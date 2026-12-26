"""Model lists, Ollama and learning which settings a model takes."""
import asyncio
import json

import httpx
import pytest

from config import settings
from services import model_catalog as catalog_module
from services.llm_router import LLMMessage, LLMRouter, OllamaProvider, OpenAIProvider
from services.model_catalog import ModelCatalog, chat_models
from services.ollama_service import NO_MODELS, NOT_RUNNING, OllamaError, OllamaService


def ids(models):
    return [m["id"] for m in models]


def test_openai_list_keeps_chat_models_only():
    raw = [{"id": i, "created": n} for n, i in enumerate([
        "gpt-5.4", "gpt-5.4-2026-03-05", "gpt-6-luna", "gpt-realtime-2", "gpt-image-2", "gpt-5.5-pro",
        "gpt-5.5-pro-2026-04-23", "gpt-4o-mini-tts", "text-embedding-3-small", "whisper-1", "gpt-5.3-codex",
        "gpt-4o-2024-08-06"])]
    assert ids(chat_models("openai", raw)) == ["gpt-4o-2024-08-06", "gpt-6-luna", "gpt-5.4"]


def test_gemini_list_keeps_chat_models_only():
    def model(name, method="generateContent"):
        return {"name": f"models/{name}", "supportedGenerationMethods": [method]}
    raw = [model("gemini-3.8-flash"), model("gemini-3.8-flash-tts"), model("gemini-embedding", "embedContent"),
           model("lyria-4"), model("gemma-4-31b-it"), model("gemini-3-pro-image")]
    assert ids(chat_models("gemini", raw)) == ["gemma-4-31b-it", "gemini-3.8-flash"]


def test_claude_list_keeps_every_model():
    raw = [{"id": "claude-opus-5-6", "display_name": "Claude Opus 5.6"}, {"id": "claude-haiku-4-5-20251001"}]
    assert ids(chat_models("anthropic", raw)) == ["claude-opus-5-6", "claude-haiku-4-5-20251001"]


def test_list_is_kept_and_survives_an_outage(monkeypatch):
    calls, up = [], [True]

    def answer(request):
        calls.append(request)
        if not up[0]:
            raise httpx.ConnectError("down")
        return httpx.Response(200, json={"data": [{"id": "claude-x"}, {"id": settings.ANTHROPIC_MODEL}]})

    async def run():
        catalog = ModelCatalog(httpx.MockTransport(answer))
        first = await catalog.list("anthropic", "key-1")
        await catalog.list("anthropic", "key-1")
        assert len(calls) == 1
        await catalog.list("anthropic", "key-2")
        assert len(calls) == 2
        up[0] = False
        return first, await catalog.list("anthropic", "key-1", refresh=True), await catalog.list("anthropic", "key-3")

    first, stale, none = asyncio.run(run())
    assert ids(first["models"])[0] == first["suggested"] == settings.ANTHROPIC_MODEL
    assert stale["models"] == first["models"] and "reached" in stale["error"]
    assert none["models"] == [] and none["error"]


def test_refused_key_is_explained():
    catalog = ModelCatalog(httpx.MockTransport(lambda r: httpx.Response(401, json={})))
    assert "key" in asyncio.run(catalog.list("openai", "bad"))["error"]


class FakeOllama:
    """Stands in for the Ollama server."""

    def __init__(self, models, loaded=()):
        self.models, self.loaded, self.sent = models, loaded, []

    def __call__(self, request):
        body = json.loads(request.content) if request.content else {}
        self.sent.append((request.url.path, body))
        if request.url.path == "/api/tags":
            return httpx.Response(200, json={"models": [{"name": n, "size": s} for n, (s, _) in self.models.items()]})
        if request.url.path == "/api/ps":
            return httpx.Response(200, json={"models": [{"name": n} for n in self.loaded]})
        if request.url.path == "/api/show":
            return httpx.Response(200, json={"capabilities": self.models[body["model"]][1]})
        if request.url.path == "/api/chat":
            if body["model"] == "broken":
                return httpx.Response(500, json={"error": "not enough memory"})
            events = [{"message": {"content": "Hel"}}, {"message": {"content": "lo"}}, {"done": True, "done_reason": "stop"}]
            return httpx.Response(200, text="\n".join(json.dumps(e) for e in events))
        return httpx.Response(200, json={})


def test_ollama_off_and_empty(monkeypatch):
    def refuse(request):
        raise httpx.ConnectError("refused")
    monkeypatch.setattr(catalog_module, "ollama_service", OllamaService(httpx.MockTransport(refuse)))
    assert asyncio.run(ModelCatalog().list("ollama"))["error"] == NOT_RUNNING
    monkeypatch.setattr(catalog_module, "ollama_service", OllamaService(httpx.MockTransport(FakeOllama({}))))
    assert asyncio.run(ModelCatalog().list("ollama"))["error"] == NO_MODELS


def test_ollama_lists_loaded_first_without_embedding_models():
    fake = FakeOllama({"big": (9, ["completion", "vision"]), "small": (1, ["completion"]), "embed": (1, ["embedding"])}, ["big"])
    models = asyncio.run(OllamaService(httpx.MockTransport(fake)).models())
    assert ids(models) == ["big", "small"]
    assert models[0]["loaded"] and models[0]["vision"] and not models[1]["loaded"]


def test_ollama_answers_without_a_key(monkeypatch):
    fake = FakeOllama({"small": (1, ["completion", "thinking"]), "broken": (1, ["completion"])})
    monkeypatch.setattr("services.llm_router.ollama_service", OllamaService(httpx.MockTransport(fake)))
    ask = LLMMessage("user", "", parts=[{"type": "text", "text": "read this"}, {"type": "image", "data": "abc"}])

    async def run(model):
        return "".join([t async for t in LLMRouter().generate_stream([ask], provider="ollama", model=model, system_prompt="s")])

    assert asyncio.run(run("small")) == "Hello"
    sent = [b for p, b in fake.sent if p == "/api/chat"][0]
    assert sent["messages"] == [{"role": "system", "content": "s"}, {"role": "user", "content": "read this"}]
    assert sent["think"] is False
    with pytest.raises(OllamaError, match="memory"):
        asyncio.run(run("broken"))


def test_ollama_is_never_a_fallback():
    assert "ollama" not in LLMRouter().available_providers
    assert OllamaProvider().is_available() is False


def test_openai_learns_what_a_model_takes():
    provider = OpenAIProvider()
    assert provider._learn("gpt-9", "'reasoning_effort' does not support 'none'. Supported values are: 'low', 'medium', and 'high'.")
    assert provider._efforts["gpt-9"] == "low"
    assert provider._learn("chat-latest", "Use 'max_completion_tokens' instead")
    assert "max_tokens" not in provider._build_chat_kwargs("chat-latest", [], 10, 0.5, False)
    assert not provider._learn("gpt-9", "context too long")
