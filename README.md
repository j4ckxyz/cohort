# Cohort

A native macOS 26+ client for [Hermes Agent](https://github.com/NousResearch/hermes-agent). Each Hermes
profile is an agent in the sidebar. You can pin agents and browse their real conversations; cron runs and
sub-agent sessions are hidden. You chat with streaming replies and can see each agent's scheduled routines.

Cohort talks to the **Hermes API server** (`API_SERVER_ENABLED=true`, default port 8642, bearer
`API_SERVER_KEY`), not the web dashboard. The in-app Help (and *Help ▸ Copy Setup Prompt*) has a prompt you
can paste to your agent so it sets the server up for you.

## Screenshots

Rendered headlessly against the bundled mock server (`Scripts/mock_hermes_server.py`), so all the data is made up.

| | |
|---|---|
| ![Main window, light](docs/screenshots/03-main-light.png) | ![Main window, dark](docs/screenshots/04-main-dark.png) |
| Main window | Dark mode |
| ![Working elsewhere](docs/screenshots/30a-working-elsewhere-dark.png) | ![Reply started from another client](docs/screenshots/32-remote-work.png) |
| A reply keeps going while you read another chat | A reply started from Discord shows as working |
| ![New bot setting up](docs/screenshots/21a-bot-setting-up.png) | ![New Bot sheet](docs/screenshots/20-new-bot-sheet.png) |
| A new bot setting up in the background | New Bot |
| ![Hide Personal Info](docs/screenshots/31-hide-personal-info.png) | ![Inline media](docs/screenshots/24-media-chat.png) |
| Hide Personal Info | Photos, videos, YouTube and attachments inline |
| ![Tool calls](docs/screenshots/12-tool-details.png) | ![Wallpaper, dark](docs/screenshots/17-themed-chat-dark.png) |
| Tool calls | Chat wallpaper in dark mode |
| ![Routines](docs/screenshots/15-routines-grid.png) | ![Routine detail](docs/screenshots/16-routine-detail.png) |
| Routines | A routine and its runs |
| ![Settings](docs/screenshots/18-settings-appearance.png) | ![Welcome](docs/screenshots/01-welcome.png) |
| Appearance settings | First run |

## Layout

| Path | What |
|---|---|
| `Sources/HermesKit` | API client: models, SSE, version negotiation, error mapping, session classifier |
| `Sources/CohortUI` | SwiftUI views and app state (shared by the app and the snapshot tool) |
| `Sources/Cohort` | `@main` app |
| `Sources/CohortProbe` | `cohort-probe`: test HermesKit against a live server from the terminal |
| `Sources/CohortSnapshot` | `cohort-snapshot`: render real UI states to PNGs without showing a window |
| `Scripts/mock_hermes_server.py` | Mock API server (profiles, cron sessions, SSE, `--legacy`) |

## Build & run

```sh
Scripts/build-app.sh            # → build/Cohort.app (ad-hoc signed, sandboxed)
open build/Cohort.app
```

API keys: builds signed by an Apple developer team (`CODESIGN_IDENTITY=… Scripts/build-app.sh`) keep them in
the login keychain. Local ad-hoc builds can't: the keychain trusts an app by a hash of its exact build, so
every rebuild asked for your login password. Those builds store keys in `credentials.json` in Cohort's
sandbox container instead (mode 0600, excluded from backups; macOS asks before another app reads a
container). Keys saved in the keychain by older builds move over the first time they can be read without a
prompt.

Only the Xcode Command Line Tools are required. Tests need the CLT Testing framework on the search path:

```sh
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
L=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
swift test -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F -Xlinker -rpath -Xlinker $L
```

## Headless verification

```sh
python3 Scripts/mock_hermes_server.py --port 18642 &           # full API
python3 Scripts/mock_hermes_server.py --port 18643 --legacy &  # old build, chat-only
swift run cohort-probe --sessions --jobs                       # uses .env (HERMES_API_ENDPOINT / HERMES_API_KEY)
swift run cohort-snapshot --out /tmp/shots --mock http://127.0.0.1:18642 --legacy http://127.0.0.1:18643 --env .env
```

`.env` keys: `HERMES_API_ENDPOINT`, `HERMES_API_KEY`, optional `HERMES_PROFILE`, and `HERMES_KEY_<PROFILE>` for
extra multiplexed profiles (each profile needs its own key).

The snapshot tool orders its windows in *below the desktop wallpaper* and captures them with ScreenCaptureKit,
so nothing appears on screen (it needs Screen Recording permission for your terminal).

## Compatibility

`HermesClient.negotiate()` probes `/health`, `/v1/models` and `/v1/capabilities` and picks a tier:

- **full**: `/api/sessions` history + `/api/sessions/{id}/chat/stream` (Hermes with `session_chat_streaming`)
- **sessionsNoStreaming**: history + synchronous `/chat`
- **chatOnly**: older builds; `/v1/chat/completions` with `X-Hermes-Session-Id`, no history browser

Errors are specific: dashboard URL instead of API server, wrong key, wrong per-profile key, unknown profile,
proxy 502 with nothing behind it, unreachable host, or an incompatible Hermes version.

## Bots (profiles)

Each Hermes profile is a separate agent, addressed as `/p/<name>/…` on the same API server. The REST API
has no profile list and its sessions carry no profile field, so Cohort discovers bots like this:

1. After any agent connects, read the dashboard's unauthenticated `GET /api/status` (same host, default
   port, then `:9119`, then the API origin) for its `profiles` list, skipping `parked_profiles`.
2. Confirm each name with `GET /p/<name>/health`, which needs no key: 200 means it exists, 404 means it doesn't.
3. Try the key you already have. Profiles that hold the same key string accept it.
4. Otherwise the bot appears as **Needs API key**, with a key field and a copyable prompt for your agent. A
   profile only accepts the `API_SERVER_KEY` in `~/.hermes/profiles/<name>/.env`. New profiles have none,
   and a newly written key works immediately without a restart.

Removing a bot hides it from discovery. Adding it again via *Settings ▸ Advanced ▸ Connect Manually…* brings
it back. Profile avatars live only on the gateway JSON-RPC surface (`profiles.get_asset`), which needs a
dashboard token, so Cohort generates a glass mascot in the profile's Hermes colour: the same
`hash*31 → hue, HSL 68%/58%` formula the Hermes desktop app uses, with violet `#8b5cf6` for `default`. A
colour picked in Hermes (`profile.yaml ui_meta`) also needs that dashboard token, so it isn't read yet.

**New Bot** (⇧⌘N, or the sidebar footer) asks your main agent, in a visible "Create bot" chat, to run
`hermes profile create <name> --clone` and give the new profile the same `API_SERVER_KEY`. The API server
has no create endpoint, so the agent does the work. The sheet closes as soon as the agent has been asked.
The bot shows in the sidebar as "Setting up…" (click it to watch the chat) until `/p/<name>/health` answers,
then it connects. Setup runs on the server, so you can keep working or quit Cohort meanwhile.

## Background replies

On servers with `/v1/runs` (Hermes 0.23+), every message is sent as a server-side run. The agent keeps
going while you switch chats, lose the connection or quit Cohort. Cohort follows the run's event stream,
reconnects from the last event if it drops, and on the next launch picks up runs that were still going.
A busy agent's mascot glances around and blinks, its sidebar line reads "Working…", and the chat shows
animated dots. That includes replies started elsewhere (Discord, another app): when a recently active
chat's newest message is a tool call, a tool result or an unanswered message, the agent is still on it. Hermes doesn't inline attached pictures (`MEDIA:` tags) in run output, so those show as file
chips. *Settings ▸ General ▸ Keep replies going in the background* switches back to the session stream,
which shows them inline but stops the reply if Cohort quits (Hermes interrupts on disconnect).

## Live updates

The REST API has no push for API-key clients, so Cohort polls. While the app is frontmost it reads the
newest 40 sessions every 4 s (20 s in the background) and does a full per-platform refresh every 60 s.
Chats that changed get a blue unread dot. An open chat pulls in new messages, which animate in. Cron
deliveries (`[Cron delivery: NAME]`) and replies to them appear as routine bubbles and quotes, not raw text.

Chat lists page through every platform (`include_children=true`, so Discord chats that continued after a
`session_reset` are kept). A weekly deep scan also finds platforms that aren't probed by default. Messages
load 200 at a time, with **Load Earlier** for longer chats.

## Media and message framing

- **Your messages.** Hermes 0.23's API server stamps the user turns it receives as
  `display_kind: internal_notification`, the same kind it uses for "[IMPORTANT: Background process …]"
  nudges. Cohort does what Hermes' own TUI does: it hides only `hidden` rows and treats a row as a notice
  only when its text looks like one. Notices, model switches and failed turns show as small centred lines.
- **Framing.** Discord's `[Triggering message id: …]` lines and `[OUT-OF-BAND USER MESSAGE …]` steer wrappers
  are stripped, so you see what you typed.
- **Inline media.** Image links and `![…](…)` images show inline. Direct `.mp4/.mov` links play in AVKit's
  player. YouTube links get a card (title via oEmbed) that plays YouTube's privacy-enhanced embed when you
  press play. *Settings ▸ General ▸ Links & Media* turns web media off.
- **Agent attachments.** The agent attaches files as `MEDIA:/path` on the Hermes host, and uploads are
  saved as `[Image attached at: /path]`. The API server has no file endpoint, but in a *live* reply it
  swaps each readable image tag for a `data:` image in `assistant.completed`. Cohort pairs those with the
  streamed tags and keeps the bytes in Application Support (`Media/`), so the picture still shows after
  the transcript reloads. Older attachments, and anything that isn't an image, show as a file chip.

## Routines

The inspector shows the next five routines. **Show All** opens a searchable grid; a routine shows its
schedule (cron expressions in words), delivery target, last error, Run Now / Pause, and past runs as chat
transcripts. Hermes 0.23.3's `title` filter is exact rather than substring, so runs are found by walking
the cron history and matching the `<job name> · <date>` titles. Quiet runs that had nothing to report aren't
saved as sessions, so they have no transcript.

## Appearance

*Settings ▸ Appearance* sets the colour of your bubbles (a preset, the system accent, or each bot's own
colour) and a chat background (mesh-gradient presets, the bot's colour, or your own picture, with a dim
slider). Like Messages, the default transcript is plain white or near-black, and wallpapers are pastel in
light mode and deep tones in dark mode. They stay in the chat column, so the floating sidebar and inspector
glass don't pick up their colour. Coloured icons and avatars put their colour under real Liquid Glass
(`glassEffect`, clear rather than tinted, because tinted glass greys out in inactive windows).

**Hide Personal Info** (toolbar eye, or ⇧⌘H) is for screenshots. It masks people's names (found on-device
with NaturalLanguage), emails, phone numbers, postcodes, IP addresses, your servers' hostnames, usernames
in paths and anything shaped like a key. Your bots' names stay. It's best effort: device names and
details in pictures aren't caught.

## Hidden sessions

Hermes stores every run as a session. Cohort hides these from the sidebar (Settings or the inspector can show them):
`source == "cron"`, ids `cron_<job>_<YYYYmmdd_HHMMSS>`, `end_reason` containing `cron`,
`source` of `subagent`/`delegate`, `is_internal_child`, and sessions with no messages, preview or title.
User forks (which also set `parent_session_id`) stay visible.
