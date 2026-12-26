"""Mock interview reviews: the three verdicts, and what the AI is told."""
import json

import pytest
from fastapi.testclient import TestClient

from api import routes_llm
from main import app
from services.llm_router import NoProviderConfiguredError
from services.review_service import SYSTEM_PROMPT, ReviewError, build_message, parse_review

BODY = {"question": "Is binary search O(log n)?", "suggested": "Yes, O(log n).", "said": "It is O(n).", "challenge": "Are you sure?"}


# Replaces the AI with fixed replies and remembers what it was asked.
@pytest.fixture
def ai(monkeypatch):
    calls, replies = [], []

    async def generate(messages, **options):
        calls.append((messages, options))
        reply = replies.pop(0)
        if isinstance(reply, Exception):
            raise reply
        return reply

    monkeypatch.setattr(routes_llm.llm_router, "generate", generate)
    return calls, replies


# Sends one review request through the real app.
# The host must be one the server trusts.
def post(body=BODY):
    return TestClient(app, base_url="http://localhost").post("/api/llm/review", json=body)


@pytest.mark.parametrize("verdict", ["defend", "clarify", "correct"])
def test_each_verdict_comes_through(ai, verdict):
    ai[1].append(json.dumps({"verdict": verdict, "answer": "Say this.", "why": "Because."}))
    assert post().json() == {"verdict": verdict, "answer": "Say this.", "why": "Because."}


def test_the_ai_sees_what_was_said_and_the_chosen_model(ai):
    ai[1].append('{"verdict": "correct", "answer": "a"}')
    post({**BODY, "provider": "anthropic", "model": "m", "api_key": "k"})
    messages, options = ai[0][0]
    for text in (BODY["question"], BODY["suggested"], BODY["said"], BODY["challenge"]):
        assert text in messages[0].content
    assert (options["provider"], options["model"], options["api_key"]) == ("anthropic", "m", "k")
    assert options["system_prompt"] == SYSTEM_PROMPT


def test_an_unusable_reply_is_tried_once_more(ai):
    ai[1].extend(["no idea", '{"verdict": "defend", "answer": "Yes."}'])
    assert post().json()["verdict"] == "defend"
    ai[1].extend(["no", "still no"])
    assert "error" in post().json()
    assert len(ai[0]) == 4


def test_failures_are_explained(ai):
    ai[1].append(NoProviderConfiguredError("no key"))
    assert post().json()["code"] == "no_ai_configured"
    ai[1].append(RuntimeError("secret detail"))
    reply = post().json()
    assert "error" in reply and "secret" not in reply["error"]


def test_said_is_required():
    assert post({**BODY, "said": ""}).status_code == 422


def test_json_in_other_text():
    raw = 'Here {it} is:\n```json\n{"verdict": "Correct", "answer": "A {x} b.", "why": null}\n```'
    assert parse_review(raw) == {"verdict": "correct", "answer": "A {x} b.", "why": ""}
    for bad in ("", "{}", '{"verdict": "maybe", "answer": "a"}', '{"verdict": "defend", "answer": ""}', '{"verdict": "def'):
        with pytest.raises(ReviewError):
            parse_review(bad)


def test_the_second_try_replaces_the_challenge():
    text = build_message("Q", "S", "new words", "Are you sure?", second_try=True)
    assert "SECOND TRY" in text and "Are you sure?" not in text


def test_the_rules_about_mishearings_and_backing_down():
    assert "misheard" in SYSTEM_PROMPT and "NOT evidence of a mistake" in SYSTEM_PROMPT
