"""Flux: turns, finished questions, and going back to Nova when it is unavailable."""
import asyncio
import json
import time
from contextlib import contextmanager
from types import SimpleNamespace as Obj

import pytest

from config import settings
from services.deepgram_live_service import DeepgramLiveTranscriptionService, DualDeepgramSession


class FakeSocket:
    """Stands in for Deepgram's connection and notes what is sent."""

    def __init__(self):
        self.sent, self.media = [], 0
        self._websocket = Obj(send=lambda raw: self.sent.append(json.loads(raw)["type"]))

    def send_media(self, data):
        self.media += 1


@pytest.fixture
def stream():
    service = DeepgramLiveTranscriptionService(api_key="k", model="flux-general-en", source="speaker")
    service.ws_client = FakeSocket()
    service.got = []

    async def heard(message):
        service.got.append(message)

    service.on_transcript_callback = heard
    return service


def turn(service, event, text):
    asyncio.run(service._handle_turn({"type": "TurnInfo", "event": event, "transcript": text}))


def test_a_turn_becomes_one_message(stream):
    stream.last_audio_time = time.time()
    turn(stream, "StartOfTurn", "How would")
    turn(stream, "Update", "How would you sort")
    turn(stream, "EndOfTurn", "How would you sort it?")
    assert [m["type"] for m in stream.got] == ["transcript.updated"] * 2 + ["transcript.final", "message.finalized"]
    assert stream.got[2]["transcript"] == "How would you sort it?"
    assert stream.got[3]["reason"] == "end_of_turn"
    turn(stream, "Update", "")
    turn(stream, "StartOfTurn", "Next")
    assert stream.got[-1]["message"] != stream.got[0]["message"]


def test_finished_question_ends_after_a_short_silence(stream):
    stream.last_audio_time = time.time()
    turn(stream, "Update", "How would you sort it?")
    assert stream.ws_client.sent == []
    stream.last_audio_time = time.time() - settings.FLUX_QUESTION_SILENCE_SECONDS - 0.1
    turn(stream, "Update", "So this file is very")
    assert stream.ws_client.sent == []
    turn(stream, "Update", "How would you sort it?")
    assert stream.ws_client.sent == ["ForceEndTurn"]


def test_talk_without_a_pause_is_closed_at_a_sentence(stream):
    stream.last_audio_time = time.time()
    turn(stream, "Update", "word " * 120 + "and")
    assert stream.ws_client.sent == []
    turn(stream, "Update", "word " * 120 + "end.")
    assert stream.ws_client.sent == ["ForceEndTurn"]


def test_flux_unavailable_falls_back_to_nova(stream):
    opened = []

    @contextmanager
    def nova(**options):
        opened.append(options["model"])
        yield Obj(recv=lambda: time.sleep(0.05), send_media=lambda d: None)

    def flux(**options):
        opened.append(options["model"])
        raise RuntimeError("no access")

    stream.deepgram = Obj(listen=Obj(v1=Obj(connect=nova), v2=Obj(connect=flux)))

    async def run():
        async def ignore(_):
            pass
        assert await stream.connect(ignore, ignore)
        await stream.disconnect()

    asyncio.run(run())
    assert opened == ["flux-general-en", settings.DEEPGRAM_MODEL]


def test_only_the_other_side_uses_flux():
    async def run():  # the session makes a lock, which needs a running loop on Python 3.9
        session = DualDeepgramSession(api_key="k")
        assert session.speaker.is_flux and not session.mic.is_flux
        assert not DualDeepgramSession(api_key="k", language="de").speaker.is_flux

    asyncio.run(run())
