# The protocol

How the app and `pigeond` talk. Both sides are written by hand against this page.

One JSON object per WebSocket text message, both directions. A request carries an `id`; the reply carries the same `id`. Anything `pigeond` sends without an `id` is an event. Replies may arrive out of order, and an event may arrive before the reply to the request that caused it.

Reply shape:

```
{"id":1,"ok":true, ...}
{"id":1,"ok":false,"error":"session 01a1... is not open"}
```

A request that cannot be parsed is answered under its `id` when the `id` can be read, and under `"id":null` when it cannot.

## Protocol version

The app sends `hello` first on every connection and goes on only when `pigeond` speaks the app's protocol version. On a mismatch it says which side is older and which to update, and retries less and less often, up to once a minute, until the versions match. A `pigeond` from before `hello` refuses it as an unknown command, and the app counts that as version 0.

Both sides ignore fields they do not know, and the app ignores events it does not know. So a change an older peer can still read keeps the version: a new field, a new event, or a new command, which an older `pigeond` refuses under its `id` and the app shows as that command's error. A change it cannot read bumps the version on both sides in the same PR: a field removed, renamed or retyped, a new field the reader cannot do without, or a new value in a field the app reads as a fixed set, such as a dialog's `method`. The version is `VERSION` in `core/src/protocol.rs` and `CoreClient.protocolVersion` in the app.

## Commands

This list is the parity checklist. A feature exists once `pigeond` carries the command and the app renders it.

| Command | Request | Reply |
| --- | --- | --- |
| `sessions` | `{"id":1,"cmd":"sessions"}` | `{"id":1,"ok":true,"directories":[{"cwd":"/home/me/Work/pigeon","sessions":[{"id":"01a1...","agent_name":"pigeon-amber-otter","name":"Refactor","started_at":"2026-10-29T20:29:06.491Z","active_at":"2026-10-29T21:02:17.330Z","live":true,"terminal":false,"working":true,"dialogs":["9f2c..."],"archived":false}]}]}` |
| `start` | `{"id":2,"cmd":"start","cwd":"/home/me/Work/pigeon"}` | `{"id":2,"ok":true,"session":{"id":"01a1...","cwd":"/home/me/Work/pigeon","name":null,"live":true,"terminal":false}}` |
| `resume` | `{"id":3,"cmd":"resume","session_id":"01a1..."}` | `{"id":3,"ok":true,"session":{"id":"01a1...","cwd":"...","name":"Refactor","live":false,"terminal":false}}` |
| `prompt` | `{"id":4,"cmd":"prompt","session_id":"01a1...","text":"...","images":["<base64 JPEG or PNG>"]}` | `{"id":4,"ok":true,"disposition":"started","images":["Xk2c..."]}` |
| `steer` | `{"id":8,"cmd":"steer","session_id":"01a1...","text":"...","images":["<base64 JPEG or PNG>"]}` | `{"id":8,"ok":true,"disposition":"queued","images":["Xk2c..."]}` |
| `follow_up` | `{"id":9,"cmd":"follow_up","session_id":"01a1...","text":"...","images":["<base64 JPEG or PNG>"]}` | `{"id":9,"ok":true,"disposition":"queued","images":["Xk2c..."]}` |
| `transcribe` | `{"id":10,"cmd":"transcribe","audio":"<base64 WAV, 16 kHz mono 16-bit>"}` | `{"id":10,"ok":true,"text":"..."}` |
| `history` | `{"id":5,"cmd":"history","session_id":"01a1..."}` | `{"id":5,"ok":true,"messages":[...],"streaming":true,"compacting":false,"seq":42,"dialogs":[...],"draft":{"role":"assistant","content":[...]},"running":[...],"steering":["..."],"followUp":[]}` |
| `images` | `{"id":25,"cmd":"images","session_id":"01a1...","images":["Xk2c...","9QaZ..."]}` | `{"id":25,"ok":true,"images":{"Xk2c...":{"data":"<base64>","mimeType":"image/jpeg"}}}` |
| `abort` | `{"id":6,"cmd":"abort","session_id":"01a1..."}` | `{"id":6,"ok":true}` |
| `close` | `{"id":7,"cmd":"close","session_id":"01a1..."}` | `{"id":7,"ok":true}` |
| `archive` | `{"id":22,"cmd":"archive","session_id":"01a1..."}` | `{"id":22,"ok":true}` |
| `restore` | `{"id":23,"cmd":"restore","session_id":"01a1..."}` | `{"id":23,"ok":true}` |
| `delete` | `{"id":24,"cmd":"delete","session_id":"01a1..."}` | `{"id":24,"ok":true}` |
| `answer` | `{"id":11,"cmd":"answer","session_id":"01a1...","dialog_id":"9f2c...","value":"Allow"}` | `{"id":11,"ok":true}` |
| `models` | `{"id":12,"cmd":"models","session_id":"01a1..."}` | `{"id":12,"ok":true,"models":[{"provider":"anthropic","id":"claude-sonnet-4-20250514","reasoning":true,"contextWindow":200000,...}]}` |
| `set_model` | `{"id":13,"cmd":"set_model","session_id":"01a1...","provider":"anthropic","model_id":"claude-sonnet-4-20250514"}` | `{"id":13,"ok":true,"model":{"provider":"anthropic","id":"claude-sonnet-4-20250514",...}}` |
| `thinking_levels` | `{"id":14,"cmd":"thinking_levels","session_id":"01a1..."}` | `{"id":14,"ok":true,"levels":["off","minimal","low","medium","high"]}` |
| `set_thinking_level` | `{"id":15,"cmd":"set_thinking_level","session_id":"01a1...","level":"high"}` | `{"id":15,"ok":true}` |
| `state` | `{"id":16,"cmd":"state","session_id":"01a1..."}` | `{"id":16,"ok":true,"model":{...},"thinkingLevel":"high","isStreaming":false,"isCompacting":false,...}` |
| `stats` | `{"id":17,"cmd":"stats","session_id":"01a1..."}` | `{"id":17,"ok":true,"tokens":{...},"cost":0.45,"contextUsage":{"tokens":60000,"contextWindow":200000,"percent":30},...}` |
| `compact` | `{"id":18,"cmd":"compact","session_id":"01a1...","instructions":"Focus on the code"}` | `{"id":18,"ok":true,"summary":"...","tokensBefore":150000,"estimatedTokensAfter":32000,...}` |
| `commands` | `{"id":19,"cmd":"commands","session_id":"01a1..."}` | `{"id":19,"ok":true,"commands":[{"name":"skill:review","description":"...","source":"skill"}]}` |
| `bash` | `{"id":20,"cmd":"bash","session_id":"01a1...","command":"git status"}` | `{"id":20,"ok":true,"output":"...","exitCode":0,"cancelled":false,"truncated":false}` |
| `abort_bash` | `{"id":21,"cmd":"abort_bash","session_id":"01a1..."}` | `{"id":21,"ok":true}` |
| `hello` | `{"id":26,"cmd":"hello"}` | `{"id":26,"ok":true,"protocol":1}` |

`sessions` lists every stored session grouped by working directory, directories sorted by path and sessions newest first. `agent_name` is the session's address for other sessions, and `name` its title. `live` marks the sessions open in `pigeond`, and `terminal` those of them that run in an interactive `pi`. `working` marks a live session whose Pi is running, from `agent_start` to `agent_settled`, and `dialogs` lists the ids of the dialogs waiting for an answer, which `dialog_closed` takes off one by one. A session started but not yet prompted has no file yet. It is listed at the top of its directory while it is live, with `started_at` and `active_at` null. `active_at` is the timestamp of the session's last message (`message` or `custom_message` entry), or `started_at` before the first, so the app can tell activity it has not seen. `archived` marks the sessions moved to the archive; the app lists them apart.

`start` opens a new session in a directory that must exist, absolute or relative to the home folder, which `~` also names; a missing one is refused as `no directory <cwd>`. Its `name` is null until Pi names it.

`resume` opens a session by its id and starts no Pi. A stored session is described with `live` false and stays asleep; an open one is the open session. While a `close` of the session is still waiting for its Pi to exit, `resume` fails with `is closing`; try again once `closed` arrives.

`prompt`, `steer`, `follow_up`, `models`, `set_model`, `thinking_levels`, `set_thinking_level`, `compact` and `bash` wake a sleeping session: `pigeond` starts its Pi on the stored file first, then relays the command. `state`, `stats`, `commands`, `abort`, `abort_bash`, `close` and `answer` leave it asleep and fail with `is not open`.

`prompt` sends text to a session. The reply comes as soon as Pi accepts the prompt. `disposition` is Pi's: `started` when a run begins, or `handled` when Pi dealt with the text without a run. The run itself arrives as `pi` events. Prompting while Pi is still working is refused by Pi; `steer` and `follow_up` are for that.

`steer` queues text for Pi to read before its next model call in the current run. `follow_up` queues text for when the run ends. Both reply `queued`, or `handled` when Pi consumed the text at once. A `queue_update` `pi` event shows the queue.

`images` is optional on `prompt`, `steer` and `follow_up`. Each image is base64 JPEG or PNG, and anything else is refused. `pigeond` fits each image to the session model's `inputLimits.images.resize`, with Pi's defaults for any limit the model leaves out: 2000 by 2000 pixels, 4.5 MiB encoded, JPEG quality 80. An image already within the limits is passed on unchanged. Any other is turned upright by its EXIF orientation, laid on white if it has transparency, and re-encoded as JPEG, scaled down until it fits. A model whose `input` lists no `image` refuses the request. When the request carries images, the reply lists the reference of each fitted image in order, so the app need not download the images it sent.

One request may be up to 64 MiB.

Pi's messages carry their images inline as base64. `pigeond` sends each one by reference instead, in `pi` events and `history` alike: an image block's `data` is replaced by `image`, the base64url SHA-256 of that data, as in `{"type":"image","image":"Xk2c...","mimeType":"image/png"}`. `images` returns the images behind references, found in the session's messages: Pi's `get_messages` when the session is open, its file when it sleeps, which it leaves asleep. A reference the messages do not hold is left out of the reply. The app asks for at most 8 at once: with images fitted to 4.5 MiB, a reply stays below 64 MiB.

`transcribe` turns a recording into text and sends nothing to Pi. The app puts the text in the composer for editing. The reply comes when the transcription is done; the first local one also waits for the model download. A remote transcription that takes over five minutes fails.

`history` returns Pi's `get_messages` for an open session: the messages in Pi's current context, in Pi's message format (`docs/message-types.md` in the Pi package). A sleeping session's history is read from its file, rebuilt the way Pi builds its context (`docs/session-format.md`), with the live state empty, `streaming` and `compacting` false and `seq` 0. `streaming` and `compacting` are Pi's `isStreaming` and `isCompacting` from `get_state`, so a client that reconnects mid-run knows Pi is still working. `dialogs` holds the `extension_ui_request` records still waiting for an answer, oldest first. The rest is the live state a client that never dropped would hold:

- `draft` is the assistant message in progress, in Pi's message format, built from its `message_start` and `message_update` events; null between messages. A tool call in it has empty `arguments` until its `toolcall_end`.
- `running` holds the latest `tool_execution_start` or `tool_execution_update` record of each tool still running.
- `steering` and `followUp` are Pi's queue from its latest `queue_update`.
- `seq` is the `seq` of the last `pi` event this state includes. A client applies the `pi` events of the session that arrive with a higher `seq` on top of it, and drops the rest. `streaming`, `compacting` and `messages` are read after the snapshot and can be ahead of it: `messages` can already hold the finished message whose `message_end` is among the events the client applies, so a client skips a `message_end` whose message it already holds.

`abort` cancels the session's open dialogs and stops the current run. The reply comes once Pi is idle again.

`close` ends the session's Pi process. A terminal session's Pi is the terminal's, and `close` refuses it with `runs in a terminal`. The reply comes once it has exited, and a `closed` event announces it. A new session in the same place is a `start` with the session's `cwd`.

`archive` puts a session away asleep, and `restore` takes it back. An idle live session is closed first, with its `closed` event. A session that is working or asking a question is refused with `finish or stop it first`, and a terminal session with `runs in a terminal`. Neither command touches the session's file. The reply comes once the archive is saved; clients learn of the change from their next `sessions`.

`delete` removes an archived session for good, and refuses one that is not archived with `is not archived`. A live session is closed first, with its `closed` event, and a terminal session is refused with `runs in a terminal`. The session's file then goes to `--trash`. When that fails, the error says why, and the session stays archived.

`answer` answers a dialog by the `id` of its `extension_ui_request`: `value` for `select`, `input` and `editor`, `confirmed` for `confirm`, or `cancelled: true` for any of them. A `dialog_closed` event follows. A dialog already answered, cancelled at its deadline or by `abort` is refused with `no open dialog`.

`models`, `set_model`, `thinking_levels`, `set_thinking_level`, `state`, `stats`, `compact`, `commands`, `bash` and `abort_bash` relay Pi's `get_available_models`, `set_model`, `get_available_thinking_levels`, `set_thinking_level`, `get_state`, `get_session_stats`, `compact`, `get_commands`, `bash` and `abort_bash` (`docs/rpc-commands.md` in the Pi package), and reply with Pi's data. A terminal session answers only `state` among them, and refuses the rest with `Unknown command`. `set_model` puts Pi's model under `model`. `stats` carries what the session costs (`cost`, in USD) and how full its context is (`contextUsage`). `compact` replies once the summary is written; its optional `instructions` go to Pi as `customInstructions`. `commands` lists the skill, prompt and extension commands; run one with `prompt` and the text `/name args`. `bash` is the `!` command: it runs in the session's directory, its output streams as `bash_execution_update` `pi` events, the reply comes when it exits, and Pi adds it to the context of the next prompt. `abort_bash` stops it.

## Events

| Event | Example |
| --- | --- |
| `pi` | `{"event":"pi","session_id":"01a1...","seq":42,"pi":{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"pong"}}}` |
| `closed` | `{"event":"closed","session_id":"01a1..."}` |
| `dialog_closed` | `{"event":"dialog_closed","session_id":"01a1...","dialog_id":"9f2c..."}` |

Every event goes to every connected client.

`pi` carries one record from the session's Pi, numbered by `seq` from 1 per open session, and from 1 again after the session's `closed`: every record except replies to `pigeond`'s own commands. The record is unchanged, except that its images travel by reference. That is Pi's event stream (`docs/json.md` in the Pi package), among them `agent_start`, `turn_start`, `message_start`, `message_update`, `message_end`, `tool_execution_start`, `tool_execution_update`, `tool_execution_end`, `turn_end`, `agent_end`, `agent_settled`, compaction, retries, queue updates, `bash_execution_update`, `session_info_changed`, and `extension_ui_request`. A run is over at `agent_settled`. `session_info_changed` carries the session's new `name`, and the app reloads `sessions` on it.

`closed` says a session's Pi has exited, whether through `close` or on its own, or that a terminal session's `pi` has left. A request that was waiting on that Pi fails with `pi exited`, and its dialogs are gone.

`dialog_closed` says a dialog needs no answer any more: a client answered it, the terminal did, or its deadline or an `abort` cancelled it. Every client drops it.

A client that falls more than 1024 events behind is disconnected. It reconnects and rebuilds from `history`.

## The socket

The extension speaks Pi's RPC on the socket, one JSON object per line, so `pigeond` drives a terminal session as it drives a Pi child. Its first line names the session:

```
{"type":"session","id":"01a1...","cwd":"/home/me/Work/pigeon","name":"Refactor"}
```

After that it answers `prompt`, `steer`, `follow_up`, `abort`, `get_state` and `get_messages`, takes `extension_ui_response`, and streams the session's `agent_start`, `turn_start`, `message_*`, `tool_execution_*`, `agent_end`, `agent_settled` and `session_info_changed` with their RPC shapes. A `prompt` with `streamingBehavior` queues while the terminal is busy, as Pi's own does. Compaction arrives as a bare `compaction_start` and `compaction_end`, the latter with `errorMessage` when it failed. Pi tells extensions nothing of its queue, so the extension sends a `queue_update` of the steers and follow-ups it queued from the phone, and again as Pi takes each one: at the user `message_start` with its text, as Pi itself does. The queue is empty again at `agent_settled`, and is sent again after the first line when the extension rejoins. One typed in the terminal is not in it. It sends a dialog as an `extension_ui_request`. When the terminal answers it first, `{"type":"extension_ui_closed","id":"9f2c..."}` follows.

The recall and session tools open a connection of their own for each call, in any mode. Its first line is the request, and `pigeond` answers with one line and closes it. No session is attached:

```
{"type":"search","keywords":"socket recall","except":"01a1..."}
{"type":"read","session_id":"01a1...","line":42}
{"type":"list","from":"01a1..."}
{"type":"send","from":"01a1...","session_name":"pigeon-amber-otter","message":"Is CI green?"}
{"type":"start","from":"01a1...","cwd":"../site","message":"/skill:review","model":"anthropic/claude-sonnet-4-5"}
{"type":"stop","session_name":"site-sunny-panda"}
{"type":"close","session_name":"site-sunny-panda"}
{"type":"peek","session_name":"site-sunny-panda"}
{"type":"wait","from":"01a1...","session_name":"site-sunny-panda"}
{"type":"answer","session_name":"site-sunny-panda","answer":"yes"}
{"type":"answer","session_name":"site-sunny-panda","cancel":true}
{"text":"..."}
{"error":"no session 01a1..."}
```

`except` is the asking session, left out of the search. `from` is the asking session: marked `(you)` in the list, the sender of a message, the directory a relative `cwd` starts from, and the session a wait's notice goes to. The session tools send it with every request, and `pigeond` ignores it where it needs none.
