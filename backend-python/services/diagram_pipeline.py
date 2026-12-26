"""
Architecture diagram pipeline for Autobots.

Two agents:
  1. DiagramSpecAgent — text LLM → structured JSON (components, tiers, cloud, …)
  2. GeminiImageAgent — google-genai Nano Banana → one PNG flow diagram

Used from the LLM SSE stream when the question looks like system design (HLD/LLD/ML).
Failures never break the text answer — callers catch and emit ``image_error``.
"""
from __future__ import annotations

import asyncio
import base64
import json
import logging
import os
import re
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from config import settings

logger = logging.getLogger(__name__)

# Lightweight WS/SSE payloads: store PNG on disk and let the client GET by id.
_DIAGRAM_DIR = Path(__file__).resolve().parent.parent / "data" / "diagrams"


def save_diagram_png(png: bytes, title: str = "Architecture") -> str:
    """Persist PNG and return a short diagram_id for client fetch."""
    _DIAGRAM_DIR.mkdir(parents=True, exist_ok=True)
    diagram_id = uuid.uuid4().hex
    path = _DIAGRAM_DIR / f"{diagram_id}.png"
    path.write_bytes(png)
    # Sidecar metadata (optional)
    meta = {"title": title or "Architecture", "bytes": len(png)}
    (_DIAGRAM_DIR / f"{diagram_id}.json").write_text(json.dumps(meta), encoding="utf-8")
    logger.info("Saved diagram %s (%d bytes) title=%r", diagram_id, len(png), title)
    return diagram_id


def load_diagram_png(diagram_id: str) -> Optional[bytes]:
    if not diagram_id or not re.fullmatch(r"[0-9a-f]{32}", diagram_id):
        return None
    path = _DIAGRAM_DIR / f"{diagram_id}.png"
    if not path.is_file():
        return None
    return path.read_bytes()

_DESIGN_HINTS = re.compile(
    r"\b("
    r"hld|lld|high[\s\-]?level\s+design|low[\s\-]?level\s+design|"
    r"system\s+design|architecture|multi[\s\-]?tier|multi[\s\-]?agent|"
    r"rate\s*limiter|distributed|microservice|class\s+diagram|"
    r"sequence\s+diagram|uml|component\s+diagram|data\s+flow|"
    r"edm|ssl|certificate|sharepoint|topology|orchestrat|"
    r"design\s+a\b|build\s+a\b.*\b(system|service|platform|tool|agent)\b"
    r")\b",
    re.I,
)
_EXCLUDE_HINTS = re.compile(
    r"\b("
    r"leetcode|two\s+sum|binary\s+search|write\s+a\s+function|"
    r"sql\s+query|select\s+from|behavioral|tell\s+me\s+about\s+a\s+time|"
    r"star\s+method|coding\s+problem|algorithm\s+only"
    r")\b",
    re.I,
)
_CLOUD_AWS = re.compile(r"\b(aws|amazon\s+web\s+services|ec2|s3|dynamodb|lambda|eks)\b", re.I)
_CLOUD_AZURE = re.compile(r"\b(azure|microsoft\s+cloud|aks|cosmos\s*db|blob\s+storage)\b", re.I)
_CLOUD_GCP = re.compile(r"\b(gcp|google\s+cloud|gke|bigquery|cloud\s+run|pubsub)\b", re.I)

_SPEC_SYSTEM = (
    "You extract an architecture diagram specification as STRICT JSON only. "
    "No markdown fences, no commentary. Schema:\n"
    "{"
    '"title": string, '
    '"one_line_context": string, '
    '"cloud": "aws"|"azure"|"gcp"|"generic", '
    '"components": [string], '
    '"tiers": [string], '
    '"requirements": [string], '
    '"edges": [{"from": string, "to": string, "label": string}]'
    "}\n"
    "Use the interview cloud if clear; else generic. Keep lists short (3-10 items)."
)


@dataclass
class DiagramSpec:
    title: str = "Architecture"
    one_line_context: str = ""
    cloud: str = "generic"
    components: List[str] = field(default_factory=list)
    tiers: List[str] = field(default_factory=list)
    requirements: List[str] = field(default_factory=list)
    edges: List[Dict[str, str]] = field(default_factory=list)

    def to_image_prompt(self, style_prompt: Optional[str] = None) -> str:
        style = (style_prompt or "").strip() or getattr(
            settings, "DIAGRAM_IMAGE_STYLE_PROMPT", ""
        ).strip()
        if not style:
            style = (
                "Generate a clean, text-only minimalist system design flowchart on a white "
                "engineering grid background, using simple dark-outlined rectangular process "
                "nodes and diamond decision gates connected by precise orthogonal arrows, "
                "featuring crisp, high-contrast typography that explicitly names the exact "
                "cloud services inside each component block with zero icons, logos, or "
                "decorative graphics."
            )
        cloud_label = {
            "aws": "AWS",
            "azure": "Azure",
            "gcp": "Google Cloud (GCP)",
            "generic": "cloud-agnostic",
        }.get(self.cloud, "cloud-agnostic")
        comps = ", ".join(self.components[:12]) or "core services"
        tiers = ", ".join(self.tiers[:8]) or "client, API, services, data"
        reqs = "; ".join(self.requirements[:8]) or "scalable, reliable"
        edge_bits = []
        for e in self.edges[:16]:
            if not isinstance(e, dict):
                continue
            fr, to, lab = e.get("from", ""), e.get("to", ""), e.get("label", "")
            if fr and to:
                edge_bits.append(f"{fr} → {to}" + (f" ({lab})" if lab else ""))
        edges = "; ".join(edge_bits) or "show clear data/control flow between components"
        return (
            f"{style}\n\n"
            f"Architecture content to depict (name exact services in each box; "
            f"no icons, logos, watermarks, or decorative clutter; NOT a photo, NOT ASCII art):\n"
            f"Title: {self.title}\n"
            f"One-line context: {self.one_line_context or self.title}\n"
            f"Cloud flavor: {cloud_label} — use {cloud_label} service naming where natural.\n"
            f"Tiers/layers: {tiers}\n"
            f"Components: {comps}\n"
            f"Requirements: {reqs}\n"
            f"Flows: {edges}\n"
            f"Layout: left-to-right or top-to-bottom multi-tier with orthogonal connectors."
        )


_MODE_DESIGN_MARKERS = (
    "system design",
    "lld_system_design",
    "hld_system",
    "uml_4_tier",
    "rule_creative_senior_architect",
    "part 1 of 2",
    "stages 1, 2, and 3",
    "bespoke end-to-end topology",
    "detected: hld",
    "detected: lld",
)


def wants_architecture_diagram(
    user_text: str = "",
    system_prompt: str = "",
    mode: str = "",
) -> bool:
    """True for HLD/LLD/system-design style asks; false for coding/SQL/behavioral."""
    if not getattr(settings, "DIAGRAM_IMAGES_ENABLED", True):
        return False
    user = user_text or ""
    sp = (system_prompt or "").lower()
    mode_l = (mode or "").lower()

    # Explicit coding/SQL/behavioral on the user turn — skip unless user also asked HLD/LLD.
    if _EXCLUDE_HINTS.search(user) and not _DESIGN_HINTS.search(user):
        return False

    if _DESIGN_HINTS.search(user):
        return True

    # Interview Mode system-design engine: fire for any non-trivial incident/architecture
    # scenario (e.g. SSL / EDM / multi-agent) even when the user text omits "design".
    mode_is_design = any(m in sp for m in _MODE_DESIGN_MARKERS) or "interview" in mode_l
    if mode_is_design and len(user.strip()) >= 24:
        if re.search(
            r"\b(design|architect|scale|tier|service|agent|edm|ssl|certificate|"
            r"sharepoint|gcs|s3|azure|aws|gcp|topology|orchestr|workflow|"
            r"incident|connector|pipeline|microservice|multi[\s\-]?agent|"
            r"rate\s*limit|queue|cache|failover|remediat)\b",
            user,
            re.I,
        ):
            return True
        # Screen OCR / scenario prompts often lack those nouns but still need a diagram
        # when the active mode is locked to HLD/LLD Part 1–2.
        if any(m in sp for m in ("lld_system_design", "uml_4_tier", "part 1 of 2", "stages 1")):
            return True

    return False


def infer_cloud(text: str) -> str:
    if _CLOUD_AWS.search(text or ""):
        return "aws"
    if _CLOUD_AZURE.search(text or ""):
        return "azure"
    if _CLOUD_GCP.search(text or ""):
        return "gcp"
    return "generic"


def _parse_spec_json(raw: str) -> DiagramSpec:
    text = (raw or "").strip()
    if text.startswith("```"):
        text = re.sub(r"^```(?:json)?\s*", "", text)
        text = re.sub(r"\s*```$", "", text)
    try:
        start, end = text.find("{"), text.rfind("}")
        if start >= 0 and end > start:
            text = text[start : end + 1]
        data = json.loads(text)
    except Exception:
        return DiagramSpec(one_line_context=(raw or "")[:200])

    cloud = str(data.get("cloud") or "generic").lower()
    if cloud not in ("aws", "azure", "gcp", "generic"):
        cloud = "generic"
    edges_raw = data.get("edges") or []
    edges: List[Dict[str, str]] = []
    for e in edges_raw:
        if isinstance(e, dict):
            edges.append({
                "from": str(e.get("from") or ""),
                "to": str(e.get("to") or ""),
                "label": str(e.get("label") or ""),
            })
    return DiagramSpec(
        title=str(data.get("title") or "Architecture")[:120],
        one_line_context=str(data.get("one_line_context") or "")[:300],
        cloud=cloud,
        components=[str(x) for x in (data.get("components") or []) if x][:12],
        tiers=[str(x) for x in (data.get("tiers") or []) if x][:8],
        requirements=[str(x) for x in (data.get("requirements") or []) if x][:8],
        edges=edges[:16],
    )


async def build_diagram_spec(
    user_text: str,
    system_prompt: str = "",
    provider: Optional[str] = None,
    api_key: Optional[str] = None,
    model: Optional[str] = None,
) -> DiagramSpec:
    """DiagramSpecAgent: one short LLM call → structured spec."""
    from services.llm_router import LLMMessage, llm_router

    cloud_hint = infer_cloud(f"{user_text}\n{system_prompt}")
    user = (
        f"Cloud hint (override if text is clearer): {cloud_hint}\n\n"
        f"User / interview material:\n{(user_text or '')[:4000]}"
    )
    try:
        raw = await llm_router.generate(
            [LLMMessage(role="user", content=user)],
            max_tokens=800,
            temperature=0.2,
            system_prompt=_SPEC_SYSTEM,
            provider=provider,
            api_key=api_key,
            model=model,
        )
        spec = _parse_spec_json(raw)
        if spec.cloud == "generic" and cloud_hint != "generic":
            spec.cloud = cloud_hint
        if not spec.one_line_context:
            spec.one_line_context = (user_text or "").strip().split("\n")[0][:200]
        return spec
    except Exception as ex:
        logger.warning("DiagramSpecAgent failed: %s", ex)
        return DiagramSpec(
            title="Architecture",
            one_line_context=(user_text or "").strip().split("\n")[0][:200],
            cloud=cloud_hint,
            components=["Client", "API Gateway", "Service", "Data store"],
            tiers=["Client", "Edge", "Application", "Data"],
            requirements=["availability", "scalability"],
        )


def _extract_image_bytes_from_interaction(interaction: Any) -> Optional[bytes]:
    """Best-effort extract PNG/JPEG bytes from google-genai interaction / response objects."""
    # Sample shape: interaction.output_image.data (base64 str)
    out_img = getattr(interaction, "output_image", None)
    if out_img is not None:
        data = getattr(out_img, "data", None)
        if isinstance(data, (bytes, bytearray)):
            return bytes(data)
        if isinstance(data, str) and data:
            try:
                return base64.b64decode(data)
            except Exception:
                pass

    # Newer SDK: outputs / candidates with inline_data
    for attr in ("outputs", "output", "candidates", "parts"):
        node = getattr(interaction, attr, None)
        if node is None:
            continue
        items = node if isinstance(node, list) else [node]
        for item in items:
            inline = getattr(item, "inline_data", None) or getattr(item, "inlineData", None)
            if inline is None and isinstance(item, dict):
                inline = item.get("inline_data") or item.get("inlineData")
            if inline is not None:
                data = getattr(inline, "data", None) if not isinstance(inline, dict) else inline.get("data")
                if isinstance(data, (bytes, bytearray)):
                    return bytes(data)
                if isinstance(data, str) and data:
                    try:
                        return base64.b64decode(data)
                    except Exception:
                        pass
            # Nested content.parts
            content = getattr(item, "content", None)
            if content is not None:
                got = _extract_image_bytes_from_interaction(content)
                if got:
                    return got
    return None


def _generate_image_sync(prompt: str, api_key: Optional[str] = None) -> bytes:
    """GeminiImageAgent (sync). Prefer google-genai Interactions API; fall back to generativeai."""
    key = (api_key or settings.GEMINI_API_KEY or "").strip()
    if not key:
        raise RuntimeError("No GEMINI_API_KEY configured for diagram image generation")

    model = getattr(settings, "GEMINI_IMAGE_MODEL", None) or "gemini-nano-banana-2.1"
    os.environ.setdefault("GOOGLE_API_KEY", key)

    # Path 1: google.genai Client.interactions (user sample)
    try:
        from google import genai  # type: ignore

        client = genai.Client(api_key=key)
        if hasattr(client, "interactions"):
            interaction = client.interactions.create(model=model, input=prompt)
            data = _extract_image_bytes_from_interaction(interaction)
            if data:
                return data
        # Path 1b: models.generate_content with image modality if available
        if hasattr(client, "models"):
            resp = client.models.generate_content(model=model, contents=prompt)
            data = _extract_image_bytes_from_interaction(resp)
            if data:
                return data
    except Exception as ex:
        logger.warning("google-genai image path failed: %s", ex)

    # Path 2: legacy google.generativeai (may not support image-out; try anyway)
    try:
        import google.generativeai as genai_old  # type: ignore

        genai_old.configure(api_key=key)
        gmodel = genai_old.GenerativeModel(model)
        resp = gmodel.generate_content(prompt)
        data = _extract_image_bytes_from_interaction(resp)
        if data:
            return data
        # Some responses put binary in candidates[0].content.parts
        for cand in getattr(resp, "candidates", None) or []:
            content = getattr(cand, "content", None)
            for part in getattr(content, "parts", None) or []:
                inline = getattr(part, "inline_data", None)
                if inline and getattr(inline, "data", None):
                    raw = inline.data
                    if isinstance(raw, str):
                        return base64.b64decode(raw)
                    return bytes(raw)
    except Exception as ex:
        logger.warning("google.generativeai image fallback failed: %s", ex)

    raise RuntimeError(
        f"Gemini image model '{model}' returned no image bytes. "
        "Check GEMINI_IMAGE_MODEL / API access for Nano Banana image generation."
    )


async def generate_diagram_png(
    user_text: str,
    system_prompt: str = "",
    provider: Optional[str] = None,
    api_key: Optional[str] = None,
    model: Optional[str] = None,
    gemini_api_key: Optional[str] = None,
    style_prompt: Optional[str] = None,
) -> Tuple[bytes, DiagramSpec]:
    """Run Spec agent then Image agent. Returns (png_bytes, spec)."""
    spec = await build_diagram_spec(
        user_text,
        system_prompt=system_prompt,
        provider=provider,
        api_key=api_key,
        model=model,
    )
    prompt = spec.to_image_prompt(style_prompt=style_prompt)
    img_key = (
        gemini_api_key
        or (api_key if (provider or "").lower() == "gemini" else None)
        or settings.GEMINI_API_KEY
    )
    png = await asyncio.to_thread(_generate_image_sync, prompt, img_key)
    return png, spec


def latest_user_text(messages: List[Any]) -> str:
    for m in reversed(messages or []):
        role = getattr(m, "role", None) or (m.get("role") if isinstance(m, dict) else None)
        if role != "user":
            continue
        content = getattr(m, "content", None)
        if content is None and isinstance(m, dict):
            content = m.get("content")
        if isinstance(content, str) and content.strip():
            return content
        parts = getattr(m, "parts", None) or (m.get("parts") if isinstance(m, dict) else None) or []
        texts = []
        for p in parts:
            if isinstance(p, dict) and p.get("type") == "text" and p.get("text"):
                texts.append(str(p["text"]))
        if texts:
            return "\n".join(texts)
    return ""
