# Developing Pigeon

How the code is tested and checked. [The protocol](protocol.md) is what the app and `pigeond` are written against, and [How pigeond works](pigeond.md) says what each part does.

## Tests

```sh
cd core
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
```

The tests drive `core/stand-in/pi`, a scripted stand-in for `pi --mode rpc`, and `core/stand-in/tailscale`, a stand-in for the Tailscale CLI. They never call a model and never touch the real tailnet. Speech-to-text runs against `core/stand-in/whisper`, the first 3 seconds of whisper.cpp's `samples/jfk.wav` and its tiny test model, and against an in-test stub transcription server.

The app's Kit runs on Linux too. Its live suite drives a running `pigeond` and is skipped unless `PIGEOND_URL` is set. `core/stand-in/stt` serves a fixed transcript, so recordings never reach a model:

```sh
mkdir -p /tmp/sessions /tmp/home
core/stand-in/stt 8791 &
HOME=/tmp/home core/target/debug/pigeond --port 8790 --pi "$PWD/core/stand-in/pi" --tailscale "$PWD/core/stand-in/tailscale" \
  --trash "$PWD/core/stand-in/trash" --stt-url http://127.0.0.1:8791/v1/audio/transcriptions --session-dir /tmp/sessions \
  --socket /tmp/sessions/pigeon.sock &
docker run --rm --network host --user "$(id -u):$(id -g)" -e HOME=/tmp/home \
  -e PIGEOND_URL=ws://127.0.0.1:8790 -e PIGEON_PROJECT=/tmp -e PIGEON_SESSIONS=/tmp/sessions \
  -v /tmp/sessions:/tmp/sessions -v /tmp/home:/tmp/home -v "$PWD:/pigeon" -w /pigeon/ios swift:6.4 swift test --scratch-path /tmp/build
```

`PIGEON_SESSIONS` is the session directory `pigeond` reads: the live suite writes a stored session there to open it asleep. `pigeond` and the tests share `HOME`, because the live suite starts a session in a folder it makes under `~`.

Against the real `pi`, set `PIGEON_PROMPT` to a short prompt and `PIGEON_LONG_PROMPT` to one that runs long enough to stop. Keep `--session-dir` pointed at a directory of the run's own, so its sessions stay out of the real list.

The extension's tests need Node 24. They drive the extension against a stand-in `pigeond` and a stand-in Pi API. One of them runs it against the real `pigeond` too, so build the core first; `PIGEOND` points that test at another binary. The same run drives `refresh/pigeon-refresh` against `refresh/stand-in/xtool`, `refresh/stand-in/notify-send` and `refresh/stand-in/date`, which answers `date +%s` with a fixed time. The run happens in a throwaway git repository, so it needs `bash` and `git` as well:

```sh
(cd core && cargo build)
npm test
```

`core/stand-in/pi --bridge <socket>` plays a terminal `pi` for the core's tests: it connects to the socket and speaks the stand-in's RPC there.

The app icon is drawn in `ios/Design/pigeon.svg`. After changing it, export it to `ios/Sources/PigeonUI/Resources/AppIcon.png`, the file the app ships: 1024 × 1024 pixels, with no transparency, as iOS requires of an app icon.

The README's pictures in `docs/screens/` are four of the screens CI shoots, in dark mode, where the snapshot draws the navigation titles. They are copies, so after the UI changes, refresh them from a pull request's `ios-screens` artifact, which is kept for a day. `gh run list --workflow iOS --branch <branch>` gives the run id:

```sh
gh run download <run-id> -n ios-screens -D /tmp/screens
for name in sessions streaming select levels-full; do
  magick "/tmp/screens/$name-dark.png" -resize 600x -strip -colors 256 "PNG8:docs/screens/$name.png"
done
```

## The app's iOS floor

The app supports the iOS versions Apple itself treats as current, not those that still get security patches after their end of life: today iOS 27 and 26. When Apple moves on, the floor moves up with it, and the app uses the platform's current APIs with no `#available` branches.

## CI

`ci.yml` runs the core, the extension and the app's Kit on every pull request and push to `main`. Its core job builds whisper.cpp with `GGML_NATIVE=OFF`, for a CPU every runner has, and keys its cache on that setting, so a cached build runs on any runner. `ios.yml` runs on a pull request that touches `ios/` or the workflow itself: it builds the app on the Simulator, runs the Kit tests and shoots every screen in light and dark into the run's `ios-screens` artifact.
