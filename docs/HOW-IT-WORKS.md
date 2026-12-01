# How Cohort works

Details behind the features in the [README](../README.md): how Cohort talks to Hermes, finds your bots, keeps replies going and shows media.

## Two ways to connect

| | Username & password | API key |
|---|---|---|
| Talks to | The gateway's web listener, `hermes dashboard` or `hermes serve` | The API server (`:8642`) |
| Bots | All of them, with one sign-in | Each profile has its own key |
| Replying in Discord, Telegram, CLI… chats | Yes | Read-only on current Hermes |
| Pictures in background replies, stored pictures | Yes | No |
| New messages | Pushed by the server | Polling |
| Hermes versions | 0.23.5 (others untested) | Any |

Both are a `HermesTransport`; the app above it doesn't know which it has. Sections that apply to only one say so.

### Signing in

`POST /auth/password-login` with the `basic` provider sets the session cookies a browser would get. Cohort
keeps those, not the password, where it keeps API keys. It renews them, and when the server no longer takes
them every bot on that server shows a sign-in form; what you were typing stays. Each WebSocket (`/api/ws`)
opens with a single-use ticket from `/api/auth/ws-ticket`, passed as a subprotocol, so no secret goes in a URL.
Removing a server's last bot signs out, which ends only this Mac's session. About ten wrong passwords in a
minute make the server refuse even the right one for a while (429).

A dropped socket or a refused connection means the gateway is away: Cohort redials after 1, 2, 4… seconds (a
minute at most) and picks up the turns it was following. A ticket refused at the socket gets one more try, as
tickets don't outlive the gateway process. Only a request refused twice counts as the end of the session. With
no `dashboard.basic_auth.secret`, Hermes makes a new signing key at every restart and plugin reload, which ends
every session.

Signing in to a server whose bots you'd connected with API keys converts them in place, keeping pins and
drafts, after checking that both addresses list the same chats.

### Two kinds of gateway

Hermes 0.23.5 answers the same sign-in from two places, and `gateway.ready` says which:

- **Webapp**: the gateway's own listener (`session_authority: true`). Turns are durable and have ids; approvals
  and questions are events, answered with the prompt's id and generation, so a stale answer is refused.
- **Standalone**: `hermes dashboard` or `hermes serve`. It runs turns itself under a live id that differs from
  the stored one, and approvals and questions are requests the server makes. Cohort's `GatewayRuns` gives both
  the same event stream. A turn doesn't survive a restart of the server; the stored reply is then marked as
  interrupted and Cohort shows it as cut off.

A dropped connection is replayed from the last event seen. If the server no longer has those events, Cohort
reads the chat again. Methods and fields come from what the server advertises where it advertises them.

An allowlist still applies: Hermes can accept a message to a messaging chat whose user isn't allowed, then end
with an empty reply.

## Compatibility (API key)

`HermesClient.negotiate()` probes `/health`, `/v1/models` and `/v1/capabilities` and picks a tier:

- **full**: `/api/sessions` history + `/api/sessions/{id}/chat/stream` (Hermes with `session_chat_streaming`)
- **sessionsNoStreaming**: history + synchronous `/chat`
- **chatOnly**: older builds; `/v1/chat/completions` with `X-Hermes-Session-Id`, no history browser

Errors are specific: dashboard URL instead of API server, wrong key, wrong per-profile key, unknown profile,
proxy 502 with nothing behind it, unreachable host, or an incompatible Hermes version.

## Chats you can only read

With an API key only; a sign-in can write in all of them.

Current Hermes refuses API-key messages into a chat that started anywhere else (Discord, Telegram, the CLI,
Desktop) with `409 permission_denied`, on `/v1/runs` and session chat alike. Cohort shows those chats with a
short explanation and **New Chat with …** instead of a message field; what you had typed goes along.

No capability says this directly. The builds that enforce it are the ones advertising
`run_unknown_resolution` (checked in source: 0.22.0 has neither, 0.22.7 to 0.23.5 have both), so on those a
chat is writable only if its `source` is `api_server` or `bot_room`. Older servers stay writable everywhere,
and a 409 on any server makes the chat read-only. Forking isn't a way round it: `POST /api/sessions/{id}/fork`
ends the original chat.

## Bots (profiles)

With a sign-in the gateway lists its profiles and Cohort adds each one that isn't parked. **New Bot** creates
the profile on the server directly. The rest of this section is about API keys.

Each Hermes profile is a separate agent, addressed as `/p/<name>/…` on the same API server. The REST API
has no profile list and its sessions carry no profile field, so Cohort discovers bots like this:

1. After any agent connects, read the dashboard's unauthenticated `GET /api/status` (same host, default
   port, then `:9119`, then the API origin) for its `profiles` list, skipping `parked_profiles`.
2. Confirm each name with `GET /p/<name>/health`, which needs no key: 200 means it exists, 404 means it doesn't.
3. Try the key you already have. Profiles that hold the same key string accept it.
4. Otherwise the bot appears as **Needs API key**, with a key field and a copyable prompt for your agent. A
   profile only accepts the `API_SERVER_KEY` in `~/.hermes/profiles/<name>/.env`. New profiles have none,
   and a newly written key works immediately without a restart.

Removing a bot hides it from discovery. **Show Again**, in its server's list of bots (*Settings ▸ Servers*), brings
it back. Profile avatars live only on the gateway JSON-RPC surface (`profiles.get_asset`), which needs a
dashboard token, so Cohort generates a glass mascot in the profile's Hermes colour: the same
`hash*31 → hue, HSL 68%/58%` formula the Hermes desktop app uses, with violet `#8b5cf6` for `default`. A
colour picked in Hermes (`profile.yaml ui_meta`) also needs that dashboard token, so it isn't read yet.

**New Bot** (⇧⌘N, or the sidebar footer) asks your main agent, in a visible "Create bot" chat, to run
`hermes profile create <name> --clone` and give the new profile the same `API_SERVER_KEY`. The API server
has no create endpoint, so the agent does the work. The sheet closes as soon as the agent has been asked.
The bot shows in the sidebar as "Setting up…" (click it to watch the chat) until `/p/<name>/health` answers,
then it connects. Setup runs on the server, so you can keep working or quit Cohort meanwhile.

## Servers

*Settings ▸ Servers* shows each server Cohort is connected to: its address and Hermes version, how you're
signed in, and its chats, routines, messaging apps and bots. The server's own part comes from `/api/status`,
read while the pane is open. **Add Server…** (also in the File menu) connects another one. With several, the
sidebar groups bots by server, since each has its own "Hermes".

**Log Out…** ends this Mac's session on the server (`/auth/logout`), and forgets it and that server's bots
here, with the names and pictures you gave them. Nothing on the server is deleted. With an API key there's no
session to end, so there it's **Remove Server…**, which forgets the keys.

## Background replies

On servers with `/v1/runs` (Hermes 0.23+), every message is sent as a server-side run. The agent keeps
going while you switch chats, lose the connection or quit Cohort. Cohort follows the run's event stream,
reconnects from the last event if it drops, and on the next launch picks up runs that were still going.
A busy agent's mascot glances around and blinks, its sidebar line reads "Working…", and the chat shows
animated dots. That includes replies started elsewhere (Discord, another app): when a recently active
chat's newest message is a tool call, a tool result or an unanswered message, the agent is still on it. With an API key, Hermes doesn't inline attached pictures
(`MEDIA:` tags) in run output, so those show as file chips. *Settings ▸ General ▸ Keep replies going in the background* switches back to the session stream,
which shows them inline but stops the reply if Cohort quits (Hermes interrupts on disconnect).

### When sending goes wrong

A message stays on screen until it's in the server's history. If it was refused or never arrived it's marked
*Not delivered*, with **Retry** (sends that exact message), **Copy** and **Delete**. A stream that ends without
saying the reply finished counts as interrupted: the partial text is kept, never shown as complete. A run the
server no longer knows (404) ends instead of reconnecting forever.

If Hermes itself loses track of a run, its status is `unknown` and it holds the chat's later turns. **Continue
Chat** acknowledges that (`POST /v1/runs/{id}/resolve-unknown`).

### Approvals, questions and steering

While a run needs you, the chat shows a card: allow or deny a command, or answer a question. Whether Hermes
asks at all is its own setting. With an API key, approvals come from the event stream; questions only appear in the run status' `pending_controls`, so Cohort polls it every
3 s during a run. Answers carry the prompt's id and generation where the server gives them, so a stale card
can't approve something else. Typing during a run adds to it (`/steer`); if Hermes couldn't deliver that, the
text returns to the message field.

The model menu sets the model and reasoning effort for a chat (`/api/sessions/{id}/model`). Runs also carry it.

## Live updates

On a sign-in the server announces changed chats and Cohort reads those; a check every 30 s covers a missed
notice. The REST API has no push for API-key clients, so there Cohort polls. While the app is frontmost it reads the
newest 40 sessions every 4 s (20 s in the background) and does a full per-platform refresh every 60 s.
Chats that changed get a blue unread dot, a Dock badge and a notification (*Settings ▸ General* turns those
two off; with Hide Personal Info on, notifications don't show the message). An open chat pulls in new
messages, paging back until it meets ones it has, so a turn with many tool calls can't push yours out. Cron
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
  press play. Nothing is fetched from the web until you click it, and link icons are off, because a
  prompt-injected agent could leak data through a URL. *Settings ▸ Privacy* loads both
  automatically.
- **Text.** Code blocks are highlighted and tables laid out, scrolling sideways when they're wide. LaTeX and
  Mermaid show as code.
- **Pictures on a gateway.** Attached and generated pictures are read from the server (`/api/fs/read-data-url`,
  then `/api/media`) when the chat is opened, and kept in `Media/`. Pictures deleted from the server show as a
  file chip.
- **Agent attachments (API key).** The agent attaches files as `MEDIA:/path` on the Hermes host, and uploads are
  saved as `[Image attached at: /path]`. The API server has no file endpoint, but in a *live* reply it
  swaps each readable image tag for a `data:` image in `assistant.completed`. Cohort pairs those with the
  streamed tags and keeps the bytes in Application Support (`Media/`), so the picture still shows after
  the transcript reloads. Older attachments, and anything that isn't an image, show as a file chip.

## Sending files and pictures

Attach with the paperclip (⇧⌘A), drag files or pictures onto the chat, or press ⌘V with files copied in
Finder or a picture on the clipboard (a screenshot, *Copy Image* in a browser). Text on the clipboard still
pastes as text. Attachments wait in a row above the message field until you send.

What Cohort can send is limited to what a chat turn carries:

- **Pictures** go as OpenAI-style `image_url` parts with `data:` URLs, which Hermes validates and passes to
  the model. Cohort scales them to 2048 px on the long edge and re-encodes large ones as JPEG; small PNG,
  JPEG, GIF and WebP files go as they are. Up to 10 per message, within Hermes' 10 MB request limit.
  With an API key, `/v1/runs` only takes a string, so a message with pictures uses the session stream instead of a
  background run (if Cohort quits mid-reply, Hermes stops that reply).
- **Documents** are sent as text in `<attached_file name="…">` blocks before your message: text and code
  files as they are, PDFs and Word/RTF documents by extracting their text. Hermes caps a turn at 64 KB of
  text, so long documents are cut short (the chip says so). The transcript shows each block as a file chip.
- **Anything else** (audio, video, archives, binaries, scanned PDFs with no text) is refused with a reason.

## Routines

The inspector shows the next five routines. **Show All** opens a searchable grid; a routine shows its
schedule (cron expressions in words), delivery target, last error, Run Now / Pause, and past runs as chat
transcripts. Create, edit and delete go through `POST/PATCH/DELETE /api/jobs`. Hermes 0.23.3's `title` filter is exact rather than substring, so runs are found by walking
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
