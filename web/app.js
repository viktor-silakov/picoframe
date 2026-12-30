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
  lockOnDisconnect: false,
  bgPowerSave: true,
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
  let swapCtrlCmd = readStorage('localStorage', 'picoframe.swapCtrlCmd') === '1';
  const getSwapCtrlCmd = () => swapCtrlCmd;
  const setSwapCtrlCmd = (enabled) => {
    swapCtrlCmd = Boolean(enabled);
    writeStorage('localStorage', 'picoframe.swapCtrlCmd', swapCtrlCmd ? '1' : '0');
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
    cur.appliedBgFps = mode.fps;
    api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
      fps: mode.fps,
      updateBitrate: true,
      maxBitrateMbps: mode.maxBitrateMbps,
    }).catch(() => {
      if (getCurrent() === cur && cur.appliedBgFps === mode.fps) cur.appliedBgFps = undefined;
    });
  }

  let viewOnly = false;
  const getViewOnly = () => viewOnly;
  const setViewOnly = (next) => {
    const val = Boolean(next);
    if (viewOnly === val) return;
    if (val) input?.releaseAll?.();
    viewOnly = val;
    stage.classList.toggle('view-only', viewOnly);
    const badge = $('viewOnlyBadge');
    if (badge) badge.hidden = !viewOnly;
    const toggle = $('viewOnlyToggle');
    if (toggle) toggle.checked = viewOnly;
  };
  $('viewOnlyBadge')?.addEventListener('click', () => {
    setViewOnly(false);
    restoreStageFocus($('viewOnlyBadge'));
  });

  // Intentionally per-session only: never persist across reloads so a fresh launch never blacks out a remote Mac.
  let curtainEnabled = false;
  let curtainRequestSeq = 0;
  let curtainPollTimer = null;
  let curtainPollInFlight = false;
  // Only the look is remembered. Whether the curtain is on never is.
  let curtainGlass = readStorage('localStorage', 'picoframe.curtainGlass') === '1';
  const syncCurtainUi = () => {
    const badge = $('curtainBadge');
    if (badge) badge.hidden = !curtainEnabled;
    const button = $('curtainButton');
    if (button) {
      const label = curtainEnabled ? t('toolbar.curtainOff') : t('toolbar.curtainOn');
      button.hidden = host?.platform !== 'macos';
      button.setAttribute('aria-pressed', String(curtainEnabled));
      button.setAttribute('aria-label', label);
      button.title = label;
    }
    syncNativeQuickState();
    const toggle = $('privacyCurtainToggle');
    if (toggle) toggle.checked = curtainEnabled;
  };
  const stopCurtainPoll = () => {
    if (curtainPollTimer !== null) {
      clearInterval(curtainPollTimer);
      curtainPollTimer = null;
    }
  };
  const pollCurtainStatus = async () => {
    if (curtainPollInFlight || !curtainEnabled) return;
    const cur = getCurrent();
    if (!cur?.id || cur.pc?.connectionState !== 'connected' || !cur.curtain) return;
    curtainPollInFlight = true;
    try {
      const rec = await api('/api/sessions/' + encodeURIComponent(cur.id) + '/stats');
      if (getCurrent() === cur && curtainEnabled && cur.curtain && rec?.hostCurtainActive === false) {
        cur.curtain = false;
        void setCurtain(false, { syncHost: false });
        transfer?.showToast?.('Privacy curtain exited on host', 3000);
      }
    } catch {
      // Ignore transient poll errors.
    } finally {
      curtainPollInFlight = false;
    }
  };
  const startCurtainPoll = () => {
    if (curtainPollTimer !== null) return;
    curtainPollTimer = setInterval(() => {
      void pollCurtainStatus();
    }, 3000);
  };
  const getCurtain = () => curtainEnabled;
  const setCurtain = async (enabled, { syncHost = true } = {}) => {
    const prev = curtainEnabled;
    const next = Boolean(enabled);
    const reqSeq = ++curtainRequestSeq;
    curtainEnabled = next;
    syncCurtainUi();
    if (!next) stopCurtainPoll();
    const cur = getCurrent();
    if (!syncHost || !cur?.id) return;
    try {
      await api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', { curtain: next, curtainGlass });
      if (reqSeq !== curtainRequestSeq || getCurrent() !== cur) return;
      cur.curtain = next;
      if (curtainEnabled && next) startCurtainPoll();
      transfer?.showToast?.(
        next ? 'Privacy curtain enabled (Ctrl+Opt+Esc on host to exit)' : 'Privacy curtain disabled',
        next ? 4000 : 2200,
      );
    } catch (err) {
      if (reqSeq === curtainRequestSeq && getCurrent() === cur) {
        curtainEnabled = prev;
        syncCurtainUi();
        if (curtainEnabled && cur.curtain) startCurtainPoll();
      }
      transfer?.showToast?.(err?.detail || err?.message || 'Failed to update privacy curtain', 3000);
    }
  };
  const toggleCurtain = () => {
    if (getCurrent()?.id && host?.platform === 'macos') void setCurtain(!curtainEnabled);
    else syncCurtainUi();
  };
  const getCurtainGlass = () => curtainGlass;
  const setCurtainGlass = async (glass) => {
    curtainGlass = Boolean(glass);
    writeStorage('localStorage', 'picoframe.curtainGlass', curtainGlass ? '1' : '0');
    const cur = getCurrent();
    if (!cur?.id || !curtainEnabled) return;
    try {
      await api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', { curtainGlass });
    } catch (err) {
      transfer?.showToast?.(err?.detail || err?.message || 'Failed to update privacy curtain', 3000);
    }
  };
  $('curtainButton').onclick = () => {
    toggleCurtain();
    restoreStageFocus($('curtainButton'));
  };
  const curtainBadge = $('curtainBadge');
  if (curtainBadge) {
    curtainBadge.onclick = () => {
      if (curtainEnabled) void setCurtain(false);
      restoreStageFocus(curtainBadge);
    };
  }

  function timestampSuffix(d = new Date()) {
    const p = (n) => String(n).padStart(2, '0');
    return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
  }

  // The native viewer writes the file itself and reports the real result.
  if (window.__picoframeNativeDownloads) {
    window.__picoframeNativeDownloads.onDone = (ok, name) =>
      transfer?.showToast?.(ok ? `Saved to Downloads: ${name}` : 'Could not save the file', 3000);
  }

  function saveBlob(blob, filename, doneText, oldViewerText) {
    // Older native viewers cannot save files.
    const native = window.__picoframeNativeDownloads;
    if (!native) transfer?.showToast?.(window.__picoframeNativeClipboard ? oldViewerText : doneText, 2200);
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = filename;
    document.body.append(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 10000);
  }

  async function takeScreenshot() {
    if (!video || !(video.videoWidth > 0) || !(video.videoHeight > 0)) {
      transfer?.showToast?.('Video not ready', 2000);
      return;
    }
    const canvas = document.createElement('canvas');
    canvas.width = video.videoWidth;
    canvas.height = video.videoHeight;
    const ctx = canvas.getContext('2d');
    if (!ctx) {
      transfer?.showToast?.('Screenshot failed', 2200);
      return;
    }
    ctx.drawImage(video, 0, 0, canvas.width, canvas.height);
    const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/png'));
    if (!blob) {
      transfer?.showToast?.('Screenshot failed', 2200);
      return;
    }
    try {
      const nativeClip = window.__picoframeNativeClipboard;
      if (typeof nativeClip?.writeImage === 'function' && nativeClip.available !== false) {
        const dataUrl = canvas.toDataURL('image/png');
        const comma = dataUrl.indexOf(',');
        if (comma >= 0) nativeClip.writeImage(dataUrl.slice(comma + 1));
      } else if (navigator.clipboard?.write && typeof ClipboardItem === 'function') {
        await navigator.clipboard.write([new ClipboardItem({ 'image/png': blob })]);
      }
    } catch {}
    saveBlob(blob, `picoframe-${timestampSuffix()}.png`, 'Screenshot saved',
      // The native clipboard takes PNGs up to 4 MiB.
      blob.size > 4 * 1024 * 1024 ? 'Update PicoFrame on this Mac to save files' : 'Screenshot copied to the clipboard');
  }

  let recorder = null;
  let recordingChunks = [];
  let recordingStartedAt = 0;
  let recordingTimer = null;
  let recordingExt = 'webm';
  let recordingMime = '';
  let recordingTrackCleanup = null;

  function formatRecDuration(ms) {
    const total = Math.max(0, Math.floor(ms / 1000));
    const mm = String(Math.floor(total / 60)).padStart(2, '0');
    const ss = String(total % 60).padStart(2, '0');
    return `${mm}:${ss}`;
  }

  function getRecordingState() {
    const active = Boolean(recorder && recorder.state !== 'inactive');
    return {
      active,
      label: active ? `Stop (${formatRecDuration(Date.now() - recordingStartedAt)})` : 'Record',
    };
  }

  function syncRecordingUi() {
    const { active, label } = getRecordingState();
    const badge = $('recBadge');
    const badgeText = $('recBadgeText');
    if (badge) badge.hidden = !active;
    if (badgeText && active) badgeText.textContent = label;
    const btn = $('recordBtn');
    if (btn) {
      btn.textContent = label;
      btn.classList.toggle('is-recording', active);
    }
  }

  function stopRecording() {
    if (!recorder || recorder.state === 'inactive') return;
    try {
      recorder.stop();
    } catch {}
  }

  function toggleRecording() {
    if (recorder && recorder.state !== 'inactive') {
      stopRecording();
      return;
    }
    if (typeof MediaRecorder === 'undefined') {
      transfer?.showToast?.('MediaRecorder is not supported in this browser', 3000);
      return;
    }
    const stream = video?.srcObject;
    if (!stream || !(stream.getTracks?.().length > 0)) {
      transfer?.showToast?.('Video stream is not active', 2200);
      return;
    }
    const candidates = [
      'video/mp4',
      'video/webm;codecs=vp9,opus',
      'video/webm;codecs=h264,opus',
      'video/webm',
    ];
    let chosenMime = '';
    if (typeof MediaRecorder.isTypeSupported === 'function') {
      chosenMime = candidates.find((m) => MediaRecorder.isTypeSupported(m)) || '';
    }
    let nextRec;
    try {
      nextRec = chosenMime ? new MediaRecorder(stream, { mimeType: chosenMime }) : new MediaRecorder(stream);
    } catch {
      try {
        nextRec = new MediaRecorder(stream);
      } catch {
        transfer?.showToast?.('Recording is not supported for this stream', 3000);
        return;
      }
    }
    recordingChunks = [];
    recordingMime = nextRec.mimeType || chosenMime || 'video/webm';
    recordingExt = recordingMime.includes('mp4') ? 'mp4' : 'webm';
    recordingStartedAt = Date.now();
    recorder = nextRec;

    const onStreamEnded = () => stopRecording();
    const tracks = stream.getVideoTracks?.() || [];
    for (const tr of tracks) tr.addEventListener('ended', onStreamEnded, { once: true });
    const activeSession = getCurrent();
    const onConnState = () => {
      const st = activeSession?.pc?.connectionState;
      if (st === 'closed' || st === 'failed' || st === 'disconnected') stopRecording();
    };
    activeSession?.pc?.addEventListener?.('connectionstatechange', onConnState);
    recordingTrackCleanup = () => {
      for (const tr of tracks) tr.removeEventListener('ended', onStreamEnded);
      activeSession?.pc?.removeEventListener?.('connectionstatechange', onConnState);
    };

    nextRec.ondataavailable = (e) => {
      if (e.data && e.data.size > 0) recordingChunks.push(e.data);
    };
    nextRec.onerror = () => stopRecording();
    nextRec.onstop = () => {
      clearInterval(recordingTimer);
      recordingTimer = null;
      recordingTrackCleanup?.();
      recordingTrackCleanup = null;
      const savedChunks = recordingChunks;
      const savedMime = recordingMime;
      const savedExt = recordingExt;
      recordingChunks = [];
      recorder = null;
      syncRecordingUi();
      if (savedChunks.length > 0) {
        const blob = new Blob(savedChunks, { type: savedMime });
        if (blob.size > 0) {
          saveBlob(blob, `picoframe-${timestampSuffix()}.${savedExt}`, 'Recording saved', 'Update PicoFrame on this Mac to save files');
        }
      }
    };

    try {
      nextRec.start(1000);
    } catch {
      recordingTrackCleanup?.();
      recordingTrackCleanup = null;
      recorder = null;
      syncRecordingUi();
      transfer?.showToast?.('Could not start recording', 2600);
      return;
    }
    syncRecordingUi();
    recordingTimer = setInterval(syncRecordingUi, 1000);
  }

  $('recBadge')?.addEventListener('click', () => {
    stopRecording();
    restoreStageFocus($('recBadge'));
  });
  video?.addEventListener('emptied', () => {
    if (recorder && recorder.state !== 'inactive') stopRecording();
  });

  let windowFocused = typeof document.hasFocus === 'function' ? document.hasFocus() : true;
  let windowOccluded = Boolean(document.hidden);
  let bgPowerSaveTimer = null;
  let decodeFpsCap = null;

  function clearBgPowerSaveTimer() {
    if (bgPowerSaveTimer !== null) {
      clearTimeout(bgPowerSaveTimer);
      bgPowerSaveTimer = null;
    }
  }

  function sendBgFps(cur, desiredFps) {
    if (!cur?.id || cur.pc?.connectionState === 'closed' || cur.pc?.connectionState === 'failed') return;
    if (cur.appliedBgFps === desiredFps) return;
    cur.appliedBgFps = desiredFps;
    api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
      fps: desiredFps,
    }).catch(() => {
      if (getCurrent() === cur && cur.appliedBgFps === desiredFps) {
        cur.appliedBgFps = undefined;
      }
    });
  }

  function evaluateBgPowerSave(immediate = false) {
    clearBgPowerSaveTimer();
    const cur = getCurrent();
    if (!prefs || !cur?.id || cur.pc?.connectionState === 'closed' || cur.pc?.connectionState === 'failed') return;
    const baseFps = streamMode(prefs).fps;
    const autoFps = prefs.fpsMode === 'auto' && !prefs.dataSaver;
    const fullFps = autoFps && Number.isFinite(decodeFpsCap) ? Math.min(baseFps, decodeFpsCap) : baseFps;
    let desiredFps;
    let delayMs = 0;
    if (!prefs.bgPowerSave || (windowFocused && !windowOccluded)) {
      desiredFps = fullFps;
      delayMs = 0;
    } else if (windowOccluded) {
      desiredFps = 5;
      delayMs = immediate ? 0 : 1500;
    } else {
      desiredFps = Math.min(30, fullFps);
      delayMs = immediate ? 0 : 2000;
    }
    if (cur.appliedBgFps === desiredFps) return;
    if (delayMs <= 0) {
      sendBgFps(cur, desiredFps);
      return;
    }
    bgPowerSaveTimer = setTimeout(() => {
      bgPowerSaveTimer = null;
      if (getCurrent() === cur) sendBgFps(cur, desiredFps);
    }, delayMs);
  }

  window.addEventListener('focus', () => {
    windowFocused = true;
    evaluateBgPowerSave();
  });
  window.addEventListener('blur', () => {
    windowFocused = false;
    evaluateBgPowerSave();
  });
  document.addEventListener('visibilitychange', () => {
    windowOccluded = Boolean(document.hidden);
    evaluateBgPowerSave();
  });
  window.__picoframeNativeUI = Object.assign(window.__picoframeNativeUI || {}, {
    onWindowFocusChange(focused) {
      windowFocused = Boolean(focused);
      evaluateBgPowerSave();
    },
    onWindowVisibility(visible) {
      windowOccluded = !visible;
      evaluateBgPowerSave();
    },
  });

  let autoFitEnabled = false;
  let autoFitBusy = false;
  let autoFitDisplayId = null;
  let autoFitBoundId = null;
  let autoFitObserver = null;
  let autoFitTimer = null;
  let autoFitLastTarget = null;

  function computeAutoFitTarget() {
    const rect = stage.getBoundingClientRect();
    const width = Math.max(640, Math.min(4096, Math.round(rect.width) & ~1));
    const height = Math.max(600, Math.min(4096, Math.round(rect.height) & ~1));
    const hiDPI = (window.devicePixelRatio || 1) >= 1.5;
    return {
      rawWidth: rect.width,
      rawHeight: rect.height,
      width,
      height,
      hiDPI,
      refreshRate: viewerHz,
    };
  }

  function disconnectAutoFitObserver() {
    if (autoFitTimer !== null) {
      clearTimeout(autoFitTimer);
      autoFitTimer = null;
    }
    if (autoFitObserver) {
      autoFitObserver.disconnect();
      autoFitObserver = null;
    }
  }

  function syncAutoFitToggleUi() {
    const box = $('autoFitVirtualToggle');
    if (box) {
      box.checked = autoFitEnabled;
      box.disabled = autoFitBusy;
    }
  }

  async function applyAutoFitMode(targetId, target) {
    const updated = await api('/api/displays/' + encodeURIComponent(targetId) + '/mode', 'POST', {
      width: target.width,
      height: target.height,
      hiDPI: target.hiDPI,
      refreshRate: target.refreshRate,
    });
    autoFitLastTarget = { width: target.width, height: target.height, hiDPI: target.hiDPI };
    if (host?.displays) {
      host = {
        ...host,
        displays: host.displays.map((d) => (d.id === updated.id ? updated : d)),
      };
    }
    if (display?.id === updated.id) {
      setDisplay(updated);
      refreshBadges();
      if (!touchViewer && prefs) zoom.setViewMode(prefs.view);
    }
    return updated;
  }

  function installAutoFitObserver() {
    disconnectAutoFitObserver();
    if (typeof ResizeObserver !== 'function') return;
    autoFitObserver = new ResizeObserver(() => {
      if (!autoFitEnabled || !autoFitBoundId) return;
      if (autoFitTimer !== null) clearTimeout(autoFitTimer);
      autoFitTimer = setTimeout(async () => {
        autoFitTimer = null;
        if (!autoFitEnabled || !autoFitBoundId || autoFitBusy || document.hidden) return;
        const target = computeAutoFitTarget();
        if (target.rawWidth <= 0 || target.rawHeight <= 0) return;
        if (
          autoFitLastTarget &&
          Math.abs(target.width - autoFitLastTarget.width) < 16 &&
          Math.abs(target.height - autoFitLastTarget.height) < 16 &&
          target.hiDPI === autoFitLastTarget.hiDPI
        ) {
          return;
        }
        const curDisp = getDisplay();
        if (!curDisp || curDisp.id !== autoFitBoundId) return;
        const curHiDPI = (curDisp.pixelWidth || curDisp.width) > curDisp.width;
        if (curDisp.width === target.width && curDisp.height === target.height && curHiDPI === target.hiDPI) {
          autoFitLastTarget = { width: target.width, height: target.height, hiDPI: target.hiDPI };
          return;
        }
        try {
          await applyAutoFitMode(autoFitBoundId, target);
        } catch {}
      }, 600);
    });
    autoFitObserver.observe(stage);
  }

  async function enableAutoFit() {
    if (autoFitBusy) return;
    autoFitBusy = true;
    syncAutoFitToggleUi();
    try {
      const target = computeAutoFitTarget();
      let virtualDisp = display?.isVirtual
        ? display
        : (host?.displays || []).find((d) => d.isVirtual) || null;
      let createdNew = false;
      if (!virtualDisp) {
        const created = await api('/api/displays', 'POST', {
          virtual: true,
          width: target.width,
          height: target.height,
          hiDPI: target.hiDPI,
          refreshRate: target.refreshRate,
        });
        autoFitDisplayId = created.id;
        autoFitBoundId = created.id;
        autoFitEnabled = true;
        createdNew = true;
        if (host?.displays && !host.displays.some((d) => d.id === created.id)) {
          host = { ...host, displays: [...host.displays, created] };
        }
        autoFitLastTarget = {
          width: created.width || target.width,
          height: created.height || target.height,
          hiDPI: target.hiDPI,
        };
        await selectDisplay(created, true, beginSelection(), false);
      } else {
        autoFitBoundId = virtualDisp.id;
        autoFitEnabled = true;
        if (display?.id !== virtualDisp.id) {
          await selectDisplay(virtualDisp, true, beginSelection(), false);
        }
        const curDisp = getDisplay() || virtualDisp;
        const curHiDPI = (curDisp.pixelWidth || curDisp.width) > curDisp.width;
        if (curDisp.width !== target.width || curDisp.height !== target.height || curHiDPI !== target.hiDPI) {
          try {
            await applyAutoFitMode(virtualDisp.id, target);
          } catch {}
        } else {
          autoFitLastTarget = { width: target.width, height: target.height, hiDPI: target.hiDPI };
        }
      }
      const cur = getCurrent();
      if (cur?.id && autoFitEnabled && autoFitBoundId) {
        api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
          autoVirtualDisplayId: Number(autoFitBoundId),
        }).catch(() => {});
      }
      if (autoFitEnabled) {
        installAutoFitObserver();
        if (createdNew) panels?.closePanel?.();
      }
    } catch (err) {
      autoFitEnabled = false;
      autoFitBoundId = null;
      autoFitDisplayId = null;
      disconnectAutoFitObserver();
      transfer?.showToast?.(err?.message || 'Failed to enable auto-fit virtual display', 3200);
    } finally {
      autoFitBusy = false;
      syncAutoFitToggleUi();
    }
  }

  async function disableAutoFit({ switchToPrimary = true } = {}) {
    disconnectAutoFitObserver();
    const createdId = autoFitDisplayId;
    autoFitEnabled = false;
    autoFitBoundId = null;
    autoFitDisplayId = null;
    autoFitLastTarget = null;
    syncAutoFitToggleUi();
    const cur = getCurrent();
    if (cur?.id) {
      api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
        autoVirtualDisplayId: 0,
      }).catch(() => {});
    }
    if (createdId) {
      autoFitBusy = true;
      syncAutoFitToggleUi();
      try {
        if (switchToPrimary && display?.id === createdId) {
          const refreshed = await api('/api/status').catch(() => host);
          if (refreshed) host = refreshed;
          const fallback =
            (host?.displays || []).find((d) => d.primary && d.id !== createdId) ||
            (host?.displays || []).find((d) => d.id !== createdId);
          if (fallback) {
            await selectDisplay(fallback, true);
          }
        }
        await api('/api/displays/' + encodeURIComponent(createdId), 'DELETE');
        if (host?.displays) {
          host = { ...host, displays: host.displays.filter((d) => d.id !== createdId) };
          displaySwitcher?.refresh();
        }
      } catch {
      } finally {
        autoFitBusy = false;
        syncAutoFitToggleUi();
      }
    }
  }

  const autoFitController = {
    isEnabled: () => autoFitEnabled,
    isBusy: () => autoFitBusy,
    setEnabled: (enabled) => (enabled ? enableAutoFit() : disableAutoFit({ switchToPrimary: true })),
  };

  measureViewerHz().then((hz) => {
    viewerHz = hz;
    viewerHzPending = false;
    if (display && prefs) {
      prefs.fps = streamMode(prefs).fps;
      refreshBadges();
      applyViewerFps();
    }
  });

  const prefKey = () => 'picoframe.display.' + display.id;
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

  function teardownBoostSource(closeCtx = false) {
    if (mediaSource) {
      try { mediaSource.disconnect(); } catch {}
      mediaSource = null;
    }
    boostTrackId = null;
    boostActive = false;
    if (gainNode) {
      try { gainNode.gain.value = 0; } catch {}
    }
    if (closeCtx && audioCtx) {
      const ctx = audioCtx;
      audioCtx = null;
      gainNode = null;
      compressorNode = null;
      try { void ctx.close(); } catch {}
    }
  }

  function syncAudioOutput({ forceMute = false, teardown = false, resumeOnly = false } = {}) {
    if (teardown) {
      teardownBoostSource(true);
      return;
    }
    const vol = normalizeVolume(prefs?.volume, DEFAULTS.volume);
    const enabled = !forceMute && effectiveAudio(prefs);
    if (resumeOnly && (boostActive || !enabled || vol <= 100)) return;
    if (!enabled || vol <= 100) {
      teardownBoostSource(true);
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
      curtain: curtainEnabled,
      curtainAvailable: host?.platform === 'macos',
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
  let toolbarPinned = nativeToolbar ? false : readStorage('localStorage', 'picoframe.pinBar') === '1';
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
    writeStorage('localStorage', 'picoframe.pinBar', toolbarPinned ? '1' : '0');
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
      toggleCurtain,
      toggleDisplays: () => {
        panels?.openDisplayPanel?.($('displayButton'));
      },
      toggleStream: () => {
        panels?.openStreamPanel?.($('qualityButton'));
      },
      onWindowBecomeKey: () => {
        windowFocused = true;
        windowOccluded = false;
        evaluateBgPowerSave();
        session?.onWindowFocus?.(false);
      },
      onWindowResignKey: () => {
        windowFocused = false;
        evaluateBgPowerSave();
        input?.releaseAll?.();
      },
      onWindowVisible: (wasOccluded) => {
        windowOccluded = false;
        evaluateBgPowerSave();
        session?.onWindowFocus?.(Boolean(wasOccluded));
      },
    };
  }
  refreshPin();

  function showNoDisplay(status) {
    overlay.showConnection(t(status.displaysStalled ? 'conn.displaysStalled' : 'conn.noDisplay'), true);
    $('addVirtualButton').hidden = Boolean(status.displaysStalled) || status.virtualDisplays === false;
    if (status.displaysStalled) session.watchHost();
  }

  async function load() {
    const generation = beginSelection();
    panels?.closePanel();
    if (curtainEnabled) void setCurtain(false, { syncHost: false });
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
      const id = routeID ?? readStorage('localStorage', 'picoframe.lastDisplay');
      let next = host.displays.find((d) => d.id === id);
      const fellBackFromRoute = Boolean(routeID && !next);
      next ??= host.displays.find((d) => d.primary) || host.displays[0];
      if (!host.screenRecording && host.platform === 'macos')
        throw new Error(t('conn.needScreenPerm'));
      if (!next) {
        showNoDisplay(host);
        return;
      }
      if (fellBackFromRoute) {
        history.replaceState(null, '', '/display/' + encodeURIComponent(next.id));
      }
      // The host removes an Auto-Fit display together with its session.
      const refit = autoFitEnabled && !host.displays.some((d) => d.id === autoFitBoundId);
      if (refit) {
        disconnectAutoFitObserver();
        autoFitEnabled = false;
        autoFitBoundId = autoFitDisplayId = autoFitLastTarget = null;
      }
      await selectDisplay(next, false, generation);
      if (refit && isSelectionCurrent(generation)) await enableAutoFit();
    } catch (error) {
      if (!isSelectionCurrent(generation)) return;
      if (error.status === 401 || error.authRequired) {
        overlay.showAuth();
        return;
      }
      const isPrereq = error.message === t('conn.needScreenPerm') || error.message === t('conn.displayGone');
      if (isPrereq) overlay.showConnection(error.message, true);
      else overlay.showConnection(t('conn.failed'), true, { context: 'Web Viewer status', error: error.detail || error.message || String(error) });
      if (!isPrereq && (!error.status || error.status >= 500)) session.watchHost();
    }
  }

  async function selectDisplay(next, push, generation = beginSelection(), matchViewer = true) {
    if (!isSelectionCurrent(generation)) return;
    let deferredDeleteAutoFitId = null;
    if (autoFitEnabled && !next.isVirtual && !autoFitBusy) {
      deferredDeleteAutoFitId = autoFitDisplayId;
      disconnectAutoFitObserver();
      autoFitEnabled = false;
      autoFitBoundId = null;
      autoFitDisplayId = null;
      autoFitLastTarget = null;
      syncAutoFitToggleUi();
      const activeCur = getCurrent();
      if (activeCur?.id) {
        api('/api/sessions/' + encodeURIComponent(activeCur.id) + '/stream', 'POST', {
          autoVirtualDisplayId: 0,
        }).catch(() => {});
      }
    }
    const cleanupDeferredAutoFit = () => {
      if (!deferredDeleteAutoFitId) return;
      const toDelete = deferredDeleteAutoFitId;
      deferredDeleteAutoFitId = null;
      api('/api/displays/' + encodeURIComponent(toDelete), 'DELETE')
        .then(() => {
          if (host?.displays) {
            host = { ...host, displays: host.displays.filter((d) => d.id !== toDelete) };
            displaySwitcher?.refresh();
          }
        })
        .catch(() => {});
    };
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
    prefs.lockOnDisconnect = Boolean(prefs.lockOnDisconnect);
    prefs.bgPowerSave = prefs.bgPowerSave !== false;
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
    writeStorage('localStorage', 'picoframe.lastDisplay', display.id);
    const path = '/display/' + encodeURIComponent(display.id) + location.search;
    if (push) history.pushState(null, '', path);
    else if (location.pathname !== path) history.replaceState(null, '', path);
    document.title =
      host.displays.length > 1
        ? host.name + ' · ' + display.name + ' · PicoFrame'
        : host.name + ' · PicoFrame';
    if (!touchViewer) zoom.setViewMode(prefs.view);
    setLabel('displayButton', display.name);
    $('displayButton').title = t('toolbar.displayTitle');
    syncCurtainUi();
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
        session.notifyDisplayChange?.(display.name);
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
        if (Boolean(prevSession.lockOnDisconnect) !== Boolean(prefs.lockOnDisconnect)) {
          const nextLock = Boolean(prefs.lockOnDisconnect);
          api('/api/sessions/' + encodeURIComponent(prevSession.id) + '/stream', 'POST', {
            lockOnDisconnect: nextLock,
          }).then(() => {
            if (getCurrent() === prevSession) prevSession.lockOnDisconnect = nextLock;
          }).catch(() => {});
        }
        prevSession.appliedBgFps = mode.fps;
        evaluateBgPowerSave();
        prevSession.sendRaw?.('request-keyframe');
        cleanupDeferredAutoFit();
        return;
      } catch {
        if (!isSelectionCurrent(generation)) {
          cleanupDeferredAutoFit();
          return;
        }
      }
    }
    session.stopSession();
    try {
      await session.connect();
    } finally {
      cleanupDeferredAutoFit();
    }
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
            showNoDisplay(status);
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
    onAudioOutputSync: (opts) => {
      if (opts?.teardown && curtainEnabled) void setCurtain(false, { syncHost: false });
      syncAudioOutput(opts);
    },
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
    onDisplayGone: load,
    onHostBack: load,
    onSessionReady: () => {
      applyViewerFps();
      const cur = getCurrent();
      if (cur && cur.id && prefs) {
        if (!cur._curtainConnBound) {
          cur._curtainConnBound = true;
          cur.pc?.addEventListener?.('connectionstatechange', () => {
            const st = cur.pc?.connectionState;
            if ((st === 'closed' || st === 'failed' || st === 'disconnected') && curtainEnabled) {
              void setCurtain(false, { syncHost: false });
            }
          });
        }
        if (cur.appliedBgFps === undefined) cur.appliedBgFps = cur.fps;
        if (prefs.lockOnDisconnect) {
          api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
            lockOnDisconnect: true,
          }).then(() => {
            if (getCurrent() === cur) cur.lockOnDisconnect = true;
          }).catch(() => {});
        }
        if (autoFitEnabled && autoFitBoundId) {
          api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
            autoVirtualDisplayId: Number(autoFitBoundId),
          }).catch(() => {});
        }
        evaluateBgPowerSave();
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
    getDecodeBackoffTarget: () => {
      const cur = getCurrent();
      const activeFocus = Boolean(windowFocused && !windowOccluded);
      const autoFps = Boolean(prefs && prefs.fpsMode === 'auto' && !prefs.dataSaver);
      return {
        eligible: Boolean(cur && activeFocus && autoFps),
        baseFps: prefs ? streamMode(prefs).fps : 60,
      };
    },
    onDecodeFpsCapChange: (cap) => {
      const next = Number.isFinite(cap) ? cap : null;
      if (decodeFpsCap === next) return;
      decodeFpsCap = next;
      const cur = getCurrent();
      if (cur) cur.decodeFpsCap = next;
      evaluateBgPowerSave(true);
    },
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
    isViewOnly: () => viewOnly,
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
    getViewOnly,
    setViewOnly,
    getCurtain,
    setCurtain,
    getCurtainGlass,
    setCurtainGlass,
    onBgPowerSaveChange: () => evaluateBgPowerSave(true),
    onTakeScreenshot: takeScreenshot,
    onToggleRecording: toggleRecording,
    getRecordingState,
    autoFit: autoFitController,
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
    if (curtainEnabled) void setCurtain(false, { syncHost: false });
    stopRecording();
    disconnectAutoFitObserver();
    clearBgPowerSaveTimer();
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
    syncCurtainUi();
    refreshPin();
    const activeFS = Boolean(document.fullscreenElement);
    setLabel('full', activeFS ? t('toolbar.exitFullscreen') : t('toolbar.fullscreen'));
    if (panel.open) panels.closePanel();
  });
  load();
}
