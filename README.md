# Trackpad Symphony

Four Macs. Four Force Touch trackpads. One tiny orchestra.

Each Mac plays a different part in a short classical arrangement through its trackpad haptic motor. No speakers involved.

## Requirements

- a modern Apple Silicon Mac with a Force Touch trackpad
- macOS 12 or later
- all Macs on the same network
- Xcode or Command Line Tools

## Install

On each Mac, either clone and build:

```sh
./build.sh
```

or install without cloning:

```sh
curl -fsSL https://raw.githubusercontent.com/Cutaiar/trackpad-symphony/main/install.sh | sh
```

The installer puts the command in `~/.local/bin/trackpad-symphony`. If your shell cannot find it, add `~/.local/bin` to your `PATH`.

## Pick a piece

```sh
trackpad-symphony --pieces
```

Current pieces:

- `ode-to-joy` — Beethoven, about 57 seconds
- `william-tell` — Rossini, about 43 seconds
- `mountain-king` — Grieg, about 50 seconds

Use `--piece NAME` on the conductor or in solo mode:

```sh
trackpad-symphony conduct --piece mountain-king
trackpad-symphony solo strings --piece william-tell
```

If no piece is selected, it plays `ode-to-joy`.

## Play

On the first Mac:

```sh
trackpad-symphony conduct
```

On each other Mac:

```sh
trackpad-symphony join
```

The conductor is **strings**. Joining Macs automatically become **brass**, **woodwinds**, then **percussion**. When all four parts are ready, the performance starts together after a 5-second countdown.

For one, two, or three Macs:

```sh
trackpad-symphony conduct --players 1
```

If automatic joining cannot find the conductor, allow the app through the Mac firewall or use `join the-conductor-name.local`.

Useful options:

```sh
trackpad-symphony join some-mac.local       join a conductor by name
trackpad-symphony join --part percussion    choose a part
trackpad-symphony solo strings              rehearse one part alone
trackpad-symphony --help                    all options
```

`--external` uses an external Magic Trackpad. `--no-motor` tests networking and timing without haptic hardware.

## Notes

The haptic playback uses Apple's private `MultitouchSupport` framework, adapted from [nospeaker](https://github.com/os6/nospeaker). It works today, but Apple can change or remove that API in any macOS release.

For how synchronization and parts work, see [ARCHITECTURE.md](ARCHITECTURE.md).
