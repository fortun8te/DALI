# Engine source provenance

`owntone/` contains OwnTone 29.2 from upstream commit `84e3755198c44c36ddf91e9919634807d68f69f9`, with DALI's changes applied. Upstream: https://github.com/owntone/owntone-server. The original license is `owntone/COPYING`. The patch against that upstream commit is `../engine/patches/dali-owntone.patch`.

The exact file hashes and patch hash are recorded in `../engine/patches/owntone-source.json`. Verify them offline with `python3 scripts/engine-source-provenance.py` from the repository root. To verify exact reconstruction, add `--upstream /path/to/owntone-server`. The upstream checkout is read only. Behavior and packaging are documented in `../docs/engine.md`.

The changes concern pipe playback timing, fractional progress accounting, AirPlay/RAOP delivery recovery, diagnostics, per-speaker delay controls, and PTP. Generated build files are excluded. The patch does not prove that a particular installed app was built from this tree.

`libinotify-kqueue/` is the unmodified upstream commit `fe1dd41dae510034e6366f98bb5e8a916ad209f2`, version 20240724, from https://github.com/libinotify-kqueue/libinotify-kqueue. Its license is included in that directory.

Build with `../scripts/build-engine.sh` from the repository root. No generated configure logs, personal runtime databases, compiled engine binaries, or local credentials are included.

Other engine dependencies are installed with Homebrew. Their versions and build flags vary with the installed formulae. Before distributing a bundled binary, generate an inventory from the actual linked files, include the correct licenses, and satisfy corresponding-source obligations for those exact versions. In particular, the development FFmpeg build enabled GPL and version-3 components; do not describe it as LGPL-only.
