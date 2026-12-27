import { api, readStorage, writeStorage } from './api.js';
import { setAudioOffer } from './codec.js';
import { resolveOfferMaxSize, sameOfferMaxSize, viewerMatchTarget } from './display-mode.js';
import { installDisplaySwitcher } from './display-switcher.js';
import { initLanguage, onLanguageChange, t } from './i18n.js';
import { createZoom, createDesktopView } from './zoom.js';
import { installInput } from './input.js';
import { installTransfer } from './transfer.js';
import { installMobileUI } from './mobile-ui.js';
import { installPanels } from './panels.js';
import { $, initOverlay } from './overlay.js';
import { initSession, logAudioDiag, normalizeVolume } from './session.js';

function measureViewerHz() {
  return new Promise((resolve) => {
    let done = false;
    const finish = (hz) => {
      if (done) return;
      done = true;
      resolve(hz);
    };
    const fallback = setTimeout(() => finish(60), 400);
    const deltas = [];
    let last = 0;
    const step = (now) => {
      if (done) return;
      if (last) deltas.push(now - last);
      last = now;
      if (deltas.length < 14) {
        requestAnimationFrame(step);
        return;
      }
      clearTimeout(fallback);
      deltas.sort((a, b) => a - b);
      const median = deltas[Math.floor(deltas.length / 2)];
      const hz = median > 0 ? 1000 / median : 60;
      finish(hz >= 110 ? 120 : hz >= 82 ? 90 : 60);
    };
    requestAnimationFrame(step);
  });
}

const DEFAULTS = {
  dataSaver: false,
  audio: true,
  muteHostAudio: false,
  sharedClipboard: true,
  volume: 100,
  lastVolume: 100,
  codec: 'auto',
  fpsMode: 'auto',
  maxBitrateMbps: 0,
  cursorMode: 'synced',
  touch: 'mouse',
  view: 'fit',
  hud: false,
  hdr: false,
};

startViewer();

function startViewer() {
  initLanguage();
  const codecQuery = new URLSearchParams(location.search).get('codec')?.toLowerCase();
  const debugCodec = codecQuery === 'h264' ? 'H264' : codecQuery === 'h265' ? 'H265' : 'auto';
  document.body.classList.add('view-mode');
  const video = $('screen');
  const touchViewer =
    matchMedia('(pointer: coarse)').matches ||
    (navigator.maxTouchPoints > 0 && matchMedia('(max-width: 1024px)').matches && !matchMedia('(pointer: fine)').matches);
  const phoneViewer = touchViewer && Math.min(screen.width, screen.height) < 600;
  document.body.classList.toggle('touch-mode', touchViewer);
  $('viewer').hidden = false;
  $('viewer').classList.remove('booting');
  const stage = $('stage');
  const toolbar = $('toolbar');
  const panel = $('panel');
  let host, display, prefs, input, panels, transfer, displaySwitcher, session, overlay;
  let hideTimer;
  let viewerHz = 60;
  let viewerHzPending = true;
  let selectionGeneration = 0;
  let nativeAudioBootstrapApplied = false;

  const getHost = () => host;
  const getDisplay = () => display;
  const syncCursorBaked = () => {
    const baked = Boolean(display?.cursorBaked) || prefs?.cursorMode === 'baked';
    stage.classList.toggle('cursor-baked', !touchViewer && baked);
  };
  const setDisplay = (next) => {
    display = next;
    syncCursorBaked();
    displaySwitcher?.refresh();
  };
  const getPrefs = () => prefs;
  let swapCtrlCmd = readStorage('localStorage', 'tailremote.swapCtrlCmd') === '1';
  const getSwapCtrlCmd = () => swapCtrlCmd;
  const setSwapCtrlCmd = (enabled) => {
    swapCtrlCmd = Boolean(enabled);
    writeStorage('localStorage', 'tailremote.swapCtrlCmd', swapCtrlCmd ? '1' : '0');
    input?.releaseAll?.();
  };
  const getCurrent = () => session?.current;
  const beginSelection = () => ++selectionGeneration;
  const getSelectionGeneration = () => selectionGeneration;
  const isSelectionCurrent = (generation) => generation === selectionGeneration;

  function hostRefreshTier() {
    const rawHost = Number(display?.refreshRate) || 60;
    return rawHost >= 110 ? 120 : rawHost >= 82 ? 90 : 60;
  }
  function streamMode(p = prefs) {
    const dataSaver = Boolean(p?.dataSaver);
    const explicitFps = Number(p?.fpsMode);
    const fps = Number.isFinite(explicitFps) && explicitFps > 0
      ? explicitFps
      : (dataSaver ? 30 : Math.min(hostRefreshTier(), viewerHz));
    const explicitMbps = Number(p?.maxBitrateMbps);
    const maxBitrateMbps = Number.isFinite(explicitMbps) && explicitMbps > 0
      ? Math.min(50, Math.max(2, Math.round(explicitMbps)))
      : (dataSaver ? 3 : 0);
    return {
      fps,
      maxBitrateMbps,
    };
  }

  function applyViewerFps() {
    const cur = getCurrent();
    if (!cur?.id || !prefs || cur.fps === prefs.fps) return;
    cur.fps = prefs.fps;
    const mode = streamMode(prefs);
    api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
      fps: mode.fps,
      updateBitrate: true,
      maxBitrateMbps: mode.maxBitrateMbps,
    }).catch(() => {});
  }

  measureViewerHz().then((hz) => {
    viewerHz = hz;
    viewerHzPending = false;
    if (display && prefs) {
      prefs.fps = streamMode(prefs).fps;
      refreshBadges();
      applyViewerFps();
    }
  });

  const prefKey = () => 'tailremote.display.' + display.id;
  function save() {
    if (!display || !prefs) return;
    writeStorage('localStorage', prefKey(), JSON.stringify(prefs));
    const persistVol = prefs.audio
      ? normalizeVolume(prefs.volume, DEFAULTS.volume)
      : normalizeVolume(prefs.lastVolume ?? prefs.volume, DEFAULTS.volume);
    const muteHost = Boolean(prefs.muteHostAudio);
    const sharedClip = Boolean(prefs.sharedClipboard);
    if (window.__picoframeNativeAudio?.initial && typeof window.__picoframeNativeAudio.initial === 'object') {
      window.__picoframeNativeAudio.initial.audio = Boolean(prefs.audio);
      window.__picoframeNativeAudio.initial.volume = persistVol;
      window.__picoframeNativeAudio.initial.muteHost = muteHost;
      window.__picoframeNativeAudio.initial.clipboard = sharedClip;
    }
    window.__picoframeNativeAudio?.save?.(Boolean(prefs.audio), persistVol, muteHost, sharedClip);
    syncNativeQuickState();
  }
  const setLabel = (id, text) => {
    const el = $(id);
    const label = el.querySelector('.btnLabel');
    if (label) label.textContent = text;
    else el.textContent = text;
  };

  function refreshBadges() {
    if (!display || !prefs) return;
    const isWin = host?.platform === 'windows';
    const target = viewerMatchTarget(host?.platform, { virtual: isWin && Boolean(display.isVirtual) });
    const curW = isWin ? (display.pixelWidth || display.width) : display.width;
    const curH = isWin ? (display.pixelHeight || display.height) : display.height;
    const mismatch = !phoneViewer && (curW !== target.width || curH !== target.height);
    $('displayMismatchDot').hidden = !mismatch;
    const mode = streamMode(prefs);
    const codecTag = prefs.codec === 'H265' ? 'HEVC' : prefs.codec === 'H264' ? 'H.264' : '';
    const fpsTag = `${mode.fps} fps`;
    setLabel('qualityButton', codecTag ? `${codecTag} · ${mode.fps}` : fpsTag);
    $('qualityButton').title = t('toolbar.streamTitle');
  }

  function restoreStageFocus(expectedEl) {
    if (panel.open || !$('connection').hidden) return;
    const active = document.activeElement;
    if (
      !active ||
      active === document.body ||
      active === document.documentElement ||
      (expectedEl && (active === expectedEl || expectedEl.contains?.(active)))
    ) {
      stage.focus({ preventScroll: true });
    }
  }

  const effectiveAudio = (p = prefs) => Boolean(p?.audio) && normalizeVolume(p?.volume, DEFAULTS.volume) > 0;

  let audioCtx = null;
  let gainNode = null;
  let compressorNode = null;
  let mediaSource = null;
  let boostTrackId = null;
  let boostActive = false;

  function teardownBoostSource() {
    if (mediaSource) {
      try { mediaSource.disconnect(); } catch {}
      mediaSource = null;
    }
    boostTrackId = null;
    boostActive = false;
    if (gainNode) {
      try { gainNode.gain.value = 0; } catch {}
    }
  }

  function syncAudioOutput({ forceMute = false, teardown = false, resumeOnly = false } = {}) {
    if (teardown) {
      teardownBoostSource();
      return;
    }
    const vol = normalizeVolume(prefs?.volume, DEFAULTS.volume);
    const enabled = !forceMute && effectiveAudio(prefs);
    if (resumeOnly && (boostActive || !enabled || vol <= 100)) return;
    if (!enabled || vol <= 100) {
      teardownBoostSource();
      video.volume = Math.min(1, vol / 100);
      video.muted = !enabled;
      return;
    }
    const tracks = video.srcObject?.getAudioTracks?.() || [];
    const liveTrack = tracks.find((tr) => tr.readyState !== 'ended') || null;
    const AudioCtx = window.AudioContext || window.webkitAudioContext;
    if (liveTrack && AudioCtx) {
      try {
        if (!audioCtx || audioCtx.state === 'closed') {
          audioCtx = new AudioCtx();
          gainNode = audioCtx.createGain();
          compressorNode = audioCtx.createDynamicsCompressor();
          compressorNode.threshold.value = -2;
          compressorNode.knee.value = 6;
          compressorNode.ratio.value = 12;
          compressorNode.attack.value = 0.003;
          compressorNode.release.value = 0.1;
          gainNode.connect(compressorNode);
          compressorNode.connect(audioCtx.destination);
        }
        if (boostTrackId !== liveTrack.id || !mediaSource) {
          if (mediaSource) {
            try { mediaSource.disconnect(); } catch {}
            mediaSource = null;
          }
          mediaSource = audioCtx.createMediaStreamSource(new MediaStream([liveTrack]));
          mediaSource.connect(gainNode);
          boostTrackId = liveTrack.id;
        }
        gainNode.gain.value = vol / 100;
        if (audioCtx.state === 'suspended') {
          audioCtx.resume().then(() => {
            if (getCurrent()?.isAutoplayBlocked?.()) return;
            syncAudioOutput();
            refreshSound();
          }).catch(() => {});
        }
        if (audioCtx.state === 'running') {
          boostActive = true;
          video.volume = 1;
          video.muted = true;
          return;
        }
      } catch {
        teardownBoostSource();
      }
    } else {
      teardownBoostSource();
    }
    boostActive = false;
    video.volume = 1;
    video.muted = false;
  }

  let audioSyncInFlight = false;
  let audioSyncInFlightTarget = null;
  let audioSyncPending = null;

  async function syncHostAudio(wantEnabled, reason, { fromSoundToggle = false } = {}) {
    const desired = Boolean(wantEnabled);
    const isSoundToggle = Boolean(fromSoundToggle || reason === 'mute' || reason === 'unmute');
    if (audioSyncInFlight) {
      if (audioSyncPending) {
        audioSyncPending = {
          wantEnabled: desired,
          reason,
          fromSoundToggle: audioSyncPending.wantEnabled === desired
            ? (audioSyncPending.fromSoundToggle || isSoundToggle)
            : isSoundToggle,
        };
      } else if (desired !== audioSyncInFlightTarget) {
        audioSyncPending = { wantEnabled: desired, reason, fromSoundToggle: isSoundToggle };
      }
      return;
    }
    audioSyncInFlight = true;
    let next = { wantEnabled: desired, reason, fromSoundToggle: isSoundToggle };
    try {
      while (next) {
        const { wantEnabled: targetEnabled, reason: targetReason, fromSoundToggle: targetFromSound } = next;
        audioSyncPending = null;
        audioSyncInFlightTarget = targetEnabled;
        const activeSession = getCurrent();
        if (!activeSession?.id) {
          next = audioSyncPending;
          continue;
        }
        const lastConfirmedAudio = Boolean(activeSession.audioStreaming);
        if (lastConfirmedAudio === targetEnabled) {
          next = audioSyncPending;
          continue;
        }
        try {
          if (targetEnabled && !activeSession.audio) {
            logAudioDiag('renegotiate', {
              enabled: true,
              volume: prefs?.volume ?? DEFAULTS.volume,
              hasSession: Boolean(activeSession.id),
              reason: targetReason,
            });
            const hasAudioTransceiver = activeSession.pc.getTransceivers?.().some(
              (tr) => tr.receiver?.track?.kind === 'audio'
            );
            if (!hasAudioTransceiver) {
              activeSession.pc.addTransceiver('audio', { direction: 'recvonly' });
            }
            await setAudioOffer(activeSession.pc);
            if (getCurrent() !== activeSession || !activeSession.id) {
              next = audioSyncPending;
              continue;
            }
            const answer = await api('/api/sessions/' + encodeURIComponent(activeSession.id) + '/audio', 'POST', {
              sdp: activeSession.pc.localDescription.sdp,
            });
            if (getCurrent() !== activeSession || !activeSession.id) {
              next = audioSyncPending;
              continue;
            }
            await activeSession.pc.setRemoteDescription({ type: 'answer', sdp: answer.sdp });
            activeSession.audio = true;
            activeSession.audioStreaming = true;
            if (getCurrent() === activeSession && effectiveAudio(prefs)) {
              if (prefs?.muteHostAudio) {
                api('/api/sessions/' + encodeURIComponent(activeSession.id) + '/stream', 'POST', {
                  muteHostAudio: true,
                }).then(() => {
                  if (getCurrent() === activeSession) activeSession.muteHostAudio = true;
                }).catch(() => {});
              }
              syncAudioOutput();
              if (video.srcObject && video.paused) video.play().catch(() => {});
              refreshSound();
            }
          } else {
            const muteHost = Boolean(prefs?.muteHostAudio);
            await api('/api/sessions/' + encodeURIComponent(activeSession.id) + '/stream', 'POST', {
              audio: targetEnabled,
              muteHostAudio: muteHost,
            });
            if (getCurrent() === activeSession) {
              activeSession.audioStreaming = targetEnabled;
              activeSession.muteHostAudio = muteHost;
            }
          }
        } catch (err) {
          logAudioDiag('sync-error', {
            enabled: targetEnabled,
            volume: prefs?.volume ?? DEFAULTS.volume,
            hasSession: Boolean(activeSession?.id),
            reason: targetReason,
            status: err?.status || 0,
          });
          if (getCurrent() === activeSession && !audioSyncPending) {
            if (targetFromSound && prefs) {
              prefs.audio = lastConfirmedAudio;
              save();
            }
            syncAudioOutput({ forceMute: !lastConfirmedAudio });
            refreshSound();
          }
        }
        next = audioSyncPending;
      }
    } finally {
      audioSyncInFlight = false;
      audioSyncInFlightTarget = null;
    }
  }

  function syncNativeQuickState(panelOverride) {
    if (!window.__picoframeNativeToolbar?.setQuickState || !prefs) return;
    const volume = normalizeVolume(prefs.volume, DEFAULTS.volume);
    const active = Boolean(prefs.audio) && volume > 0 && (!video.muted || boostActive);
    const displayedVolume = active ? volume : 0;
    const activePanel = panelOverride !== undefined
      ? String(panelOverride || '')
      : (panel.open ? String(panel.dataset.kind || '') : '');
    window.__picoframeNativeToolbar.setQuickState({
      audio: active,
      volume: displayedVolume,
      muteHost: Boolean(prefs.muteHostAudio),
      hud: Boolean(prefs.hud),
      panel: activePanel,
    });
  }

  function refreshSound() {
    if (!prefs) return;
    const volume = normalizeVolume(prefs.volume, DEFAULTS.volume);
    prefs.volume = volume;
    if (volume > 0) prefs.lastVolume = volume;
    const active = Boolean(prefs.audio) && volume > 0 && (!video.muted || boostActive);
    const displayedVolume = active ? volume : 0;
    const soundBtn = $('sound');
    soundBtn.setAttribute('aria-pressed', String(active));
    soundBtn.setAttribute('aria-label', active ? t('toolbar.mute') : t('toolbar.unmute'));
    soundBtn.title = active ? t('toolbar.mute') : t('toolbar.unmute');
    $('audioControl')?.classList.toggle('is-muted', !active);
    const slider = $('volumeSlider');
    const valueEl = $('volumeValue');
    if (slider) {
      slider.value = String(displayedVolume);
      slider.setAttribute('aria-valuetext', `${displayedVolume}%`);
    }
    if (valueEl) {
      valueEl.textContent = `${displayedVolume}%`;
      valueEl.classList.toggle('is-boosted', displayedVolume > 100);
    }
    syncNativeQuickState();
  }

  function applySliderVolume(rawValue) {
    if (!prefs) return;
    const prevVolume = effectiveAudio(prefs) ? normalizeVolume(prefs.volume, DEFAULTS.volume) : 0;
    const nextVolume = normalizeVolume(rawValue, DEFAULTS.volume);
    const activeSession = getCurrent();
    if (nextVolume === 0) {
      if (prefs.volume > 0) prefs.lastVolume = prefs.volume;
      prefs.audio = false;
      prefs.volume = 0;
    } else {
      prefs.audio = true;
      prefs.volume = nextVolume;
      prefs.lastVolume = nextVolume;
      activeSession?.clearAutoplayBlocked?.();
    }
    syncAudioOutput();
    if (nextVolume > 0 && video.srcObject && video.paused) video.play().catch(() => {});
    save();
    const wantAudio = effectiveAudio(prefs);
    refreshSound();
    if (nextVolume !== prevVolume) {
      logAudioDiag('volume', {
        enabled: wantAudio,
        volume: nextVolume,
        hasSession: Boolean(activeSession?.id),
      });
    }
    if (activeSession?.id && (activeSession.audioStreaming !== wantAudio || audioSyncInFlight)) {
      syncHostAudio(wantAudio, 'volume');
    }
  }

  $('sound').onclick = async () => {
    const activeSession = getCurrent();
    if (!prefs || !activeSession?.id) return;
    const sound = $('sound');
    const volumeNow = normalizeVolume(prefs.volume, DEFAULTS.volume);
    const active = Boolean(prefs.audio) && volumeNow > 0 && (!video.muted || boostActive);
    const enable = !active;
    if (!enable) {
      if (volumeNow > 0) prefs.lastVolume = volumeNow;
      prefs.audio = false;
      save();
      syncAudioOutput();
      refreshSound();
      logAudioDiag('mute', {
        enabled: false,
        volume: 0,
        hasSession: Boolean(activeSession.id),
      });
      restoreStageFocus(sound);
      syncHostAudio(false, 'mute', { fromSoundToggle: true });
      return;
    }
    const restored = volumeNow > 0 ? volumeNow : normalizeVolume(prefs.lastVolume, 50);
    prefs.volume = restored > 0 ? restored : 50;
    prefs.lastVolume = prefs.volume;
    prefs.audio = true;
    save();
    activeSession.clearAutoplayBlocked?.();
    syncAudioOutput();
    refreshSound();
    restoreStageFocus(sound);
    logAudioDiag('unmute', {
      enabled: true,
      volume: prefs.volume,
      hasSession: Boolean(activeSession.id),
    });
    const playing = video.play().then(() => null, (error) => error);
    await syncHostAudio(true, 'unmute', { fromSoundToggle: true });
    const playbackError = await playing;
    if (playbackError && getCurrent() === activeSession && effectiveAudio(prefs)) {
      prefs.audio = false;
      syncAudioOutput();
      save();
      refreshSound();
      logAudioDiag('sync-error', {
        enabled: true,
        volume: prefs.volume,
        hasSession: Boolean(activeSession.id),
        reason: 'playback',
        status: 0,
      });
      syncHostAudio(false, 'playback-error', { fromSoundToggle: true });
    }
  };

  const volumeSlider = $('volumeSlider');
  if (volumeSlider) {
    let pointerSliding = false;
    volumeSlider.addEventListener('pointerdown', () => {
      pointerSliding = true;
    });
    volumeSlider.addEventListener('input', () => {
      applySliderVolume(volumeSlider.value);
    });
    const finishSliderPointer = () => {
      if (!pointerSliding) return;
      pointerSliding = false;
      restoreStageFocus(volumeSlider);
      scheduleHide();
    };
    volumeSlider.addEventListener('pointerup', finishSliderPointer);
    volumeSlider.addEventListener('pointercancel', finishSliderPointer);
    volumeSlider.addEventListener('change', () => {
      scheduleHide();
    });
  }

  // Hide the toolbar fullscreen toggle in macOS standalone --app= windows; keep it on Windows.
  const isMacClient = /Mac/i.test(navigator.platform || navigator.userAgent) && !/iPhone|iPad|iPod/i.test(navigator.userAgent);
  const isMacStandalone = () =>
    isMacClient &&
    window.matchMedia('(display-mode: standalone), (display-mode: minimal-ui), (display-mode: window-controls-overlay)').matches;
  const isOsFullscreen = () =>
    !document.fullscreenElement &&
    (window.matchMedia('(display-mode: fullscreen)').matches ||
      (window.innerWidth >= screen.width - 2 && window.innerHeight >= screen.availHeight - 2));
  const syncFullscreenButton = () => {
    const active = Boolean(document.fullscreenElement);
    const hideFull = !document.fullscreenEnabled || isMacStandalone() || (!active && isOsFullscreen());
    setLabel('full', active ? t('toolbar.exitFullscreen') : t('toolbar.fullscreen'));
    $('full').dataset.fullscreen = String(active);
    $('full').hidden = hideFull;
    const prev = $('full').previousElementSibling;
    if (prev?.classList.contains('divider')) prev.hidden = hideFull;
  };
  document.addEventListener('fullscreenchange', () => {
    const active = Boolean(document.fullscreenElement);
    syncFullscreenButton();
    refreshBadges();
    if (active) navigator.keyboard?.lock?.()?.catch?.(() => {});
    else {
      navigator.keyboard?.unlock?.();
      input?.releaseAll?.();
    }
  });
  const onViewportChange = () => {
    syncFullscreenButton();
    refreshBadges();
  };
  window.addEventListener('resize', onViewportChange);
  screen?.orientation?.addEventListener?.('change', onViewportChange);
  syncFullscreenButton();
  $('full').onclick = async () => {
    if (document.fullscreenElement) await document.exitFullscreen();
    else if (!isMacStandalone() && !isOsFullscreen()) await $('viewer').requestFullscreen();
    stage.focus({ preventScroll: true });
  };

  let hasPlayedFirstFrame = false;
  let initialHideUntil = 0;
  const nativeToolbar = Boolean(window.__picoframeNativeToolbar);
  let nativeToolbarOpen = false;
  let toolbarPinned = nativeToolbar ? false : readStorage('localStorage', 'tailremote.pinBar') === '1';
  if (nativeToolbar) {
    document.body.classList.add('native-toolbar');
  }
  function syncNativeToolbar(open) {
    if (!nativeToolbar) return;
    nativeToolbarOpen = Boolean(open);
    toolbar.classList.toggle('collapsed', !nativeToolbarOpen);
    $('revealBar').classList.remove('visible');
    window.__picoframeNativeToolbar?.setVisible?.(nativeToolbarOpen);
  }
  function refreshPin() {
    if (nativeToolbar) {
      syncNativeToolbar(nativeToolbarOpen);
      return;
    }
    const btn = $('pinBarButton');
    btn.setAttribute('aria-pressed', String(toolbarPinned));
    btn.title = toolbarPinned ? t('toolbar.unpinTitle') : t('toolbar.pinTitle');
    if (toolbarPinned) {
      clearTimeout(hideTimer);
      toolbar.classList.remove('collapsed');
      $('revealBar').classList.remove('visible');
    } else {
      scheduleHide();
    }
  }
  $('pinBarButton').onclick = () => {
    if (nativeToolbar) return;
    toolbarPinned = !toolbarPinned;
    writeStorage('localStorage', 'tailremote.pinBar', toolbarPinned ? '1' : '0');
    refreshPin();
    restoreStageFocus($('pinBarButton'));
  };
  function reveal(delay = 2400) {
    if (nativeToolbar) {
      if (nativeToolbarOpen) clearTimeout(hideTimer);
      return;
    }
    toolbar.classList.remove('collapsed');
    $('revealBar').classList.remove('visible');
    scheduleHide(delay);
  }
  function collapse() {
    clearTimeout(hideTimer);
    if (nativeToolbar) {
      if (panel.open) panel.close();
      syncNativeToolbar(false);
      return;
    }
    if (!hasPlayedFirstFrame || toolbarPinned || panel.open || !$('connection').hidden) return;
    toolbar.classList.add('collapsed');
    $('revealBar').classList.add('visible');
  }
  function scheduleHide(delay = 2400) {
    clearTimeout(hideTimer);
    if (nativeToolbar) return;
    if (!hasPlayedFirstFrame || toolbarPinned || panel.open || !$('connection').hidden) return;
    const baseMs = typeof delay === 'number' ? delay : 2400;
    const waitMs = Math.max(baseMs, initialHideUntil - performance.now());
    hideTimer = setTimeout(() => {
      if (toolbarPinned || toolbar.matches(':focus-within') || panel.open) return;
      collapse();
    }, waitMs);
  }
  if (nativeToolbar) {
    window.__picoframeToggleToolbar = () => {
      panels?.openStreamPanel?.($('qualityButton'));
    };
    window.__picoframeNativeActions = {
      toggleMute: () => {
        $('sound')?.onclick?.();
      },
      setVolume: (v) => {
        applySliderVolume(v);
      },
      toggleMuteHost: () => {
        if (!prefs) return;
        prefs.muteHostAudio = !prefs.muteHostAudio;
        save();
        const box = $('muteHostAudioToggle');
        if (box) box.checked = Boolean(prefs.muteHostAudio);
        const cur = getCurrent();
        if (cur?.id) {
          cur.muteHostAudio = Boolean(prefs.muteHostAudio);
          api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
            muteHostAudio: Boolean(prefs.muteHostAudio),
          }).catch(() => {});
        }
        syncNativeQuickState();
      },
      toggleHud: () => {
        if (!prefs) return;
        prefs.hud = !prefs.hud;
        save();
        const box = $('statsHudToggle');
        if (box) box.checked = Boolean(prefs.hud);
        overlay?.refreshHud?.();
        syncNativeQuickState();
      },
      toggleDisplays: () => {
        panels?.openDisplayPanel?.($('displayButton'));
      },
      toggleStream: () => {
        panels?.openStreamPanel?.($('qualityButton'));
      },
      onWindowBecomeKey: () => {
        session?.onWindowFocus?.(false);
      },
      onWindowResignKey: () => {
        input?.releaseAll?.();
      },
      onWindowVisible: (wasOccluded) => {
        session?.onWindowFocus?.(Boolean(wasOccluded));
      },
    };
  }
  refreshPin();

  async function load() {
    const generation = beginSelection();
    panels?.closePanel();
    session.stopSession();
    display = null;
    syncCursorBaked();
    displaySwitcher?.refresh();
    prefs = null;
    session.setSuppressAutoReconnect(true);
    try {
      const status = await api('/api/status');
      if (!isSelectionCurrent(generation)) return;
      host = status;
      if (overlay.completedUpdateVersion && status.update?.current !== overlay.completedUpdateVersion) {
        overlay.clearCompletedUpdateVersion();
      }
      overlay.receiveHostUpdate(host.update);
      if (overlay.hostUpdating) return;
      if (host.sessionLocked) { overlay.showLocked(); return; }
      if (host.sameDevice) {
        overlay.showConnection(t('conn.sameDevice'), true);
        $('reconnect').hidden = true;
        return;
      }
      const routeID =
        location.pathname.split('/')[1] === 'display'
          ? decodeURIComponent(location.pathname.split('/')[2] || '')
          : null;
      const id = routeID ?? readStorage('localStorage', 'tailremote.lastDisplay');
      let next = host.displays.find((d) => d.id === id);
      const fellBackFromRoute = Boolean(routeID && !next);
      next ??= host.displays.find((d) => d.primary) || host.displays[0];
      if (!host.screenRecording && host.platform === 'macos')
        throw new Error(t('conn.needScreenPerm'));
      if (!next) {
        overlay.showConnection(t('conn.noDisplay'), true);
        $('addVirtualButton').hidden = host.virtualDisplays === false;
        return;
      }
      if (fellBackFromRoute) {
        history.replaceState(null, '', '/display/' + encodeURIComponent(next.id));
      }
      await selectDisplay(next, false, generation);
    } catch (error) {
      if (!isSelectionCurrent(generation)) return;
      if (error.status === 401 || error.authRequired) {
        overlay.showAuth();
        return;
      }
      const isPrereq = error.message === t('conn.needScreenPerm') || error.message === t('conn.displayGone');
      if (isPrereq) overlay.showConnection(error.message, true);
      else overlay.showConnection(t('conn.failed'), true, { context: 'Web Viewer status', error: error.detail || error.message || String(error) });
    }
  }

  async function selectDisplay(next, push, generation = beginSelection(), matchViewer = true) {
    if (!isSelectionCurrent(generation)) return;
    if (next.isVirtual && matchViewer && !phoneViewer) {
      const isWin = host.platform === 'windows';
      const target = viewerMatchTarget(host.platform, { virtual: true });
      const curW = isWin ? (next.pixelWidth || next.width) : next.width;
      const curH = isWin ? (next.pixelHeight || next.height) : next.height;
      const curHiDPI = !isWin && (next.pixelWidth || next.width) > next.width;
      if (curW !== target.width || curH !== target.height || curHiDPI !== target.hiDPI) {
        try {
          next = await api('/api/displays/' + encodeURIComponent(next.id) + '/mode', 'POST', target);
        } catch {
          // Keep current virtual mode if the host cannot apply this geometry.
        }
      }
    }
    if (!isSelectionCurrent(generation)) return;
    const prevSession = getCurrent();
    const prevCodec = prefs?.codec;
    const prevHdrActive = Boolean(prefs?.hdr && display?.hdr);
    display = next;
    syncCursorBaked();
    let saved = {};
    try {
      const parsed = JSON.parse(readStorage('localStorage', prefKey()) || '{}');
      if (parsed && typeof parsed === 'object') saved = parsed;
    } catch {}
    prefs = Object.fromEntries(Object.entries(DEFAULTS).map(([key, value]) => [key, saved[key] ?? value]));
    prefs.sharedClipboard = saved.sharedClipboard !== undefined ? Boolean(saved.sharedClipboard) : true;
    const nativeAudio = !nativeAudioBootstrapApplied ? window.__picoframeNativeAudio?.initial : null;
    if (nativeAudio && typeof nativeAudio === 'object') {
      if (typeof nativeAudio.audio === 'boolean') prefs.audio = nativeAudio.audio;
      if (nativeAudio.volume !== undefined) prefs.volume = nativeAudio.volume;
      if (typeof nativeAudio.muteHost === 'boolean') prefs.muteHostAudio = nativeAudio.muteHost;
      if (typeof nativeAudio.clipboard === 'boolean') prefs.sharedClipboard = nativeAudio.clipboard;
    }
    nativeAudioBootstrapApplied = true;
    prefs.audio = Boolean(prefs.audio);
    prefs.muteHostAudio = Boolean(prefs.muteHostAudio);
    prefs.sharedClipboard = Boolean(prefs.sharedClipboard);
    prefs.volume = normalizeVolume(prefs.volume, DEFAULTS.volume);
    prefs.lastVolume = normalizeVolume(saved.lastVolume ?? (prefs.volume > 0 ? prefs.volume : 50), 50);
    if (prefs.lastVolume <= 0) prefs.lastVolume = 50;
    if (saved.dataSaver === undefined) {
      const oldBitrate = String(saved.maxBitrate ?? '');
      prefs.dataSaver = oldBitrate === '1' || oldBitrate === '6' || (typeof saved.fps === 'number' && saved.fps <= 30);
    } else {
      prefs.dataSaver = Boolean(prefs.dataSaver);
    }
    prefs.codec = debugCodec !== 'auto'
      ? debugCodec
      : (saved.codec === 'H264' || saved.codec === 'H265' ? saved.codec : 'auto');
    prefs.fpsMode = [30, 60, 90, 120].includes(Number(saved.fpsMode)) ? Number(saved.fpsMode) : 'auto';
    const savedMbps = Number(saved.maxBitrateMbps);
    prefs.maxBitrateMbps = Number.isFinite(savedMbps) && savedMbps >= 2 && savedMbps <= 50 ? Math.round(savedMbps) : 0;
    prefs.cursorMode = saved.cursorMode === 'baked' ? 'baked' : 'synced';
    prefs.hdr = Boolean(prefs.hdr);
    prefs.fps = streamMode(prefs).fps;
    const hostCodecs = Array.isArray(host.codecs) ? host.codecs.map((c) => String(c).toUpperCase()) : [];
    const hasHevc = hostCodecs.includes('H265') || hostCodecs.includes('HEVC');
    const hasH264 = hostCodecs.includes('H264');
    if (prefs.codec === 'H265' && !hasHevc) prefs.codec = 'auto';
    if (prefs.codec === 'H264' && !hasH264) prefs.codec = 'auto';
    syncCursorBaked();
    save();
    writeStorage('localStorage', 'tailremote.lastDisplay', display.id);
    const path = '/display/' + encodeURIComponent(display.id) + location.search;
    if (push) history.pushState(null, '', path);
    else if (location.pathname !== path) history.replaceState(null, '', path);
    document.title =
      host.displays.length > 1
        ? host.name + ' · ' + display.name + ' · TailRemote'
        : host.name + ' · TailRemote';
    if (!touchViewer) zoom.setViewMode(prefs.view);
    setLabel('displayButton', display.name);
    $('displayButton').title = t('toolbar.displayTitle');
    displaySwitcher?.refresh();
    refreshBadges();
    refreshTouchMode();
    syncAudioOutput();
    refreshSound();
    transfer?.setClipboardEnabled?.(prefs.sharedClipboard);
    overlay.resetWeakNetworkDetector();
    overlay.refreshHud();
    if (
      prevSession?.id &&
      getCurrent() === prevSession &&
      prevSession.pc?.connectionState === 'connected' &&
      !overlay.hostUpdating &&
      prevCodec === prefs.codec &&
      prevHdrActive === Boolean(prefs.hdr && display.hdr) &&
      sameOfferMaxSize(prevSession.offerMaxSize, resolveOfferMaxSize(touchViewer, display, Boolean(prefs.dataSaver)))
    ) {
      try {
        while (prevSession.switching) {
          await prevSession.switching;
          if (!isSelectionCurrent(generation) || getCurrent() !== prevSession) return;
        }
        const mode = streamMode(prefs);
        const switchReq = api('/api/sessions/' + encodeURIComponent(prevSession.id) + '/display', 'POST', {
          displayId: display.id,
          fps: mode.fps,
          maxBitrateMbps: mode.maxBitrateMbps,
          updateBitrate: true,
          showCursor: touchViewer ? prefs.touch === 'touch' : prefs.cursorMode === 'baked',
        });
        prevSession.switching = switchReq.catch(() => {});
        try {
          await switchReq;
        } finally {
          if (prevSession.switching) prevSession.switching = null;
        }
        if (!isSelectionCurrent(generation) || getCurrent() !== prevSession) return;
        session.claimTab(display.id);
        prevSession.applyAudio?.();
        syncAudioOutput();
        const want = effectiveAudio(prefs);
        if (prevSession.audioStreaming !== want || audioSyncInFlight) {
          syncHostAudio(want, 'display-switch');
        } else if (Boolean(prevSession.muteHostAudio) !== Boolean(prefs.muteHostAudio)) {
          const nextMuteHost = Boolean(prefs.muteHostAudio);
          api('/api/sessions/' + encodeURIComponent(prevSession.id) + '/stream', 'POST', {
            muteHostAudio: nextMuteHost,
          }).then(() => {
            if (getCurrent() === prevSession) prevSession.muteHostAudio = nextMuteHost;
          }).catch(() => {});
        }
        if (Boolean(prevSession.clipboardSync) !== Boolean(prefs.sharedClipboard)) {
          const nextClip = Boolean(prefs.sharedClipboard);
          api('/api/sessions/' + encodeURIComponent(prevSession.id) + '/stream', 'POST', {
            clipboardSync: nextClip,
          }).then(() => {
            if (getCurrent() === prevSession) prevSession.clipboardSync = nextClip;
          }).catch(() => {});
        }
        prevSession.sendRaw?.('request-keyframe');
        return;
      } catch {
        if (!isSelectionCurrent(generation)) return;
      }
    }
    session.stopSession();
    await session.connect();
  }

  function createDisplayConfigHandler(activeSession) {
    return async () => {
      if (getCurrent() !== activeSession) return;
      const gen = selectionGeneration;
      try {
        const status = await api('/api/status');
        if (getCurrent() !== activeSession || !isSelectionCurrent(gen)) return;
        host = status;
        const next = display ? status.displays.find((d) => d.id === display.id) : null;
        if (next) {
          await selectDisplay(next, false, beginSelection(), false);
        } else {
          const fallback = status.displays.find((d) => d.primary) || status.displays[0];
          if (fallback) {
            history.replaceState(null, '', '/display/' + encodeURIComponent(fallback.id));
            await selectDisplay(fallback, false, beginSelection(), false);
          } else {
            panels?.closePanel();
            session.stopSession();
            display = null;
            syncCursorBaked();
            displaySwitcher?.refresh();
            prefs = null;
            session.setSuppressAutoReconnect(true);
            overlay.showConnection(t('conn.noDisplay'), true);
            $('addVirtualButton').hidden = status.virtualDisplays === false;
          }
        }
      } catch (err) {
        if (getCurrent() === activeSession && isSelectionCurrent(gen)) {
          overlay.showConnection(t('conn.failed'), true, { context: 'Display refresh', error: err.detail || err.message || String(err) });
        }
      }
    };
  }

  session = initSession({
    getOfferFps: () => Math.min(hostRefreshTier(), viewerHzPending ? 120 : viewerHz),
    touchViewer,
    getHost,
    getDisplay,
    getPrefs,
    refreshSound,
    onAudioOutputSync: syncAudioOutput,
    scheduleHide,
    onFirstFrame: () => {
      if (!hasPlayedFirstFrame) {
        hasPlayedFirstFrame = true;
        initialHideUntil = performance.now() + 2800;
        reveal(2800);
      } else {
        scheduleHide();
      }
    },
    onDisplayChange: createDisplayConfigHandler,
    onSessionReady: () => {
      applyViewerFps();
      const cur = getCurrent();
      if (cur && cur.id && prefs) {
        const wantAudio = effectiveAudio(prefs);
        if (cur.audioStreaming !== wantAudio) {
          syncHostAudio(wantAudio, 'session-ready');
        } else if (prefs.muteHostAudio && !cur.muteHostAudio) {
          api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
            muteHostAudio: true,
          }).then(() => {
            if (getCurrent() === cur) cur.muteHostAudio = true;
          }).catch(() => {});
        }
        syncAudioOutput();
        refreshSound();
      }
    },
    getInput: () => input,
    getTransfer: () => transfer,
    getOverlay: () => overlay,
  });
  overlay = initOverlay({
    getHost,
    getPrefs,
    getPanels: () => panels,
    getTransfer: () => transfer,
    session,
    reveal,
    load,
  });

  $('revealBar').onclick = (e) => {
    reveal();
    if (e?.detail > 0) restoreStageFocus($('revealBar'));
  };
  $('switchDirection').onclick = () => session.connect(true);
  $('keepDirection').onclick = () => overlay.showConnection(t('conn.kept'), true);
  $('reconnect').onclick = load;
  $('dataSaverButton').onclick = () => {
    if (overlay.hostUpdating || !display || !prefs) return;
    session.resetStartupRecovery();
    prefs.dataSaver = true;
    prefs.fps = streamMode(prefs).fps;
    save();
    refreshBadges();
    session.connect();
  };
  $('fallbackH264Button').onclick = () => {
    if (overlay.hostUpdating || !display || !prefs) return;
    session.resetStartupRecovery();
    session.resetHevcAutoFallback();
    prefs.codec = 'H264';
    save();
    refreshBadges();
    session.connect();
  };
  $('addVirtualButton').onclick = async () => {
    const button = $('addVirtualButton');
    button.disabled = true;
    const generation = beginSelection();
    try {
      const created = await api('/api/displays', 'POST', viewerMatchTarget(host?.platform, { virtual: true }));
      await selectDisplay(created, true, generation);
    } catch (error) {
      if (!isSelectionCurrent(generation)) return;
      if (error.code === 'vdd-not-installed') overlay.showConnection(error.message, true);
      else overlay.showConnection(t('conn.failed'), true, { context: 'Add virtual display', error: error.detail || error.message || String(error) });
      button.hidden = false;
    } finally {
      button.disabled = false;
    }
  };
  toolbar.onpointerenter = () => clearTimeout(hideTimer);
  toolbar.onpointerleave = () => scheduleHide();
  toolbar.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && !panel.open) {
      e.preventDefault();
      stage.focus({ preventScroll: true });
      collapse();
    }
  });
  stage.addEventListener('pointerdown', () => {
    if (prefs && effectiveAudio(prefs) && normalizeVolume(prefs.volume, DEFAULTS.volume) > 100) {
      syncAudioOutput();
    }
    if (!toolbar.classList.contains('collapsed') && !panel.open) collapse();
  });

  const zoom = touchViewer ? createZoom(stage, video) : createDesktopView(stage, video, $('desktopExtent'), () => (
    display && display.width > 0 ? display.pixelWidth / display.width : 1
  ));
  transfer = installTransfer({
    stage,
    zoom,
    getCurrent,
    getDisplay,
    getHostName: () => host?.name || 'host',
    restoreStageFocus,
    isClipboardEnabled: () => Boolean(prefs?.sharedClipboard ?? DEFAULTS.sharedClipboard),
  });
  input = installInput({
    zoom,
    touchViewer,
    stage,
    touchCursor: $('touchCursor'),
    softKeyboard: $('softKeyboard'),
    mode: () => (prefs?.touch === 'direct' ? 'direct' : 'mouse'),
    getHost,
    getSwapCtrlCmd,
    send: (data) => getCurrent()?.sendInput(data) ?? false,
    cancelPending: () => getCurrent()?.sendInput.cancelPending?.(),
    onBeforePaste: transfer.syncClipboardBeforePaste,
    onRemoteClipboardAction: transfer.noteRemoteClipboardAction,
  });
  panels = installPanels({
    panel,
    toolbar,
    zoom,
    touchViewer,
    input,
    getHost,
    setHost: (next) => {
      host = next;
      displaySwitcher?.refresh();
    },
    getDisplay,
    setDisplay,
    getPrefs,
    getSwapCtrlCmd,
    setSwapCtrlCmd,
    getCurrent,
    save,
    streamMode,
    syncCursorBaked,
    selectDisplay,
    beginSelection,
    getSelectionGeneration,
    isSelectionCurrent,
    connect: session.connect,
    load,
    refreshBadges,
    refreshHud: overlay.refreshHud,
    subscribeRtcStats: overlay.subscribeRtcStats,
    getLatestRtcStats: overlay.getLatestRtcStats,
    scheduleHide,
    clearHideTimer: () => clearTimeout(hideTimer),
    onHostUpdate: overlay.receiveHostUpdate,
    showToast: (msg, ms) => transfer.showToast(msg, ms),
    restoreStageFocus,
    onPanelChange: (kind) => syncNativeQuickState(kind),
    onClipboardToggle: (enabled) => transfer?.setClipboardEnabled?.(enabled),
  });
  displaySwitcher = installDisplaySwitcher({
    toolbar,
    container: $('displaySwitcher'),
    items: $('displaySwitcherItems'),
    moreButton: $('displayMoreButton'),
    getHost,
    getDisplay,
    phoneViewer,
    onSelectDisplay: (nextDisplay) => selectDisplay(nextDisplay, true),
    onOpenPanel: (trigger) => panels.openDisplayPanel(trigger),
    onClosePanel: () => panels.closePanel(),
    restoreStageFocus,
    getMoreLabel: () => t('toolbar.displayTitle'),
  });
  const { refreshTouchMode } = installMobileUI({
    touchViewer,
    zoom,
    input,
    getHost,
    getPrefs,
    save,
    closePanel: panels.closePanel,
    restoreStageFocus,
  });

  window.addEventListener('popstate', load);
  window.addEventListener('pagehide', () => {
    beginSelection();
    session.retireOnPageHide();
  });
  window.addEventListener('pageshow', (event) => {
    if (event.persisted) load();
  });
  onLanguageChange(() => {
    if (display) {
      setLabel('displayButton', display.name);
      $('displayButton').title = t('toolbar.displayTitle');
    }
    displaySwitcher?.refresh();
    refreshBadges();
    if (prefs) refreshSound();
    refreshPin();
    const activeFS = Boolean(document.fullscreenElement);
    setLabel('full', activeFS ? t('toolbar.exitFullscreen') : t('toolbar.fullscreen'));
    if (panel.open) panels.closePanel();
  });
  load();
}
