# Audio engine

DALI plays through a bundled build of [OwnTone](https://github.com/owntone/owntone-server).
The source in `third_party/owntone` is upstream commit
`84e3755198c44c36ddf91e9919634807d68f69f9` plus DALI's changes, and
`engine/patches/dali-owntone.patch` is exactly that difference.

After changing engine source, refresh the patch and the hash record together:

```sh
python3 scripts/engine-source-provenance.py --upstream /path/to/owntone-server --update
python3 scripts/engine-source-provenance.py --upstream /path/to/owntone-server
```

Without `--upstream` the script only checks hashes, offline. The upstream checkout is never modified.

## Playback clock

- Pipe timestamps are bounded by the monotonic clock at the moment a marker is read. Running
  ahead is clamped after 5 ms. Running behind by 100 to 250 ms gets a 100 µs correction. A larger
  lag is repaid at a paced rate, and one beyond 5 s starts the clock again.
- On macOS the player thread asks for time-constraint scheduling (2 ms of every 10 ms) and uses a
  libevent timer instead of `SIGALRM`.
- Catch-up sends at most three reads per tick. Finding the input empty drops what is still owed.
- Fractions of a millisecond carry over between reads, so progress does not drift.

## Delivery to speakers

- The AirPlay data socket never blocks. A short "buffer full" from the network costs packets for one
  speaker and does not hold up the others.
- A resend counts as sent only when every packet went out, so a failed resend can be retried at once.
- Requests during playback time out after 3 seconds. Connecting and pairing use the longer upstream limit.
- A failed or late volume reply keeps the speaker playing and reports an error to the app. Other
  failed requests close that speaker's session, and the app reconnects it.
- A reply that arrives after its session was closed is ignored.
- 0 % sends the protocol's mute value (-144 dB).
- During shutdown the HTTP server refuses new work and finishes what it already accepted.

A successful volume request means the speaker accepted the command. It says nothing about how loud
the room is.

## Surround

`channel_mix_apply()` in `src/outputs/airplay.c`. Mix 0 is the recording as is, 1 the back pair, 2 the front pair.

- Bass (below about 150 Hz) is the recording in both pairs, in phase. Never filter, delay or lower it in one pair.
- The front is the recording, sample for sample, unless much of the spectrum is mixed in opposite
  phase, which is how a stereo mix marks sound behind you.
- Above the bass, the back goes through a 13 ms delay and per-side all-pass filters, with ambience
  louder than direct sound. A slow leveller then restores the loudness the pair was set to.
- Every 16-bit stereo stream is one analysis window (512 frames) late in every mode, and
  `output_buffer_samples` makes up for it. Surround therefore adds no delay.
- Off runs no analysis.

The speaker test's circle is `circle_apply()`, switched by `test_circle` on `PUT /api/outputs/{id}`.
It ends itself after three rounds.

## Packaging

`scripts/build-engine.sh` builds the engine inside the checkout and `scripts/vendor-owntone.sh`
collects it, its libraries and the web files in `vendor/owntone`.

- `owntone-sqlext.so` is loaded at run time, so ordinary library collection misses it. It is copied explicitly and passed with `-s`.
- The engine needs its web files to serve the API. They ship in `Contents/Resources/OwnTone` and are passed with `-w`.
- `scripts/tests/engine-packaging.py` moves the finished tree to a new path, loads the SQLite module there, and rejects any new built-in path nobody has reviewed.
- `scripts/build-release.sh` compares the macOS version every bundled file needs with the version the
  app promises. Homebrew libraries need the macOS they were built on, so a build for others has to be
  made on the oldest supported macOS.
