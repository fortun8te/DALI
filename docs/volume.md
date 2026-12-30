# Room volume

## What a speaker is told

While the Mac volume controls the room:

```
command = round(min(slider × master × limit / 100 × gain, 100, limit))
```

`master` is the Mac volume from 0 to 1. The exponent on it is `RoomVolumePolicy.masterExponent`, now 1,
so each volume key is an even step. When DALI plays a single app the Mac volume is left out.

- Captured audio stays at full level unless the room is muted. Volume is set at the speaker.
- Mac volume 0 mutes the audio and sends the speakers the protocol's mute value.
- Each speaker is calculated on its own, so the difference between two speakers can shift near the
  limit, where one stops at 100 first.

## Speaker-specific levels

- **Gain** (`dali.gain.<name>`): a fixed adjustment, shown under Settings > Room > Fine tuning.
- **Curve** (`SpeakerLevelCurve`): a different gain per Mac volume step, for a speaker whose loudness
  does not follow its partner's. It interpolates without overshoot. One speaker name has a built-in
  table, taken from listening. `dali.curve.<name>` (percentages for step 1 and up) overrides it.
- **Balance** (`dali.balance.<name>`): shifts the whole curve by -30 to +30 %.

These are settings, not measurements of the room. Saved values are never migrated or reset.

## Who sends volume

`RoomVolumeCoordinator` is the only sender. It keeps what was asked for apart from what the engine
accepted, and it sends one request at a time.

- New intent replaces waiting work. A request already on its way is allowed to finish.
- Session numbers reject answers that belong to an earlier session.
- A write with an unknown result is retried after 3, 6, 12, 24 and then every 30 seconds. New intent or a mute goes first.
- Polled values one step off are accepted while both are above zero. A mismatch across zero is corrected, because zero means mute.
- Volume keys pressed within 60 ms become one command per speaker. Mute is never held.
- `MuteHold`: from the two quietest steps, the speakers keep their level for 0.5 s when the Mac
  reaches zero. The audio itself is already silent, so brushing past zero is not heard as a jump.

`RoomSessionController` owns starting, stopping and rejoining. `RoomTimingController` owns delay
measurement and ignores samples taken during gaps or silence.
