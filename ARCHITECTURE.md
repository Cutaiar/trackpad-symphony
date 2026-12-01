# Architecture

## Shape

One Mac is the **conductor**. Every other Mac is a **player**.

The conductor does not send audio. Every Mac already has the same score and renders its own part locally through its own trackpad motor. The network is only used for discovery, part assignment, clock synchronization, and the start time.

This keeps the timing path short: after the start message, playback does not depend on network latency.

```text
conductor                         player
---------                         ------
listen on TCP 47777
advertise _symphony._tcp  ◀─────  browse Bonjour, or connect by hostname
assign open part          ─────▶  hello + optional part request
                              ◀─  welcome: assigned part
answer clock pings          ◀──── 9 ping/pong samples
                              ◀─  ready
enough players ready?
conductor presses Enter
broadcast start time        ─────▶ wait, then render locally
play strings locally          ─▶  play assigned part locally
```

## Sync decision

The conductor and players use their local monotonic clocks. Before joining as ready, each player sends nine ping messages. The conductor answers each ping immediately with its current clock time.

For each sample, the player estimates:

```text
offset = conductor_time - (local_send_time + round_trip_time / 2)
```

The three lowest-latency samples are kept and their median offset is used. This is a small NTP/Cristian-style clock synchronization step. On a normal LAN it should usually align starts within a few milliseconds; asymmetrical Wi-Fi latency is the main error.

When at least `--players N` total machines are ready, the conductor presses Enter. The conductor chooses a start time five seconds in the future and broadcasts it in conductor-clock time. Each player converts it to its own clock with the measured offset. Every machine then schedules notes locally against that shared start instant. `--auto-start` keeps the old automatic behavior for scripts and tests.

Why not stream audio? The trackpad is not an audio output; it needs precisely scheduled haptic actuations. Streaming control data would put Wi-Fi jitter in the music. Sending one clock-aligned start time is simpler and tighter.

Why not rely on system clocks? System clocks on separate Macs are close but not guaranteed to agree tightly enough for musical attacks, especially after sleep, manual clock changes, or network time drift.

## Part assignment

Part order is fixed:

1. strings — conductor
2. brass — first automatic join
3. woodwinds — second automatic join
4. percussion — third automatic join

A player can override assignment with `--part`. Automatic assignment rotates through the four parts using the number of machines already in the roster. Once all four are occupied, additional machines duplicate parts in the same rotation, so eight total machines produce two of each part.

`conduct --players N` controls the minimum total machine count, including the conductor, before Enter can start the performance. It is not a maximum; additional machines can continue joining until the countdown begins.

## Score and rendering

Pieces are embedded in the binary. The catalog contains three classical arrangements plus genre sketches for 808 breakbeat, trap, swing, cumbia, salsa, waltz, house, funk, and reggae. Genre sketches use the same four-part model: strings carry lead lines, brass carries bass, woodwinds carry counterlines, and percussion carries the drum pattern.

The score model is deliberately small:

- events have a start beat and duration in beats
- pitched events contain MIDI note numbers and velocity
- percussion events contain a drum kind instead of notes
- each part has its own event list
- sequence notation can use explicit rests (`R`)
- short notes are articulated slightly shorter than their notated spacing so repeated notes do not blur together

The renderer is independent from networking. At about 20 ms control intervals — 5 ms while percussion is ringing — it:

1. finds active events for the local part
2. applies instrument-specific envelopes, vibrato, and harmonics
3. mixes at most six sine tones into one haptic actuation
4. schedules the actuation for exactly the next control interval
5. aligns control boundaries to note starts and ends

Instrument approximations:

- **strings**: fundamental plus weak upper harmonics, sustained vibrato
- **woodwinds**: mostly pure fundamental, softer attack and vibrato
- **brass**: lower notes with strong harmonic stack and slight attack scoop
- **percussion**: pitch-diving low thumps, short high taps, noise-like crashes

The melody is transposed upward because the trackpad motor reproduces roughly 100 Hz–4 kHz, with cleaner loud output around 1 kHz. Bass parts rely partly on harmonics because very low fundamentals are quiet.

## Haptics backend

Playback uses the private macOS `MultitouchSupport` framework:

- `MTDeviceCreateList` / `MTDeviceGetDeviceID` find a trackpad
- `MTActuatorCreateFromDeviceID` / `MTActuatorOpen` open its motor
- `MTActuationCreateFromDictionary` constructs tone bursts
- `MTActuationActuate` plays them

This is adapted from nospeaker, which demonstrated that the haptic motor can be driven as a small sound transducer. The motor is not driven beyond its normal maximum amplitude. Because this is a private API, the backend should be treated as replaceable.

`--no-motor` runs the full networking, clock sync, sequencer, and display path without opening the hardware. That is the development and CI-friendly mode.

## Failure behavior

- no Force Touch device: exits with a hardware explanation
- no conductor found: keeps browsing if using Bonjour; use `join HOST` if needed
- performance already started: late joins are rejected
- Ctrl-C: stops only that Mac
- network disconnect during playback: playback continues, because the network is only control-plane setup

## Extension points

The prototype separates four replaceable layers:

1. **score** — add another piece as event lists
2. **instrument renderer** — change tone generation without changing sync
3. **network coordinator** — replace LAN TCP/Bonjour later if needed
4. **haptic backend** — replace the private API if Apple exposes a better one

The start message already carries a piece identifier and each binary has the same small piece catalog. Adding another classical piece means adding another score function and catalog entry, not changing the synchronization or playback layers.

## Build and install decision

The binary targets Apple Silicon only. That keeps the build fast and simple; Force Touch MacBooks in active use are overwhelmingly Apple Silicon, and maintaining a second architecture is not useful for this prototype.

`install.sh` downloads the repository tarball rather than requiring a clone. It builds locally because the project is unsigned and this avoids distributing a binary that macOS Gatekeeper would challenge. It installs the resulting executable to `~/.local/bin/trackpad-symphony`. Every Mac still needs the same repository version so their embedded scores match.
