# Cohort TODO

Handover from a bug audit and competitor research on 2026-11-29. Sections 0-2 and section 4 priorities 1-3 were implemented by 2026-12-01 on branch `todo-implementation` (uncommitted); section 3 has a prototype and a verdict.

- **Cohort:** commit `41c6318` (line numbers below refer to it). Read `README.md`, `docs/HOW-IT-WORKS.md` and `docs/DEVELOPING.md` first.
- **Hermes:** source read at `8b1f3640b4f786006e4e314a72a56774e3324367` (main); release v0.23.5. No live Hermes server was contacted.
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

Add `--disable-keychain` if it hangs. 92 tests in 15 suites pass (36 at the audit).

## Decisions for the owner

- [ ] **Connection:** recommended plan is gateway (URL, username, password) as the main connection and API key as a simpler fallback. The owner approved the prototype on 2026-12-01; the rewrite isn't approved yet.
- [x] **Server details for the prototype:** v0.23.5 (`a428f5344f77`), reached by Tailscale at a standalone dashboard, password sign-in.
- [ ] **Live check:** permission to send one harmless message into a Discord chat of the owner's choice: given 2026-12-01, chat not chosen yet, nothing sent. The expected `409 permission_denied` with an API key is confirmed in the lab.
- [ ] **Release:** the GitHub repo is private with no releases, so the README install command and Sparkle feed have nothing public to fetch. Make the repo public, or use a public release feed.

## 0. Foundation

- [x] Add a `CohortUI` test target, using `@testable import CohortUI`, `InMemorySecretStore` and `AccountStore(directory: nil)`.
- [x] Extend `Scripts/mock_hermes_server.py` with: 409 on sending to a chat whose `source` isn't `api_server` or `bot_room`; rejected runs; lost runs (404); stream drop mid-reply; slow messages, run submit and chat; 100+ row turns.
- [x] Reuse the repro harness if it still exists: it was gone, so the tests were written from the descriptions below.
  - `/private/tmp/claude-501/-Users-jack-code-cohort/4a35e906-a9fa-41db-8d11-c2525be4dad3/scratchpad/repro/Sources/Repro/main.swift` (second round only: bugs 3, 9, 10, 12)
  - `/private/tmp/claude-501/-Users-jack-code-cohort/4a35e906-a9fa-41db-8d11-c2525be4dad3/scratchpad/mock/mock2.py`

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

## 3. Gateway prototype (needs the decisions above)

Goal: prove Cohort can use the gateway WebSocket (`/api/ws`, protocol `hermes-gateway-v1`) before any large rewrite. Keep it out of the shipping app.

Read in NousResearch/hermes-agent: `website/docs/developer-guide/programmatic-integration.md`, `website/docs/developer-guide/gateway-internals.md`, `website/docs/user-guide/features/web-dashboard.md` (authentication), `apps/shared/src/gateway-contract.openrpc.json`, `apps/desktop/src/api/canonical-protocol.ts`.

- [x] Sign in. Not with the session token: `POST /auth/password-login`, then `POST /api/auth/ws-ticket` (30 s, single use), then `/api/ws` with the ticket in `Sec-WebSocket-Protocol`.
- [ ] Test it through Tailscale Serve. Done against the owner's standalone dashboard (sign-in, ticket, socket and profile list work; chat list timed out, see below) and against a lab Webapp behind a plain proxy. Webapp behind Tailscale Serve is not tested.
- [x] Read `runtime.describe` for capabilities; don't hardcode methods. Send `client.capabilities` with `{"server_requests": true}` after `gateway.ready`, or approvals and questions fail.
- [x] List chats, attach to a Discord chat, send with `prompt.submit`, receive pushed events, answer an approval and a question, reconnect and replay. Lab only, with a seeded Discord chat; delivery to real Discord is not tested. On the Webapp, approvals and questions are events, not server requests.
- [x] Record what works per Hermes version, then go or no-go: `Prototypes/GatewayProbe/README.md`.

**Verdict: go for the gateway Webapp on v0.23.5, pending the two untested points above. Not for the standalone dashboard alone:** it accepts the same sign-in but speaks an older dialect and runs turns itself instead of in the gateway, so either the server moves to the Webapp (`webapp.enabled`, or `hermes gateway migrate --backends`) or Cohort needs both dialects. Other versions are untested.

**Open problem:** on 2026-12-01 the owner's dashboard stopped answering during the read-only probe, starting with `session.list` (limit 200). It answered again (in 4 s) when next checked, about six minutes later, after the probe had stopped. Whether the probe caused it is unknown; a 1.2 GB lab database answered the same call in under 0.5 s. Find out before shipping, and page in small steps.

Notes: password sign-in needs no browser, local listener or `network.server` entitlement (only the native browser sign-in does). Keep the gateway on the tailnet: its credential can also read `.env` and change config. The protocol changes quickly and has already broken third-party WebSocket clients once.

- **Go:** add a transport protocol behind `AppModel`/`ConversationState`, with API-key and gateway implementations; prefer the gateway when configured. Store its token like API keys.
- **No-go:** stay API-key only and present other platforms' chats as read-only history.

## 4. Features, after 1-3

Done for API-key mode: priorities 1-3, with Markdown limited to code and tables (no LaTeX or Mermaid). Priorities 4-5 not started.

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
| 4 | Quick chat hotkey, menu bar item | client-only | client-only | M |
| 4 | Voice input, command palette, pop-out chats, export, deep links | client-only | client-only | M |
| 4 | Edit/regenerate, slash commands, file upload, file browser, profile/SOUL editing | not available | yes | L |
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
- [ ] The owner has tried it against a real server, including a chat with 50+ tool calls and a dropped connection.
- [x] Section 3 has a recorded go or no-go.
- [x] README and docs match actual behaviour.
