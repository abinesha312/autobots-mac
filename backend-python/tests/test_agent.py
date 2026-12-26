"""
Tests for the agent: file guard, undo, sandbox, the task loop and its connection.
No AI service is called.
"""
import asyncio
import http.server
import os
import threading
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from config import settings
from services.agent import loop
from services.agent.loop import Task, sort_speech
from services.agent.models import Call, Reply
from services.agent.shell import Shell
from services.agent.workspace import Snapshots, Workspace, WorkspaceError


@pytest.fixture
def project(tmp_path, monkeypatch):
    monkeypatch.setattr(settings, "AGENT_DATA_DIR", str(tmp_path / "data"))
    root = tmp_path / "my project"
    root.mkdir()
    (root / "a.txt").write_text("one\ntwo\n")
    return root


class Fake:
    """Plays back prepared replies in place of an AI model."""
    name, tokens = "fake/model", 0

    def __init__(self, turns, verdicts=(), plan=None):
        self.turns, self.verdicts, self.seen = list(turns), list(verdicts), []
        self.plan = plan or {"kind": "work", "title": "T", "steps": [{"what": "x", "where": "code"}], "checks": ["c"]}

    async def ask(self, system, history, tools, limit=0):
        self.seen.append([dict(h) for h in history])
        calls = self.turns.pop(0)
        if callable(calls):
            calls = await calls()
        return Reply(calls=[Call(f"{len(self.seen)}-{i}", n, a) for i, (n, a) in enumerate(calls)], raw=[])

    async def pick(self, system, text, tool, images=None, limit=0):
        if tool["name"] == "plan":
            return dict(self.plan)
        self.evidence = text
        return self.verdicts.pop(0) if self.verdicts else {"done": True, "missing": []}


def play(project, model, on_event=None, **options):
    """Run one task to its end and return it with everything it sent."""
    events = []

    async def main():
        async def send(event):
            events.append(event)
            if on_event:
                on_event(task, event)
        task = Task("do it", str(project), model, send, **options)
        await asyncio.wait_for(task.run(), 40)
        return task
    return asyncio.run(main()), events


FINISH = ("finish", {"worked": True, "summary": "ok"})


# Files

@pytest.mark.parametrize("name", ["../x", "/etc/hosts", "~/x", "a/../../x"])
def test_paths_outside_are_refused(project, name):
    with pytest.raises(WorkspaceError):
        Workspace(str(project)).write(name, "x")


def test_links_out_git_and_secrets_are_refused(project, tmp_path):
    space = Workspace(str(project))
    (project / "link").symlink_to(tmp_path)
    (project / ".env").write_text("KEY=sekret")
    for attempt in (lambda: space.write("link/x", "x"), lambda: space.write(".git/config", "x"),
                    lambda: space.read(".env"), lambda: space.delete(".")):
        with pytest.raises(WorkspaceError):
            attempt()
    assert "sekret" not in space.search("KEY")
    assert "sekret" not in space.write(".env", "KEY=other")


@pytest.mark.parametrize("folder", ["", "~", "/", "~/Library", "/Users"])
def test_broad_folders_are_refused(folder):
    with pytest.raises(WorkspaceError):
        Workspace(folder)


def test_edit_needs_one_exact_match(project):
    space = Workspace(str(project))
    assert "+2" in space.edit("a.txt", "two", "2")
    with pytest.raises(WorkspaceError):
        space.edit("a.txt", "missing", "x")
    (project / "b.txt").write_text("x x")
    with pytest.raises(WorkspaceError):
        space.edit("b.txt", "x", "y")


def test_undo_restores_and_leaves_later_edits(project, tmp_path):
    space, saved = Workspace(str(project)), Snapshots(tmp_path / "s")
    (project / "b.txt").write_text("b")
    (project / "run.sh").write_text("s")
    (project / "run.sh").chmod(0o755)
    saved.save(space, "t-before")
    space.write("a.txt", "changed")
    space.write("new/deep/c.txt", "c")
    space.delete("run.sh")
    space.write("b.txt", "agent")
    saved.save(space, "t-after")
    (project / "b.txt").write_text("mine")
    restored, left = saved.undo("t")
    assert (project / "a.txt").read_text() == "one\ntwo\n"
    assert not (project / "new").exists()
    assert (project / "run.sh").stat().st_mode & 0o777 == 0o755
    assert left == ["b.txt"] and (project / "b.txt").read_text() == "mine"


# Sandbox

def shell_run(project, tmp_path, command, **options):
    return asyncio.run(Shell(project.resolve(), tmp_path / "private").run(command, options.pop("seconds", 20), **options))


def test_writes_stay_inside(project, tmp_path):
    target = Path.home() / ".autobots-sandbox-test"
    try:
        assert shell_run(project, tmp_path, "echo x > in.txt")["code"] == 0
        assert shell_run(project, tmp_path, "d=$(mktemp -d) && echo x > $d/a && rm -r $d")["code"] == 0
        assert shell_run(project, tmp_path, f"echo x > '{target}'")["code"] != 0
        assert shell_run(project, tmp_path, f"echo x > '{tmp_path}/out.txt'")["code"] != 0
        assert shell_run(project, tmp_path, f"ls '{Path.home()}'")["code"] != 0
        assert shell_run(project, tmp_path, "mkdir -p .git && echo x > .git/config")["code"] != 0
        assert not target.exists() and not (tmp_path / "out.txt").exists()
    finally:
        target.unlink(missing_ok=True)


def test_backend_port_is_closed_to_commands(project, tmp_path, monkeypatch):
    """The same server is reachable on one port and not on the backend's, with internet allowed too."""
    servers = [http.server.ThreadingHTTPServer(("127.0.0.1", 0), http.server.SimpleHTTPRequestHandler) for _ in range(2)]
    for server in servers:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    backend, other = (s.server_address[1] for s in servers)
    monkeypatch.setattr(settings, "API_PORT", backend)
    try:
        for internet in (False, True):
            for host in ("127.0.0.1", "localhost"):
                assert shell_run(project, tmp_path, f"curl -s -m 3 http://{host}:{other} -o /dev/null", internet=internet)["code"] == 0
                assert shell_run(project, tmp_path, f"curl -s -m 3 http://{host}:{backend} -o /dev/null", internet=internet)["code"] != 0
    finally:
        for server in servers:
            server.shutdown()


def test_no_keys_in_the_environment_and_timeout(project, tmp_path, monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "sekret")
    assert "sekret" not in shell_run(project, tmp_path, "env")["output"]
    done = shell_run(project, tmp_path, "sleep 30", seconds=1)
    assert done["code"] is None and done["seconds"] < 5


# The loop

def test_work_check_repair_done(project):
    model = Fake([[("write_file", {"path": "b.txt", "content": "b"}), ("run", {"command": "cat b.txt", "why": "w"}), FINISH],
                  [("write_file", {"path": "b.txt", "content": "better"}), FINISH]],
                 verdicts=[{"done": False, "missing": ["not better"]}, {"done": True, "missing": []}])
    _, events = play(project, model)
    done = events[-1]
    assert done["type"] == "done" and done["ok"] and done["files"] == ["b.txt"]
    assert "not better" in str(model.seen[1]) and "+better" in model.evidence
    assert "changed after the last command" in model.evidence


def test_never_done_without_the_check(project):
    model = Fake([[FINISH]] * 3, verdicts=[{"done": False, "missing": ["m"]}] * 3)
    _, events = play(project, model)
    assert not events[-1]["ok"] and events[-1]["missing"] == ["m"]


def test_limit_stops(project):
    _, events = play(project, Fake([[("list_files", {})]] * 9), max_calls=3)
    assert events[-1]["limit"] and not events[-1]["ok"]


@pytest.mark.parametrize("yes", [True, False])
def test_risky_command_waits_for_approval(project, yes):
    asked = []

    def answer(task, event):
        if event["type"] == "approval":
            asked.append(event)
            asyncio.get_running_loop().call_soon(task.answer, event["id"], {"ok": yes})
    model = Fake([[("run", {"command": "touch ran.txt", "why": "w", "internet": True}), FINISH]])
    play(project, model, answer)
    assert asked[0]["detail"] == "touch ran.txt"
    assert (project / "ran.txt").exists() is yes


def test_new_words_drop_the_old_idea(project):
    def speak(task, event):
        if event["type"] == "tool_end" and not (project / "x").exists():
            (project / "x").touch()
            task.say("use blue")
    model = Fake([[("list_files", {}), ("write_file", {"path": "old.txt", "content": "o"})], [FINISH]])
    play(project, model, speak)
    assert not (project / "old.txt").exists() and "use blue" in str(model.seen[1])


def test_question_is_answered_by_words(project):
    def speak(task, event):
        if event["type"] == "question":
            asyncio.get_running_loop().call_soon(task.say, "the red one")
    model = Fake([[("ask_user", {"question": "which?"})], [FINISH]])
    play(project, model, speak)
    assert "the red one" in str(model.seen[1][-1])


def test_stop_ends_commands_and_keeps_undo(project):
    async def main():
        events = []

        async def send(event):
            events.append(event)
            if event["type"] == "tool" and event["name"] == "run":
                asyncio.get_running_loop().call_later(1, lambda: (task.shell.stop(), work.cancel()))
        model = Fake([[("write_file", {"path": "b.txt", "content": "b"}), ("run", {"command": "sleep 25", "why": "w"})]])
        task = Task("t", str(project), model, send)
        work = asyncio.ensure_future(task.run())
        await asyncio.wait({work}, timeout=10)
        assert events[-1]["type"] == "done" and events[-1]["stopped"] and events[-1]["files"] == ["b.txt"]
        task.snapshots.undo(task.id)
        assert not (project / "b.txt").exists()
    asyncio.run(main())


def test_app_actions_go_to_the_app(project):
    def act(task, event):
        if event["type"] == "act":
            asyncio.get_running_loop().call_soon(task.answer, event["id"], {"ok": True, "text": "[1] button Save", "image": "cGlj"})
    model = Fake([[("look", {"app": "TextEdit"})], [FINISH]])
    task, events = play(project, model, act)
    assert "button Save" in str(model.seen[1]) and "button Save" in model.evidence
    assert "cGlj" not in task.log.read_text()


@pytest.mark.parametrize("url", ["file:///etc/passwd", "javascript://x", "../x.html", "a.txt"])
def test_only_web_and_project_pages_open(project, url):
    acts = []

    def act(task, event):
        if event["type"] == "act":
            acts.append(event)
            asyncio.get_running_loop().call_soon(task.answer, event["id"], {"ok": True, "text": ""})
    play(project, Fake([[("open_url", {"url": url})], [FINISH]]), act)
    assert not acts


def test_speech_sorting():
    class Says:
        def __init__(self, found):
            self.found = found

        async def pick(self, *a, **k):
            return self.found
    sort = lambda found, task="": asyncio.run(sort_speech(Says(found), "w", "", task))
    assert sort({"kind": "change", "task": "x"}) == {"kind": "task", "task": "x", "lane": "project"}
    assert sort({"kind": "change", "task": "x"}, "busy")["kind"] == "change"
    assert sort({"kind": "nonsense"})["kind"] == "talk"


def test_screen_lane_ends_with_a_plain_reply(project):
    """No plan, no check: it acts, and a reply without a tool call ends it."""
    def act(task, event):
        if event["type"] == "act":
            asyncio.get_running_loop().call_soon(task.answer, event["id"], {"ok": True, "text": "View 1", "image": "cGlj"})
    model = Fake([[("look", {})], [("draw", {"view": 1, "marks": [{"shape": "circle", "item": 1}]})], []])
    _, events = play(project, model, act, lane="screen", instructions="Speak French")
    kinds = [e["type"] for e in events]
    assert "plan" not in kinds and "check" not in kinds and events[-1]["ok"] and events[-1]["answer"]


def test_typed_words_are_always_a_task():
    class Says:
        async def pick(self, *a, **k):
            return {"kind": "talk", "lane": "screen"}
    assert asyncio.run(sort_speech(Says(), "open notes", "", "", typed=True)) == {"kind": "task", "task": "open notes", "lane": "screen"}


def test_draft_only_opens_until_the_sentence_ends(project):
    """While the user talks it may open an app, but not click, and it goes on once they finish."""
    box = {}
    def act(task, event):
        box["task"] = task
        if event["type"] == "act":
            box.setdefault("acts", []).append((event["name"], task.draft))
            loop_ = asyncio.get_running_loop()
            loop_.call_soon(task.answer, event["id"], {"ok": True, "text": "View 1", "image": "cGlj"})
            if event["name"] == "open_app":
                loop_.call_later(0.05, task.hear, "open chrome and search cats please")
                loop_.call_later(0.1, task.commit, "open chrome and search cats please now")
    model = Fake([[("open_app", {"app": "Chrome"}), ("click", {"view": 1, "why": "x"})], [("click", {"view": 1, "why": "x"})], []])
    task, events = play(project, model, act, lane="screen", draft=True)
    assert box["acts"] == [("look", True), ("open_app", True), ("click", False)]
    assert events[-1]["ok"] and task.text == "open chrome and search cats please now"


def test_draft_that_leads_nowhere_ends_quietly(project, monkeypatch):
    monkeypatch.setattr(loop, "PATIENCE", 0.05)
    def act(task, event):
        if event["type"] == "act":
            asyncio.get_running_loop().call_soon(task.answer, event["id"], {"ok": True, "text": "View 1"})
    _, events = play(project, Fake([[("wait", {})]]), act, lane="screen", draft=True)
    assert events[-1]["quiet"] and events[-1]["stopped"]


def test_odd_actions_stop_for_the_user(project):
    """What the watch finds odd holds the next action until the user says yes."""
    class Watch:
        async def odd(self, request, actions, screen):
            return "It opened your bank."
    seen = []
    def act(task, event):
        seen.append(event["type"])
        if event["type"] in ("act", "approval"):
            asyncio.get_running_loop().call_later(0.02, task.answer, event["id"], {"ok": event["type"] == "act", "text": "View 1"})
    model = Fake([[("click", {"view": 1, "why": "x"})], [("look", {})], [("click", {"view": 1, "why": "y"})], []])
    _, events = play(project, model, act, lane="screen", guard=Watch())
    assert [e["name"] for e in events if e["type"] == "act"] == ["look", "click", "look"]
    assert [e["detail"] for e in events if e["type"] == "approval"] == ["It opened your bank."]


# The connection

def test_connection_needs_token_and_no_origin(project, monkeypatch):
    from starlette.websockets import WebSocketDisconnect
    import main
    monkeypatch.setattr(settings, "AUTOBOTS_TOKEN", "t" * 64)
    client = TestClient(main.app, base_url="http://localhost")
    host = {"Host": "127.0.0.1"}  # the test client would send its own name, refused for another reason
    good = {**host, "X-Autobots-Token": "t" * 64}
    for headers in (host, {**host, "X-Autobots-Token": "wrong"}, {**good, "Origin": "http://localhost"}):
        with pytest.raises(WebSocketDisconnect) as refused:
            with client.websocket_connect("/api/agent/ws", headers=headers) as ws:
                ws.receive_json()
        assert refused.value.code == 1008
    assert client.get("/health", headers={"Origin": "https://example.com"}).status_code == 403
    assert client.get("/health").status_code == 200
    monkeypatch.setattr("api.routes_agent._model", lambda m: Fake([[FINISH]]))
    with client.websocket_connect("/api/agent/ws", headers=good) as ws:
        ws.send_json({"type": "start", "text": "x", "project": "/"})
        assert ws.receive_json()["type"] == "refused"
        ws.send_json({"type": "start", "text": "x", "project": str(project)})
        while (event := ws.receive_json())["type"] != "done":
            pass
        assert event["ok"]


@pytest.mark.parametrize("asks,kind,detail,asked", [
    ("never", "odd", "x", False), ("serious", "internet", "npm i", False), ("serious", "git", "git commit -m a", False),
    ("serious", "git", "git push", True), ("serious", "odd", "It opened your bank.", True), ("unsure", "internet", "npm i", True)])
def test_asks_only_as_often_as_wanted(project, asks, kind, detail, asked):
    events = []

    async def send(event):
        events.append(event)
        if event["type"] == "approval":
            task.answer(event["id"], {"ok": True})

    async def main():
        nonlocal task
        task = Task("t", str(project), Fake([]), send, asks=asks)
        return await task._allow("Do it?", detail, kind)

    task = None
    assert asyncio.run(main())
    assert any(e["type"] == "approval" for e in events) == asked


@pytest.mark.parametrize("worked", [True, False])
def test_workflow_task_says_whether_it_worked(project, worked):
    def act(task, event):
        if event["type"] == "act":
            asyncio.get_running_loop().call_soon(task.answer, event["id"], {"ok": True, "text": "View 1", "image": "cGlj"})
    _, events = play(project, Fake([[], [("finish", {"worked": worked, "summary": "s"})]]), act, lane="screen", workflow=True)
    assert events[-1]["type"] == "done" and events[-1]["ok"] is worked and events[-1]["summary"] == "s"


def test_workflow_task_without_a_verdict_fails(project):
    def act(task, event):
        if event["type"] == "act":
            asyncio.get_running_loop().call_soon(task.answer, event["id"], {"ok": True, "text": "View 1", "image": "cGlj"})
    _, events = play(project, Fake([[], []]), act, lane="screen", workflow=True)
    assert events[-1]["ok"] is False


def test_steps_are_tidied_and_never_empty():
    class Says:
        def __init__(self, found):
            self.found = found

        async def pick(self, *a, **k):
            return self.found
    found = asyncio.run(loop.write_steps(Says({"steps": [" Open  Mail ", "", "Read it"], "done_when": "It is read"}), "x"))
    assert found == {"steps": ["Open Mail", "Read it"], "done_when": "It is read"}
    with pytest.raises(loop.ModelError):
        asyncio.run(loop.write_steps(Says({"steps": "no"}), "x"))


def test_an_openai_key_alone_is_enough(monkeypatch):
    from services.agent.models import Model
    monkeypatch.setattr(settings, "ANTHROPIC_API_KEY", "")
    monkeypatch.setattr(settings, "OPENAI_API_KEY", "x")
    assert Model().name == f"openai/{settings.AGENT_SCREEN_MODEL}"
    monkeypatch.setattr(settings, "ANTHROPIC_API_KEY", "x")
    assert Model().name == f"{settings.AGENT_PROVIDER}/{settings.AGENT_MODEL}"
