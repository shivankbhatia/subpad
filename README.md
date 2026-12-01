> [!WARNING]
> **Disclaimer: use at your own risk.** subpad drives your Mac's trackpad haptic motor through a private,
> undocumented macOS framework, far more than normal clicking does. Apple publishes no specs for this motor, and
> subpad's safety limits are best-effort estimates, not guarantees. **You alone are responsible for using this
> software. The authors and contributors of this repository accept no responsibility for any damage to your Mac,
> its trackpad, or anything else**, including hardware wear or failure, data loss, or voided warranty coverage.
> The software is provided "as is", without warranty of any kind (see [LICENSE](LICENSE)).

```text
   _____ __  ______  ____  ___    ____
  / ___// / / / __ )/ __ \/   |  / __ \
  \__ \/ / / / __  / /_/ / /| | / / / /
 ___/ / /_/ / /_/ / ____/ ___ |/ /_/ /
/____/\____/_____/_/   /_/  |_/_____/

─  audio → haptics  ───────────────────────────────  trackpad  ─
```

**A subwoofer for your trackpad.** subpad listens to whatever your Mac is playing and turns the bass and the
kick drum into vibration you feel under your fingers, through the Force Touch trackpad's haptic motor.

## 01 / what it does

- **bass mode** (`b`): follows one frequency band (the mid band, 150–400 Hz, by default) and turns its loudness
  and pitch into continuous vibration.
- **kick mode** (`k`): ignores everything except the kick drum, and gives one fixed low thump per kick, like a
  Force Touch press.
- **live spectrum** of the whole song, 20 Hz–20 kHz, in the terminal. Click or drag on it to choose the band.
- **follows your volume**: quieter audio means softer vibration, and muting your Mac stops it completely.

## 02 / needs

- A Force Touch trackpad (MacBooks from 2015 on, or a Magic Trackpad 2 or newer)
- macOS 14.2 or later, to capture system audio (`--file` works on older versions)
- Xcode or the Command Line Tools to build (`xcode-select --install`)
- A terminal window of at least 80 × 24

## 03 / build and run

```sh
git clone https://github.com/shivankbhatia/subpad
cd subpad
./build.sh
./subpad
```

The first time you run it, macOS asks for permission to record system audio. Allow your terminal under
**System Settings › Privacy & Security › Screen & System Audio Recording**, then run it again.
subpad listens only; your speakers keep playing as normal.

```text
./subpad                          open the panel and feel system audio
./subpad --file song.mp3          play a file and feel it instead
./subpad --mode kick              start in kick mode
./subpad --band low               start on a band: sub | low | mid | high | full | 80-300
./subpad --sweep                  motor test: a rising tone, 100 Hz to 4 kHz
./subpad --dark                   white on black
./subpad --plain                  one status line, no panel
./subpad --help                   everything else
```

## 04 / controls

```text
b             bass mode on the mid band
k             kick mode
space         on / off
↑ ↓   ← →     select a row / change it
[ ]           previous / next band
- +           gain          (follows your Mac's volume; 0 when muted)
, .           sensitivity   (higher catches more kicks)
r             relearn the kick (when the song changes)
q  esc        quit

mouse         click the graph to move the band there; drag across it to set its range
```

The panel shows:

- **the controls**: power, mode, band, gain and sensitivity
- **the spectrum**: bright inside your band, grey in the rest of the range you can select, faint outside it
- **a green line** under the graph, marking where the band can go (30 Hz–4 kHz). It thickens on every kick.
- **the status row**: whether there's audio, how much of the song is in your band, the kick detector's state
  (`○` learning, `●` locked) and the tempo
- **three traffic lights** showing the motor's heat: green ok, yellow warm, red limiting

## 05 / how it works

```text
system audio ─▶ band filter ─▶ loudness · pitch ──────────────▶ bass mode ─┐
  (macOS tap)    (48 dB/oct)    in-band share gate                         ├─▶ safety limits ─▶ haptic motor
              └▶ kick detector (learned kick shape + beat grid) ▶ kick mode ─┘
              └▶ FFT ─▶ spectrum display
```

- **Capture.** A private macOS audio tap (macOS 14.2+) copies the system mix without muting it.
- **Band.** Steep filters (8th-order, 48 dB per octave) isolate the selected band. The vibration is weighted by
  how much of the whole song is actually in that band, so a quiet band feels quiet instead of being boosted up.
- **Bass mode.** Your band's loudness and pitch become motor tones. The motor can't play below about 100 Hz,
  so sub-bass is played as higher harmonics of the same note.
- **Kick detection.** A bank of filters watches how sharply each band jumps, from 40–300 Hz plus the beater's
  click around 3.5 kHz. subpad learns what this song's kick looks like from the cleanest hits, then picks that
  pattern out even under a busy bassline. It also locks onto the tempo to catch kicks the bass is covering up.
  It starts learning again after a few seconds of silence, or when you press `r`.
- **Spectrum.** A 4096-point FFT of the full mix, 30 times a second, scaled by your system volume.

## 06 / safety limits

Every vibration passes through one function that enforces:

| limit | value |
|---|---|
| frequency | 100–4000 Hz only |
| strength | at most 85% of what the driver allows |
| pulse length | 2–25 ms |
| heat | the average strength over ~3 s is held at 0.35 or below (red light) |
| mute / zero volume | no vibration at all |

These keep the motor inside the range macOS's own clicks use, but they are estimates. See the disclaimer at
the top. For long listening, kick mode is the gentlest: short thumps with gaps between them. Stop if the
trackpad feels warm or its click starts to feel different.

## 07 / inspiration

subpad is inspired by **[nospeaker](https://github.com/os6/nospeaker)** by Cody Collier, which showed that a
MacBook trackpad's haptic motor can make sound. subpad builds on its trackpad haptic driver and its terminal
rendering, under its MIT license. Everything audio-reactive is new: the system audio capture, band analysis,
kick detection, the spectrum panel and the safety limits.

## 08 / license

MIT. See [LICENSE](LICENSE). The original project's copyright notice is kept, as its license requires.
