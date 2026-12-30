// DALI Video Sync — Whop automatic highest-resolution helper (MAIN world).
//
// Whop embeds lessons with <mux-player> / <mux-video> (hls.js) using
// capLevelToPlayerSize: true and auto-ABR, which frequently holds playback at
// 270p–480p. This runs in the page's MAIN world on whop.com so it can access
// mux-player's videoRenditions and hls instance directly and start every video
// at its highest resolution. It chooses once per source: after that the
// quality menu belongs to the viewer.

(() => {
  'use strict';

  // Injection into an open tab reaches every frame, also those of other sites.
  if (!/(^|\.)whop\.com$/.test(location.hostname)) return;

  const VERSION = '1.2.12';
  if (window.__daliWhopQuality === VERSION) return;
  window.__daliWhopQuality = VERSION;

  const hookedPlayers = new WeakSet();
  const hookedRenditions = new WeakSet();
  const immediateSwitchDone = new WeakSet();
  const settled = new WeakSet();   // players whose current source already got its top quality

  function getHls(player) {
    try {
      const mv = player.tagName === 'MUX-VIDEO'
        ? player
        : player.shadowRoot && player.shadowRoot.querySelector('mux-video');
      return (mv && (mv._hls || mv.hls)) || player._hls || player.hls || null;
    } catch (e) {
      return null;
    }
  }

  function getRenditions(player) {
    try {
      if (player.videoRenditions && player.videoRenditions.length) {
        return player.videoRenditions;
      }
      const mv = player.shadowRoot && player.shadowRoot.querySelector('mux-video');
      if (mv && mv.videoRenditions && mv.videoRenditions.length) {
        return mv.videoRenditions;
      }
    } catch (e) { /* ignore */ }
    return null;
  }

  function highestIndex(list) {
    let bestIdx = -1;
    let bestScore = -1;
    for (let i = 0; i < list.length; i++) {
      const item = list[i];
      const score = (item.height || 0) * 1e9 + (item.width || 0) * 1e5 + (item.bitrate || 0);
      if (score > bestScore) {
        bestScore = score;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  function pickHighest(player, allowImmediate) {
    if (settled.has(player)) return;
    const hls = getHls(player);
    if (hls && hls.config && hls.config.capLevelToPlayerSize) {
      try { hls.config.capLevelToPlayerSize = false; } catch (e) { /* ignore */ }
    }

    const renditions = getRenditions(player);
    if (renditions && renditions.length) {
      if (!hookedRenditions.has(renditions) && typeof renditions.addEventListener === 'function') {
        hookedRenditions.add(renditions);
        try {
          renditions.addEventListener('addrendition', () => {
            settled.delete(player);
            pickHighest(player, true);
          });
        } catch (e) { /* ignore */ }
      }

      const bestR = highestIndex(renditions);
      if (bestR >= 0 && renditions.selectedIndex !== bestR) {
        try { renditions[bestR].selected = true; } catch (e) { /* ignore */ }
      }
      if (bestR >= 0 && !hls) settled.add(player);
    }

    // Independently resolve the top index in hls.levels (never assume
    // videoRenditions and hls.levels share identical indices).
    if (hls && Array.isArray(hls.levels) && hls.levels.length) {
      const bestHls = highestIndex(hls.levels);
      if (bestHls >= 0) {
        try {
          if (hls.autoLevelEnabled || hls.nextLevel !== bestHls) {
            hls.nextLevel = bestHls;
          }
          // Only trigger an immediate buffer-flushing switch once per hls
          // instance so steady playback never stutters on periodic checks.
          if (allowImmediate && !immediateSwitchDone.has(hls) &&
              hls.currentLevel !== bestHls && hls.loadLevel !== bestHls) {
            immediateSwitchDone.add(hls);
            hls.currentLevel = bestHls;
          }
          settled.add(player);
        } catch (e) { /* ignore */ }
      }
    }
  }

  function hookPlayer(player) {
    if (!player) return;
    const first = !hookedPlayers.has(player);
    if (first) {
      hookedPlayers.add(player);
      const onReady = () => { settled.delete(player); pickHighest(player, true); };
      try {
        player.addEventListener('loadedmetadata', onReady);
        player.addEventListener('loadeddata', () => pickHighest(player, true));
      } catch (e) { /* ignore */ }
    }
    pickHighest(player, first);
  }

  function scanNode(node) {
    if (!node || node.nodeType !== 1) return;
    if (node.tagName === 'MUX-PLAYER' || node.tagName === 'MUX-VIDEO') {
      hookPlayer(node);
      return;
    }
    try {
      const found = node.querySelectorAll && node.querySelectorAll('mux-player, mux-video');
      if (found) {
        for (const p of found) hookPlayer(p);
      }
    } catch (e) { /* ignore */ }
  }

  function scanDocument() {
    try {
      for (const p of document.querySelectorAll('mux-player, mux-video')) {
        hookPlayer(p);
      }
    } catch (e) { /* ignore */ }
  }

  scanDocument();

  try {
    const mo = new MutationObserver((mutations) => {
      for (const m of mutations) {
        for (const n of m.addedNodes) scanNode(n);
      }
    });
    mo.observe(document.documentElement || document, { childList: true, subtree: true });
  } catch (e) { /* ignore */ }

  // Catches a player whose quality list was not there yet. Settled ones are skipped.
  const timer = setInterval(() => {
    if (window.__daliWhopQuality !== VERSION) { clearInterval(timer); return; }
    if (document.visibilityState === 'hidden') return;
    scanDocument();
  }, 5000);
})();
