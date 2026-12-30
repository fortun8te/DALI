# Contributing

DALI is a macOS app in Swift, a bundled AirPlay engine in C, and a Chrome extension.

```
Sources/BeamCapture   captures Mac audio (Core Audio process tap) and writes it to the engine's pipe
Sources/BeamEngine    starts the engine, talks to its API, holds the volume and session rules
Sources/DALI          the app: state in DALIStore*.swift, screens in Views
Tests                 unit tests for the two libraries
scripts               build and check scripts, with integration tests in scripts/tests
chrome-extension      delays video so the picture matches the speakers
third_party           engine source, see docs/engine.md
```

"Beam" was the app's first name and still appears in the names of the libraries and the pipe.

## Making a change

1. [Build DALI](docs/building.md).
2. Change it, with a test that fails without your change.
3. Run `bash scripts/check.sh`. [Testing](docs/testing.md) explains each check.
4. Open a pull request that says what was wrong and how you checked it.

Rules that are easy to miss:

- After editing `third_party/owntone`, refresh the patch and hashes ([how](docs/engine.md)). The checks fail otherwise.
- After editing the extension, raise the version in `manifest.json` and `content.js`, and the build stamp in `content.js` and `background.js`. Installed copies update themselves by comparing versions.
- Never migrate or reset saved volume, balance or speaker choices as a side effect.
- An accepted request does not prove that a speaker made sound. Say what you heard, and on which speaker.
- Leave device names, addresses and media titles out of issues, logs and screenshots.
