"""
OCR Service for Autobots

Reads screenshots on this Mac with Apple's Vision framework, through ocrmac.
Nothing leaves the computer.
"""
import asyncio
import base64
import io
import logging
import re
import time
from typing import Dict, List, Optional, Tuple

from PIL import Image

logger = logging.getLogger(__name__)

# (text, confidence, (x, y, width, height)): 0 to 1, y measured from the bottom.
Piece = Tuple[str, float, Tuple[float, float, float, float]]


# Code fonts draw zero with a slash. Inside a real word, such as "smørrebrød", it is a letter.
_SLASHED_ZERO = re.compile(r"(?<![^\W\d_])[øØ](?![^\W\d_])")


def join_pieces(pieces: List[Piece], width: int, height: int) -> str:
    """
    Put the pieces Vision finds back into lines, and the lines into blocks.
    Blocks keep side-by-side columns (a sidebar and an editor) from mixing.
    Indentation is rebuilt from positions, so code stays readable.
    """
    boxes = []
    for text, _confidence, (x, y, w, h) in pieces:
        if text.strip():
            boxes.append({"text": _SLASHED_ZERO.sub("0", text.strip()), "x": x * width, "end": (x + w) * width,
                          "top": (1 - y - h) * height, "h": max(h * height, 1.0)})
    boxes.sort(key=lambda b: b["top"] + b["h"] / 2)

    rows: List[List[dict]] = []
    for box in boxes:
        middle = box["top"] + box["h"] / 2
        first = rows[-1][0] if rows else None
        if first and abs(middle - first["top"] - first["h"] / 2) < 0.5 * min(box["h"], first["h"]):
            rows[-1].append(box)
        else:
            rows.append([box])

    lines: List[dict] = []
    for row in rows:
        row.sort(key=lambda b: b["x"])
        line = None
        for box in row:
            # A wide gap on one row is another column, not another word.
            if line and box["x"] - line["end"] < 2.5 * line["h"]:
                line["text"] += " " + box["text"]
                line["end"] = max(line["end"], box["end"])
            else:
                line = dict(box)
                lines.append(line)

    blocks: List[List[dict]] = []
    for line in lines:
        best, best_overlap = None, 0.0
        for block in blocks:
            last = block[-1]
            overlap = min(line["end"], last["end"]) - max(line["x"], last["x"])
            if overlap > best_overlap and line["top"] - last["top"] - last["h"] < 2.5 * line["h"]:
                best, best_overlap = block, overlap
        if best is None:
            blocks.append([line])
        else:
            best.append(line)

    out = []
    for block in blocks:
        left = min(b["x"] for b in block)
        # The longest line gives the steadiest character width. Positions are a little
        # off, so indentation is rounded to steps of two spaces.
        longest = max(block, key=lambda b: len(b["text"]))
        char = max((longest["end"] - longest["x"]) / len(longest["text"]), 1.0)
        out.append("\n".join(" " * min(40, 2 * round((b["x"] - left) / char / 2)) + b["text"] for b in block))
    return "\n\n".join(out)


class OCRService:
    """Apple Vision text recognition. No external API calls."""

    def __init__(self):
        self._ocrmac = None
        self._ready = False
        self._error = "Text recognition is still loading"

    async def warm_up(self) -> None:
        """
        Load the recognizer before the first capture needs it.
        macOS can take about 30 seconds the first time a program uses it.
        """
        start = time.perf_counter()
        try:
            await asyncio.to_thread(self._load)
            self._ready = True
            logger.info(f"ocrmac ready in {time.perf_counter() - start:.1f}s")
        except Exception as e:
            self._error = f"ocrmac is not available: {e}"
            logger.warning(self._error)

    def _load(self) -> None:
        """Import ocrmac and read one blank picture, which loads Apple's model."""
        from ocrmac import ocrmac

        self._ocrmac = ocrmac
        self._read(Image.new("RGB", (200, 60), "white"))

    def _read(self, image: Image.Image) -> str:
        """Recognize one picture and return its text in reading order."""
        pieces = self._ocrmac.OCR(image, framework="vision", recognition_level="accurate").recognize()
        return join_pieces(pieces, image.width, image.height)

    async def extract_text(
        self,
        image_base64: str,
        use_ai: bool = False,
        query: Optional[str] = None,
    ) -> Dict:
        """
        Extract text from a base64-encoded image. ``use_ai`` and ``query`` are
        accepted for older clients and ignored. Answers at once while loading,
        so the app can use its own recognizer instead of waiting.
        """
        if not self._ready:
            return {"success": False, "error": self._error, "text": "", "method": "unavailable"}
        start = time.perf_counter()
        try:
            image = Image.open(io.BytesIO(base64.b64decode(image_base64))).convert("RGB")
            text = await asyncio.to_thread(self._read, image)
        except Exception as e:
            logger.exception(f"OCR extraction error: {e}")
            return {"success": False, "error": str(e), "text": "", "method": "error"}
        ms = int((time.perf_counter() - start) * 1000)
        logger.info(f"ocrmac read {len(text)} chars from {image.width}x{image.height} in {ms} ms")
        return {"success": True, "text": text, "method": "ocrmac", "ms": ms,
                "width": image.width, "height": image.height}

    @property
    def is_available(self) -> bool:
        return self._ready

    @property
    def info(self) -> Dict:
        return {"available": self._ready, "engine": "ocrmac", "error": None if self._ready else self._error}


ocr_service = OCRService()
