# Testing

```sh
bash scripts/check.sh
```

This runs every automated check and stops at the first failure. `scripts/build-release.sh` runs it
before packaging. It works in temporary folders with fake devices and does not install or launch DALI.
On a Mac that is playing through DALI, wait until the music has stopped.

| Check | Covers | Does not cover |
| --- | --- | --- |
| `swift test` | Volume and session rules, request queue, engine lifecycle, capture buffers | Real speakers, audio permission |
| `scripts/tests/capture-lifecycle.sh` | Starting, stopping and rebuilding capture | A real Core Audio tap |
| `scripts/tests/system-volume.sh` | Reading and setting the Mac volume | A real output device |
| `scripts/tests/video-mode.sh` | Desk mode and restoring the output | A real output device |
| `scripts/tests/call-router.sh` | The automatic switch during calls, with a fake amp | A real call |
| `scripts/tests/app-controller.sh` | The real `DALIStore` with recorded requests | Starting the engine |
| `scripts/tests/app-controller.sh --native-controls` | Sliders in the main window and menu | |
| `scripts/engine-source-provenance.py` | Engine source matches the patch and hashes | |
| `scripts/tests/airplay-backpressure.mjs`, `rear-surround.sh` | Engine C code under the address sanitizer | A running engine |
| `scripts/tests/onboarding.sh` | Setup and the extension installer | The macOS permission prompt |
| `chrome-extension/tools/harness/regressions.mjs` | The extension against simulated players | Live, signed-in sites |
| `scripts/tests/app-compile.sh` | The complete app, unsigned | |

Not part of the suite:

- `DALI_TEST_ENGINE_BUNDLE=/path/to/DALI.app bash scripts/check.sh` also runs the packaged engine on silent private pipes.
- `scripts/tests/window-blacks.sh` measures the colours of the DALI window on screen.
- `scripts/tests/sqlite-startup-probe.py` compares SQLite builds for engine start-up time.
- `scripts/preview-onboarding.sh` draws every setup step to image files.

## What only a room can show

Passing checks do not prove that a speaker makes sound. Before a release, listen on at least two
different speakers: low, middle and high volume, mute, pause and seek, removing and rejoining a
speaker, sleep and wake, and a network drop.
