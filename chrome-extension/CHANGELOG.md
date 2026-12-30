# DALI Video Sync changes

## 1.2.12

- The delayed picture sits exactly on the video inside containers that are moved or scaled with a CSS
  transform. It used to be drawn in the wrong place, or too small.
- Players built as custom elements (Mux, Whop): fullscreen keeps the picture delayed when the player
  goes fullscreen, and shows the real video when only the video does. Same for picture-in-picture.
- A video placed directly in a shadow root is now delayed too.
- Scrolling a page without a playing video no longer searches the whole page.
- Whop starts at the top quality once per video. Choosing another quality now sticks.
- Whop tabs that were already open get the quality helper after an update.
- An emoji cut in half by the title limit no longer hides the now-playing list in DALI.

## 1.2.11

- Whop (`mux-player` / `mux-video`) now automatically locks to the highest available
  video resolution instead of sitting on Auto (270p–480p), via a MAIN-world helper
  (`whop-quality.js`) that disables `capLevelToPlayerSize` and selects the top
  rendition on load and lesson changes.
- Fixed an overlay positioning bug in `syncGeometry()` where a canvas that started
  `display: none` fell back to `position: fixed` and stayed trapped in `fixed`
  positioning once armed (because `position: fixed` elements always report
  `offsetParent === null`), breaking relative anchoring inside `<mux-video>` shadow
  DOM.
- `mutationTouchesVideo()` now detects custom elements and shadow-DOM hosts
  (`<mux-player>`, `<mux-video>`) immediately on mount/navigation instead of waiting
  for the 4-second discovery sweep.

## 1.2.10

- Instagram Reels now get the delayed picture. Until now Instagram was left
  alone, so a Reel's picture ran a full delay ahead of the speakers.
- Reels loop in script, not with the loop attribute: the clip ends, then
  Instagram calls play() a few milliseconds later. That used to drop the
  buffer and freeze the restarted clip's first frame for the whole delay,
  while the room was still playing the end of the clip. The end of a clip is
  now held for 250 ms; a restart from the top carries the delayed picture
  straight through, and a clip that really ended is handed back as before.
- Live check on instagram.com/reels (logged out, muted test browser): steady
  presentation one delay behind, loops without a cut or a freeze, and each
  swipe hands the old Reel back and starts the next one in sync.

## 1.2.9

- The delayed picture keeps the player's resolution up to 1920 wide (it was
  capped at 1280, so 1080p looked like 720p on a Retina screen).
- At 1.25x to 2x the decoded frame rate rises; the ring is now sized for it,
  so 2x keeps every frame instead of every other one. When memory is short,
  resolution gives way (not below 1280) before frame rate does.

## 1.2.7

- The extension icon is now the DALI app icon, taken from the macOS app's
  icon set, replacing the earlier generated tile.

## 1.2.5

- Native looping videos preserve their delayed frame history at each wrap,
  avoiding the repeated jump and freeze caused by treating a loop as a seek.
  Manual rewinds and jumps still release old frames.
- Tall, high-resolution videos retain the full requested picture delay within
  the memory budget by reducing capture resolution when necessary.
- Captures that complete late cannot move the displayed picture backward.
- Site-created clones of a playing video restore their inherited original
  visibility when sync stops, preventing an invisible replacement player.
- Pause/resume shares the pending app-status request, preventing an older
  reply from overwriting newer room status.
- The native browser smoke check uses a disposable, silent Chrome for Testing
  profile and real frame callbacks. It does not touch personal Chrome or audio.

Run the deterministic release checks from the repository root:

```sh
node --test chrome-extension/tools/harness/regressions.mjs
```

Run the native browser check with a separate testing executable:

```sh
python3 chrome-extension/tools/harness/native-check.py \
  --chrome '/path/to/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing' \
  --output /tmp/dali-native-results.json
```

The same runner supports two additional release checks:

- `--loop-probe` runs a short native looping video and asserts that frame
  history, pipeline generation and delay survive every wrap.
- `--real-extension` loads the actual Manifest V3 extension in a disposable
  Chrome profile. It uses real content-script messaging and real worker
  requests against an isolated fake app, then verifies extension reload,
  app reconnect and video replacement. Only the copied beacon endpoint is
  changed. The running DALI app and personal Chrome are never contacted.
