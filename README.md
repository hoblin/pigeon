# Pigeon

Drive the [Pi](https://pi.dev) coding agent from your iPhone. See every session on your computer, carry on the one open in your terminal or start a new one, follow Pi's work as it streams, and talk to it with text, voice, photos and screenshots. Answer its questions, stop it, steer it, switch its model.

<p>
  <img src="docs/screens/sessions.png" width="200" alt="The session list, grouped by folder, with unseen activity marked">
  <img src="docs/screens/streaming.png" width="200" alt="Pi's Markdown reply streaming in">
  <img src="docs/screens/select.png" width="200" alt="Pi asking whether to run a command, with Allow, Allow for this session and Block">
  <img src="docs/screens/levels-full.png" width="200" alt="Pi's tool calls and a message to another session">
</p>

Pigeon has three parts:

- **`pigeond`**, a daemon on your Linux computer. It runs Pi sessions and serves them to the phone.
- **The Pi extension**, which connects the `pi` in your terminal to `pigeond`, so the phone sees that session too.
- **The iPhone app**, which you build yourself with [xtool](https://github.com/xtool-org/xtool) and sign with your own Apple ID.

The phone reaches the computer over your [Tailscale](https://tailscale.com) tailnet. There is no server or relay in between, and no account besides the ones you already have.

## Who can connect

The app can do on your computer what Pi can: read and change files and run commands. So `pigeond` decides carefully who it lets in:

- It listens only on the computer's Tailscale address, so nothing outside your tailnet reaches it.
- It admits a device only when Tailscale says the device belongs to the same Tailscale user as the computer. Tagged devices and devices shared with you from other tailnets are turned away.
- It refuses browsers, so a web page you open can't talk to it, even on your own devices.

Pairing the phone adds no trust: these checks are the only door. Anyone who can sign in to your Tailscale account can use Pigeon on your computer, so guard that account. Details are in [How pigeond works](docs/pigeond.md#who-may-connect).

## What you need

- A Linux computer with systemd, where you use Pi.
- [Pi](https://pi.dev), installed and signed in to a model provider.
- [Tailscale](https://tailscale.com) on the computer and on the iPhone, both signed in as the same Tailscale user.
- A C and C++ compiler, CMake and libclang, then [Rust](https://rustup.rs) (stable), to build `pigeond`. On Ubuntu: `sudo apt update && sudo apt install build-essential cmake libclang-dev`.
- Optionally, [trash-cli](https://github.com/andreafrancia/trash-cli): deleting a session from the phone moves its file to the trash, and fails without trash-cli.
- For the app: an iPhone on iOS 26 or newer, an Apple ID (a free one works), and [xtool](https://github.com/xtool-org/xtool) set up on the computer.

## Install pigeond

`pigeond` runs as a systemd user service, which doesn't see your shell's `PATH`. Pi, and the commands Pi runs for you, must be on the service's `PATH` too. Add the directories your shell has and systemd lacks, such as `~/.pi/agent/bin`, where Pi's installer puts `pi`, and `~/.cargo/bin`, so Pi finds `cargo` when it runs it for you:

```sh
mkdir -p ~/.config/environment.d
echo 'PATH=$HOME/.pi/agent/bin:$HOME/.cargo/bin:$PATH' > ~/.config/environment.d/pigeon.conf
systemctl --user daemon-reload
systemctl --user show-environment | grep ^PATH
```

Then build and start `pigeond`:

```sh
git clone https://github.com/hoblin/pigeon
cd pigeon
cargo install --locked --path core
systemctl --user enable --now "$PWD/core/pigeond.service"
```

The unit stays linked to this clone, so keep it where it is. `pigeond` now runs whenever you are logged in; to keep it running after you log out, run `loginctl enable-linger`. Follow its log with `journalctl --user -u pigeond -f`.

If the computer runs a firewall, let the tailnet reach port 8780, or the phone's connection is dropped before `pigeond` sees it. With ufw:

```sh
sudo ufw allow in on tailscale0 to any port 8780 proto tcp
```

## Install the Pi extension

```sh
pi install git:github.com/hoblin/pigeon
```

This installs Pigeon's Pi package; `pi list` shows it. From now on, every `pi` you start in a terminal shows up on the phone. The extension also names your sessions, lets Pi search and read its earlier sessions, lets one session message and run others, and keeps a session's images under the model's request-size limit. [How pigeond works](docs/pigeond.md#sessions) describes these.

## Install the app

Set up xtool first, as [its documentation](https://github.com/xtool-org/xtool) says: `xtool setup` signs in with your Apple ID. Connect the iPhone with a cable, unlock it and trust the computer. Then, in the clone:

```sh
cp ios/xtool.example.yml ios/xtool.yml
```

Edit `ios/xtool.yml` and set `bundleID` to an identifier of your own, such as `com.yourname.pigeon`. Then build and install:

```sh
cd ios
xtool dev run
```

The first build takes a few minutes. Before the app opens, the iPhone asks you to turn on Developer Mode (Settings → Privacy & Security) and to trust your Apple ID as a developer (Settings → General → VPN & Device Management).

## Pair the phone

In a `pi` in your terminal, run `/pigeon`, or run `pigeond pair` in a shell. It shows a QR code. Point the iPhone's Camera at it and tap **Open in Pigeon**, then **Pair**. The app connects and lists your sessions.

The app remembers every computer it has paired; switch between them with Computers in the session list. You can also type a computer's Tailscale address, such as `100.101.102.103:8780`, instead of scanning.

## Keep the app installed

An app signed with a free Apple ID stops launching 7 days after it was installed. A timer in `refresh/` checks every hour and reinstalls it before it expires, whenever the phone is on the same Wi-Fi as the computer or plugged in. It uses a checkout of its own, and [netmuxd](https://github.com/jkcoxson/netmuxd) to find the phone over Wi-Fi:

```sh
cargo install --locked --git https://github.com/jkcoxson/netmuxd --tag v0.4.3 netmuxd
git clone https://github.com/hoblin/pigeon ~/.local/share/pigeon
cd ~/.local/share/pigeon
cp ios/xtool.example.yml ios/xtool.yml   # and set the same bundleID as above
systemctl --user link "$PWD/refresh/pigeon-refresh.service"
systemctl --user enable --now "$PWD/refresh/netmuxd.service" "$PWD/refresh/pigeon-refresh.timer"
```

With 3 days or fewer left, the computer shows a notification and the app shows "Expires in N days". The timer only re-signs the checkout as it is. To have it pull new versions too, set `PIGEON_REFRESH_BRANCH=main` in `~/.config/pigeon/pigeon.env` (see [Configuration](#configuration)).

```sh
systemctl --user list-timers pigeon-refresh   # the last and the next run
journalctl --user -u pigeon-refresh           # what each run did
systemctl --user start pigeon-refresh         # run it now
systemctl --user disable --now pigeon-refresh.timer netmuxd.service   # stop it
```

What the timer does when the phone is away or a build fails is in [How pigeond works](docs/pigeond.md#keeping-the-app-installed).

## Using it

- **Sessions** are grouped by folder, newest first. A dot marks activity you haven't seen. Open one to read it, or start a new one in any folder.
- **Write, talk or show.** The composer takes text, a voice recording that turns into text you can edit before sending, and photos or screenshots.
- **While Pi works**, a message you send steers it or waits for the end of the run. Stop ends the run.
- **Pi's questions** wait on the phone for your answer. A session in your terminal can be answered on either side.
- **In the composer**, `/` offers Pi's commands and skills, and a message starting with `!` runs as a shell command in the session's folder.
- **Session controls** switch the model and thinking level and compact the context.
- **Archive** a session to put it away, and delete it from the archive.

The first voice recording downloads a speech model of about 490 MB, so it takes a while; after that, speech is turned into text on the computer, with nothing sent elsewhere. To use a transcription server instead, see [Configuration](#configuration).

## Configuration

`pigeond` and the refresh service read `~/.config/pigeon/pigeon.env`. Copy [`pigeon.env.example`](pigeon.env.example) there and set what you want to change, then `systemctl --user restart pigeond`. The settings, all optional:

| Setting | What it does |
| --- | --- |
| `PIGEON_PORT` | The port `pigeond` listens on, 8780 by default. Set it in your shell too, for `/pigeon` and `pigeond pair`. |
| `PIGEON_STT_URL`, `PIGEON_STT_MODEL` | An OpenAI-compatible transcription URL and model, used instead of the local speech model. |
| `PIGEON_STT_API_KEY_FILE`, `PIGEON_STT_FIELDS` | A file holding that server's API key, and its own request fields as a query string, such as `chunking_strategy=auto`. |
| `PIGEON_NAMING_MODEL` | The model, as `provider/id`, that names sessions. By default each session's own model does. Set it in your shell too, for terminal sessions. |
| `PIGEON_REFRESH_BRANCH` | The branch the refresh timer pulls before it reinstalls the app. Unset, it pulls nothing. |

A `pi` you start in a terminal doesn't read this file, hence the two settings to repeat in your shell. Every flag of `pigeond` is in [How pigeond works](docs/pigeond.md#configuration).

## Updating

In the clone:

```sh
git pull
cargo install --locked --path core && systemctl --user restart pigeond
pi update --extensions
```

Restarting `pigeond` stops the Pi sessions it runs; your terminal sessions reconnect by themselves. Rebuild the app with `xtool dev run` in `ios/`, or let the refresh timer pull it.

## More

- [How pigeond works](docs/pigeond.md): sessions, the extension's tools, every setting.
- [The protocol](docs/protocol.md) between the app and `pigeond`.
- [Developing Pigeon](docs/development.md): tests and CI.

## Licence

MIT, see [LICENSE](LICENSE).
