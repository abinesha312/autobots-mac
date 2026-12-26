"""Text capture: order, columns, indentation, and the not-ready answer."""
import asyncio
import base64
import io
import sys

import pytest
from PIL import Image, ImageDraw, ImageFont

from services.ocr_service import OCRService, join_pieces


def piece(text, x, top, w, h=0.02):
    return (text, 1.0, (x, 1 - top - h, w, h))


def test_pieces_of_one_line_are_joined():
    found = [piece("items):", 0.21, 0.101, 0.07), piece("def total(self,", 0.05, 0.1, 0.15), piece("return 1", 0.09, 0.13, 0.08)]
    assert join_pieces(found, 1000, 1000) == "def total(self, items):\n    return 1"


def test_columns_do_not_mix():
    found = []
    for i in range(4):
        found += [piece(f"file{i}", 0.02, 0.1 + i * 0.03, 0.05), piece(f"code line {i}", 0.4, 0.1 + i * 0.03, 0.11)]
    assert join_pieces(found, 1000, 1000).split("\n\n") == [
        "\n".join(f"file{i}" for i in range(4)), "\n".join(f"code line {i}" for i in range(4))]


def test_slashed_zero_is_a_zero():
    assert join_pieces([piece("return ø", 0.1, 0.1, 0.2)], 100, 100) == "return 0"
    assert join_pieces([piece("x[1ø] smørrebrød", 0.1, 0.1, 0.2)], 100, 100) == "x[10] smørrebrød"


def test_nothing_found():
    assert join_pieces([], 100, 100) == ""


def test_answers_at_once_while_loading():
    result = asyncio.run(OCRService().extract_text("abc"))
    assert result["success"] is False and result["method"] == "unavailable"


@pytest.mark.skipif(sys.platform != "darwin", reason="Apple Vision")
def test_reads_a_real_picture():
    code = ["def add(a, b):", "    total = a + b", "    return total"]
    image = Image.new("RGB", (1200, 300), "white")
    font = ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", 32)
    for i, line in enumerate(code):
        ImageDraw.Draw(image).text((40, 40 + i * 50), line, fill="black", font=font)
    data = io.BytesIO()
    image.save(data, "PNG")

    async def run():
        service = OCRService()
        await service.warm_up()
        return await service.extract_text(base64.b64encode(data.getvalue()).decode())

    result = asyncio.run(run())
    assert result["method"] == "ocrmac"
    lines = result["text"].split("\n")
    # Vision may space punctuation differently; words, order and indentation must hold.
    assert [l.replace(" ", "") for l in lines] == [l.replace(" ", "") for l in code]
    assert [len(l) - len(l.lstrip()) for l in lines] == [0, 4, 4]
