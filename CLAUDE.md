# Pigeon

Pigeon drives the Pi coding agent from an iPhone. It has two programs: `pigeond`, a Rust daemon in `core/`, and a SwiftUI app that lives in `ios/`. One protocol over a WebSocket on the tailnet connects them.

## The protocol

The command and event tables in `docs/protocol.md` are the protocol. Both sides write it by hand, and the tables are the parity checklist. A change to the protocol changes `docs/protocol.md` in the same PR. A feature exists once `pigeond` carries the command and the app renders it.

`pigeond` holds all logic that touches Pi, the filesystem and the network. The app only renders and sends.

The installed app and the running `pigeond` update at different times, so every change asks whether an older peer can still read it. A field or event added keeps the version, since both sides ignore what they do not know, and so does a command, which an older `pigeond` refuses with an error the app shows. A field removed, renamed or retyped, one the reader cannot do without, or a new value in a field the app reads as a fixed set bumps `VERSION` in `core/src/protocol.rs` and `CoreClient.protocolVersion` in the app in the same PR, so the phone says which side to update instead of failing to decode.

## Correctness is machine-checked

Tests and CI carry correctness, so every behaviour a PR adds is pinned by a test that names it. The screens CI shoots, in the run's `ios-screens` artifact, pin nothing.

We test our own business logic, not our dependencies. Whisper, transcription servers, Pi and the models own their correctness. Our tests stop at the boundary: the request we send, and how we handle the answer and the failure, against stand-ins.

A test earns its place by the regression it catches. Name that regression, and see the test fail when the code breaks.
- **Delete, don't keep:**
  - a test that checks a stand-in or fake returns what it was scripted to return;
  - one that restates the implementation;
  - one that checks serde, clap, Foundation or SwiftUI;
  - one that repeats a pin another test already holds.
- **What the app reads from `pigeond`** is tested in the live suite against the real `pigeond`, not only against JSON written by hand in `FakeCore` or `StandInCore`.
- **Time is the test's.** Whatever a test checks that depends on time runs on a clock the test freezes or moves: tokio's paused clock in the core, the `TestClock` a Kit test gives `Store`, node's mock timers in the extension, a frozen `date` in the refresh script's stand-ins. A stand-in that has to hold still holds until the test releases it. On the real clock a test waits for a condition (an event, a reply, or a marker that must come after what it checks), never for a pause to pass, and measures no duration. A deadline on a wait is reached only by a broken run.

What runs:

- **Core:** `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings` and `cargo test`, run from `core/`.
  - Tests drive `core/stand-in/pi` (a scripted `pi --mode rpc`) and `core/stand-in/tailscale`. They never call a model and never touch the real tailnet.
  - A Pi behaviour the stand-in lacks is added to the stand-in, matching Pi's documented RPC: `docs/rpc*.md` and `docs/json.md` in the installed Pi package.
- **App:** the Kit tests, a Simulator build, and screenshots of every screen in light and dark against a stand-in `pigeond`.
- A change to how `pigeond` drives Pi is also run once against the installed `pi`, and the run is recorded in the PR.
- Tests and runs against the real `pi` use a session directory of their own, never `~/.pi/agent/sessions`, which is the real session list of the person running them. `pigeond` gets `--session-dir` and its own `--socket`. A `pi` run outside `pigeond` gets `PI_CODING_AGENT_SESSION_DIR`, or `--no-session`.

## Keeping the conversation smooth

A scrolling frame has a few milliseconds, and every row that scrolls in runs its `body` on the main thread inside them.

- **Take the platform's or a trusted library's way before writing our own.** Markdown renders with MarkdownUI, scrolling uses `ScrollPosition` and `onScrollGeometryChange`, and `ForEach` iterates `Identifiable` data, never indices.
- **A row's `init` stores its inputs, and its `body` looks up what is costly.** An `init` runs on every update of the parent. A `body` runs on every row that scrolls in.
- **A picture decodes off the main actor, once.** Decode it in a `.task` keyed by its reference, cache it by reference, and `body` only looks it up. Rows are identified by index, so a row's `@State` can outlive the picture it was made for.
- **A streamed token invalidates only what shows it.** Observation tracks each property of each instance, so per-session state is an `@Observable` class (`Conversation`). The `Store`'s dictionary holds it by reference, not as a struct that every record writes back. Only `LiveRows` reads the draft, and only `ShellRow` reads the running shell. The finished rows, toolbar, composer and status bar stay still while Pi writes. While a reply streams, the last finished entry, if it ends in a tool tally the reply continues, is drawn by `LiveRows` instead of the finished list, so the tally line never moves. `aStreamedTokenChangesTheDraftAndNothingElseAViewReads` pins this.
- **What rows receive, Kit stores.** A collection derived from the whole conversation and handed to every row, such as `results`, is kept up to date in `Conversation` and never rebuilt per render. A stored value compares in O(1) when it has not changed. A rebuilt one is compared in full, once for every visible row.
- **The conversation's `ScrollView` appears with its content.** It is built only once the session's `Conversation` exists, so `defaultScrollAnchor(.bottom)` opens it at the bottom through its initial-offset role. A scroll view shown empty first spends that role on nothing, and a history that lands later opens blank. `aSessionHasNoConversationWhileItsHistoryLoads` pins what the view relies on.
- **Give `Text` only a little more than it shows.** A collapsed card gets the tail of its text, not the whole text cut down by `lineLimit`. The tail is still longer than the card, so the truncation mark stays.

## Conventions

- Everything written down is in English: code, commits, PRs and issues.
- Prefer what the language, its standard library and the crates already in use provide over code of our own.
- The smallest change that does the job. No speculative options, branches or armour.
- Tests carry no comments. A test's name states the behaviour it pins.
