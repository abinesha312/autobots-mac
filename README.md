# Autobots

A voice agent for the Mac, with its own cursor. Talk or type, and it uses your apps or does coding tasks from start to finish.

## Set it up with your own keys
You need a Mac with macOS 14 or newer, and Xcode.
```
git clone <your fork> && cd Autobots
./setup.sh
```
Open the app it names. It starts on **Settings › Environment**: paste your keys, press **Test**, then **Save**.

| Key | For | Needed |
|---|---|---|
| `ANTHROPIC_API_KEY` | The work in your apps and code | This one or OpenAI |
| `OPENAI_API_KEY` | Live voice and the safety check; also the work if there is no Claude key | This one or Anthropic |
| `DEEPGRAM_API_KEY` | Hearing you when Live voice is off | Only for that |

Then allow the permissions on the **Home** page. The services charge for what you use.

## Use it
1. Open the app, and press **Start** in Settings. A blue mic in the menu bar shows that it listens; click it to stop, or right-click it for Settings.
2. Say or type what you want. Work on the screen starts at once, with its own cursor, which looks like yours with a coral glow, and travels to everything it uses. Text and code are typed letter by letter.
   Ask "show me how" and it draws on the screen instead. Coding tasks use the project folder you choose.
3. Move the mouse or type to take over; it goes on when you pause. Keep talking to change its mind.
4. ⌥Space stops it and goes back to Settings, a normal window you can resize, minimize or leave behind other apps. ⌃⌥Space starts listening, or stops and closes it; Esc twice closes it too.
   ⌃⌥F shows all steps.

It works without asking, except before paying, before sending, submitting, posting or deleting something you didn't
ask for, and before a git push. Change this under Settings › Agent › Ask me. It never types passwords.

## Pages
![Home: talk or type, permissions, project folder](docs/pages/01-home.png)

![Voice: microphone, live voice, spoken replies](docs/pages/02-voice.png)

![Control: apps, when it asks, speed](docs/pages/03-control.png)

![Control: your rules and limits](docs/pages/04-control-limits.png)

![My Task: build a workflow](docs/pages/05-my-task.png)

![My Task: choose when it runs](docs/pages/06-my-task-schedule.png)

![Theme: privacy and steps](docs/pages/07-theme.png)

![Environment: your own API keys](docs/pages/08-environment.png)

![Shortcuts: keys that work in any app](docs/pages/09-shortcuts.png)

## Live
With **Live** on (Settings › Agent), your voice and screen stream to OpenAI's `gpt-live-1.2` while the mic is on, and
`gpt-6.1-terra` works in your apps. It opens the app you name while you are still talking. Needs an OpenAI key.
Without it, Claude Sonnet works from pictures taken during a task. Captions and translation: "show captions in Spanish".
A quick check watches the agent's actions and a careful one looks at anything odd.

## How it fits together
![Autobots architecture: the Mac app, its local server, the AI services and your Mac](docs/architecture.png)

The coral arrows are the path of a task on the screen. Redraw it with `python docs/architecture.py` (needs Graphviz and `pip install diagrams`).

## Parts
| Folder | What |
|---|---|
| `Autobots/` | The Mac app (Swift). `Agent.swift` talks to the agent, `ComputerControl.swift` uses other apps |
| `backend-python/` | Local server on port 8090: speech, answers, and the agent in `services/agent/` |
| `backend-python/data/agent/` | Saved copies for Undo, and a log of every step |

**My Task** holds workflows: drag in Start, any number of tasks and End, and set when it runs. A failed task stops the workflow. A start is skipped if the Mac is asleep or locked, or Autobots is closed.

Your keys are on the **Environment** page, which keeps them in `backend-python/.env`. Git ignores that file. There is no chat and no choice of models: it only does tasks.

## Work on it
```
./build.sh                                             # build and sign
cd backend-python && .venv/bin/python -m pytest -q     # test the backend
Autobots.app/Contents/MacOS/Autobots --self-test DIR   # test the app; results.txt and pictures go to DIR
```

The planner, executor and assessor idea comes from NVIDIA NOCA; none of its code is used.

## License
[MIT](LICENSE), © 2026 Abinesh Haridoss.
