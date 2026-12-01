# Gateway probe

A throwaway Swift client for the Hermes gateway WebSocket (TODO.md, section 3). The app doesn't use it.

Credentials are read from files and never printed. Output is structure and counts, plus chat text only in the
lab stages. `read` opens no chats; every stage that sends needs `--allow-writes` and was only run against a
throwaway local gateway.

## Results (2026-12-01, Hermes v0.23.5, commit a428f5344f77)

Local lab: the gateway's Webapp behind a proxy standing in for Tailscale Serve, with a fake model.

| Check | Result |
|---|---|
| Password sign-in, ticket, `/api/ws` from `URLSession`, no `Origin` header | Works. No browser, listener or extra entitlement |
| Wrong password, reused ticket, no sign-in | Refused (401, 403, 401) |
| Reply into a seeded Discord chat | Works. With an API key the same chat answers 409 on `/v1/runs` and session chat |
| Approval and question | Arrive as `approval.request` / `clarify.request` **events**, answered with `approval.respond` / `clarify.respond` plus `execution_generation` and `prompt_id`. A stale generation is refused |
| Connection dropped mid-reply | `session.events.since`, then `session.resume`: missed events replayed, reply finished |
| Gateway restarted mid-reply | Same sign-in works; replay says to reload; the turn ends `interrupted`; resending the same `input_id` doesn't run it twice |
| Several profiles on one sign-in | Works, with `profile` on each call |

Not proven: delivery of the reply to the real Discord channel (the lab has no Discord connection), and `cli`/`tui` chats.

A standalone `hermes serve` / `hermes dashboard` accepts the same sign-in, but speaks an older dialect: no
`runtime.describe`, a live session id that differs from the stored one, approvals as server requests. It runs the
turn itself and only hands it to the gateway when the gateway is already busy with that chat. Sign-in cookies tell
them apart: the Webapp's end in `_<gateway>`.

An allowlist still applies: a messaging chat whose user isn't allowed is accepted, then ends with an empty reply
and no model call. Treat that as a failure.
