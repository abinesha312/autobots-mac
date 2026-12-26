"""
Runs the agent's commands inside macOS's own sandbox. The rules are enforced by the
system, not by reading the command: writing outside the project fails, and so does
the internet or changing git history unless the user said yes.
"""
import asyncio
import os
import re
import signal
import subprocess
import time
from pathlib import Path
from typing import Dict, List, Optional

from config import settings

KEEP = 200_000
_path: Optional[str] = None

# Programs are often installed in these places inside the home folder.
TOOLS = [".local", ".nvm", ".volta", ".bun", ".deno", ".cargo", ".rustup", ".pyenv", ".rbenv", ".asdf", ".sdkman",
         "go", ".dotnet", "Library/pnpm", "Library/Python", "miniconda3", "anaconda3"]


def tool_path() -> str:
    """The PATH of the user's Terminal. Apps opened from the Finder don't get it."""
    global _path
    if _path is None:
        try:
            out = subprocess.run(["/bin/zsh", "-lic", "echo __$PATH"], capture_output=True, text=True, timeout=8,
                                 stdin=subprocess.DEVNULL).stdout
            _path = re.findall(r"^__(.+)$", out, re.M)[-1]
        except (subprocess.SubprocessError, OSError, IndexError):
            _path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    return _path


def _quote(path) -> str:
    return '"' + str(path).replace("\\", "\\\\").replace('"', '\\"') + '"'


def profile(root: Path, private: Path, internet: bool, git: bool) -> str:
    """The sandbox rules for one command. Later rules win over earlier ones."""
    home = Path.home().resolve()
    rules = [
        "(version 1)", "(allow default)",
        # The rest of the home folder can't be read, so its contents can't reach the AI either.
        f"(deny file-read-data file-write* (subpath {_quote(home)}))",
        "(deny file-write*)",
        *[f"(allow file-read-data (subpath {_quote(home / t)}))" for t in TOOLS],
        f"(allow file-read* file-write* (subpath {_quote(root)}) (subpath {_quote(private)}))",
        '(allow file-write* (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (literal "/dev/dtracehelper")'
        ' (regex #"^/dev/fd/") (regex #"^/private/var/folders/.*/(C|T)/(xcrun_db|clang|org.llvm|com.apple)")'
        # `mktemp` ignores TMPDIR. Only its own names are allowed, not the files of other apps.
        ' (regex #"^/private/var/folders/[^/]+/[^/]+/T/tmp\\.[A-Za-z0-9]+(/|$)"))',
        # Other programs can't be asked to do what the command itself may not.
        "(deny appleevent-send)", "(deny job-creation)",
        '(deny process-exec (literal "/usr/bin/open") (literal "/usr/bin/osascript") (literal "/bin/launchctl"))',
        '(deny mach-lookup (global-name "com.apple.pasteboard.1") (global-name "com.apple.SecurityServer")'
        ' (global-name "com.apple.coreservices.launchservicesd"))',
    ]
    if not git:
        rules.append(f"(deny file-write* (regex #\"^{re.escape(str(root))}/(.*/)?\\.git(/|$)\"))")
    if not internet:
        rules += ["(deny network*)",
                  '(allow network* (local ip "localhost:*") (remote ip "localhost:*"))',
                  f"(allow network* (subpath {_quote(root)}) (subpath {_quote(private)}))"]
    # Never the local backends: they hold the API keys and take the user's approvals.
    for port in sorted({settings.API_PORT, 8080, 8090, 11434}):
        rules.append(f'(deny network-outbound (remote ip "localhost:{port}"))')
    return "\n".join(rules)


class Running:
    """One command: its process, its output so far and how it ended."""

    def __init__(self, command: str, process):
        self.command, self.process = command, process
        self.output = b""
        self.dropped = 0
        self.reader = asyncio.ensure_future(self._read())

    async def _read(self) -> None:
        while True:
            chunk = await self.process.stdout.read(8192)
            if not chunk:
                return
            self.output += chunk
            if len(self.output) > KEEP:
                self.dropped += len(self.output) - KEEP
                self.output = self.output[-KEEP:]

    def text(self, limit: int = 12_000) -> str:
        """The output, cut in the middle when long: errors are usually at the end."""
        text = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", self.output.decode("utf-8", "replace")).strip()
        if len(text) > limit:
            text = text[:limit // 4] + f"\n… {len(text) - limit} characters left out …\n" + text[-limit * 3 // 4:]
        return text or "(no output)"

    def kill(self) -> None:
        """End the command and everything it started."""
        try:
            os.killpg(self.process.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


class Shell:
    def __init__(self, root: Path, private: Path):
        self.root, self.private = root, private.resolve()
        for name in ("home", "tmp"):
            (self.private / name).mkdir(parents=True, exist_ok=True, mode=0o700)
        self.background: Dict[int, Running] = {}
        self.current: List[Running] = []

    def _env(self) -> Dict[str, str]:
        """A clean environment: none of the backend's keys, and a home folder of its own."""
        return {
            "PATH": tool_path(), "HOME": str(self.private / "home"), "TMPDIR": str(self.private / "tmp") + "/",
            "LANG": "en_US.UTF-8", "TERM": "dumb", "NO_COLOR": "1", "CI": "1", "USER": os.environ.get("USER", "user"),
            "PYTHONDONTWRITEBYTECODE": "1", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0",
            "PYTHONUNBUFFERED": "1",
        }

    async def start(self, command: str, internet: bool = False, git: bool = False) -> Running:
        """Start a command in the project folder, inside the sandbox."""
        process = await asyncio.create_subprocess_exec(
            "/usr/bin/sandbox-exec", "-p", profile(self.root, self.private, internet, git), "/bin/zsh", "-fc", command,
            cwd=str(self.root), env=self._env(), start_new_session=True,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        running = Running(command, process)
        self.current.append(running)
        return running

    async def run(self, command: str, timeout: float, internet: bool = False, git: bool = False) -> Dict[str, object]:
        """Run to the end or the time limit. Returns the exit code, output and time taken."""
        started = time.monotonic()
        running = await self.start(command, internet, git)
        code: Optional[int] = None
        try:
            code = await asyncio.wait_for(running.process.wait(), timeout)
            # Something it left running may hold the output open.
            await asyncio.wait({running.reader}, timeout=1)
        except asyncio.TimeoutError:
            pass
        finally:
            running.kill()
            running.reader.cancel()
            self.current.remove(running)
        return {"code": code, "output": running.text(), "seconds": round(time.monotonic() - started, 1)}

    async def serve(self, command: str, internet: bool = False) -> int:
        """Start something that keeps running, such as a web server. Returns its number."""
        running = await self.start(command, internet)
        self.current.remove(running)
        number = max(self.background, default=0) + 1
        self.background[number] = running
        await asyncio.sleep(2.5)
        return number

    def stop(self) -> None:
        """End everything still running."""
        for running in self.current + list(self.background.values()):
            running.kill()
            running.reader.cancel()
        self.background.clear()
