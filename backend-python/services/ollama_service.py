"""
Ollama: models that run on this Mac. Optional; nothing else depends on it.
"""
import json
import logging
from typing import Any, AsyncGenerator, Dict, List, Optional

import httpx

from config import settings

logger = logging.getLogger(__name__)

KEEP_LOADED = "30m"
NOT_RUNNING = "Ollama isn't running. Open the Ollama app, then press Refresh."
NO_MODELS = "No Ollama models are downloaded. In Terminal, run: ollama pull <model name>"


class OllamaError(Exception):
    """Something Ollama said no to, in words for the user."""


class OllamaService:
    def __init__(self, transport: Optional[httpx.AsyncBaseTransport] = None):
        self._transport = transport
        self._capabilities: Dict[str, List[str]] = {}

    def _client(self, timeout: Any) -> httpx.AsyncClient:
        """Make a client for the local server. Proxies are ignored on purpose."""
        return httpx.AsyncClient(base_url=settings.OLLAMA_BASE_URL, timeout=timeout,
                                 transport=self._transport, trust_env=False)

    async def _call(self, method: str, path: str, body: Optional[dict] = None, timeout: float = 5) -> dict:
        """Send one request and return its JSON. Every failure becomes an OllamaError."""
        try:
            async with self._client(timeout) as client:
                reply = await client.request(method, path, json=body)
        except httpx.ConnectError as e:
            raise OllamaError(NOT_RUNNING) from e
        except httpx.HTTPError as e:
            raise OllamaError("Ollama didn't answer in time") from e
        if reply.status_code != 200:
            raise OllamaError(self._reason(reply.content))
        return reply.json() if reply.content else {}

    @staticmethod
    def _reason(raw: bytes) -> str:
        """Pull Ollama's own error message out of a failed reply."""
        try:
            return str(json.loads(raw).get("error") or "Ollama returned an error")
        except (ValueError, AttributeError):
            return "Ollama returned an error"

    async def capabilities(self, model: str) -> List[str]:
        """What a model can do, such as "vision" or "thinking". Remembered per model."""
        if model not in self._capabilities:
            shown = await self._call("POST", "/api/show", {"model": model})
            self._capabilities[model] = shown.get("capabilities") or []
        return self._capabilities[model]

    async def models(self) -> List[Dict[str, Any]]:
        """
        List the downloaded chat models, loaded ones first, then smallest first.
        Embedding models are left out because they can't answer.
        """
        self._capabilities.clear()
        downloaded = (await self._call("GET", "/api/tags")).get("models") or []
        loaded = {m.get("name") for m in (await self._call("GET", "/api/ps")).get("models") or []}
        found = []
        for m in downloaded:
            try:
                can = await self.capabilities(m["name"])
            except OllamaError:
                can = []
            if can and "completion" not in can:
                continue
            found.append({"id": m["name"], "name": m["name"], "size": m.get("size", 0),
                          "loaded": m["name"] in loaded, "vision": "vision" in can})
        return sorted(found, key=lambda m: (not m["loaded"], m["size"]))

    async def load(self, model: str) -> None:
        """Bring a model into memory, so its first answer isn't slow."""
        await self._call("POST", "/api/generate", {"model": model, "keep_alive": KEEP_LOADED}, timeout=180)

    async def unload(self, model: str) -> None:
        """Free the memory a model holds."""
        await self._call("POST", "/api/generate", {"model": model, "keep_alive": 0}, timeout=20)

    async def chat(self, model: str, messages: List[dict], max_tokens: int,
                   temperature: float) -> AsyncGenerator[Dict[str, Any], None]:
        """
        Stream a reply as Ollama's own events. Pictures are dropped for models
        that can't see, since the captured text is in the message as well.
        """
        can = await self.capabilities(model)
        if "vision" not in can:
            messages = [{k: v for k, v in m.items() if k != "images"} for m in messages]
        body: Dict[str, Any] = {
            "model": model, "messages": messages, "stream": True, "keep_alive": KEEP_LOADED,
            # Ollama's default window can cut off the transcript and screen text.
            "options": {"num_ctx": settings.OLLAMA_CONTEXT, "num_predict": max_tokens, "temperature": temperature},
        }
        if "thinking" in can:
            body["think"] = False
        try:
            async with self._client(httpx.Timeout(180, connect=3)) as client:
                async with client.stream("POST", "/api/chat", json=body) as reply:
                    if reply.status_code != 200:
                        raise OllamaError(self._reason(await reply.aread()))
                    async for line in reply.aiter_lines():
                        if not line.strip():
                            continue
                        event = json.loads(line)
                        if event.get("error"):
                            raise OllamaError(str(event["error"]))
                        yield event
        except httpx.ConnectError as e:
            raise OllamaError(NOT_RUNNING) from e
        except httpx.HTTPError as e:
            raise OllamaError("Ollama stopped answering") from e


ollama_service = OllamaService()
