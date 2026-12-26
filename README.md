<p align="center"><img src="docs/img/icon.png" width="110" alt=""></p>

<h1 align="center">Roundtable</h1>

<p align="center"><b>A team of AIs that argues before it builds.</b><br>
Free and open source, for Mac. Bring your own AI: Claude Code, Codex, Ollama, or a key from another service.</p>

<p align="center"><a href="https://libbrew.github.io/roundtable/">Website</a> · <a href="https://github.com/libbrew/roundtable/releases/latest">Download</a></p>

[![Watch the 30-second intro](docs/img/intro-poster.jpg)](https://libbrew.github.io/roundtable/#video)

![Roundtable with a finished chat on the left and a live preview of what the team built on the right](docs/img/app-light.png)

## Download

Get `Roundtable.dmg` from [Releases](https://github.com/libbrew/roundtable/releases/latest) and drag Roundtable into Applications. It needs macOS 14 or newer and at least one AI.

**The first time you open it:** the app isn't signed with Apple yet, so your Mac will say it can't check it. Close that message, go to System Settings, Privacy & Security, scroll down and click **Open Anyway**.

## How it works

A Mac app where several Claude Code agents share a group chat with you. They debate, write a plan, build it once you approve, review each other's work and fix what's wrong.

The chat works like a messenger, and replies quote the message they answer. When a build starts, the window opens a work pane: the steps, a live preview of web pages (offline unless you allow the internet), the files, and what changed.

Each chat has a mode (`Mode.swift`): Work (documents, no code and no shell), Vibe coding (apps, explained in everyday words) or Coder (technical). It sets the agents' roles, instructions and tools, and what the screens show. Switch it in Details.

- `scripts/package.sh` builds `dist/Roundtable.app` (needs Xcode), and `scripts/package.sh release` the disk image
- `scripts/check.sh` runs the end-to-end checks (real `claude` CLI, stand-in API, no account or usage)

Needs macOS 14 or later and Claude Code, signed in.

How it works: each agent has its own Claude Code session (`claude -p` with streaming JSON). On its turn it gets everything said since it last spoke. While debating, agents can read, search and use connected tools but not edit files or run commands. When building, they can edit files in the project folder; Claude Code also allows simple file commands there (such as `mkdir` and `cp`). Connected tools ask you first.

Tools are locked down (`ToolPolicy.swift`). Connectors on your Claude account, such as Gmail, are off until you turn one on in a chat, and every tool call has to pass Roundtable's own check, whatever Claude Code loads. Builders' commands run in Claude Code's sandbox: writing stays in the project, private files such as keys can't be read, and each new site needs your OK. `EngineCheck lockdown` checks this on a real account.

The Connectors window lists what's connected and finds more: servers set up in other apps on this Mac (`Importer.swift`: Codex, OpenCode, Cursor, VS Code, Cline, Windsurf, Gemini, Antigravity, Copilot, Zed, LM Studio, Kiro, Factory and the Claude app), a checked list of services (`Catalog.swift`), and whatever is connected on claude.ai. Each chat has its own switches in Details. For services online, "always allow" is only offered for tools that just look.

The waveform button starts a spoken chat (`Talk.swift`, `Voice.swift`): speech is recognized on the Mac where macOS supports it, a short silence sends it, and each agent answers in their own voice, one at a time. The microphone is off while anyone speaks, approvals always need a click, and agents are told to keep it short.

`@PrivateChat Rex` starts a private chat (`Whisper.swift`). The other agents are never sent those messages, nothing from them goes into shared memory, and Copy Whole Chat leaves them out. A message that starts like a private one but doesn't name anyone isn't sent. Agents are told to keep private things out of the group, which is an instruction, not a guarantee.

Agents can run on other AIs too (`AI.swift`): Codex through the user's own install and sign-in (`Codex.swift`), Ollama, or any OpenAI-style service with a key kept in the keychain (`ChatEndpoint.swift`). They get the whole chat on every turn, so no session is kept. Their tools are Roundtable's own (`TeamTools.swift`), checked on every call: looking outside the project asks first, and commands run in a macOS sandbox with no network. Codex's own shell, apps and plugins are switched off for the chat. Connectors the user added work for them too: Roundtable speaks MCP itself (`Connector.swift`, `ConnectorHub.swift`), signs in through the browser (`SignIn.swift`), and keeps the sign-ins in the keychain. Agents on Claude Code get the same sign-ins through a private file that's deleted after each message. When there are too many tools to show an AI at once, it looks them up instead. Connectors on the user's Claude account (Gmail and so on) work only for agents on Claude. Without Claude Code, connectors are kept in `connectors/added.json` next to the chats.

Photos and videos are copied next to the saved chats, without their location. Agents see photos and still frames from videos, not motion or sound.

The team shares a memory across chats, in `memory.json` next to them. Agents add a note when you tell them something lasting; every change shows in the chat with an Undo, and the Memory window lets you edit, delete or turn it off.

Before a build, Roundtable keeps a copy of the project (`Undo.swift`), so the build can be undone and brought back. Undoing saves the current state first, so nothing is lost either way. Git's own records and installed packages are left alone, and projects over 20,000 files or 2 GB can't be undone.

When you're in another app, a notification says when the team needs your OK, has a plan, or is finished (`Alerts.swift`). The Mac stays awake while they work, and closing the window doesn't stop them.

Chats are saved in `~/Library/Application Support/Roundtable`.

Roundtable is an independent app. It isn't made by, endorsed by or affiliated with Claude or Anthropic, Codex or OpenAI, Ollama, or any other AI or service it works with. It runs the user's own, unmodified Claude Code, and each person signs in through Anthropic's own flow with their own plan or API key. ([Why it works this way](https://code.claude.com/docs/en/legal-and-compliance).)

MIT licensed. Made by [libbrew](https://github.com/libbrew).
