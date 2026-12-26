"""
The one project folder a task may change: guarded file access and undo.
"""
import difflib
import fnmatch
import hashlib
import json
import os
import re
import shutil
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional, Tuple

# Rebuilt by tools, so never listed, searched or saved for undo.
SKIP = {".git", "node_modules", ".venv", "venv", "__pycache__", ".pytest_cache", ".mypy_cache", ".next",
        "DerivedData", ".gradle", ".build", ".tox", ".DS_Store"}
SECRET = re.compile(r"(^|/)(\.env(\.(?!example|sample|template)[^/]*)?|id_(rsa|ed25519|ecdsa)|[^/]*\.(pem|p12|key))$", re.I)
MAX_SAVED = 20_000_000
MAX_READ = 400_000


class WorkspaceError(Exception):
    """Why something was refused, in words for the model and the user."""


class Workspace:
    def __init__(self, folder: str):
        """Open a project folder. Folders that hold the whole user account are refused."""
        root = Path(folder).expanduser()
        if not folder or not root.is_dir():
            raise WorkspaceError("Choose a project folder first")
        self.root = root.resolve()
        home = Path.home().resolve()
        library = home / "Library"
        if self.root == home or self.root in home.parents or self.root == library or library in self.root.parents:
            raise WorkspaceError("That folder is too broad. Choose the folder of one project.")

    def path(self, name: str, write: bool = False) -> Path:
        """Turn a name into a real path inside the project, or refuse. Links are followed first."""
        given = Path(name or ".").expanduser()
        real = (given if given.is_absolute() else self.root / given).resolve()
        if real != self.root and self.root not in real.parents:
            raise WorkspaceError(f"{name} is outside the project folder")
        if write and (real == self.root or ".git" in real.relative_to(self.root).parts):
            raise WorkspaceError(f"{name} can't be changed with this tool")
        return real

    def name(self, path: Path) -> str:
        """The path as shown to people and the model."""
        return str(path.relative_to(self.root)) if path != self.root else "."

    def files(self, start: Optional[Path] = None) -> Iterator[Path]:
        """Every file worth knowing about, in a stable order."""
        for folder, folders, names in os.walk(start or self.root):
            folders[:] = sorted(f for f in folders if f not in SKIP)
            # Links to folders count as files here: they are saved as links, never entered.
            links = [f for f in folders if os.path.islink(os.path.join(folder, f))]
            for name in sorted(names + links):
                if name not in SKIP:
                    yield Path(folder) / name

    # Reading

    def listing(self, name: str = ".", limit: int = 400) -> str:
        """The project's files, one per line."""
        start = self.path(name)
        if not start.is_dir():
            raise WorkspaceError(f"{name} is not a folder")
        found: List[str] = []
        for path in self.files(start):
            if len(found) == limit:
                found.append(f"… more than {limit} files; list a subfolder")
                break
            found.append(self.name(path))
        return "\n".join(found) or "(empty)"

    def text(self, path: Path) -> str:
        """A file's text. Secrets, pictures and very large files are refused."""
        if SECRET.search(self.name(path)):
            raise WorkspaceError(f"{self.name(path)} may hold passwords or keys, so it isn't read")
        if not path.is_file():
            raise WorkspaceError(f"{self.name(path)} doesn't exist")
        if path.stat().st_size > MAX_READ:
            raise WorkspaceError(f"{self.name(path)} is too large to read whole; use search or run")
        raw = path.read_bytes()
        if b"\0" in raw[:4000]:
            raise WorkspaceError(f"{self.name(path)} is not a text file")
        return raw.decode("utf-8", "replace")

    def read(self, name: str, start: int = 1, lines: int = 400) -> str:
        """Part of a file with line numbers."""
        every = self.text(self.path(name)).splitlines()
        start = max(1, start)
        part = every[start - 1:start - 1 + max(1, lines)]
        shown = "\n".join(f"{n}\t{line[:2000]}" for n, line in enumerate(part, start))
        left = len(every) - (start - 1 + len(part))
        return (shown or "(empty)") + (f"\n… {left} more lines" if left > 0 else "")

    def search(self, pattern: str, name: str = ".", glob: str = "") -> str:
        """Lines matching a regular expression."""
        try:
            wanted = re.compile(pattern)
        except re.error as e:
            raise WorkspaceError(f"Bad pattern: {e}")
        start, hits = self.path(name), []
        for path in ([start] if start.is_file() else self.files(start)):
            if glob and not fnmatch.fnmatch(path.name, glob) and not fnmatch.fnmatch(self.name(path), glob):
                continue
            try:
                text = self.text(self.path(str(path)))
            except (WorkspaceError, OSError):
                continue
            for n, line in enumerate(text.splitlines(), 1):
                if wanted.search(line[:2000]):
                    hits.append(f"{self.name(path)}:{n}: {line.strip()[:240]}")
                    if len(hits) == 150:
                        return "\n".join(hits) + "\n… more matches; narrow the search"
        return "\n".join(hits) or "No matches"

    # Changing. Each returns a diff for the panel.

    def write(self, name: str, content: str) -> str:
        """Create a file or replace all of it."""
        path = self.path(name, write=True)
        if path.is_dir():
            raise WorkspaceError(f"{name} is a folder")
        before = path.read_text("utf-8", "replace") if path.is_file() else ""
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, "utf-8")
        return self.diff(self.name(path), before, content)

    def edit(self, name: str, old: str, new: str, every: bool = False) -> str:
        """Replace an exact piece of a file. It must be found once unless every is set."""
        path = self.path(name, write=True)
        before = self.text(path)
        count = before.count(old) if old else 0
        if count == 0:
            raise WorkspaceError(f"That text isn't in {name}. Read the file again and copy it exactly.")
        if count > 1 and not every:
            raise WorkspaceError(f"That text is in {name} {count} times. Include more lines around it.")
        after = before.replace(old, new)
        path.write_text(after, "utf-8")
        return self.diff(self.name(path), before, after)

    def delete(self, name: str) -> str:
        """Delete one file, or a folder that holds only files saved for undo."""
        # Not followed: deleting a link must not delete what it points to.
        path = self.root / name if not os.path.isabs(name) else Path(name)
        path = self.path(str(path.parent)) / path.name
        self.path(self.name(path.parent), write=False)
        if not os.path.lexists(path):
            raise WorkspaceError(f"{name} doesn't exist")
        if path == self.root or ".git" in path.relative_to(self.root).parts:
            raise WorkspaceError(f"{name} can't be deleted with this tool")
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        else:
            path.unlink()
        return f"--- {self.name(path)}\n+++ deleted"

    @staticmethod
    def diff(name: str, before: str, after: str) -> str:
        """A unified diff of one file. Files that may hold keys only show that they changed."""
        if SECRET.search(name):
            return f"--- {name}\n+++ changed (contents not shown)" if before != after else ""
        return "\n".join(difflib.unified_diff(before.splitlines(), after.splitlines(), name, name, lineterm="", n=2))


class Snapshots:
    """Copies of a project before and after each task. The project's own git is never used."""

    def __init__(self, folder: Path):
        self.folder = folder
        self.blobs = folder / "blobs"
        self.blobs.mkdir(parents=True, exist_ok=True, mode=0o700)

    def _record(self, path: Path) -> Optional[List[Any]]:
        """What a file is now: kind, content hash and permissions. None if it is too big to save."""
        if path.is_symlink():
            return ["link", os.readlink(path), 0]
        info = path.stat()
        if not path.is_file() or info.st_size > MAX_SAVED:
            return None
        return ["file", hashlib.sha256(path.read_bytes()).hexdigest(), info.st_mode & 0o777]

    def save(self, space: Workspace, label: str) -> Dict[str, List[Any]]:
        """Save every file of the project and return the list of what was saved."""
        saved: Dict[str, List[Any]] = {}
        for path in space.files():
            try:
                record = self._record(path)
                if record is None:
                    continue
                blob = self.blobs / record[1] if record[0] == "file" else None
                if blob and not blob.exists():
                    # Written under another name first, so a crash can't leave half a copy.
                    part = blob.with_suffix(".part")
                    shutil.copyfile(path, part)
                    os.replace(part, blob)
                saved[space.name(path)] = record
            except OSError:
                continue
        (self.folder / f"{label}.json").write_text(json.dumps({"root": str(space.root), "files": saved}))
        return saved

    def load(self, label: str) -> Tuple[str, Dict[str, List[Any]]]:
        """A saved list and the folder it belongs to."""
        try:
            data = json.loads((self.folder / f"{label}.json").read_text())
        except (OSError, ValueError):
            raise WorkspaceError("There is no saved copy to go back to")
        return data["root"], data["files"]

    def changes(self, before: Dict[str, List[Any]], after: Dict[str, List[Any]]) -> List[str]:
        """Names of files added, changed or deleted between two saves."""
        return sorted(n for n in set(before) | set(after) if before.get(n) != after.get(n))

    def content(self, record: Optional[List[Any]]) -> str:
        """Saved text of one file, for a diff. Empty for links and other kinds of file."""
        if not record or record[0] != "file":
            return ""
        raw = (self.blobs / record[1]).read_bytes()
        return "" if b"\0" in raw[:4000] else raw.decode("utf-8", "replace")

    def undo(self, task: str) -> Tuple[List[str], List[str]]:
        """
        Put back every file a task changed. Files changed again since then are left
        alone. Returns the names restored and the names left.
        """
        root, before = self.load(f"{task}-before")
        _, after = self.load(f"{task}-after")
        space, restored, left = Workspace(root), [], []
        for name in self.changes(before, after):
            path = space.path(str(Path(name).parent)) / Path(name).name
            now = self._record(path) if os.path.lexists(path) and (path.is_symlink() or path.is_file()) else None
            if now == before.get(name):
                continue
            if now != after.get(name):
                left.append(name)
                continue
            old = before.get(name)
            if os.path.lexists(path):
                path.unlink()
            if old:
                path.parent.mkdir(parents=True, exist_ok=True)
                if old[0] == "link":
                    path.symlink_to(old[1])
                else:
                    shutil.copyfile(self.blobs / old[1], path)
                    path.chmod(old[2])
            else:
                # Folders the task made go too, once nothing is left in them.
                for folder in path.parents:
                    if folder == space.root or any(folder.iterdir()):
                        break
                    folder.rmdir()
            restored.append(name)
        return restored, left

    def prune(self, keep: int = 30) -> None:
        """Forget the oldest tasks and the file copies only they used."""
        lists = sorted(self.folder.glob("*-before.json"), key=lambda p: p.stat().st_mtime, reverse=True)
        for old in lists[keep:]:
            old.unlink()
            (self.folder / old.name.replace("-before", "-after")).unlink(missing_ok=True)
        used = set()
        for path in self.folder.glob("*.json"):
            try:
                used |= {r[1] for r in json.loads(path.read_text())["files"].values()}
            except (OSError, ValueError, KeyError):
                return
        for blob in self.blobs.iterdir():
            if blob.name not in used:
                blob.unlink()
