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

> [!IMPORTANT]
> **Cohort needs macOS 26 (Tahoe) or later**, on Apple silicon or Intel. Check yours in *Apple menu ▸ About This Mac*.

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
Change that, or check now, in *Settings ▸ General* (or *Cohort ▸ Check for Updates…*).

You'll also need a Hermes agent you can [sign in to](#connect-to-hermes). Cohort is tested with Hermes 0.23.5.

## Features

- **Every bot in one place.** Each Hermes profile shows up as an agent with its own mascot and colour.
  Cohort finds your other profiles on its own, and pinned agents stay at the top.
- **Your real conversations.** Chats from Discord, Telegram, the CLI and the API, listed by agent, to read
  and to reply in. Cron runs and sub-agent sessions are hidden, so only actual conversations show. Rename,
  pin and archive them too.
- **Replies that keep going.** Switch chats, lose Wi-Fi or quit, and your agent finishes on the server.
  A reply started somewhere else (say Discord) shows as *Working…* too.
- **Send any file.** Use the paperclip, drag it in, or paste with ⌘V: pictures, PDFs, audio, video, archives,
  whole folders, up to 100 MB each. (An API key can only send pictures and text.)
- **Get files back.** Pictures your agent sends show in the chat. Open, save or copy them and any other file it
  attaches, and play its videos. (Needs a sign-in; an API key can't download files.)
- **See what your agent did.** Tool calls fold up above each reply, with their arguments and results,
  and failures flagged. Code blocks and tables are laid out properly.
- **Stay in charge.** Approve or deny commands, answer your agent's questions, add to a reply while it's
  being written, and pick the model and reasoning effort for each chat. (Needs a recent Hermes.)
- **Mini chat.** Record a shortcut in *Settings ▸ General* and press it in any app: type a message, press
  Return, and it opens as a new chat in Cohort. Tab switches bots and Esc closes it.
- **Slash commands.** Type `/` for your server's commands and skills, like `/compress`, `/undo` or `/plan`.
  What a command says shows in the chat. (With an API key, only Cohort's own commands work.)
- **Know when something happens.** Notifications for new messages and for agents waiting on you, and a
  Dock badge for unread chats.
- **Routines.** The scheduled jobs each agent runs, with their schedule in plain words, next and last
  run, errors, *Run Now* and *Pause*, and every past run as a transcript. Create, edit and delete them too.
- **Pictures, video and links inline.** Images, `.mp4`s and YouTube (privacy-enhanced player) load from the
  web when you click them. Settings can load them automatically and add website icons next to links.
- **Skills, tokens and cost.** The inspector lists what each agent can do and what a chat has used.
- **Make new bots.** *New Bot* (⇧⌘N) creates a new profile on your server and adds it to the sidebar.
- **Made for macOS 26.** A translucent window, Liquid Glass, Messages-style bubbles, chat wallpapers in light
  and dark, and **Hide Personal Info** (⇧⌘H) for screenshots.
- **At home on the Mac.** Everything is in the menu bar with the shortcuts you'd expect. Double-click a chat for
  a window of its own, ⌘F to find one, ⌃Tab for the next, ⌘+ for bigger text, swipe to pin, archive or delete,
  Quick Look for files, and a toolbar you can customize. Cohort reopens on the chat you left.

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

Enter three things: **your server's address, your username and your password**. They're the ones you use
to open Hermes in a browser. All your bots come with that one sign-in.

**Not set up yet?** In Cohort, choose *Help ▸ Copy Setup Prompt for Your Agent* and send it to your agent
wherever you already talk to it. It sets the password, makes the server reachable from your Mac without
exposing it to the internet (Tailscale Serve if you have it), and tells you what to enter.

<details>
<summary>Doing it by hand</summary>

Hermes out of the box has no password and only listens to its own machine. Five commands on the machine
running it change that. Here, with Tailscale (`my-server.tailnet.ts.net` is the machine's Tailscale name):

```sh
hermes dashboard password --username you
hermes config set webapp.public_url https://my-server.tailnet.ts.net
hermes config set webapp.enabled true
hermes gateway restart
tailscale serve --bg --https=443 http://127.0.0.1:9120
```

That turns on the gateway's own web listener. It asks for a sign-in because it has a public address, and
Cohort doesn't need its web page to be built. To check, `https://my-server.tailnet.ts.net/api/status` should say
`"auth_required": true`. If you already open the Hermes dashboard (`hermes dashboard`) in a browser with a
username and password, that address works too, with nothing to change.

If you set the password some other way (in `.env`, say), also give `dashboard.basic_auth.secret` a random value.
Without one, Hermes signs everyone out at every gateway restart and plugin reload. It's read at startup, so
restart the gateway once after adding it.

Keep either address off the public internet: whoever signs in can change your server's settings.
</details>

<details>
<summary>Using an API key instead</summary>

If your server has no password sign-in, or runs an older Hermes, choose **API Key** and enter the address of
the API server (port `8642`) and its key. Turn the API server on in `~/.hermes/.env` and restart the gateway:

```sh
API_SERVER_ENABLED=true
API_SERVER_KEY=...   # make one with: openssl rand -hex 32
```

Each extra profile only accepts the `API_SERVER_KEY` in its own `~/.hermes/profiles/<name>/.env`. A key can do
less: chats from Discord and other apps are
[read-only](docs/HOW-IT-WORKS.md#chats-you-can-only-read) and stored pictures don't load.
To move a key connection to a sign-in, add the server again with your username and password.
</details>

## How it works

```mermaid
flowchart LR
    subgraph Mac["Your Mac"]
        Cohort["Cohort"]
    end
    subgraph Server["Your server"]
        GW["Hermes gateway or dashboard"]
        P1["default"]
        P2["profile: helix"]
        P3["profile: …"]
        GW --- P1 & P2 & P3
    end
    GH["GitHub Releases"]
    Cohort -- "HTTPS + WebSocket<br/>signed in" --> GW
    Cohort -. "daily update check<br/>(signed appcast)" .-> GH
```

- **One sign-in, many bots.** Cohort signs in once, opens one WebSocket and reads every profile's chats,
  routines and models through it.
- **Replies run on the server.** Cohort follows along, reconnects where it left off if the connection drops,
  and picks unfinished replies back up on the next launch.
- **Changes arrive by themselves.** The server says when a chat changed, and Cohort checks now and then in
  case a notice was missed. (With an API key it checks every few seconds instead.)
- **Works with older Hermes too.** With an API key Cohort checks what the server supports and falls back to
  plain streaming chat, or chat-only without history, and says why if it can't connect.

The details (profile discovery, how media and attachments travel, which sessions are hidden) are in
[How Cohort works](docs/HOW-IT-WORKS.md).

## Privacy

- Cohort talks to **your** Hermes server. There's no account, analytics or telemetry.
- Other connections: web media you click, the daily update check to GitHub and, if you turn them on,
  website icons and automatic web media. Those two are off by default because a message your agent was
  tricked into writing could use a web address to leak information.
- Your password is used to sign in and never saved. Cohort keeps the renewable sign-in the server gives it
  (or your API key) on your Mac: in the login keychain for Developer ID builds, otherwise in a file inside
  its sandbox container, readable only by your account and excluded from backups.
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

Yes, when you're signed in to the server: any type, up to 100 MB a file and ten files a message. Folders are
zipped. Pictures go to the model to look at; everything else is put on the server as it is, where your agent
can open it with its tools.

With an API key, Hermes takes only pictures and text. PDFs with text, Word and RTF documents, Markdown, code, CSV
and JSON go as text, cut to 64 KB per message. Audio, video and archives need a sign-in.
</details>

<details>
<summary><b>Do I need to keep Cohort open while my agent works?</b></summary>

No. Replies run on the server and Cohort catches up when you come back. If the server itself restarts
mid-reply, the reply is marked as cut off. With an API key this needs Hermes 0.23 or later, and messages with
pictures are the exception: those use the live stream, so quitting stops that reply.
</details>

<details>
<summary><b>Why do my agent's pictures show as files?</b></summary>

You're probably connected with an API key, which Hermes doesn't let download files. Sign in with your username
and password at your server's Webapp or dashboard address (*File ▸ Add Server…*): the same bots move over, and
pictures show in the chats you already have.
</details>

<details>
<summary><b>Why doesn't my mini chat shortcut work?</b></summary>

Cohort has to be running. It stays open when you close its window, but not after you quit it (⌘Q). If another app uses the same keys, record different ones. It needs no Accessibility permission:
macOS tells Cohort about that one combination and no other key.
</details>

<details>
<summary><b>Where's my data, and how do I uninstall?</b></summary>

Settings, sign-ins and cached media are in `~/Library/Containers/app.cohort.mac`. Your conversations live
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
