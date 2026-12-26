"""
What the agent can do, as described to the model.
"""
from typing import Any, Dict, List


def _tool(name: str, description: str, needs: List[str] = [], **fields: Any) -> Dict[str, Any]:
    kinds = {"s": "string", "i": "integer", "b": "boolean", "n": "number"}
    shape = {k: v if isinstance(v, dict) else {"type": kinds[v[0]], "description": v[2:]} for k, v in fields.items()}
    return {"name": name, "description": description, "parameters": {"type": "object", "properties": shape, "required": list(needs)}}


def _one_of(description: str, *values: str) -> Dict[str, Any]:
    return {"type": "string", "enum": list(values), "description": description}


def _list(description: str, items: Dict[str, Any] = {"type": "string"}) -> Dict[str, Any]:
    return {"type": "array", "items": items, "description": description}


CODE = [
    _tool("list_files", "List the project's files.", path="s:Subfolder; leave out for the whole project"),
    _tool("search", "Find lines matching a regular expression in the project's files.", ["pattern"],
          pattern="s:Regular expression", path="s:File or folder to search", glob="s:Only files like this, e.g. *.py"),
    _tool("read_file", "Read a text file with line numbers. The numbers are not part of the file.", ["path"],
          path="s:File", start="i:First line, from 1", lines="i:How many lines, 400 by default"),
    _tool("write_file", "Create a file, or replace all of it. Use edit_file for small changes.", ["path", "content"],
          path="s:File", content="s:The complete new content"),
    _tool("edit_file", "Replace an exact piece of text in a file. Read the file first and copy the text exactly.",
          ["path", "old", "new"], path="s:File", old="s:Text to replace; must appear once", new="s:New text",
          every="b:Replace every occurrence"),
    _tool("delete_path", "Delete a file or folder of the project.", ["path"], path="s:File or folder"),
    _tool("run", "Run a shell command in the project folder and get its output and exit code. It can write only inside the "
          "project. It has no internet and can't change git history unless you set those fields, and then the user is asked.",
          ["command", "why"], command="s:Command for zsh", why="s:A few plain words for the user",
          internet="b:Needs the internet, e.g. installing packages or git push", git="b:Changes git history, e.g. git init or commit",
          seconds="i:Time limit, 120 by default, at most 600",
          background="b:Keep it running, e.g. a web server; you get a number for process_output"),
    _tool("process_output", "Output so far of something started with background.", ["number"], number="i:Its number"),
]

COMPUTER = [
    _tool("look", "See the front window of an app: a picture, and numbered things you can click or type into. Every click and "
          "key press needs the newest view number. Actions return a new view themselves, so look again only while something loads.", app="s:App to look at; leave out for the one in front"),
    _tool("open_app", "Open a Mac app or bring it to the front.", ["app"], app="s:Name, e.g. TextEdit"),
    _tool("open_url", "Open a web address, or an HTML file of the project, in the user's browser.", ["url"],
          url="s:http(s) address or a project file"),
    _tool("click", "Click something in the last view.", ["view", "why"], view="i:View number from look",
          item="i:Number of the thing", x="n:Or a position in the picture, in pixels", y="n:Position in the picture",
          why="s:What this does, in plain words", double="b:Double-click", right="b:Right-click, for the context menu"),
    _tool("drag", "Press at one place, move, and let go at another: move files, sliders and shapes, select, or draw in a canvas.", ["view", "x", "y", "to_x", "to_y", "why"],
          view="i:Newest view number", x="n:Start, in the picture", y="n:Start, in the picture", to_x="n:End, in the picture", to_y="n:End, in the picture",
          why="s:What this does, in plain words"),
    _tool("type_text", "Type into the text box in use, or into an item, which is clicked first. Passwords are never typed.",
          ["view", "text"], view="i:View number from look", text="s:Text", item="i:Number of the text box",
          replace="b:Replace all that is in the box. Also set it when the box is empty", enter="b:Press Return afterwards, e.g. to search. Saves a step."),
    _tool("press_key", "Press one key, with modifiers if needed, such as Return, Tab, Escape, Down, cmd+s.", ["view", "key", "why"],
          view="i:View number from look", key="s:Key", why="s:What this does, in plain words"),
    _tool("scroll", "Scroll the window.", ["view", "direction"], view="i:View number from look",
          direction=_one_of("Which way", "up", "down"), pages="n:How far, 1 by default"),
    _tool("draw", "Draw on the user's screen to show or teach something: circle a button, point an arrow, add a short note. "
          "It changes nothing in the app. New drawings replace the old ones; an empty list clears them.", ["view", "marks"],
          view="i:The newest view number", marks=_list("What to draw, at most 6", {
              "type": "object", "properties": {
                  "shape": _one_of("Kind of mark", "circle", "box", "arrow", "note"),
                  "color": _one_of("Orange unless the user wants another", "orange", "red", "yellow", "green", "blue", "purple", "white", "black"),
                  "item": {"type": "integer", "description": "Number of the thing to mark"},
                  "x": {"type": "number", "description": "Or a position in the picture"},
                  "y": {"type": "number", "description": "Position in the picture"},
                  "text": {"type": "string", "description": "A few words beside it"}},
              "required": ["shape"]})),
    _tool("captions", "Show what is being said as live captions on the screen, translated if a language is given. They stay on after "
          "the task until switched off.", ["on"], on="b:On or off", language="s:Translate into this language; leave out for the spoken words",
          who=_one_of("Whose words: the Mac's sound (videos, calls), the user's own, or both", "mac", "user", "both")),
]

CONTROL = [
    _tool("step", "Say where you are in the plan. Call it when you start a step and when it ends.", ["number", "state"],
          number="i:Step number", state=_one_of("State", "started", "done", "failed"), note="s:One short sentence"),
    _tool("ask_user", "Ask the user something you can't find out or decide yourself. Rarely needed.", ["question"],
          question="s:One short question"),
    _tool("finish", "Say the task is over. Your work is then checked against the evidence.", ["worked", "summary"],
          worked="b:Whether everything asked for was done",
          summary="s:For the user: what you did, what works and what doesn't. At most five short sentences.",
          how_to_run="s:How to start or use it, if that applies"),
]

COMPUTER_NAMES = {t["name"] for t in COMPUTER}
# These change something in an app, so they are watched.
ACTIONS = {"click", "drag", "type_text", "press_key", "open_url"}

# All that is allowed while the user is still talking.
EARLY = [t for t in COMPUTER if t["name"] in ("open_app", "look")] + [
    _tool("wait", "Nothing is certain yet. Listen on.")]

ODD = _tool("watch", "Say what you found.", ["odd"], odd="b:True if something doesn't fit the request and could matter", why="s:One short sentence for the user")
HARMLESS = _tool("review", "Say whether it may go ahead without the user.", ["harmless"], harmless="b:True only if plainly harmless")

PLAN = _tool("plan", "Give the plan, or answer directly when no work is needed.", ["kind"],
             kind=_one_of("work: something must be done. answer: a question you can answer now. ask: too unclear to start.",
                          "work", "answer", "ask"),
             title="s:Two to five words naming the task",
             steps=_list("Two to seven steps, in order", {
                 "type": "object", "properties": {
                     "what": {"type": "string", "description": "One short sentence"},
                     "where": _one_of("What the step uses", "code", "browser", "computer")},
                 "required": ["what", "where"]}),
             checks=_list("What must be true at the end, each provable by a test, a command or a look"),
             reply="s:The answer, or your question")

VERDICT = _tool("verdict", "Judge the work.", ["done", "missing"],
                done="b:True only if the evidence shows every requirement is met",
                missing=_list("What is wrong or unproven, each with what to do about it. Empty when done."))

STEPS = _tool("steps", "The task, written as clear steps.", ["steps", "done_when"],
              steps=_list("One short action each, in order, 1 to 12 of them"),
              done_when="s:One short sentence: what can be seen when the task is finished")

HEARD = _tool("heard", "Sort what was just said.", ["kind"],
              kind=_one_of("task: a clear instruction for you to do something on the computer. "
                           "change: adds to or corrects the task you are working on. talk: anything else.",
                           "task", "change", "talk"),
              lane=_one_of("For a task. screen: using, reading or explaining apps, web pages or what is on the screen, and writing text, an answer or code into a box or editor that is open there. "
                           "project: writing, changing, running or testing code or files in a project folder.", "screen", "project"),
              task="s:For task and change: the instruction, tidied up, with every detail that was said")
