"""A provider picked in the app must be the one that answers."""
import asyncio

import pytest

from services.llm_router import LLMMessage, LLMRouter, NoProviderConfiguredError


class FakeProvider:
    last_finish_reason = "stop"

    def __init__(self, name, fail=False):
        self.name, self.fail, self.models = name, fail, []

    async def generate_stream(self, messages, model_override=None, **_):
        self.models.append(model_override)
        if self.fail:
            raise RuntimeError("down")
        yield self.name


def ask(providers, **choice):
    router = LLMRouter()
    router._providers = {p.name: p for p in providers}
    router._provider_order = [p.name for p in providers]

    async def run():
        return "".join([t async for t in router.generate_stream([LLMMessage("user", "hi")], **choice)])

    return asyncio.run(run())


def test_chosen_provider_answers_without_a_race():
    openai, claude = FakeProvider("openai"), FakeProvider("anthropic")
    assert ask([openai, claude], provider="anthropic", model="my-model") == "anthropic"
    assert claude.models == ["my-model"]
    assert openai.models == []


def test_chosen_provider_is_never_replaced():
    openai, claude = FakeProvider("openai"), FakeProvider("anthropic", fail=True)
    with pytest.raises(RuntimeError, match="down"):
        ask([openai, claude], provider="anthropic", model="my-model")
    with pytest.raises(NoProviderConfiguredError, match="grok"):
        ask([openai, claude], provider="grok", model="my-model")
    assert openai.models == []


def test_claude_reply_with_a_thinking_block():
    from types import SimpleNamespace as Obj

    from services.llm_router import AnthropicProvider

    async def create(**_):
        return Obj(content=[Obj(type="thinking", thinking="hm"), Obj(type="text", text="Hello")])

    provider = AnthropicProvider()
    provider._client = Obj(messages=Obj(create=create))
    assert asyncio.run(provider.generate([LLMMessage("user", "hi")])) == "Hello"
