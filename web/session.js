import { codecName, createHevcFallbackTracker, createJitterBufferController, hasMain10HEVC, setViewerOffer, sortVideoCodecs, supportsEfficientHEVC } from './codec.js';
import { api, getClientId } from './api.js';
import { resolveOfferMaxSize } from './display-mode.js';
import { t } from './i18n.js';
import { inputSender } from './input.js';
import { decodeHostMessage } from './input-sender.js';
import {
  $,
  resetRemoteCursor,
  resolveSlowConnectActions,
  setTouchCursorShape,
} from './overlay.js';
import { createPresentationWatchdog } from './presentation-watchdog.js';
import { readInboundVideoDiag, summarizeRtcStats } from './rtc-stats.js';

const AUTO_RECONNECT_DELAYS = [250, 500, 1000, 2000, 3500, 5000];
const AUTO_RECONNECT_STEADY_DELAY_MS = 5000;
const AUTO_RECONNECT_MAX_MS = 120000;
// After that, only ask the host for its status until it answers again.
const HOST_WATCH_MS = 15000;
const ALLOWED_CURSOR_SHAPES = new Set([
  'default', 'none', 'text', 'vertical-text', 'pointer',
  'ew-resize', 'ns-resize', 'nwse-resize', 'nesw-resize',
  'e-resize', 'w-resize', 'n-resize', 's-resize',
  'ne-resize', 'nw-resize', 'se-resize', 'sw-resize',
  'col-resize', 'row-resize',
  'move', 'all-scroll', 'grab', 'grabbing',
  'zoom-in', 'zoom-out',
  'wait', 'progress', 'crosshair', 'not-allowed',
  'help', 'context-menu', 'copy', 'alias',
]);

export function normalizeVolume(value, fallback = 100) {
  if (value === null || value === undefined || value === '') return fallback;
  const n = Number(value);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(0, Math.min(150, Math.round(n)));
}

export function logAudioDiag(event, { enabled, volume, hasSession = false, reason, status } = {}) {
  const payload = {
    event,
    enabled: Boolean(enabled),
    volume: normalizeVolume(volume),
    hasSession: Boolean(hasSession),
  };
  if (reason !== undefined && reason !== null) payload.reason = reason;
  if (status !== undefined && status !== null) payload.status = status;
  console.info('[picoframe:audio]', payload);
}

export function initSession({
  touchViewer,
  getHost,
  getDisplay,
  getPrefs,
  getOfferFps,
  refreshSound,
  onAudioOutputSync,
  scheduleHide,
  onFirstFrame,
  onDisplayChange,
  onDisplayGone,
  onHostBack,
  onSessionReady,
  getInput,
  getTransfer,
  getOverlay,
  overlay,
}) {
  const ov = () => overlay || getOverlay?.();
  const video = $('screen');
  const stage = $('stage');
  const panel = $('panel');
  let current = null;
  let lastIceState = 'none';
  let lastConnState = 'none';
  let lastRtcStats = null;
  let version = 0;
  let connectOverlayTimer = null;
  let autoReconnectTimer = null;
  let disconnectTimer = null;
  let autoReconnectAttempts = 0;
  let autoReconnectStartedAt = 0;
  let pendingReconnect = false;
  let hostWatchTimer = null;
  let displayGoneHandled = false;
  let suppressAutoReconnect = false;
  let startupRecoveryAttempts = 0;
  let hevcAutoFallback = false;
  const hevcTracker = createHevcFallbackTracker();
  let foregroundWatchdog = null;
  let pauseResumeTimer = null;
  let pauseResumeAttempts = 0;
  const recordRtcStats = (stats, pc = current?.pc) => {
    const summary = summarizeRtcStats(stats);
    if (summary && (!current || current.pc === pc)) lastRtcStats = summary;
    return summary;
  };
  const snapshotRtcStats = async (pc = current?.pc, timeoutMs = 250) => {
    if (!pc || pc.connectionState === 'closed') return lastRtcStats;
    let timer;
    try {
      const stats = await Promise.race([
        pc.getStats(),
        new Promise((resolve) => { timer = setTimeout(() => resolve(null), timeoutMs); }),
      ]);
      return (stats ? recordRtcStats(stats, pc) : null) || lastRtcStats;
    } catch {
      return lastRtcStats;
    } finally {
      clearTimeout(timer);
    }
  };
  const readSessionVideoDiag = (pc) => readInboundVideoDiag(pc, recordRtcStats);

  const clearConnectOverlay = () => {
    if (connectOverlayTimer) {
      clearTimeout(connectOverlayTimer);
      connectOverlayTimer = null;
    }
  };
  const revealFirstFrame = () => {
    if (ov()?.hostUpdating) return;
    if (current?.isInputHealthy()) clearAutoReconnect(true);
    const updatedVersion = ov()?.completedUpdateVersion ?? null;
    if (updatedVersion !== null) {
      getTransfer().showToast(t('update.completedToast', { version: updatedVersion }), 5000);
      ov()?.clearCompletedUpdateVersion();
    }
    clearConnectOverlay();
    ov()?.clearSlowConnect();
    $('connection').hidden = true;
    refreshSound();
    if (!panel.open) stage.focus({ preventScroll: true });
    onFirstFrame();
  };
  const setSuppressAutoReconnect = (value) => { suppressAutoReconnect = value; };
  const resetStartupRecovery = () => {
    startupRecoveryAttempts = 0;
    hevcTracker.reset();
  };
  const resetHevcAutoFallback = () => {
    hevcAutoFallback = false;
    hevcTracker.reset();
  };

  function clearAutoReconnect(resetAttempts = false) {
    clearTimeout(autoReconnectTimer);
    autoReconnectTimer = null;
    clearTimeout(disconnectTimer);
    disconnectTimer = null;
    clearInterval(hostWatchTimer);
    hostWatchTimer = null;
    pendingReconnect = false;
    if (resetAttempts) {
      autoReconnectAttempts = 0;
      autoReconnectStartedAt = 0;
    }
  }

  async function checkHost() {
    const watch = hostWatchTimer;
    const waiting = () => watch !== null && watch === hostWatchTimer && document.visibilityState === 'visible'
      && !ov()?.hostUpdating && $('unlockForm').hidden && $('authForm').hidden;
    if (!waiting()) return;
    const abort = new AbortController();
    const timer = setTimeout(() => abort.abort(), 5000);
    try {
      await api('/api/status', 'GET', undefined, { signal: abort.signal });
    } catch (error) {
      if (!error.status || error.status >= 500) return;
    } finally {
      clearTimeout(timer);
    }
    if (!waiting()) return;
    clearAutoReconnect(true);
    onHostBack?.();
  }

  function watchHost() {
    clearInterval(hostWatchTimer);
    hostWatchTimer = setInterval(checkHost, HOST_WATCH_MS);
    const host = getHost();
    if (!host?.name) return;
    $('connectionSub').textContent = t('conn.connectingTo', { name: host.name });
    $('connectionSub').hidden = false;
  }

  function scheduleAutoReconnect(fallbackMessage) {
    if (ov()?.hostUpdating || suppressAutoReconnect || !getDisplay()) return false;
    clearTimeout(autoReconnectTimer);
    autoReconnectTimer = null;
    clearTimeout(disconnectTimer);
    disconnectTimer = null;
    if (document.visibilityState !== 'visible') {
      pendingReconnect = true;
      return true;
    }
    const now = Date.now();
    if (!autoReconnectStartedAt) autoReconnectStartedAt = now;
    const delay = autoReconnectAttempts < AUTO_RECONNECT_DELAYS.length
      ? AUTO_RECONNECT_DELAYS[autoReconnectAttempts]
      : AUTO_RECONNECT_STEADY_DELAY_MS;
    if (autoReconnectAttempts > 0 && (now - autoReconnectStartedAt) + delay > AUTO_RECONNECT_MAX_MS) {
      clearAutoReconnect(true);
      ov()?.showConnection(t('conn.lost'), true, {
        context: 'Web Viewer reconnect',
        error: fallbackMessage || 'Auto-reconnect exhausted',
      });
      watchHost();
      return true;
    }
    autoReconnectAttempts++;
    const host = getHost();
    ov()?.showConnection(host?.name ? t('conn.connectingTo', { name: host.name }) : t('conn.connecting'), false);
    autoReconnectTimer = setTimeout(() => {
      autoReconnectTimer = null;
      if (!ov()?.hostUpdating && !suppressAutoReconnect && getDisplay()) connect();
    }, delay);
    return true;
  }

  function clearFirstFrameWatchdog(session, resetAttempts = false) {
    if (session?.firstFrameTimer) {
      clearTimeout(session.firstFrameTimer);
      session.firstFrameTimer = null;
    }
    if (resetAttempts) {
      startupRecoveryAttempts = 0;
      hevcTracker.reset();
    }
  }

  function notifyNativeSession(id, displayName) {
    try {
      const disp = id ? String(displayName ?? getDisplay()?.name ?? '') : '';
      window.webkit?.messageHandlers?.picoframeSession?.postMessage({ id: id || '', display: disp });
    } catch {}
  }

  function clearStartVideoFallback() {
    const startBtn = $('startVideoButton');
    if (startBtn) {
      startBtn.hidden = true;
      startBtn.onclick = null;
    }
    const connEl = $('connection');
    if (connEl) connEl.onclick = null;
  }

  const setAudioControlsDisabled = (disabled) => {
    $('sound').disabled = disabled;
    const volumeSlider = $('volumeSlider');
    if (volumeSlider) volumeSlider.disabled = disabled;
  };

  function retire(session, { pageExit = false, deleteRemote = true } = {}) {
    if (!session) return;
    const id = session.id;
    session.id = null;
    if (session === current) notifyNativeSession('');
    session.stopInputRecovery?.();
    session.stopJb?.();
    session.stopLiveness?.();
    session.stopPresentationWatchdog?.();
    session.stopDiagHb?.();
    session.stopFirstFrameListeners?.();
    clearFirstFrameWatchdog(session, false);
    session.sendInput?.cancelPending?.();
    if (session === current) {
      clearStartVideoFallback();
      clearTimeout(pauseResumeTimer);
      pauseResumeTimer = null;
      pauseResumeAttempts = 0;
      onAudioOutputSync?.({ teardown: true });
      getInput().releaseAll();
      getTransfer?.()?.resetSession?.();
    }
    session.pc.close();
    if (deleteRemote && id) {
      const path = '/api/sessions/' + encodeURIComponent(id);
      fetch(path, { method: 'DELETE', keepalive: pageExit }).catch(() => {});
    }
  }
  function stopSession({ deleteRemote = true } = {}) {
    ov()?.clearSlowConnect();
    clearAutoReconnect(true);
    clearFirstFrameWatchdog(current, true);
    clearTimeout(foregroundWatchdog);
    foregroundWatchdog = null;
    clearTimeout(pauseResumeTimer);
    pauseResumeTimer = null;
    pauseResumeAttempts = 0;
    ++version;
    clearConnectOverlay();
    retire(current, { deleteRemote });
    current = null;
    resetRemoteCursor();
    video.srcObject = null;
    onAudioOutputSync?.({ teardown: true });
    setAudioControlsDisabled(true);
  }
  const retireOnPageHide = () => {
    ++version;
    retire(current, { pageExit: true });
    current = null;
    resetRemoteCursor();
  };

  const tabId = Math.random().toString(36).slice(2);
  const tabChannel = typeof BroadcastChannel === 'function' ? new BroadcastChannel('picoframe.sessions') : null;
  const claimTab = (displayId) => tabChannel?.postMessage({ type: 'claim', tabId, displayId });
  if (tabChannel) {
    tabChannel.onmessage = ({ data }) => {
      if (!data || data.type !== 'claim' || data.tabId === tabId) return;
      const display = getDisplay();
      if (!display || data.displayId !== display.id || !current) return;
      suppressAutoReconnect = true;
      stopSession();
      ov()?.showConnection(t('conn.activeOtherTab'), true);
    };
  }

  async function connect(switchDirection = false) {
    suppressAutoReconnect = false;
    clearAutoReconnect(false);
    const generation = ++version;
    const hadPicture = Boolean(video.srcObject && video.videoWidth > 0 && $('connection').hidden);
    clearConnectOverlay();
    retire(current);
    current = null;
    lastRtcStats = null;
    resetRemoteCursor();
    if (!hadPicture) video.srcObject = null;
    setAudioControlsDisabled(true);
    const host = getHost();
    const display = getDisplay();
    const prefs = getPrefs();
    if (!display || !prefs) return;
    if (typeof window.RTCPeerConnection !== 'function') {
      suppressAutoReconnect = true;
      clearAutoReconnect(true);
      ov()?.showConnection(t('conn.noWebRTC'), true, {
        context: 'WebRTC support',
        error: 'RTCPeerConnection unavailable',
      });
      return;
    }
    claimTab(display.id);
    if (hadPicture) {
      connectOverlayTimer = setTimeout(() => {
        connectOverlayTimer = null;
        if (generation === version) ov()?.showConnection(t('conn.connectingTo', { name: host.name }));
      }, 1500);
    } else if (ov()?.completedUpdateVersion) {
      ov().showConnection(t('update.reconnectingTitle', { version: ov().completedUpdateVersion }));
      $('connectionSub').textContent = t('update.reconnectingSub');
      $('connectionSub').hidden = false;
    } else {
      ov()?.showConnection(t('conn.connectingTo', { name: host.name }));
    }
    try {
      const pc = new RTCPeerConnection({ iceServers: [] });
      const channel = pc.createDataChannel('input');
      channel.binaryType = 'arraybuffer';
      let inputFailed = false;
      const mouseChannel = pc.createDataChannel('mouse', { ordered: false, maxRetransmits: 0 });
      const wantAudioInitial = Boolean(prefs.audio) && normalizeVolume(prefs.volume, 100) > 0;
      const wantMuteHostInitial = Boolean(prefs.muteHostAudio && wantAudioInitial);
      const wantClipboardInitial = prefs.sharedClipboard !== false;
      const session = {
        pc,
        isInputHealthy: () => !inputFailed && channel.readyState === 'open',
        sendInput: inputSender(channel, mouseChannel),
        sendRaw: (text) => {
          if (channel.readyState !== 'open') return false;
          try {
            channel.send(text);
            return true;
          } catch {
            return false;
          }
        },
        audio: wantAudioInitial,
        audioStreaming: wantAudioInitial,
        muteHostAudio: wantMuteHostInitial,
        clipboardSync: wantClipboardInitial,
        id: null,
        offerMaxSize: null,
      };
      current = session;
      const recoverInput = () => {
        if (current !== session) return;
        inputFailed = true;
        snapshotRtcStats(pc);
        scheduleAutoReconnect(t('conn.lost'));
      };
      channel.onclose = channel.onerror = recoverInput;
      session.stopInputRecovery = () => { channel.onclose = channel.onerror = null; };
      ov()?.startSlowConnectDiag(session);
      const onDisplayConfigChanged = onDisplayChange(session);
      const directionSwitched = (reason = t('conn.directionSwitched')) => {
        if (current !== session) return;
        suppressAutoReconnect = true;
        stopSession({ deleteRemote: false });
        ov()?.showConnection(reason, true);
      };
      channel.onmessage = async ({ data }) => {
        if (session !== current) return;
        if (data instanceof ArrayBuffer || ArrayBuffer.isView(data)) {
          const msg = decodeHostMessage(data);
          if (!msg || current !== session) return;
          if (msg.type === 'host-update-state') {
            ov()?.receiveHostUpdate(msg.update);
            return;
          }
          if (msg.type === 'sas-result') {
            if (msg.ok === false) getTransfer?.()?.showToast(t('sas.requiresUnlock'), 5000);
            return;
          }
          if (msg.type === 'cursor-embedded') {
            stage.classList.toggle('cursor-embedded', !!msg.embedded);
            return;
          }
          if (msg.type === 'cursor-shape' && typeof msg.cursor === 'string') {
            const valid = ALLOWED_CURSOR_SHAPES.has(msg.cursor);
            const nextCursor = valid ? msg.cursor : 'default';
            stage.style.cursor = valid ? msg.cursor : '';
            setTouchCursorShape(nextCursor);
            return;
          }
          await getTransfer().handleRemoteMessage(msg);
          return;
        }
        if (data === 'display-configuration-changed') {
          await onDisplayConfigChanged();
          return;
        }
        if (data === 'session-locked') { stopSession(); ov()?.showLocked(); return; }
        if (data === 'direction-switched' || data === 'session-replaced') directionSwitched(data === 'session-replaced' ? t('conn.lost') : t('conn.directionSwitched'));
      };
      let stream = new MediaStream();
      let firstFrameReady = false;
      let awaitingUserPlay = false;
      const isStreamReady = () => video.srcObject === stream && video.videoWidth > 0 && video.readyState >= 2;
      const markFirstFrameReady = () => {
        if (firstFrameReady || video.paused || !(video.videoWidth > 0)) return;
        firstFrameReady = true;
        awaitingUserPlay = false;
        clearFirstFrameWatchdog(session, true);
        const acknowledge = () => session.sendRaw('video-ready');
        if (channel.readyState === 'open') acknowledge();
        else channel.addEventListener('open', acknowledge, { once: true });
        revealFirstFrame();
      };
      const firstFrameEvents = ['loadeddata', 'loadedmetadata', 'resize', 'playing', 'canplay'];
      let checkFirstFrame = () => false;
      const removeFirstFrameListeners = () => {
        for (const ev of firstFrameEvents) {
          video.removeEventListener(ev, checkFirstFrame);
        }
      };
      checkFirstFrame = () => {
        if (current !== session || video.srcObject !== stream || !(video.videoWidth > 0) || video.paused) return false;
        clearConnectOverlay();
        clearStartVideoFallback();
        removeFirstFrameListeners();
        markFirstFrameReady();
        return true;
      };
      session.stopFirstFrameListeners = removeFirstFrameListeners;
      for (const ev of firstFrameEvents) {
        video.addEventListener(ev, checkFirstFrame);
      }
      session.onFirstFrame = () => {
        checkFirstFrame();
      };
      const scheduleFirstFrameWatchdog = () => {
        if (firstFrameReady || awaitingUserPlay || session.firstFrameTimer || current !== session ||
            document.visibilityState !== 'visible' || ov()?.hostUpdating || suppressAutoReconnect) return;
        if (checkFirstFrame()) {
          ensureVideoPlaying();
          return;
        }
        session.firstFrameTimer = setTimeout(async () => {
          session.firstFrameTimer = null;
          if (current !== session || firstFrameReady || awaitingUserPlay || document.visibilityState !== 'visible' || ov()?.hostUpdating || suppressAutoReconnect) return;
          if (checkFirstFrame()) {
            return;
          }
          if (isStreamReady() && video.paused) {
            ensureVideoPlaying();
            return;
          }
          const diagBefore = await readSessionVideoDiag(pc);
          if (current !== session || firstFrameReady || awaitingUserPlay || document.visibilityState !== 'visible' || ov()?.hostUpdating || suppressAutoReconnect) return;
          const keyframeRequested = (!diagBefore || !diagBefore.framesDecoded) &&
            Boolean(session.sendRaw('request-keyframe'));
          if (!keyframeRequested && (!diagBefore || !diagBefore.framesDecoded) && channel.readyState !== 'open') {
            channel.addEventListener('open', () => {
              if (current === session && !firstFrameReady) session.sendRaw('request-keyframe');
            }, { once: true });
          }
          ensureVideoPlaying();
          const retryWaitMs = 2500 + startupRecoveryAttempts * 2000;
          session.firstFrameTimer = setTimeout(async () => {
            session.firstFrameTimer = null;
            if (current !== session || firstFrameReady || awaitingUserPlay || document.visibilityState !== 'visible' || ov()?.hostUpdating || suppressAutoReconnect) return;
            if (checkFirstFrame()) {
              return;
            }
            if (isStreamReady() && video.paused) {
              ensureVideoPlaying();
              return;
            }
            const diagAfter = await readSessionVideoDiag(pc);
            if (current !== session || firstFrameReady || awaitingUserPlay || document.visibilityState !== 'visible' || ov()?.hostUpdating || suppressAutoReconnect) return;
            const hostCodecs = Array.isArray(getHost()?.codecs) ? getHost().codecs : [];
            const hostSupportsH264 = hostCodecs.length === 0 || hostCodecs.includes('H264');
            if (hevcTracker.record({
              diagBefore,
              diagAfter,
              keyframeRequested,
              codecPref: getPrefs()?.codec,
              hostSupportsH264,
              alreadyFellBack: hevcAutoFallback,
              streamReady: isStreamReady(),
            })) {
              hevcAutoFallback = true;
              hevcTracker.reset();
              startupRecoveryAttempts = 0;
              clearAutoReconnect(false);
              const transfer = getTransfer?.();
              if (transfer && !transfer.hasActionToast?.()) {
                transfer.showToast(t('net.switchedH264'), 6000);
              }
              connect();
              return;
            }
            if (!diagAfter || !diagAfter.framesDecoded || !isStreamReady()) {
              if (startupRecoveryAttempts < 2) {
                startupRecoveryAttempts++;
                clearAutoReconnect(false);
                connect();
              } else {
                stopSession();
                ov()?.showConnection(t('conn.lost'), true, {
                  context: 'WebRTC video stream',
                  error: 'No video frames decoded after recovery retries',
                });
                const prefsNow = getPrefs();
                if (prefsNow) {
                  const actions = resolveSlowConnectActions({
                    ice: 'connected',
                    pkts: diagAfter?.packetsReceived || 0,
                    decoded: diagAfter?.framesDecoded ?? 0,
                    codecMime: diagAfter?.codec || '',
                    codecPref: prefsNow.codec,
                    dataSaver: prefsNow.dataSaver,
                    canH264: hostSupportsH264,
                  });
                  $('dataSaverButton').hidden = !actions.showDataSaver;
                  $('fallbackH264Button').hidden = !actions.showFallbackH264;
                  if (actions.showFallbackH264 || actions.showDataSaver) $('reconnect').hidden = true;
                }
              }
            } else {
              ensureVideoPlaying();
            }
          }, retryWaitMs);
        }, 1500);
      };
      session.armFirstFrameWatchdog = scheduleFirstFrameWatchdog;
      let autoplayBlocked = false;
      const syncVideoAudioState = () => {
        const p = getPrefs();
        const enabled = Boolean(p?.audio);
        const vol = normalizeVolume(p?.volume);
        video.volume = Math.min(1, vol / 100);
        video.muted = autoplayBlocked || !enabled || vol === 0;
        onAudioOutputSync?.({ forceMute: autoplayBlocked });
        return { enabled, vol };
      };
      let nativeUnlockRequested = false;
      const restoreConnectingTitle = () => {
        const titleEl = $('connectionTitle');
        if (!titleEl) return;
        const h = getHost();
        titleEl.textContent = h?.name ? t('conn.connectingTo', { name: h.name }) : t('conn.connecting');
      };
      const handlePlaySuccess = (wasAwaiting) => {
        if (current !== session) return;
        const shouldResumeWatchdog = wasAwaiting || awaitingUserPlay;
        awaitingUserPlay = false;
        clearStartVideoFallback();
        onAudioOutputSync?.({ forceMute: autoplayBlocked });
        refreshSound();
        if (!checkFirstFrame() && shouldResumeWatchdog) {
          restoreConnectingTitle();
          scheduleFirstFrameWatchdog();
        }
      };
      const showStartVideoFallback = () => {
        if (current !== session || firstFrameReady || ov()?.hostUpdating) return;
        const startBtn = $('startVideoButton');
        if (!startBtn) return;
        awaitingUserPlay = true;
        clearFirstFrameWatchdog(session, true);
        clearConnectOverlay();
        ov()?.showConnection('Click to start video', false);
        const connEl = $('connection');
        if (connEl) connEl.hidden = false;
        startBtn.hidden = false;
        const titleEl = $('connectionTitle');
        if (titleEl) titleEl.textContent = 'Click to start video';
        const triggerPlay = (e) => {
          e?.stopPropagation?.();
          if (current !== session || video.srcObject !== stream) return;
          awaitingUserPlay = false;
          autoplayBlocked = false;
          syncVideoAudioState();
          refreshSound();
          video.play().then(() => {
            handlePlaySuccess(true);
          }).catch(() => {
            if (current !== session) return;
            autoplayBlocked = true;
            onAudioOutputSync?.({ forceMute: true });
            video.muted = true;
            refreshSound();
            video.play().then(() => {
              handlePlaySuccess(true);
            }).catch(() => {
              if (current === session) {
                awaitingUserPlay = true;
                startBtn.hidden = false;
              }
            });
          });
        };
        startBtn.onclick = triggerPlay;
        if (connEl) connEl.onclick = triggerPlay;
        if (!nativeUnlockRequested) {
          nativeUnlockRequested = true;
          try {
            window.webkit?.messageHandlers?.picoframeSession?.postMessage({ action: 'unlockPlayback' });
          } catch {}
        }
      };
      const ensureVideoPlaying = () => {
        if (current !== session || video.srcObject !== stream) return;
        syncVideoAudioState();
        refreshSound();
        video.play().then(() => {
          handlePlaySuccess(false);
        }).catch((err) => {
          if (current !== session) return;
          if (!video.muted) {
            autoplayBlocked = true;
            onAudioOutputSync?.({ forceMute: true });
            video.muted = true;
            refreshSound();
            video.play().then(() => {
              handlePlaySuccess(false);
            }).catch((err2) => {
              if (current === session && (err2?.name === 'NotAllowedError' || err?.name === 'NotAllowedError')) {
                showStartVideoFallback();
              }
            });
          } else if (err?.name === 'NotAllowedError') {
            showStartVideoFallback();
          }
        });
      };
      session.resumeVideo = ensureVideoPlaying;
      session.clearAutoplayBlocked = () => {
        autoplayBlocked = false;
      };
      session.isAutoplayBlocked = () => autoplayBlocked;
      session.applyAudio = () => {
        autoplayBlocked = false;
        ensureVideoPlaying();
        onAudioOutputSync?.();
        refreshSound();
      };
      session.tryAutoUnmute = () => {
        const p = getPrefs();
        const vol = normalizeVolume(p?.volume);
        if (current !== session || !p?.audio || vol === 0 || !video.srcObject) return;
        if (!autoplayBlocked) {
          if (vol > 100) onAudioOutputSync?.({ resumeOnly: true });
          return;
        }
        if (!video.muted) return;
        autoplayBlocked = false;
        video.volume = Math.min(1, vol / 100);
        video.muted = false;
        onAudioOutputSync?.();
        refreshSound();
        video.play().catch(() => {
          if (current === session) {
            autoplayBlocked = true;
            onAudioOutputSync?.({ forceMute: true });
            video.muted = true;
            refreshSound();
          }
        });
      };
      const jb = createJitterBufferController(pc, () => current === session);
      session.stopJb = jb.stop;
      let livenessTimer = null;
      let livenessInFlight = false;
      let livenessFails = 0;
      const stopLiveness = () => {
        if (livenessTimer !== null) {
          clearInterval(livenessTimer);
          livenessTimer = null;
        }
        livenessFails = 0;
      };
      const startLiveness = () => {
        if (livenessTimer !== null) return;
        livenessFails = 0;
        livenessTimer = setInterval(async () => {
          if (livenessInFlight || current !== session || !session.id || ov()?.hostUpdating || suppressAutoReconnect) return;
          livenessInFlight = true;
          try {
            await api('/api/sessions/' + encodeURIComponent(session.id) + '/stats');
            if (current === session) livenessFails = 0;
          } catch (err) {
            if (current !== session || ov()?.hostUpdating || suppressAutoReconnect) return;
            if (err?.status === 404) {
              stopLiveness();
              scheduleAutoReconnect(t('conn.lost'));
            } else {
              livenessFails++;
              if (livenessFails >= 2) {
                stopLiveness();
                scheduleAutoReconnect(t('conn.lost'));
              }
            }
          } finally {
            livenessInFlight = false;
          }
        }, 4000);
      };
      session.stopLiveness = stopLiveness;
      let probeCanvas = null;
      let probeCtx = null;
      const sampleVideoLuma = () => {
        if (!(video.videoWidth > 0) || video.readyState < 2) return -1;
        try {
          if (!probeCanvas) {
            probeCanvas = document.createElement('canvas');
            probeCanvas.width = 16;
            probeCanvas.height = 10;
            probeCtx = probeCanvas.getContext('2d', { willReadFrequently: true });
          }
          if (!probeCtx) return -1;
          probeCtx.drawImage(video, 0, 0, 16, 10);
          const d = probeCtx.getImageData(0, 0, 16, 10).data;
          let sum = 0;
          const n = d.length / 4;
          for (let i = 0; i < d.length; i += 4) {
            sum += (d[i] + d[i + 1] + d[i + 2]) / 3;
          }
          return Math.round(sum / n);
        } catch {
          return -1;
        }
      };
      const emitDiagEvent = (event, extra = {}) => {
        try {
          const vTrack = stream?.getVideoTracks?.()[0] || null;
          window.webkit?.messageHandlers?.picoframeDiag?.postMessage({
            event: String(event || 'event'),
            w: video.videoWidth || 0,
            ready: video.readyState || 0,
            paused: Boolean(video.paused),
            muted: Boolean(video.muted),
            trackMuted: Boolean(vTrack?.muted),
            dec: extra.dec ?? -1,
            kf: extra.kf ?? -1,
            drop: extra.drop ?? -1,
            frz: extra.frz ?? -1,
            lost: extra.lost ?? -1,
            nack: extra.nack ?? -1,
            jbMs: extra.jbMs ?? -1,
            rtt: extra.rtt ?? -1,
            pres: extra.pres ?? (session.getPresentedFrames?.() ?? -1),
            luma: extra.luma !== undefined ? extra.luma : sampleVideoLuma(),
            focus: typeof document.hasFocus === 'function' ? document.hasFocus() : true,
            dc: channel?.readyState || 'none',
            dcBuf: channel?.bufferedAmount ?? -1,
            pendMs: getInput?.()?.getPendingInputMs?.() ?? 0,
          });
        } catch {}
      };
      session.emitDiagEvent = emitDiagEvent;
      let diagHbTimer = null;
      let prevDiagJbDelay = null;
      let prevDiagJbCount = null;
      const stopDiagHb = () => {
        if (diagHbTimer !== null) { clearInterval(diagHbTimer); diagHbTimer = null; }
      };
      const startDiagHb = () => {
        if (diagHbTimer !== null || !window.webkit?.messageHandlers?.picoframeDiag) return;
        diagHbTimer = setInterval(async () => {
          if (current !== session || session.pc?.connectionState !== 'connected') return;
          let dec = -1, kf = -1, drop = -1, frz = -1, lost = -1, nack = -1, jbMs = -1, rtt = -1;
          try {
            const rep = await pc.getStats();
            for (const r of rep.values()) {
              if (r.type === 'inbound-rtp' && r.kind === 'video') {
                dec = r.framesDecoded ?? -1;
                kf = r.keyFramesDecoded ?? -1;
                drop = r.framesDropped ?? -1;
                frz = r.freezeCount ?? -1;
                lost = r.packetsLost ?? -1;
                nack = r.nackCount ?? -1;
                if (Number.isFinite(r.jitterBufferDelay) && Number.isFinite(r.jitterBufferEmittedCount)) {
                  if (prevDiagJbDelay !== null && prevDiagJbCount !== null) {
                    const dCnt = r.jitterBufferEmittedCount - prevDiagJbCount;
                    const dDel = r.jitterBufferDelay - prevDiagJbDelay;
                    if (dCnt > 0 && dDel >= 0) jbMs = Math.round((dDel / dCnt) * 1000);
                  } else if (r.jitterBufferEmittedCount > 0) {
                    jbMs = Math.round((r.jitterBufferDelay / r.jitterBufferEmittedCount) * 1000);
                  }
                  prevDiagJbDelay = r.jitterBufferDelay;
                  prevDiagJbCount = r.jitterBufferEmittedCount;
                }
              } else if (
                rtt < 0 &&
                r.type === 'candidate-pair' &&
                (r.selected || (r.nominated && r.state === 'succeeded')) &&
                Number.isFinite(r.currentRoundTripTime)
              ) {
                rtt = Math.round(r.currentRoundTripTime * 1000);
              }
            }
          } catch {}
          const luma = sampleVideoLuma();
          emitDiagEvent(luma === 0 ? 'hb_black' : 'hb', { dec, kf, drop, frz, lost, nack, jbMs, rtt, luma });
        }, 30000);
      };
      session.stopDiagHb = stopDiagHb;
      const presentationWatchdog = createPresentationWatchdog({
        video,
        isSessionActive: () => current === session && session.pc?.connectionState === 'connected',
        isSuppressed: () => Boolean(ov()?.hostUpdating || suppressAutoReconnect),
        readDiag: () => readSessionVideoDiag(pc),
        sampleLuma: sampleVideoLuma,
        onResumeVideo: () => session.resumeVideo?.(),
        onRequestKeyframe: () => session.sendRaw('request-keyframe'),
        onNudge: (dec, pres) => {
          emitDiagEvent('watchdog_nudge', { dec, pres });
          session.sendRaw('request-keyframe');
          session.resumeVideo?.();
        },
        onReconnect: (dec, pres) => {
          emitDiagEvent('watchdog_reconnect', { dec, pres });
          clearAutoReconnect(true);
          connect();
        },
      });
      session.stopPresentationWatchdog = presentationWatchdog.stop;
      session.resetPresentationWatchdog = presentationWatchdog.reset;
      session.onPresentationPause = presentationWatchdog.onPause;
      session.onPresentationPlaying = presentationWatchdog.onPlaying;
      session.getPresentedFrames = presentationWatchdog.getPresentedFrames;
      pc.ontrack = ({ track, receiver }) => {
        if (current !== session) return;
        stream.addTrack(track);
        if (track.kind === 'video') {
          jb.setReceiver(receiver);
          video.srcObject = stream;
          ensureVideoPlaying();
          if (video.videoWidth > 0) checkFirstFrame();
          track.onmute = () => {
            if (current === session) emitDiagEvent('track_mute');
          };
          track.onunmute = () => {
            if (current === session) {
              emitDiagEvent('track_unmute');
              if (video.paused) ensureVideoPlaying();
            }
          };
        } else if (track.kind === 'audio') {
          if (!video.srcObject) video.srcObject = stream;
          track.onended = () => {
            if (current === session) {
              onAudioOutputSync?.({ forceMute: autoplayBlocked });
              refreshSound();
            }
          };
          onAudioOutputSync?.({ forceMute: autoplayBlocked });
          refreshSound();
        }
      };
      pc.oniceconnectionstatechange = () => {
        if (current !== session) return;
        lastIceState = pc.iceConnectionState || 'none';
        if (lastIceState === 'failed' || lastIceState === 'disconnected') snapshotRtcStats(pc);
      };
      pc.onconnectionstatechange = () => {
        if (current !== session) return;
        lastConnState = pc.connectionState || 'none';
        lastIceState = pc.iceConnectionState || lastIceState;
        if (pc.connectionState === 'connected') {
          clearAutoReconnect(true);
          displayGoneHandled = false;
          if (!video.srcObject && stream.getVideoTracks().length > 0) video.srcObject = stream;
          ensureVideoPlaying();
          scheduleFirstFrameWatchdog();
          scheduleHide();
          jb.start();
          startLiveness();
          presentationWatchdog.start();
          startDiagHb();
          emitDiagEvent('connected');
        } else if (pc.connectionState === 'disconnected') {
          jb.stop();
          stopLiveness();
          presentationWatchdog.stop();
          stopDiagHb();
          emitDiagEvent('conn_disconnected');
          snapshotRtcStats(pc);
          if (ov()?.hostUpdating) return;
          clearTimeout(disconnectTimer);
          disconnectTimer = setTimeout(() => {
            if (ov()?.hostUpdating || current !== session || pc.connectionState !== 'disconnected') return;
            scheduleAutoReconnect(t('conn.lost'));
          }, 1500);
        } else if (pc.connectionState === 'failed') {
          jb.stop();
          stopLiveness();
          presentationWatchdog.stop();
          stopDiagHb();
          emitDiagEvent('conn_failed');
          snapshotRtcStats(pc);
          if (ov()?.hostUpdating) return;
          if (!scheduleAutoReconnect(t('conn.lost'))) {
            video.pause();
            video.srcObject = null;
            ov()?.showConnection(t('conn.lost'), true, {
              context: 'WebRTC session',
              error: `PeerConnection failed (ice=${pc.iceConnectionState || 'unknown'})`,
            });
          }
        }
      };
      const transceiver = pc.addTransceiver('video', { direction: 'recvonly' });
      const localCodecs = RTCRtpReceiver.getCapabilities?.('video')?.codecs || [];
      const streamGeometry = {
        pixelWidth: Math.max(2, Math.floor(Math.round(display.pixelWidth) / 2) * 2),
        pixelHeight: Math.max(2, Math.floor(Math.round(display.pixelHeight) / 2) * 2),
      };
      const hostCodecsUpper = (host.codecs || []).map((c) => String(c).toUpperCase());
      const hostHasHevc = hostCodecsUpper.includes('H265') || hostCodecsUpper.includes('HEVC');
      // Default Auto to H.264 for universal WKWebView/WebRTC decode reliability;
      // HEVC remains selectable explicitly via Codec = HEVC.
      const autoHEVC = false;
      const effectiveCodec = hevcAutoFallback && prefs.codec === 'auto' ? 'H264' : prefs.codec;
      const wantHdr = Boolean(prefs.hdr && display.hdr && hostHasHevc && (effectiveCodec === 'H265' || (autoHEVC && effectiveCodec === 'auto')));
      const preferHdr = wantHdr && hasMain10HEVC(localCodecs);
      const requestFps = prefs.fps;
      const offerFps = getOfferFps();
      const preferred = codecName(preferHdr ? 'H265' : (effectiveCodec === 'auto' ? (autoHEVC ? 'H265' : 'H264') : effectiveCodec));
      if (localCodecs.length && transceiver.setCodecPreferences) {
        transceiver.setCodecPreferences(sortVideoCodecs(localCodecs, preferred, autoHEVC, preferHdr));
      }
      if (wantAudioInitial) pc.addTransceiver('audio', { direction: 'recvonly' });
      const offerMeta = await setViewerOffer(pc, streamGeometry, offerFps, effectiveCodec, preferHdr, requestFps);
      // The browser connects to the private UDP candidate in the host answer.
      if (generation !== version) return;
      const request = {
        sdp: pc.localDescription.sdp,
        displayID: display.id,
        fps: requestFps,
        audio: wantAudioInitial,
        muteHostAudio: wantMuteHostInitial,
        clipboardSync: wantClipboardInitial,
        showCursor: !touchViewer && prefs.cursorMode === 'baked',
        clientId: getClientId(),
      };
      if (prefs.maxBitrateMbps > 0) request.maxBitrateMbps = prefs.maxBitrateMbps;
      else if (prefs.dataSaver) request.maxBitrateMbps = 3;
      if (prefs.codec !== 'auto') request.codec = prefs.codec;
      if (preferHdr) {
        request.hdr = true;
        if (prefs.codec === 'auto') request.preferredCodec = 'H265';
      } else if (autoHEVC) request.preferredCodec = 'H265';
      else if (hevcAutoFallback && prefs.codec === 'auto') request.preferredCodec = 'H264';
      if (offerMeta?.hevcLevel) request.hevcLevel = offerMeta.hevcLevel;
      if (switchDirection) request.switchDirection = true;
      const maxSize = resolveOfferMaxSize(touchViewer, streamGeometry, Boolean(prefs.dataSaver));
      if (maxSize) {
        request.maxWidth = maxSize.maxWidth;
        request.maxHeight = maxSize.maxHeight;
      }
      const tcpPort = Number(new URLSearchParams(location.search).get('tcpPort') || 0);
      if (tcpPort > 0) request.tcpCandidatePort = tcpPort;
      session.offerMaxSize = maxSize ? { maxWidth: maxSize.maxWidth, maxHeight: maxSize.maxHeight } : null;
      session.fps = request.fps;
      const answer = await api('/api/offer', 'POST', request);
      session.id = answer.sessionID;
      if (generation !== version) {
        retire(session);
        return;
      }
      notifyNativeSession(session.id);
      startLiveness();
      await pc.setRemoteDescription({ type: 'answer', sdp: answer.sdp });
      if (generation !== version) return;
      const restoredVolume = normalizeVolume(prefs.volume);
      const wantAudioNow = Boolean(prefs.audio) && restoredVolume > 0;
      video.volume = Math.min(1, restoredVolume / 100);
      video.muted = !wantAudioNow;
      onAudioOutputSync?.();
      logAudioDiag('reconnect-restore', {
        enabled: wantAudioNow,
        volume: restoredVolume,
        hasSession: Boolean(session.id),
      });
      onSessionReady?.();
      setAudioControlsDisabled(false);
      ensureVideoPlaying();
    } catch (error) {
      if (generation !== version) return;
      retire(current);
      current = null;
      resetRemoteCursor();
      if (error.status === 401 || error.authRequired) {
        suppressAutoReconnect = true;
        clearAutoReconnect(true);
        ov()?.showAuth();
      } else if (error.code === 'session-locked') {
        suppressAutoReconnect = true;
        clearAutoReconnect(true);
        ov()?.showLocked();
      } else if (error.code === 'reverse-control') {
        suppressAutoReconnect = true;
        clearAutoReconnect(true);
        ov()?.showConnection(t('conn.reverseControl', { name: host.name }), true);
        $('reconnect').hidden = $('addVirtualButton').hidden = true;
        $('switchDirection').hidden = $('keepDirection').hidden = false;
      } else if (error.code === 'DISPLAY_NOT_FOUND' && onDisplayGone && !displayGoneHandled) {
        displayGoneHandled = true;
        onDisplayGone();
      } else if (error.status && error.status >= 400 && error.status < 500) {
        suppressAutoReconnect = true;
        clearAutoReconnect(true);
        ov()?.showConnection(t('conn.failed'), true, {
          context: 'WebRTC signaling',
          error: error.detail || error.message || `HTTP ${error.status}`,
        });
      } else if (!scheduleAutoReconnect(error.detail || error.message)) {
        ov()?.showConnection(t('conn.failed'), true, {
          context: 'WebRTC signaling',
          error: error.detail || error.message || String(error),
        });
      }
    }
  }

  const unlockAutoplayAudio = () => {
    current?.tryAutoUnmute?.();
    if (current?.pc?.connectionState === 'connected' && video.paused && video.srcObject) {
      clearTimeout(pauseResumeTimer);
      pauseResumeAttempts = 0;
      current.resumeVideo?.();
    }
  };
  stage.addEventListener('pointerdown', unlockAutoplayAudio, { capture: true, passive: true });
  window.addEventListener('keydown', unlockAutoplayAudio, { capture: true, passive: true });
  video.addEventListener('pause', () => {
    const session = current;
    session?.onPresentationPause?.();
    clearTimeout(pauseResumeTimer);
    if (!session || session.pc?.connectionState !== 'connected' || document.visibilityState !== 'visible' || !video.srcObject || ov()?.hostUpdating || suppressAutoReconnect || pauseResumeAttempts >= 2) return;
    pauseResumeTimer = setTimeout(() => {
      if (current !== session || session.pc?.connectionState !== 'connected' || document.visibilityState !== 'visible' || !video.paused || !video.srcObject || ov()?.hostUpdating || suppressAutoReconnect) return;
      pauseResumeAttempts++;
      session.resumeVideo?.();
    }, 250);
  });

  video.onplaying = () => {
    clearTimeout(pauseResumeTimer);
    if (pauseResumeAttempts > 0) {
      pauseResumeTimer = setTimeout(() => {
        if (!video.paused) pauseResumeAttempts = 0;
      }, 2000);
    }
    if (ov()?.hostUpdating || video.paused || !(video.videoWidth > 0)) return;
    current?.onFirstFrame?.();
    current?.onPresentationPlaying?.();
    revealFirstFrame();
  };

  const recoverConnection = (event) => {
    void checkHost();
    if (event?.type === 'visibilitychange') current?.resetPresentationWatchdog?.();
    if (document.visibilityState !== 'visible' || ov()?.hostUpdating || suppressAutoReconnect || !getDisplay()) return;
    const state = current?.pc?.connectionState;
    if (pendingReconnect || !current || state === 'disconnected' || state === 'failed' || state === 'closed') {
      clearAutoReconnect(true);
      connect();
      return;
    }
    if (state === 'connected') {
      current.armFirstFrameWatchdog?.();
    }
    if (state === 'connected' && video.srcObject) {
      const session = current;
      clearTimeout(pauseResumeTimer);
      pauseResumeAttempts = 0;
      const playVideo = () => session.resumeVideo?.();
      if (event?.type === 'visibilitychange') {
        session.sendRaw('request-keyframe');
        if (touchViewer) {
          const activeStream = video.srcObject;
          video.srcObject = null;
          requestAnimationFrame(() => {
            if (current !== session || document.visibilityState !== 'visible') return;
            if (!video.srcObject) video.srcObject = activeStream;
            playVideo();
          });
        } else if (video.paused) {
          playVideo();
        }
        clearTimeout(foregroundWatchdog);
        readSessionVideoDiag(session.pc).then((before) => {
          if (before?.framesDecoded == null || current !== session) return;
          foregroundWatchdog = setTimeout(async () => {
            if (current !== session || document.visibilityState !== 'visible' || ov()?.hostUpdating || suppressAutoReconnect) return;
            const after = await readSessionVideoDiag(session.pc);
            if (current !== session || document.visibilityState !== 'visible') return;
            const pktsArrived = after?.packetsReceived != null && before?.packetsReceived != null
              && after.packetsReceived > before.packetsReceived;
            if (pktsArrived && after?.framesDecoded != null && after.framesDecoded <= before.framesDecoded) {
              clearAutoReconnect(true);
              connect();
            }
          }, 2500);
        });
      } else if (video.paused) {
        playVideo();
      }
    }
  };
  document.addEventListener('visibilitychange', recoverConnection);
  window.addEventListener('online', recoverConnection);

  let lastFocusRefreshAt = 0;
  const onWindowFocus = (fromOcclusion = false) => {
    void checkHost();
    if (ov()?.hostUpdating || suppressAutoReconnect || !getDisplay()) return;
    const state = current?.pc?.connectionState;
    if (pendingReconnect || !current || state === 'disconnected' || state === 'failed' || state === 'closed') {
      clearAutoReconnect(true);
      connect();
      return;
    }
    if (state === 'connected' && video.srcObject) {
      if (!panel.open) stage.focus({ preventScroll: true });
      if (video.paused) current.resumeVideo?.();
      const now = performance.now();
      if (now - lastFocusRefreshAt >= 500) {
        lastFocusRefreshAt = now;
        current.sendRaw('request-keyframe');
        current.emitDiagEvent?.(fromOcclusion ? 'occlusion_return' : 'focus_return');
      }
    }
  };

  return {
    get current() { return current; },
    getConnStates: () => ({ ice: lastIceState, conn: lastConnState }),
    getRtcStats: () => lastRtcStats,
    snapshotRtcStats,
    recordRtcStats,
    readInboundVideoDiag: readSessionVideoDiag,
    clearConnectOverlay,
    setSuppressAutoReconnect,
    resetStartupRecovery,
    resetHevcAutoFallback,
    claimTab,
    notifyDisplayChange: (name) => {
      if (current?.id) notifyNativeSession(current.id, name);
    },
    stopSession,
    watchHost,
    connect,
    onWindowFocus,
    retireOnPageHide,
  };
}
