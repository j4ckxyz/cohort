# How Cohort works

Details behind the features in the [README](../README.md): how Cohort talks to Hermes, finds your bots, keeps replies going and shows media.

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

## Sending files and pictures

Attach with the paperclip (⇧⌘A), drag files or pictures onto the chat, or press ⌘V with files copied in
Finder or a picture on the clipboard (a screenshot, *Copy Image* in a browser). Text on the clipboard still
pastes as text. Attachments wait in a row above the message field until you send.

The API server has no upload endpoint, so what Cohort can send is limited to what a chat turn carries:

- **Pictures** go as OpenAI-style `image_url` parts with `data:` URLs, which Hermes validates and passes to
  the model. Cohort scales them to 2048 px on the long edge and re-encodes large ones as JPEG; small PNG,
  JPEG, GIF and WebP files go as they are. Up to 10 per message, within Hermes' 10 MB request limit.
  `/v1/runs` only takes a string, so a message with pictures uses the session stream instead of a
  background run (if Cohort quits mid-reply, Hermes stops that reply).
- **Documents** are sent as text in `<attached_file name="…">` blocks before your message: text and code
  files as they are, PDFs and Word/RTF documents by extracting their text. Hermes caps a turn at 64 KB of
  text, so long documents are cut short (the chip says so). The transcript shows each block as a file chip.
- **Anything else** (audio, video, archives, binaries, scanned PDFs with no text) is refused with a reason.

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
