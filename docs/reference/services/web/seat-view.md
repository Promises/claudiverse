# The seat view

The seat view is the web panel's page for one seat, at the route `/sessions/:id`. It shows the seat's conversation as it streams in, lets you type a message to the seat, interrupt it, and switch its model, and it hosts the permission dialog and question card (documented on [permissions-and-questions.md](permissions-and-questions.md)). It exists so you can watch and steer a Claude Code seat from a browser without being at its terminal.

The page is `server/web/src/pages/SessionPage.tsx`. The live connection is in `server/web/src/hooks/useSession.ts` and `server/web/src/lib/socket.ts`; each message row is drawn by `server/web/src/components/MessageBubble.tsx`.

## How it works

### Loading the row

On mount the page calls `GET /api/sessions/:id` (through `getSession` in `server/web/src/api/sessions.ts`, with the stored token as `Authorization: Bearer <token>`). Any non-2xx response, or a network failure, makes the page navigate to `/`. Until the row has loaded the page renders nothing at all. The row supplies the header (title, display title, type) and is the fallback for the model picker.

The browser tab title is set by `useDocumentTitle(session?.title)` to `<title> · Claudiverse`. Before the row loads, and after you leave the page, the title is plain `Claudiverse`.

### The live connection

`getSocket(token)` in `server/web/src/lib/socket.ts` builds one Phoenix `Socket`. Its URL is `VITE_API_URL` (default `http://localhost:4000`) with the leading `http` replaced by `ws`, plus `/socket`, for example `wss://claudiverse.example/socket`. The token goes in the socket params as `{token}`.

The socket is reused unless its `connectionState()` is `"closed"`. The code deliberately does not test `isConnected()`: that is false while the handshake is still in flight, so a second caller during connect used to build a second socket and abandon the first, which stayed open with its channels subscribed, and every broadcast then arrived twice. Two mounts racing the initial connect happen normally (React StrictMode in development, any second subscriber in production).

`useSession` then joins the channel `session:<id>` with `{role: "observer"}`. Before joining it finds any channel already on the same topic in the socket's `channels` list and removes it with `socket.remove`. `channel.leave()` is asynchronous, so under StrictMode's mount, cleanup, mount sequence the second join would otherwise happen while the first channel was still subscribed, giving two channel objects on one topic and every broadcast delivered to both.

`connected` becomes true when the join is acknowledged (`ok`). A join error is only written to the browser console as `Join error:` plus the payload. On unmount the hook leaves the channel and sets `connected` false.

```mermaid
sequenceDiagram
    participant B as Browser (SessionPage)
    participant S as Phoenix socket /socket
    participant C as SessionChannel
    participant R as Room
    participant M as Seat (sidecar or mod)

    B->>B: GET /api/sessions/:id
    B->>S: connect {token}
    B->>C: join session:<id> {role: "observer"}
    C-->>B: ok  (connected = true)
    C->>B: replay {messages, pending_permissions, ...}
    Note over B: message list replaced by replay
    M->>R: mirrored messages
    R-->>B: message (appended unless uuid already seen)
    B->>C: send_message {content, force? | interrupt?}
    C->>R: Room.send_message, or force_message with force/interrupt
    alt seat idle, or force/interrupt
        R->>M: deliver prompt
        R-->>C: delivered (+ message_id for an app sign-in)
    else seat busy
        R-->>C: busy + hint
    end
    C-->>B: reply {status: "delivered" | "busy" | "error"}
    M->>R: prompt_queue {queue}
    R-->>B: message (prompt_queue: the Outbox)
    B->>C: interrupt {}
    C->>R: Room.interrupt
```

### Events received

| Event | Payload fields the page uses | Effect |
|---|---|---|
| `replay` | `messages`, `pending_permissions` (optional), `prompt_queue` (optional), `held` (optional) | Replaces the whole message list with `messages`, the pending permission list with `pending_permissions` (or `[]` if absent), the Outbox's queue with `prompt_queue` (or `[]`) and its held Sends with `held` (or `[]`). |
| `message` | one message object | A `prompt_queue` row replaces the Outbox's queue, a `held_messages` row its held Sends; neither is added to the list. Anything else is appended to the list, unless its `uuid` matches a message already in the list. |
| `permission_request` | a permission request | Appended to the pending permission list. |
| `permission_resolved` | `request_id` | Removes that request from the pending list. |
| `session_ended` | none | Sets `connected` to false. |

The `replay` payload from the server carries more fields (`earlier_count`, `agent_messages`, `agents`, `busy_agents`, `background_tasks`); the web panel reads only the four listed above.

De-duplication is by `uuid` only. A message without a `uuid` is always appended. Content is not used as a key because identical `stream_event` payloads legitimately recur many times in a turn, and de-duplicating on content would drop real data. The check exists as defence against a re-delivery the socket and channel fixes above did not prevent.

### Pushes sent

| Push | Payload | Sent by |
|---|---|---|
| `send_message` | `{"content": "<text>"}`, plus `"force": true` (Send) or `"interrupt": true` (Send now) for an app sign-in | the composer's Send and Send now; the model picker and the question card send it without either |
| `permission_response` | `{"request_id": "<id>", "decision": "allow" \| "deny"}` | the permission dialog |
| `interrupt` | `{}` | the Stop button |

In the web panel, Stop interrupts the current turn; it does not stop the seat (the apps' Stop ends the seat).

All pushes go through the current channel reference; if there is no channel, the push is silently dropped. The composer reads the reply to `send_message` (see Composer below); no other push has a reply handler.

### What the server does with them

From `server/api/lib/claudiverse_server_web/channels/session_channel.ex`:

- Join. Host tokens are refused (`host tokens cannot join seats`). The `role` param defaults to `observer`. If the signed-in user does not own the session the join fails with `{reason: "not_found"}`. An observer join registers nothing with the room (only `sidecar` joins start the room and register the sidecar); it only schedules a replay.
- Replay. Right after the join the server pushes `replay`: the earlier conversation of a resumed seat's previous rows, followed by the room's replay buffer, plus the agent data and `pending_permissions` (the prompts asked before you joined).
- `send_message` (observer role only). The reply is `{status: "delivered"}` (with `message_id` for an app sign-in), `{status: "busy", hint: <text>}` or `{status: "error", error: "not connected"}`. Without `force` or `interrupt` this is reject-busy: the room accepts the prompt only while the seat is idle; otherwise nothing is delivered and the `hint` is the first 120 characters of the latest assistant text, or `in progress`. `force` delivers to a busy seat (into Claude's own queue, run when its turn ends); `interrupt` also asks the seat to end its turn first. Both are an app sign-in's only: another sign-in gets an error reply `only the operator's app may force a send or interrupt a seat`. The interrupt reaches only a mod seat (claudiverse-seat 0.12.0); any other seat takes it as a force.
- `interrupt` (observer role only). Forwarded to the room; no reply.
- `permission_response` is covered on [permissions-and-questions.md](permissions-and-questions.md).

How a delivered prompt reaches the seat depends on the seat: through its MCP channel, else its inbox (mod seats), else its sidecar. See [../mod/inbox.md](../mod/inbox.md).

## Configuration

| Setting | Default | Notes |
|---|---|---|
| `VITE_API_URL` | `http://localhost:4000` | Compile-time. Used for REST calls; for the socket it is rewritten from `http` to `ws` and `/socket` is appended. Changing it needs a rebuild (see [build-and-deploy.md](build-and-deploy.md)). |
| `localStorage` key `token` | none | Read by the REST helper for the `Authorization` header. The socket token comes from the auth context. |

There are no per-page settings.

## Interface

### Header

- Back link to `/`.
- Title (`session.title`).
- Display title (`session.display_title`), shown only when it is set and differs from the title.
- `session.type` (`sidecar` or `spawned` in the client's types).
- A dot and the text `Connected` or `Disconnected`, from the channel state.

`session.model` is not shown in the header. The code comment gives the reason that no client reported it, so the server's `sonnet` default appeared for every seat. The server has since started updating the row's `model` from each mirrored assistant message, so that reason is out of date, but until a seat's first reply the row still holds the `sonnet` default. The model is shown in the picker, which uses the seat's latest reply first (below).

### Empty state

While the message list is empty the page shows:

```
Waiting for messages...
Connect Claude with: claude --claudiverse-server ws://localhost:4000
```

The hint is hard-coded and shown verbatim, regardless of your server address. See the mismatch note under Failure modes.

### Message list

The page renders one `MessageBubble` per message, keyed by array index, then any pending permission dialogs (see [permissions-and-questions.md](permissions-and-questions.md)), then scrolls the newest message into view with smooth scrolling whenever the message list changes. (Pending permission requests alone do not trigger the scroll.)

`MessageBubble` decides by the message's `type`:

| `type` | Rendering |
|---|---|
| `stream_event`, `stream_request_start`, `set_in_progress_tool_use_ids` (the `SILENT_TYPES` set) | Nothing. |
| `idle` | Nothing. It is a repeating state flag, and drawing it next to `turn_complete` produced two rules in a row. |
| `agents`, `agent_ended`, `background_tasks` | Nothing. They feed the apps' side panels, which the web panel does not have. |
| `control_request` | Nothing. The permission dialog under the conversation shows the prompt while it waits. |
| `user`, with `isMeta` true | A collapsed block labelled `Tool result` with the first line (first 100 characters) as a peek; the body is the content text. Nothing if the body is blank. These are Claude Code's own notes on the user turn, for example about an image it read. |
| `user`, content array containing `tool_result` blocks | One collapsed block per tool result: summary `Tool result` (or `Tool failed` when `is_error`) plus a first-line peek of up to 100 characters; the body is a preformatted block of the result text, or pretty JSON if the result has no text. |
| `user`, anything else | A user bubble with the text. A string is shown as is; an array has its `text` fields joined with newlines (so an interrupt, `[{type:"text", text:"[Request interrupted by user]"}]`, shows its text); other shapes are JSON-stringified. Nothing is drawn if the text is blank. Images are not rendered as images: an image block has no `text`, so it contributes nothing. |
| `assistant` | One bubble containing, in order, only blocks of type `text`, `thinking` or `tool_use`; if there are none the row is empty. `text` is rendered as Markdown with `react-markdown` and `remark-gfm` (raw HTML is not evaluated). `thinking` is a collapsed `Thought` block. A `tool_use` named `AskUserQuestion` whose input has a non-empty `questions` array of objects is drawn as a question card (see [permissions-and-questions.md](permissions-and-questions.md)). Any other `tool_use` is a collapsed block whose summary is the tool name followed by two spaces and its most identifying input (the first present of `file_path`, `path`, `command`, `pattern`, `query`, `url`, `prompt`), whitespace collapsed and cut to 80 characters with an ellipsis; opening it shows the input as pretty JSON. With no such argument the summary is the bare tool name. |
| `attachment` | Dropped entirely when the attachment type is `date` or `total_tokens_reminder`. Otherwise a collapsed block whose body is the attachment as pretty JSON. The summary is `Context: <file names>` (last path segment of each file) when the attachment lists files; otherwise a label by attachment type: `session_context` and `context` give `Environment context`, `prompt_snapshot` and `systemPrompt` give `System prompt`, `deferred_tools_delta` gives `Tool availability changed`, `mcp_servers` gives `MCP servers`, `instructions` gives `Instructions`, `remote_session_change` gives `Remote control session changed`, and any other type shows its raw type name. |
| `result` | A bubble labelled `Done` when `subtype` is `success`, otherwise `Error`, followed by `result` rendered as Markdown if it is not null. |
| `turn_complete` | A horizontal rule (the turn divider). |
| `post_turn_summary` | Nothing when `value` is null or empty. Otherwise a line labelled `recap` followed by the value. |
| `system`, `status` | A small line `system: <message as JSON>` or `status: <message as JSON>`. |
| anything else | A small line `[<type>]`, so an unknown type is visible rather than silently dropped. |

### Composer

What Send does depends on the sign-in's scope (`hasAppPowers` in `server/web/src/lib/appOnly.ts`):

| Sign-in | Send (form submit) | Send now |
|---|---|---|
| `app` or `super` | `send_message` with `force: true`: to an idle seat at once; to a busy one it is held for 15 s (or until the seat goes idle), when it can still be taken back, then goes into Claude's own queue. Tooltip `While Claude works it is held 15 s (you can cancel it), then goes into its queue`. | `send_message` with `interrupt: true`: the seat ends its current turn, then runs it. Tooltip `End Claude's current turn, then run this`. |
| any other (`api`, a sign-in from before 2026-10-07) | `send_message` alone: delivered only while the seat is idle. Tooltip `Delivered only while the seat is idle`. | not shown |

- A text input with the placeholder `Send a message to Claude...`.
- Send and Send now are disabled while disconnected, when the input is blank after trimming, and while a send is waiting for its reply. They send the trimmed text.
- The input is cleared only when the reply is `delivered` or `held`. Otherwise the text stays and a line under the composer says why: `Not sent: the seat is busy (<hint>). Send it again when it is idle.`, `Not sent: <error>`, or, when the server does not answer, `No answer from the server; it may or may not have been sent.` The line goes away on the next delivered send.
- Stop: sends `interrupt` with `{}`. Disabled while disconnected. Its tooltip is `Interrupt`.
- The input is also disabled while disconnected.

### Outbox

Above the composer, while anything is on its way: an `Outbox` list. First the Sends the server still holds (`held` in the replay, then each `held_messages` event): each shows its text, `sending in <n> s` (counting down to its `deliver_at`), and two buttons. `Send now` posts `POST /api/notify/held/:id/now` (it goes out at once and ends Claude's turn), `Cancel` posts `DELETE /api/notify/held/:id`. Only a refusal is reported under the composer: `Too late: it has already gone to the seat.`, `That message is no longer held.`, or `No answer from the server; try again.`. Then the prompts waiting in Claude's own queue, oldest first, as the seat last reported them (a `prompt_queue` row, claudiverse-seat 0.12.0; see [sessions-and-rooms.md](../../server/sessions-and-rooms.md)). Each shows its text on one line and `in Claude's queue`, or `interrupting…` (in the danger colour) for a Send now whose turn the seat is ending. Nothing here takes a prompt back: the seat cannot remove one from Claude's queue. A seat that does not report its queue (anything older than claudiverse-seat 0.12.0) never shows an Outbox.

### Model picker

A `Model` select under the composer, disabled while disconnected. Its choices are the server's list (`GET /api/models`, see [sessions-and-rooms.md](../../server/sessions-and-rooms.md#get-apimodels)), read once per page by `useModels`; until it loads, or if it cannot be read, the built-in copy in `server/web/src/lib/models.ts` is used (a test holds the two equal). The current models come first, then `Earlier models` (Opus 4.8 down to Sonnet 4), then the aliases. A label gets ` (1M)` where the bare id is 1M (`one_m`):

| Group | Label | `id` (sent) |
|---|---|---|
| Models | Opus 5.5 (1M) | `claude-opus-5-5` |
| | Opus 5 (1M) | `claude-opus-5` |
| | Sonnet 5.5 (1M) | `claude-sonnet-5-5` |
| | Sonnet 5 (1M) | `claude-sonnet-5` |
| | Haiku 5.5 (1M) | `claude-haiku-5-5` |
| | Fable 5.1 (1M) | `claude-fable-5-1` |
| | Fable 5 (1M) | `claude-fable-5` |
| | Mythos 5.1 (1M) | `claude-mythos-5-1` |
| | Mythos 5 (1M) | `claude-mythos-5` |
| | Haiku 4.5 | `claude-haiku-4-5` |
| Earlier models | Opus 4.8 (1M), Opus 4.7 (1M), Opus 4.6, Opus 4.5, Opus 4.1, Sonnet 4.6, Sonnet 4.5, Sonnet 4 | `claude-opus-4-8` … `claude-sonnet-4-0` |
| Aliases | Default, Opus (latest), Sonnet (latest), Haiku (latest), Opus plan | `default`, `opus`, `sonnet`, `haiku`, `opusplan` |

The ids are bare. Every Claude 5 model has a 1M context window with its bare id (`one_m`: `native_1m` in Claude Code 2.1.296's built-in model catalog), so no suffix is needed. A `[1m]` suffix gives the 1M window only to some earlier models (`accepts_1m_suffix`: Opus 4.6 and Sonnet 4.6, 4.5 and 4); the picker offers those by their bare id, the 200K window, and a seat already on one keeps its window until switched.

The displayed value is `modelChoice(runningModel, models)`, against the same list. `runningModel` is the `message.model` of the latest `assistant` message in the list, falling back to `session.model` from the row loaded at page open, then to nothing. `modelChoice` lowercases the reported model, drops a trailing `[1m]`, and looks for a choice with exactly that id; a dated id (`claude-haiku-4-5-20251001`) matches the id before its date. It never matches on a prefix: `claude-opus-5` is a prefix of `claude-opus-5-5`, and prefix matching once showed Opus 5.5 seats as Opus 5, so choosing that entry would have switched them down to Opus 5. Because the value follows the seat's latest reply, it shows what is running, not what you last clicked, and it follows a `/model` typed in the terminal within a turn.

If no choice matches, an extra first option is shown with the raw reported model id as its text (or `unknown` if there is none), so the control never claims a model the seat is not running.

Choosing an option sends `send_message` with `{"content": "/model <id>"}`, for example `/model sonnet`. Nothing else happens client-side: the picker changes only when a later assistant reply reports a new model.

## Failure modes and troubleshooting

- Blank page. The row failed to load (or is still loading). On failure you are redirected to the dashboard; check that you are logged in and that the seat id exists and belongs to your account.
- `Disconnected`, with the composer, Stop and model picker disabled. The channel join has not succeeded, failed (see `Join error:` in the browser console; `not_found` means the seat is not yours, and host tokens cannot join), or the server sent `session_ended`. The page does not rejoin after `session_ended`; reload it.
- Sending while the seat is busy, from a sign-in that is not app-powered. The server rejects the message (`status: "busy"`); the text stays in the input and the reason is shown under it. Wait for the seat to go idle and send again, or sign in afresh so the panel holds an `app` token.
- Messages that are doubled. Should not happen: the page reuses one socket, removes stale channels, and drops repeated `uuid`s. A message with no `uuid` that is re-delivered would still be duplicated.
- The model picker does not work on a mod seat. This is a mismatch. The picker sends the text `/model <id>` as an ordinary `send_message`. The server's channel does not filter it, so for a mod seat it is queued in the seat's inbox and handed to the mod's `deliver` function in `agent/mod/hooks/register.ts`. `deliver` runs only `/compact` from the inbox; any other slash command is refused with the seat's log line `claudiverse: /model from the inbox was not run (only /compact is)`, and the seat is reported idle again. The picker therefore does nothing on a mod seat, and since it reflects the latest assistant reply, it keeps showing the old model. The server's own code for the API route (`notify_controller.ex`) likewise lists only `compact` as an inbox command. For a patched sidecar seat the text goes to the sidecar as `remote_input`; this page does not establish whether that runs `/model`.
- Empty-state hint is wrong. This is a mismatch. The hint `claude --claudiverse-server ws://localhost:4000` appears only in `SessionPage.tsx` and in the project's old `PLAN.md` (which describes the flag as a planned addition to a patched Claude CLI). No such flag exists in the seat mod, the orchestrator scripts or the server. Seats are started as described in the [mod pages](../mod/mirroring.md) and by the host agent, not with this flag.
- Images in a user turn are not shown (see the message table).
- Pending permission requests do not cause an auto-scroll.

## Related pages

- [Web panel reference](README.md)
- [Setup, login and the session token](setup-and-login.md)
- [Dashboard](dashboard.md)
- [Permissions and questions in the web panel](permissions-and-questions.md)
- [Accounts page](accounts.md)
- [Forum page](forum.md)
- [Building and serving the panel](build-and-deploy.md)
- [../mod/inbox.md](../mod/inbox.md)
- [../mod/mirroring.md](../mod/mirroring.md)
- Server: [HTTP mirror, inbox long-poll and liveness](../../server/mirror-inbox-liveness.md), [Sessions and Rooms](../../server/sessions-and-rooms.md)
- Runners and tools: [cvctl: the orchestrator CLI](../../runners/cvctl.md), [cv-mcp: seat, ping and question tools](../../runners/mcp-seats.md)
- Host agent: [Seat control](../../host-agent/seat-control.md)
- Android: [Seat controls](https://github.com/Promises/claudiverse-apps/blob/main/docs/android/seat-controls.md), [Seat view](https://github.com/Promises/claudiverse-apps/blob/main/docs/android/seat-view.md)
- Mac: [Seat view](https://github.com/Promises/claudiverse-apps/blob/main/docs/mac/seat-view.md), [Transcript](https://github.com/Promises/claudiverse-apps/blob/main/docs/mac/transcript.md)

## Source

- `server/web/src/pages/SessionPage.tsx`
- `server/web/src/lib/models.ts`, `server/web/src/lib/models.test.ts`, `server/web/src/hooks/useModels.ts`, `server/web/src/api/models.ts`
- `server/web/src/hooks/useSession.ts`
- `server/web/src/hooks/useDocumentTitle.ts`
- `server/web/src/lib/socket.ts`
- `server/web/src/api/sessions.ts`
- `server/web/src/components/MessageBubble.tsx`
- `server/api/lib/claudiverse_server_web/channels/session_channel.ex`
- `server/api/lib/claudiverse_server/sessions/room.ex`
- `agent/mod/hooks/register.ts`
