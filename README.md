# Trackpad Symphony

Four Macs. Four Force Touch trackpads. One tiny orchestra.

Each Mac plays a different part in a ~1-minute arrangement of Beethoven's **Ode to Joy** through its trackpad haptic motor. No speakers involved.

## Requirements

- macOS 12 or later
- a Force Touch trackpad: MacBook 2015 or newer, or Magic Trackpad 2 or newer
- all Macs on the same network
- Xcode or Command Line Tools, if building from source

## Build

```sh
./build.sh
```

## Play

On the first Mac:

```sh
./trackpad-symphony conduct
```

On each other Mac:

```sh
./trackpad-symphony join
```

The conductor is **strings**. Joining Macs automatically become **brass**, **woodwinds**, then **percussion**. When all four parts are ready, the performance starts together after a 5-second countdown.

For one, two, or three Macs:

```sh
./trackpad-symphony conduct --players 1
```

If automatic joining cannot find the conductor, allow the app through the Mac firewall or use `join the-conductor-name.local`.

Useful options:

```sh
./trackpad-symphony join some-mac.local     join a conductor by name
./trackpad-symphony join --part percussion  choose a part
./trackpad-symphony solo strings            rehearse one part alone
./trackpad-symphony --help                  all options
```

`--external` uses an external Magic Trackpad. `--no-motor` tests networking and timing without haptic hardware.

## Notes

The haptic playback uses Apple's private `MultitouchSupport` framework, adapted from [nospeaker](https://github.com/os6/nospeaker). It works today, but Apple can change or remove that API in any macOS release.

For how synchronization and parts work, see [ARCHITECTURE.md](ARCHITECTURE.md).
