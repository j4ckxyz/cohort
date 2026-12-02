# Cohort TODO

Handover from a bug audit and competitor research on 2026-11-29. Sections 0-2 and section 4 priorities 1-3 were implemented by 2026-12-01. Section 3 went from prototype to the main connection the same day: the app signs in to the gateway, with API keys as the fallback.

- **Cohort:** commit `41c6318` (line numbers below refer to it). Read `README.md`, `docs/HOW-IT-WORKS.md` and `docs/DEVELOPING.md` first.
- **Hermes:** source read at `8b1f3640b4f786006e4e314a72a56774e3324367` (main); release v0.23.5. The audit contacted no live Hermes server; the gateway work was tested against one (section 3).
- **Labels:** `[R]` reproduced against a mock server, `[C]` found by reading Cohort's code, `[H]` read in Hermes source or docs, `[?]` unverified. Re-check `[C]` and `[?]` items before fixing them.

## Ground rules

- Work in order: 0, 1, 2, 3, then 4. Add a regression test with each fix. Tick items off here.
- Never read `.env`, keys or tokens.
- Ask the owner before: contacting a real Hermes server, sending a message to a real chat, committing or pushing, publishing a release, or changing repo visibility.
- Research other apps for ideas only. Don't copy their code, assets or text.
- `/Applications/Hermes.app` is the owner's own project, not the official Hermes Desktop.

## Build and test

Building fails with the default macOS 27 SDK and Command Line Tools only (`SwiftUIMacros` plugin not found). Use the 26.5 SDK:

```sh
export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
L=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
swift test -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F -Xlinker -rpath -Xlinker $L
```

Add `--disable-keychain` if it hangs. 179 tests in 25 suites pass (36 at the audit).

## Decisions for the owner

- [x] **Connection:** gateway (URL, username, password) as the main connection, API key as the fallback. Approved and built on 2026-12-01.
- [x] **Server details for the prototype:** v0.23.5 (`a428f5344f77`), reached by Tailscale at a standalone dashboard, password sign-in.
- [x] **Live check:** the owner allowed new "Cohort test" chats only, with other chats read and not written to. The expected `409 permission_denied` with an API key is confirmed in the lab.
- [x] **Release:** the repo is public. Releases are built by GitHub Actions from v0.2.0.

## 0. Foundation

- [x] Add a `CohortUI` test target, using `@testable import CohortUI`, `InMemorySecretStore` and `AccountStore(directory: nil)`.
- [x] Extend `Scripts/mock_hermes_server.py` with: 409 on sending to a chat whose `source` isn't `api_server` or `bot_room`; rejected runs; lost runs (404); stream drop mid-reply; slow messages, run submit and chat; 100+ row turns.
- [x] Reuse the repro harness if it still exists: it was gone, so the tests were written from the descriptions below.

## 1. Bugs

### Lost messages or wrong chat (fix first)

- [x] **1. Rejected send erases the message** `[R]` `ConversationState.swift:137`, `:416`. `turnFinished` calls `sync()`, which rebuilds without local bubbles; the composer is already empty. Keep unconfirmed and failed messages, and make Retry resend that exact message. Also `[C]`: with a partial reply on screen, "Retry" only reloads (`ConversationView.swift:178`).
- [x] **2. Turn of 50+ tool calls loses the user's message** `[R]` `ConversationState.swift:141`. `sync()` fetches only the newest 100 rows. Page back until it meets known rows.
- [x] **3. Dropped stream counts as success** `[R]` `HermesClient.swift:536`. A stream that ends without a terminal event is marked complete; the partial reply and user message then vanish. Report an interruption and keep the text. Also `[C]`: errors while reading the stream bypass `perform`, so they aren't mapped to `HermesError`.
- [x] **4. Chat swaps while the agent row is selected** `[R]` `AppModel.swift:488`. `.agent` always resolves to the latest chat, so a message elsewhere replaces the open one. Pin the resolved session.
- [x] **5. Load Earlier mid-reply** removes the message and live reply `[R]` `ConversationState.swift:124`.
- [x] **6. Sending before history loads** loses the live reply and shows idle while the run continues `[R]` `ConversationState.swift:96`.

### Stuck or stale

- [x] **7. Run that returns 404** loops on "Reconnecting…" with no exit `[R]` `ConversationState.swift:503`. Run status is durable on current Hermes `[H]`, so a restart won't always cause this.
- [x] **8. Open chat misses messages** when the 60 s `refresh()` sees them before `poll()` `[R]` `AppModel.swift:354`. Sync changed open chats from both. Remote-work state has the same gap `[C]`.
- [x] **9. Locked bot's key field resets** every 60 s `[R for state, C for UI]` `AppModel.swift:339`, `ConversationView.swift:9`. `.connecting` clears `needsKey`, so the view is replaced and the typed key and rejection text are lost.
- [x] **10. Stop during submit** never stops the run `[R]` `ConversationState.swift:426`. Remember the stop and send it once the run id is known.
- [x] **11. Launching offline** forgets pending runs `[R]` `AppModel.swift:594`. A failed status check in `resume()` does the same `[C]` `ConversationState.swift:394`.
- [x] **12. Reply finishing while another chat is open** gets no unread dot `[R]` `AppModel.swift:612`.
- [x] **13. Chat deleted during a poll** reappears until the next refresh `[R]` `AppModel.swift:447`. `poll()` writes back a snapshot taken before an `await`.
- [x] **14. Non-streaming tier** fails any turn over 30 s `[R]` `HermesClient.swift:350`.
- [x] **15. Run status `unknown`** is treated as failed `[C+H]` `HermesClient.swift:379`. Hermes holds later turns in that chat until `POST /v1/runs/{id}/resolve-unknown` with exactly `{admission_id, execution_generation}` from the run status. Also handle `run.interrupted` and `replay.truncated`.

### Smaller

- [x] **16.** `https://host/p/name/v1` is rejected as invalid `[R]` `HermesClient.swift:32`.
- [x] **17.** Own message starting `[todo] ` shows as a system notice `[R]` `MessageContent.swift:327`.
- [x] **18.** Session ids needing escaping are double-encoded `[R]` `HermesClient.swift:546`. Real ids may never need it.
- [x] **19.** Cron preview without a newline is misparsed when its text ends in `]` `[R]` `Models.swift:427`.
- [x] **20.** Streaming forces scroll to the bottom, so you can't read back `[C]` `ConversationView.swift:203`.
- [x] **21.** One failed source query fails the whole refresh and marks the agent offline `[C]` `HermesClient.swift:222`.
- [x] **22.** An unreadable `agents.json` loads as empty, and the next save overwrites it `[C]` `Persistence.swift:221`.
- [x] **23.** New Chat discards an unsent draft `[C]` `AppModel.swift:514`.
- [x] **24.** Two files attached at once can exceed the 64 KB text limit, which Hermes then cuts silently `[C]` `ConversationState.swift:289`.
- [x] **25.** Bubble accessibility labels ignore Hide Personal Info `[C]` `ConversationView.swift:353`.
- [x] **26.** `isActive` checks for `waiting_for_clarify`, which wasn't found in Hermes' API server code `[H]`.

### Crashes and hangs

Found from a crash report (0.3.0 on macOS 27.0, a few seconds after launch with bots that couldn't connect) and a read of the code for others. Tests are in `StabilityTests.swift` and `HostileInputTests.swift`.

- [x] **27. Crash at launch in AppKit's layout** `[C]` `Stability.swift`, `RootView.swift`. AppKit ends the app when a window asks for more layout rounds in one frame than it has views, and each split-view column was telling the window its smallest size from whatever it showed. The columns now have fixed limits, and `Stability.install()` turns AppKit's exception into a log line. Not reproduced on macOS 27.2.1: the limits were measured before and after, and the setting was checked against a layout loop written for it.
- [x] **28. Back without the main window, nothing works** `[C]` `CohortApp.swift`. Connecting started from the main window only, and the Dock icon did nothing until that window had been up once. The app now connects at launch, always shows the main window then, and leaves the Dock click to the system when it can't act on it.
- [x] **29. Numbers too large for an `Int`** end the app: a message id, a routine's run count, token counts added together `[R]` `Models.swift`, `InspectorView.swift`.
- [x] **30. A prompt id of `""` or `#`** ends the app when answered `[R]` `GatewayRuns.swift`.
- [x] **31. A long line of `![` or `MEDIA:/`** in a message freezes the window for most of a minute each time the chat opens `[R]` `MessageContent.swift`. Addresses with brackets in them are read whole now, too.
- [x] **32. A page written to be slow** freezes the window when its site's icon is looked up `[R]` `Favicons.swift`.
- [x] **33. A gateway that repeats its first page** under a large total is asked for ever, and the app never finishes connecting `[R]` `GatewayClient.swift`.
- [x] **34. Web pictures and icons are read whole into memory** before their size is checked `[C]` `MediaStore.swift`.
- [x] **35. Dates of `nan`, `inf` or `1e300`, and cron minutes over 59,** reach the calendar `[C]` `Models.swift`.
- [x] **36. Two rows with one id** in a chat, the `/model` menu or a routine's runs `[C]`.
- [x] **37. The placeholder screens** (needs a key, sign in again, can't connect) run off both ends of a short window `[C]`. They scroll.
- [x] **38. `swift run Cohort` ends at launch** with an exception from Notification Centre `[R]` `Notifier.swift`.
- [ ] A long reply with a large table is parsed and laid out again on every streamed piece `[C]` `ConversationView.swift:512`, `Markdown.swift:273`. Slow, not a crash.
- [ ] A picture under 25 MB with enormous dimensions is decoded at full size on the main thread `[C]` `MediaStore.swift`.
- [ ] Keychain reads at launch wait on a locked keychain or its prompt, once per bot `[C]` `AppModel.swift:273`.
- [ ] Tests and `cohort-snapshot` each leave an empty `cohort-*.plist` in `~/Library/Preferences` per run.

### Safety, build and release

- [x] Confirm before **Delete Chat**: it deletes on the server `[C]` `SidebarView.swift:78`.
- [x] Turn off automatic web images and link icons by default `[C]` `Theme.swift:91`. A prompt-injected agent could leak data through a URL with no click.
- [x] Beta and final releases share a `CFBundleVersion`, so Sparkle won't offer the final to beta users `[C]` `Scripts/build-app.sh`, `Scripts/release.sh`.
- [x] Release workflow skips whenever `Cohort.zip` exists, so a run that failed after upload can't finish `[C]` `.github/workflows/release.yml`.
- [x] Fix the "only Command Line Tools are required" claim in `README.md` and `docs/DEVELOPING.md`.

## 2. API-key mode: be honest about its limits

Current Hermes refuses API-key messages into chats that started on Discord, Telegram, CLI, TUI or Desktop: `409 permission_denied` `[H]`. It covers `/v1/runs` and session chat (`gateway/session_api_turn.py`, `admit_api_steps`), and is present in v0.22.7, v0.23.0, v0.23.3 and v0.23.5.

- [x] Make those chats read-only with a short explanation and a "New chat with this bot" action.
- [x] Map 409 `permission_denied` to its own `HermesError`, and never lose the typed message.
- [x] Keep older servers working: confirm how to tell whether a server enforces this. Resolved: it advertises `run_unknown_resolution` (docs/HOW-IT-WORKS.md).
- [x] Correct the README and docs where they imply you can reply in every chat.
- [x] Don't offer **Branch** as a workaround: `POST /api/sessions/{id}/fork` ends the source session as "branched".

## 3. Gateway

The main connection since v0.2.0 (`/api/ws`, protocol `hermes-gateway-v1`).

Read in NousResearch/hermes-agent: `website/docs/developer-guide/programmatic-integration.md`, `website/docs/developer-guide/gateway-internals.md`, `website/docs/user-guide/features/web-dashboard.md` (authentication), `apps/shared/src/gateway-contract.openrpc.json`, `apps/desktop/src/api/canonical-protocol.ts`.

- [x] Sign in. Not with the session token: `POST /auth/password-login`, then `POST /api/auth/ws-ticket` (30 s, single use), then `/api/ws` with the ticket in `Sec-WebSocket-Protocol`.
- [ ] Test it through Tailscale Serve. Done against the owner's standalone dashboard (sign-in, ticket, socket and profile list work; chat list timed out, see below) and against a lab Webapp behind a plain proxy. Webapp behind Tailscale Serve is not tested.
- [x] Read `runtime.describe` for capabilities; don't hardcode methods. Send `client.capabilities` with `{"server_requests": true}` after `gateway.ready`, or approvals and questions fail.
- [x] List chats, attach to a Discord chat, send with `prompt.submit`, receive pushed events, answer an approval and a question, reconnect and replay. Lab only, with a seeded Discord chat; delivery to real Discord is not tested. On the Webapp, approvals and questions are events, not server requests.
- [x] Record what works per Hermes version, then go or no-go. The prototype is gone; `Scripts/mock_hermes_gateway.py`, `cohort-probe --gateway` and `GatewayTests` replaced it.

**Verdict: go, with both dialects.** Checked on v0.23.5 only.

- Lab, webapp and standalone: everything, including approvals, routines, other bots and restarts mid-turn.
- Live standalone server over Tailscale Serve: sign-in, chat lists, send, follow-up, stop, steer, pictures, reconnect, relaunch, change notices, model, a question answered. It didn't ask for approval of the harmless test command, so approvals are proven in the lab only.
- [ ] Not tested: delivery of a reply to the real Discord channel, the webapp behind Tailscale Serve, the sandboxed app end to end, other Hermes versions.

The dashboard that stopped answering during the first read-only probe hasn't done so since. Cause unknown; Cohort pages in small steps.

Notes: password sign-in needs no browser, local listener or `network.server` entitlement (only the native browser sign-in does). Keep the gateway on the tailnet: its credential can also read `.env` and change config. The protocol changes quickly and has already broken third-party WebSocket clients once.

## 4. Features, after 1-3

Done on both connections: priorities 1-3, with Markdown limited to code and tables (no LaTeX or Mermaid). Priorities 4-5 not started.

Design once behind the transport interface. Effort is a rough S/M/L.

| Priority | Feature | API key | Gateway | Effort |
|---|---|---|---|---|
| 1 | Approve/deny cards | Own runs: `POST /v1/runs/{id}/approval` | `approval` request | M |
| 1 | Answer agent questions | Own runs: `POST /v1/runs/{id}/clarify` | `clarify` request | M |
| 1 | Steer a running agent | Own runs: `POST /v1/runs/{id}/steer` | `session.steer` | S |
| 1 | Rename and pin chats (`renameSession` exists, unused) | `PATCH /api/sessions/{id}` | check | S |
| 2 | Notifications, Dock badge | client-only | client-only | S-M |
| 2 | Real Markdown: code highlighting, tables, LaTeX, Mermaid | client-only | client-only | M-L |
| 3 | Create, edit, delete routines | `POST/PATCH/DELETE /api/jobs` | check | M |
| 3 | Model and reasoning picker | `GET /api/model/options`, `POST /api/sessions/{id}/model`, `model_options` | `model.options` | M |
| 3 | Tokens and cost | fields in session rows | check | S |
| 3 | Skills and toolsets list | `GET /v1/skills`, `/v1/toolsets` | check | S |
| 4 | Quick chat hotkey (built: Mini Chat), menu bar item | client-only | client-only | M |
| 4 | Voice input, command palette, pop-out chats (built), export, deep links | client-only | client-only | M |
| 4 | Edit/regenerate (`/undo`, `/retry` built), slash commands (built), file upload (built), file browser, profile/SOUL editing | not available | yes | L |
| 5 | Shortcuts, Spotlight, Share extension, widgets (not found in either rival) | client-only | client-only | M-L |

API details worth knowing `[H]`:

- **Approval body:** with the gateway's session authority it must be exactly `{request_id, execution_generation, choice}`, where `request_id` is the `prompt_id` in the run status's `pending_controls`. Otherwise `{choice}` is enough. Choices: `once`, `session`, `always`, `deny`. Stale ids return 409.
- **Questions:** `{request_id, execution_generation, answer}`, session authority only, found by polling `pending_controls`.
- **Steer:** 409 unless the run is `running`. A 200 means queued; undelivered text comes back as `pending_steer` on the terminal event.
- **Unread:** PATCH accepts `unread`, but session responses omit it, so it can't sync.
- **Feature detection:** use `/v1/capabilities` (`run_approval_response`, `run_steer`, `session_fork`, `model_options`, `skills_api`, `run_unknown_resolution`).
- **Unknown:** whether `/v1/runs` accepts images. Keep using session chat for pictures.

## Done when

- [x] Sections 0-2 are complete, every `[R]` bug has a regression test, and all tests pass.
- [ ] The owner has tried the app against a real server, including a chat with 50+ tool calls and a dropped connection.
- [x] Section 3 has a recorded go or no-go.
- [x] README and docs match actual behaviour.
