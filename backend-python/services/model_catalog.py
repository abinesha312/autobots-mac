"""
The models each AI service offers right now, asked from the service itself.
"""
import hashlib
import logging
import re
import time
from typing import Any, Dict, List, Optional, Tuple

import httpx

from config import settings
from services.ollama_service import NO_MODELS, OllamaError, ollama_service

logger = logging.getLogger(__name__)

KEEP_SECONDS = 3600

# Models these services list that can't hold a normal chat through our requests.
_NOT_CHAT = re.compile(
    r"audio|realtime|transcribe|tts|image|live|whisper|embedding|moderation|search|codex|-pro(-|$)|instruct|healthcare"
)
_NOT_CHAT_GEMINI = re.compile(
    r"tts|image|transcribe|banana|robotics|computer-use|customtools|omni|embedding|live|audio"
    # Still listed by Google, but closed to new users.
    r"|^gemini-2\.5-|^gemini-4-argon$"
)
_DATED = re.compile(r"-(\d{4}-\d{2}-\d{2}|\d{8})$")


class CatalogError(Exception):
    """Why a list couldn't be fetched, in words for the user."""


def chat_models(provider: str, raw: List[Dict[str, Any]]) -> List[Dict[str, str]]:
    """
    Turn a service's raw list into chat models only, newest first where dated.
    A dated copy is dropped when the plain name is also offered.
    """
    if provider == "anthropic":
        found = [{"id": m["id"], "name": m.get("display_name") or m["id"]} for m in raw]
    elif provider == "gemini":
        found = []
        for m in raw:
            name = m["name"].split("/")[-1]
            if ("generateContent" in m.get("supportedGenerationMethods", [])
                    and name.startswith(("gemini-", "gemma-")) and not _NOT_CHAT_GEMINI.search(name)):
                found.append({"id": name, "name": m.get("displayName") or name})
        found.reverse()
    else:
        starts = ("gpt-", "chat", "o1", "o3", "o4") if provider == "openai" else ("grok-",)
        kept = [m for m in raw if m["id"].startswith(starts) and not _NOT_CHAT.search(m["id"])]
        kept.sort(key=lambda m: m.get("created", 0), reverse=True)
        found = [{"id": m["id"], "name": m["id"]} for m in kept]
    ids = {m["id"] for m in found}
    return [m for m in found if _DATED.sub("", m["id"]) == m["id"] or _DATED.sub("", m["id"]) not in ids]


class ModelCatalog:
    def __init__(self, transport: Optional[httpx.AsyncBaseTransport] = None):
        self._transport = transport
        self._kept: Dict[Tuple[str, str], Tuple[float, List[Dict[str, str]]]] = {}

    @staticmethod
    def _defaults(provider: str) -> Tuple[str, str]:
        """The .env key and the suggested fast model of a service."""
        return {
            "anthropic": (settings.ANTHROPIC_API_KEY, settings.ANTHROPIC_MODEL),
            "openai": (settings.OPENAI_API_KEY, settings.LLM_RACE_OPENAI_MODEL),
            "gemini": (settings.GEMINI_API_KEY, settings.GEMINI_MODEL),
            "grok": (settings.XAI_API_KEY, settings.XAI_MODEL),
        }[provider]

    async def list(self, provider: str, api_key: str = "", refresh: bool = False) -> Dict[str, Any]:
        """
        Return ``{models, suggested, error}`` for one service and never raise.
        Cloud lists are kept for an hour; Ollama's is always read fresh.
        """
        if provider == "ollama":
            try:
                models = await ollama_service.models()
            except OllamaError as e:
                return {"models": [], "suggested": None, "error": str(e)}
            return {"models": models, "suggested": models[0]["id"] if models else None,
                    "error": None if models else NO_MODELS}

        env_key, suggested = self._defaults(provider)
        key = api_key or env_key
        if not key:
            return {"models": [], "suggested": suggested, "error": "Add an API key to see every model"}
        slot = (provider, hashlib.sha256(key.encode()).hexdigest())
        kept = self._kept.get(slot)
        if kept and not refresh and time.monotonic() - kept[0] < KEEP_SECONDS:
            return {"models": kept[1], "suggested": suggested, "error": None}
        try:
            models = chat_models(provider, await self._fetch(provider, key))
        except CatalogError as e:
            return {"models": kept[1] if kept else [], "suggested": suggested, "error": str(e)}
        models.sort(key=lambda m: m["id"] != suggested)
        self._kept[slot] = (time.monotonic(), models)
        return {"models": models, "suggested": suggested, "error": None}

    async def _fetch(self, provider: str, key: str) -> List[Dict[str, Any]]:
        """Ask a cloud service for its raw model list, following its pages."""
        bearer = {"Authorization": f"Bearer {key}"}
        url, headers, params, field = {
            "anthropic": ("https://api.anthropic.com/v1/models",
                          {"x-api-key": key, "anthropic-version": "2023-06-01"}, {"limit": "1000"}, "data"),
            "openai": ("https://api.openai.com/v1/models", bearer, {}, "data"),
            "gemini": ("https://generativelanguage.googleapis.com/v1beta/models",
                       {"x-goog-api-key": key}, {"pageSize": "1000"}, "models"),
            "grok": (f"{settings.XAI_BASE_URL}/models", bearer, {}, "data"),
        }[provider]
        found: List[Dict[str, Any]] = []
        try:
            async with httpx.AsyncClient(timeout=10, transport=self._transport) as client:
                for _ in range(5):
                    reply = await client.get(url, headers=headers, params=params)
                    if reply.status_code in (400, 401, 403):
                        raise CatalogError("The service didn't accept the API key")
                    if reply.status_code != 200:
                        raise CatalogError(f"The service returned an error ({reply.status_code})")
                    page = reply.json()
                    found += page.get(field) or []
                    if not page.get("nextPageToken"):
                        break
                    params = {**params, "pageToken": page["nextPageToken"]}
        except (httpx.HTTPError, ValueError) as e:
            logger.warning(f"Model list from {provider} failed: {type(e).__name__}")
            raise CatalogError("The service can't be reached") from e
        return found


model_catalog = ModelCatalog()
