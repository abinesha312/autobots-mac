"""Draws docs/architecture.png. Needs Graphviz and `pip install diagrams`; run it from any folder."""
from pathlib import Path

from diagrams import Cluster, Diagram, Edge, Node
from diagrams.onprem.client import User
from diagrams.programming.framework import Fastapi
from diagrams.programming.language import Python, Swift

NAVY, CREAM, CORAL, GREY = "#16213E", "#F4EDE0", "#C9452F", "#5B6275"
FONT = "Helvetica"


def box(title, file="", fill="white"):
    """A plain box with a name and, below it, the file it lives in.
    Used where no icon would say more than the words."""
    label = f"{title}\n{file}" if file else title
    return Node(label, shape="box", style="rounded,filled", fillcolor=fill, color=NAVY, fontcolor=NAVY,
                fontname=FONT, fontsize="14", height="0.8", width="2.2", fixedsize="false", margin="0.2,0.12", labelloc="c")


def arrow(label="", main=False, **more):
    """A labelled arrow. The main path of a task is coral,
    everything beside it is grey."""
    color = CORAL if main else GREY
    return Edge(label=f"    {label} ", color=color, fontcolor=color, fontname=FONT, fontsize="13", penwidth="2.4" if main else "1.3", **more)


def group(name, fill, side="l"):
    """A frame around the parts that run in the same place.
    The fill tells the places apart."""
    return Cluster(name, graph_attr={"bgcolor": fill, "pencolor": NAVY, "fontcolor": NAVY, "fontname": FONT, "fontsize": "18", "margin": "22", "labeljust": side, "style": "rounded"})


look = {"bgcolor": "white", "fontname": FONT, "fontcolor": NAVY, "fontsize": "26", "labelloc": "t", "pad": "0.5", "nodesep": "0.5", "ranksep": "0.95", "dpi": "130", "splines": "spline"}
words = {"fontname": FONT, "fontcolor": NAVY, "fontsize": "14"}

with Diagram("Autobots architecture", filename=str(Path(__file__).with_name("architecture")), outformat="png", show=False,
             direction="TB", graph_attr=look, node_attr=words):
    you = User("You")

    with group("Mac app (Swift)", CREAM):
        workflows = box("My Task workflows", "Workflow.swift")
        panel = box("Panel and Settings", "SideView, SettingsView")
        mic = box("Microphone and\nspeech link", "AudioMonitor, LiveAnswerService")
        live_link = box("Live voice link", "LiveLink.swift")
        agent = Swift("Agent.swift\ntasks and approvals")
        control = box("Computer control", "ComputerControl.swift")
        overlay = box("Cursor and drawings", "ScreenOverlay.swift")

    with group("Local server, 127.0.0.1:8090 (Python)", "#E6ECF5", side="r"):
        speech = box("Speech route", "routes_realtime.py")
        socket = Fastapi("Agent WebSocket\nroutes_agent.py")
        live = box("Live conversation", "agent/live.py")
        loop = Python("Task loop\nagent/loop.py")
        guard = box("Safety watcher", "agent/guard.py")
        models = box("Model connector", "agent/models.py")
        shell = box("Sandboxed commands\nand file edits", "agent/shell.py, workspace.py")

    with group("AI services (internet)", "#FBE3DC"):
        deepgram = box("Deepgram Flux", "speech to text")
        gpt_live = box("OpenAI live voice", "optional")
        openai = box("OpenAI GPT", "watching, or the work itself")
        claude = box("Anthropic Claude", "decides each step")

    with group("Your Mac", "#EAF2E6"):
        apps = box("Your apps and browser")
        project = box("Your project folder")
        data = box("Undo copies and step log", "data/agent/")

    you >> arrow("types") >> panel
    you >> arrow("talks") >> mic
    you >> arrow("talks, Live on") >> live_link
    you >> arrow("sets up") >> workflows

    panel >> arrow("task") >> agent
    workflows >> arrow("task, on time") >> agent
    mic >> arrow("what you said") >> agent
    mic >> arrow("sound, words", reverse=True) >> speech >> arrow("sound, words", reverse=True) >> deepgram
    live_link >> arrow("voice and screen", reverse=True) >> agent

    agent >> arrow("tasks and actions", main=True, reverse=True) >> socket
    socket >> arrow("runs", main=True, reverse=True) >> loop
    socket >> arrow("voice and screen", reverse=True) >> live >> arrow(reverse=True) >> gpt_live

    loop >> arrow("asks for the next step", main=True, reverse=True) >> models
    models >> arrow(main=True, reverse=True) >> claude
    models >> arrow(reverse=True) >> openai
    loop >> arrow("recent actions") >> guard >> arrow("is this odd?") >> openai
    loop >> arrow("coding tasks") >> shell >> arrow("reads, writes, runs") >> project
    loop >> arrow("saves") >> data

    agent >> arrow("actions", main=True, reverse=True) >> control
    control >> arrow("sees, clicks, types", main=True, reverse=True) >> apps
    control >> arrow("moves") >> overlay
