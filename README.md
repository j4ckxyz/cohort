<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Cohort app icon">
</p>

<h1 align="center">Cohort</h1>

<p align="center">
  <b>A native Mac app for your <a href="https://github.com/NousResearch/hermes-agent">Hermes</a> agents.</b><br>
  Every bot in one sidebar, real conversations, streaming replies that keep going in the background,<br>
  and the routines your agents run for you.
</p>

<p align="center">
  <a href="https://github.com/j4ckxyz/cohort/releases/latest"><img src="https://img.shields.io/github/v/release/j4ckxyz/cohort?label=release&color=8b5cf6" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-black?logo=apple" alt="macOS 26 or later">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2">
  <img src="https://img.shields.io/badge/Apple%20silicon%20%2B%20Intel-universal-555" alt="Universal app">
</p>

<p align="center">
  <a href="#install"><b>Install</b></a> ·
  <a href="#features">Features</a> ·
  <a href="#connect-to-hermes">Connect to Hermes</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#faq">FAQ</a> ·
  <a href="docs/DEVELOPING.md">Build from source</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.png">
    <img src="docs/hero-light.png" alt="Cohort's main window: agents in the sidebar, a chat with tool calls in the middle, and the agent's routines on the right" width="920">
  </picture>
</p>

## Install

**Recommended:** paste this into Terminal.

```sh
curl -fsSL https://raw.githubusercontent.com/j4ckxyz/cohort/main/install.sh | bash
```

It downloads the latest release, checks it against the release's checksums and its code signature,
installs it in `/Applications` and opens it. Run it again any time to reinstall. ([Read the script](install.sh).)

**Or download it:** grab **Cohort.dmg** from the [latest release](https://github.com/j4ckxyz/cohort/releases/latest)
and drag Cohort into Applications. Cohort isn't notarized by Apple yet, so the first time you open a
downloaded copy macOS says it can't check it. Go to *System Settings ▸ Privacy & Security* and click
**Open Anyway**. The Terminal install doesn't hit this: files fetched with `curl` aren't quarantined.

**Updates are automatic.** Cohort checks GitHub once a day and installs new versions when you quit it.
Change that, or check now, in *Settings ▸ General ▸ Software Update* (or *Cohort ▸ Check for Updates…*).

**You'll need** macOS 26 Tahoe or later (Apple silicon or Intel) and a Hermes agent with its
[API server](#connect-to-hermes) turned on.

## Features

- **Every bot in one place.** Each Hermes profile shows up as an agent with its own mascot and colour.
  Cohort finds your other profiles on its own, and pinned agents stay at the top.
- **Your real conversations.** Chats from Discord, Telegram, the CLI and the API, listed by agent.
  Cron runs and sub-agent sessions are hidden, so only actual conversations show. Rename and pin them too.
  Current Hermes only takes API-key messages in chats the API started, so you can read the others but not
  reply ([why](docs/HOW-IT-WORKS.md#chats-you-can-only-read)).
- **Replies that keep going.** Switch chats, lose Wi-Fi or quit, and your agent finishes on the server.
  A reply started somewhere else (say Discord) shows as *Working…* too.
- **Send files and pictures.** Use the paperclip, drag them in, or paste a screenshot with ⌘V.
  Pictures go to the model; PDFs, documents and code go as text.
- **See what your agent did.** Tool calls fold up above each reply, with their arguments and results,
  and failures flagged. Code blocks and tables are laid out properly.
- **Stay in charge.** Approve or deny commands, answer your agent's questions, add to a reply while it's
  being written, and pick the model and reasoning effort for each chat. (Needs a recent Hermes.)
- **Know when something happens.** Notifications for new messages and for agents waiting on you, and a
  Dock badge for unread chats.
- **Routines.** The scheduled jobs each agent runs, with their schedule in plain words, next and last
  run, errors, *Run Now* and *Pause*, and every past run as a transcript. Create, edit and delete them too.
- **Pictures, video and links inline.** Images, `.mp4`s and YouTube (privacy-enhanced player) load from the
  web when you click them. Settings can load them automatically and add website icons next to links.
- **Skills, tokens and cost.** The inspector lists what each agent can do and what a chat has used.
- **Make new bots.** *New Bot* (⇧⌘N) asks your main agent to create and configure a new profile, and
  it appears in the sidebar when it's ready.
- **Made for macOS 26.** Liquid Glass, Messages-style bubbles, chat wallpapers in light and dark, and
  **Hide Personal Info** (⇧⌘H) for screenshots.

<table>
  <tr>
    <td><img src="docs/screenshots/24-media-chat.png" alt="Pictures, video, YouTube and file attachments inline in a chat"></td>
    <td><img src="docs/screenshots/15-routines-grid.png" alt="The Routines grid for an agent"></td>
  </tr>
  <tr>
    <td align="center"><sub>Pictures, video and attachments inline</sub></td>
    <td align="center"><sub>Each agent's routines</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/12-tool-details.png" alt="Tool calls expanded above a reply"></td>
    <td><img src="docs/screenshots/17-themed-chat-dark.png" alt="A chat with a wallpaper in dark mode"></td>
  </tr>
  <tr>
    <td align="center"><sub>Tool calls, with results</sub></td>
    <td align="center"><sub>Wallpapers in dark mode</sub></td>
  </tr>
</table>

## Connect to Hermes

Cohort talks to the **Hermes API server**, which is off by default and separate from the web dashboard.

1. **Let your agent set it up.** In Cohort, choose *Help ▸ Copy Setup Prompt for Your Agent* and send it
   to your agent wherever you already talk to it. It turns on the API server, makes it reachable from
   your Mac without exposing it to the internet (Tailscale Serve if you have it), and tells you what to
   enter.
2. **Sign in.** Enter the server address (port `8642` by default) and the key. Leave *Profile* empty for
   your main agent. Cohort finds your other bots and asks for a key for any that need one.

<details>
<summary>Doing it by hand</summary>

In `~/.hermes/.env` on the machine running Hermes:

```sh
API_SERVER_ENABLED=true
API_SERVER_KEY=$(openssl rand -hex 32)   # paste the generated value; at least 16 characters
```

Restart the gateway, then check it with `curl -s http://127.0.0.1:8642/health`. To reach it from your
Mac privately, `tailscale serve --bg --https=8642 http://127.0.0.1:8642` works well. Each extra profile
only accepts the `API_SERVER_KEY` in its own `~/.hermes/profiles/<name>/.env`.
</details>

## How it works

```mermaid
flowchart LR
    subgraph Mac["Your Mac"]
        Cohort["Cohort"]
    end
    subgraph Server["Your server"]
        API["Hermes API server<br/>:8642"]
        P1["default"]
        P2["profile: helix"]
        P3["profile: …"]
        API --- P1 & P2 & P3
    end
    GH["GitHub Releases"]
    Cohort -- "HTTPS + API key<br/>sessions, runs, SSE, jobs" --> API
    Cohort -. "daily update check<br/>(signed appcast)" .-> GH
```

- **One connection, many bots.** Every profile is served by the same API server under `/p/<name>/…`.
  Cohort reads the profile list from the dashboard's public status, checks each one and reuses your key
  where it works.
- **Server-side runs.** On Hermes 0.23+, each message starts a run on the server. Cohort follows its event
  stream, reconnects from the last event if it drops, and picks unfinished runs back up on the next launch.
- **Works with older Hermes too.** Cohort checks what the server supports and falls back to plain
  streaming chat, or chat-only without history on old builds, and says why if it can't connect.
- **Polling, not push.** The API has no push for key-based clients, so Cohort checks for new messages
  every few seconds while it's in front (less often in the background) and marks changed chats unread.

The details (profile discovery, how media and attachments travel, which sessions are hidden) are in
[How Cohort works](docs/HOW-IT-WORKS.md).

## Privacy

- Cohort talks to **your** Hermes server. There's no account, analytics or telemetry.
- Other connections: web media you click, the daily update check to GitHub and, if you turn them on,
  website icons and automatic web media. Those two are off by default because a message your agent was
  tricked into writing could use a web address to leak information.
- API keys stay on your Mac: in the login keychain for Developer ID builds, otherwise in a file only
  Cohort can read inside its sandbox container (excluded from backups).
- Updates are only installed if they're signed with this project's key.

## FAQ

<details>
<summary><b>Why does macOS warn me about the downloaded app?</b></summary>

Releases are signed but not notarized, because notarizing needs a paid Apple Developer ID. A browser
download is quarantined, so Gatekeeper asks first: use *System Settings ▸ Privacy & Security ▸ Open
Anyway*, or install with the Terminal command instead.
</details>

<details>
<summary><b>Can I send any file?</b></summary>

Pictures, and documents Cohort can turn into text: PDFs with text, Word and RTF documents, Markdown,
plain text, code, CSV and JSON. Hermes' API has no file upload, so audio, video and archives can't be sent
yet. Long documents are cut to what Hermes accepts in one message (64 KB of text).
</details>

<details>
<summary><b>Do I need to keep Cohort open while my agent works?</b></summary>

No, on Hermes 0.23 or later. Replies run on the server and Cohort catches up when you come back.
Messages with pictures are the exception: those use the live stream, so quitting stops that reply.
</details>

<details>
<summary><b>Where's my data, and how do I uninstall?</b></summary>

Settings, keys and cached media are in `~/Library/Containers/app.cohort.mac`. Your conversations live
on your Hermes server. To uninstall, quit Cohort and run
`rm -rf /Applications/Cohort.app ~/Library/Containers/app.cohort.mac`.
</details>

## Build from source

```sh
git clone https://github.com/j4ckxyz/cohort && cd cohort
Scripts/build-app.sh && open build/Cohort.app
```

You need Swift 6.2 and the macOS 26 SDK; the macOS 27 SDK needs Xcode, not just the Command Line Tools
([details](docs/DEVELOPING.md#build--run)). See [Developing Cohort](docs/DEVELOPING.md) for the
project layout, tests, the mock Hermes server, the headless screenshot tool and how releases are made.

## Acknowledgements

Built for [Hermes Agent](https://github.com/NousResearch/hermes-agent) by Nous Research. Updates by
[Sparkle](https://sparkle-project.org). The mascot colours follow Hermes' own formula, so your bots
look the same as in the Hermes desktop app.
