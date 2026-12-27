import { api } from './api.js';
import { resolveOfferMaxSize } from './display-mode.js';
import { t } from './i18n.js';
import { canSwapCtrlCmd } from './input.js';

export function formatNetworkPath(path) {
  if (!path) return '';
  if (path === 'direct') return 'Direct';
  if (path === 'peer-relay') return 'Peer relay';
  if (path.startsWith('relay:')) {
    const region = path.slice(6).trim();
    return region ? 'DERP (' + region + ')' : 'DERP';
  }
  return '';
}

export function el(tag, text, css) {
  const n = document.createElement(tag);
  if (text) n.textContent = text;
  if (css) n.className = css;
  return n;
}

export function segmentedField(parent, label, choices, selected, onChange) {
  const row = el('div', null, 'field');
  const group = el('div', null, 'segmented');
  group.setAttribute('role', 'group');
  group.setAttribute('aria-label', label);
  const buttons = [];
  for (const choice of choices) {
    const [value, title, disabled = false] = choice;
    const button = el('button', title);
    button.type = 'button';
    button.disabled = Boolean(disabled);
    button.setAttribute('aria-pressed', String(value === selected));
    button.onclick = () => {
      if (button.disabled) return;
      for (const item of buttons) item.setAttribute('aria-pressed', String(item === button));
      onChange(value);
    };
    buttons.push(button);
    group.append(button);
  }
  row.append(el('span', label), group);
  parent.append(row);
  return row;
}

function sectionHeader(parent, title) {
  parent.append(el('div', title, 'engSectionTitle'));
}

export function renderStreamPanel({
  panel,
  content,
  touchViewer,
  input,
  getHost,
  getDisplay,
  getPrefs,
  getSwapCtrlCmd,
  setSwapCtrlCmd,
  getCurrent,
  save,
  streamMode,
  syncCursorBaked,
  preference,
  updateLiveStream,
  connect,
  refreshBadges,
  refreshHud,
  subscribeRtcStats,
  getLatestRtcStats,
  closePanel,
  showToast,
}) {
  const prefs = getPrefs();
  const host = getHost();
  const hostCodecs = Array.isArray(host?.codecs)
    ? host.codecs.map((c) => String(c).toUpperCase())
    : [];
  const hasHevc = hostCodecs.includes('H265') || hostCodecs.includes('HEVC');

  const wrap = el('div', null, 'engPanel');

  // --- VIDEO ---
  sectionHeader(wrap, 'Video');

  segmentedField(
    wrap,
    'Codec',
    [
      ['auto', 'Auto'],
      ['H264', 'H.264'],
      ['H265', 'HEVC', !hasHevc],
    ],
    prefs.codec || 'auto',
    (v) => preference('codec', v),
  );

  const applyStreamControlChange = (exitedDataSaver) => {
    const currentPrefs = getPrefs();
    if (!currentPrefs) return;
    const mode = streamMode(currentPrefs);
    currentPrefs.fps = mode.fps;
    save();
    refreshBadges?.();
    const payload = {
      fps: mode.fps,
      updateBitrate: true,
      maxBitrateMbps: mode.maxBitrateMbps,
    };
    const nextMaxSize = exitedDataSaver ? resolveOfferMaxSize(touchViewer, getDisplay(), false) : null;
    if (exitedDataSaver) {
      payload.updateMaxSize = true;
      payload.maxWidth = nextMaxSize?.maxWidth ?? 0;
      payload.maxHeight = nextMaxSize?.maxHeight ?? 0;
    }
    updateLiveStream?.(payload, (session) => {
      if (exitedDataSaver) session.offerMaxSize = nextMaxSize;
      session.fps = mode.fps;
    });
  };

  const fpsCurrent = [30, 60, 90, 120].includes(Number(prefs.fpsMode)) ? String(prefs.fpsMode) : 'auto';
  const fpsRow = segmentedField(
    wrap,
    'Target FPS',
    [
      ['auto', 'Auto'],
      ['30', '30'],
      ['60', '60'],
      ['90', '90'],
      ['120', '120'],
    ],
    fpsCurrent,
    (v) => {
      const currentPrefs = getPrefs();
      if (!currentPrefs) return;
      const exitedDataSaver = Boolean(currentPrefs.dataSaver);
      currentPrefs.fpsMode = v === 'auto' ? 'auto' : Number(v);
      currentPrefs.dataSaver = false;
      applyStreamControlChange(exitedDataSaver);
    },
  );
  fpsRow.classList.add('engCompactField');

  // Max Bitrate slider (0 = Auto, 2..50 Mbps)
  const bitrateField = el('div', null, 'field engSliderField');
  const bitrateLabel = el('span', 'Max Bitrate');
  const bitrateCtrl = el('div', null, 'engSliderWrap');
  const bitrateSlider = document.createElement('input');
  bitrateSlider.type = 'range';
  bitrateSlider.min = '0';
  bitrateSlider.max = '50';
  bitrateSlider.step = '2';
  bitrateSlider.value = String(prefs.maxBitrateMbps || 0);
  bitrateSlider.className = 'engRange';
  bitrateSlider.setAttribute('aria-label', 'Max Bitrate (Mbps)');
  const formatBitrateLabel = (mbps) => (Number(mbps) <= 0 ? 'Auto' : `${Number(mbps)} Mbps`);
  const bitrateVal = el('span', formatBitrateLabel(prefs.maxBitrateMbps || 0), 'engSliderVal');
  bitrateSlider.addEventListener('input', () => {
    bitrateVal.textContent = formatBitrateLabel(bitrateSlider.value);
  });
  bitrateSlider.addEventListener('change', () => {
    const currentPrefs = getPrefs();
    if (!currentPrefs) return;
    const exitedDataSaver = Boolean(currentPrefs.dataSaver);
    const nextMbps = Number(bitrateSlider.value) || 0;
    currentPrefs.maxBitrateMbps = nextMbps;
    currentPrefs.dataSaver = false;
    applyStreamControlChange(exitedDataSaver);
  });
  bitrateCtrl.append(bitrateSlider, bitrateVal);
  bitrateField.append(bitrateLabel, bitrateCtrl);
  wrap.append(bitrateField);

  // --- INPUT & DISPLAY ---
  sectionHeader(wrap, 'Input & Display');

  if (!touchViewer) {
    segmentedField(
      wrap,
      'Cursor',
      [
        ['synced', 'Synced'],
        ['baked', 'Baked'],
      ],
      prefs.cursorMode === 'baked' ? 'baked' : 'synced',
      (v) => {
        const currentPrefs = getPrefs();
        if (!currentPrefs) return;
        currentPrefs.cursorMode = v === 'baked' ? 'baked' : 'synced';
        save();
        syncCursorBaked?.();
        updateLiveStream?.({
          showCursor: currentPrefs.cursorMode === 'baked',
        });
      },
    );
  }

  if (canSwapCtrlCmd(host?.platform, touchViewer)) {
    segmentedField(
      wrap,
      t('panel.swapCtrlCmd'),
      [
        ['off', t('panel.off')],
        ['on', t('panel.on')],
      ],
      getSwapCtrlCmd?.() ? 'on' : 'off',
      (v) => setSwapCtrlCmd?.(v === 'on'),
    );
  }

  if (getDisplay()?.hdr === true) {
    segmentedField(
      wrap,
      t('panel.hdr'),
      [
        ['off', t('panel.off')],
        ['on', t('panel.on')],
      ],
      prefs.hdr ? 'on' : 'off',
      (v) => preference('hdr', v === 'on'),
    );
  }

  segmentedField(
    wrap,
    t('panel.statsHud'),
    [
      ['off', t('panel.off')],
      ['on', t('panel.on')],
    ],
    prefs.hud ? 'on' : 'off',
    (v) => {
      const currentPrefs = getPrefs();
      if (!currentPrefs) return;
      currentPrefs.hud = v === 'on';
      save();
      refreshHud();
    },
  );

  if (host?.platform === 'windows') {
    const cadBtn = el('button', t('panel.sendCad'), 'panelActionBtn');
    cadBtn.type = 'button';
    cadBtn.onclick = () => {
      input?.sendSas?.();
      closePanel();
    };
    wrap.append(cadBtn);
  }

  // --- LIVE TELEMETRY ---
  sectionHeader(wrap, 'Telemetry');
  const readings = el('dl', null, 'readings engReadings');
  function reading(label) {
    const value = el('dd', '—');
    readings.append(el('dt', label), value);
    return value;
  }
  const transportOut = reading('Transport');
  const videoOut = reading('Video');
  const bitrateOut = reading('Bitrate');
  const bufferOut = reading('Buffer');
  const audioOut = reading('Audio');
  wrap.append(readings);

  // --- ACTIONS ---
  const actionsRow = el('div', null, 'engActions');
  const keyframeBtn = el('button', 'Force Keyframe', 'engActionBtn');
  keyframeBtn.type = 'button';
  keyframeBtn.onclick = async () => {
    const cur = getCurrent();
    if (!cur?.id) return;
    keyframeBtn.disabled = true;
    try {
      cur.sendRaw?.('request-keyframe');
      await api('/api/sessions/' + encodeURIComponent(cur.id) + '/stream', 'POST', {
        forceKeyframe: true,
      });
      showToast?.('Keyframe requested', 1800);
    } catch {
      showToast?.('Keyframe request failed', 2200);
    } finally {
      keyframeBtn.disabled = false;
    }
  };
  const reconnectBtn = el('button', 'Reconnect', 'engActionBtn');
  reconnectBtn.type = 'button';
  reconnectBtn.onclick = () => {
    closePanel();
    connect?.();
  };
  actionsRow.append(keyframeBtn, reconnectBtn);
  wrap.append(actionsRow);

  content.append(wrap);

  // Wake-on-LAN peers (preserved if host provides them)
  const wakeablePeers = host?.wakeablePeers;
  if (Array.isArray(wakeablePeers) && wakeablePeers.length > 0) {
    const wolSection = el('div', null, 'wolSection');
    wolSection.append(el('div', t('wol.section'), 'wolTitle'));
    const wolList = el('div', null, 'wolList');
    const formatLastSeen = (raw) => {
      if (!raw || typeof raw !== 'string') return '';
      const ts = Date.parse(raw);
      if (!Number.isFinite(ts) || new Date(ts).getUTCFullYear() < 2000) return '';
      const elapsed = Math.max(0, Math.floor((Date.now() - ts) / 1000));
      if (elapsed < 60) return t('time.justNow');
      if (elapsed < 3600) return t('time.minAgo', { n: Math.floor(elapsed / 60) });
      if (elapsed < 86400) return t('time.hourAgo', { n: Math.floor(elapsed / 3600) });
      return t('time.dayAgo', { n: Math.floor(elapsed / 86400) });
    };
    for (const peer of wakeablePeers) {
      if (!peer?.mac) continue;
      const row = el('div', null, 'wolRow');
      const info = el('div', null, 'wolInfo');
      const rel = formatLastSeen(peer.lastSeen);
      const meta = rel ? `${t('wol.offline')} · ${rel}` : t('wol.offline');
      info.append(el('span', peer.name || peer.mac, 'wolName'), el('span', meta, 'wolMeta'));
      const btn = el('button', t('wol.wake'), 'wolBtn');
      btn.type = 'button';
      btn.onclick = async () => {
        btn.disabled = true;
        try {
          const payload = { mac: peer.mac };
          if (peer.broadcast) payload.broadcast = peer.broadcast;
          const res = await api('/api/wake', 'POST', payload);
          const via = res?.via || getHost()?.name || '';
          showToast?.(t('wol.sentVia', { host: via }), 4000);
        } catch (error) {
          showToast?.(error?.message || t('wol.failed'), 5000);
        } finally {
          btn.disabled = false;
        }
      };
      row.append(info, btn);
      wolList.append(row);
    }
    if (wolList.childElementCount > 0) {
      wolSection.append(wolList);
      content.append(wolSection);
    }
  }

  let stopStats = null;
  let previousSession = null;
  let previousSender = null;
  let previousSenderAt = 0;
  let previousReceiver = null;
  let samplingSender = false;
  let lastSender = null;
  let lastAudioPps = null;
  let lastRecvMbps = '';
  let lastRttMs = null;
  let lastProto = '';
  let lastJitterMs = null;
  let lastDecoded = null;
  let lastCodec = '';
  let lastRes = '';
  let lastFps = null;
  let lastDropped = null;

  const isVisible = (session) =>
    document.visibilityState === 'visible' &&
    session === getCurrent() &&
    panel.open &&
    wrap.isConnected;

  const join = (...values) => values.filter(Boolean).join(' · ');

  function renderTelemetry() {
    const protoText = lastProto ? lastProto.toUpperCase() : (lastSender?.iceNominated ? 'ICE' : '');
    const rttText = Number.isFinite(lastRttMs) ? `${Math.round(lastRttMs)} ms RTT` : '';
    transportOut.textContent = join(protoText, rttText) || 'Connecting…';

    const codecText = (lastCodec || lastSender?.codec || '').toUpperCase();
    const fpsText = Number.isFinite(lastFps) ? `${Math.round(lastFps)} fps` : (lastSender?.fps ? `${lastSender.fps} fps` : '');
    const dropText = Number.isFinite(lastDropped) ? `drop ${lastDropped}` : '';
    videoOut.textContent = join(codecText, lastRes, fpsText, dropText) || 'Waiting for video…';

    const bweMbps = Number.isFinite(lastSender?.appliedBitrateKbps) && lastSender.appliedBitrateKbps > 0
      ? `enc ${(lastSender.appliedBitrateKbps / 1000).toFixed(1)} Mbps`
      : (Number.isFinite(lastSender?.targetBitrateBps) && lastSender.targetBitrateBps > 0
        ? `BWE ${(lastSender.targetBitrateBps / 1e6).toFixed(1)} Mbps`
        : '');
    const capMbps = Number.isFinite(lastSender?.maxBitrateKbps) && lastSender.maxBitrateKbps > 0
      ? `cap ${(lastSender.maxBitrateKbps / 1000).toFixed(0)}M`
      : '';
    bitrateOut.textContent = join(lastRecvMbps, bweMbps, capMbps) || '—';

    const jbText = Number.isFinite(lastJitterMs) ? `jb ${lastJitterMs.toFixed(1)} ms` : '';
    const framesText = lastSender?.framesSent != null && lastDecoded != null
      ? `tx ${lastSender.framesSent} / dec ${lastDecoded}`
      : (lastDecoded != null ? `dec ${lastDecoded}` : '');
    bufferOut.textContent = join(jbText, framesText) || '—';

    if (lastSender) {
      if (!lastSender.audioEnabled) {
        audioOut.textContent = 'OFF (0 pkt/s)';
      } else if (Number.isFinite(lastAudioPps)) {
        audioOut.textContent = `Opus ${Math.round(lastAudioPps)} pkt/s`;
      } else {
        audioOut.textContent = `Opus (${lastSender.audioPacketsSent ?? 0} pkts)`;
      }
    } else {
      audioOut.textContent = '—';
    }
  }

  async function readSender(session) {
    if (samplingSender || !session?.id || session.pc.connectionState !== 'connected' || !isVisible(session)) return;
    samplingSender = true;
    try {
      const record = await api('/api/sessions/' + encodeURIComponent(session.id) + '/stats');
      if (!isVisible(session)) return;
      const now = performance.now();
      if (previousSender && previousSenderAt > 0 && now > previousSenderAt) {
        const dt = (now - previousSenderAt) / 1000;
        const da = (record.audioPacketsSent ?? 0) - (previousSender.audioPacketsSent ?? 0);
        if (dt > 0 && da >= 0) lastAudioPps = da / dt;
      }
      lastSender = record;
      previousSender = record;
      previousSenderAt = now;
      renderTelemetry();
    } catch {
      // Keep last known telemetry on transient poll failure.
    } finally {
      samplingSender = false;
    }
  }

  function applyReceiverReport(session, report) {
    if (!isVisible(session) || !report) return;
    const inbound = [...report.values()].find(
      (r) => r.type === 'inbound-rtp' && r.kind === 'video',
    );
    if (!inbound) return;
    const codec = report.get(inbound.codecId)?.mimeType?.split('/')[1] || '';
    const transport = report.get(inbound.transportId);
    const pair = transport ? report.get(transport.selectedCandidatePairId) : null;
    const localCand = pair ? report.get(pair.localCandidateId) : null;
    const remoteCand = pair ? report.get(pair.remoteCandidateId) : null;
    const proto = localCand?.protocol || remoteCand?.protocol || '';
    lastProto = proto === 'tcp' ? 'ICE-TCP' : proto === 'udp' ? 'UDP' : proto;
    lastRttMs = Number.isFinite(pair?.currentRoundTripTime) ? pair.currentRoundTripTime * 1000 : null;
    lastCodec = codec;
    lastRes = inbound.frameWidth && inbound.frameHeight ? `${inbound.frameWidth}×${inbound.frameHeight}` : '';
    lastFps = Number.isFinite(inbound.framesPerSecond) ? inbound.framesPerSecond : null;
    lastDropped = Number.isFinite(inbound.framesDropped) ? inbound.framesDropped : null;
    lastDecoded = Number.isFinite(inbound.framesDecoded) ? inbound.framesDecoded : null;

    if (previousReceiver) {
      const dt = (inbound.timestamp - previousReceiver.timestamp) / 1000;
      const bits = (inbound.bytesReceived - previousReceiver.bytesReceived) * 8;
      if (dt > 0 && bits >= 0) lastRecvMbps = `${(bits / 1e6 / dt).toFixed(1)} Mbps`;
      const dJbDelay = (inbound.jitterBufferDelay ?? 0) - (previousReceiver.jitterBufferDelay ?? 0);
      const dJbCount = (inbound.jitterBufferEmittedCount ?? 0) - (previousReceiver.jitterBufferEmittedCount ?? 0);
      if (dJbCount > 0 && dJbDelay >= 0) lastJitterMs = (dJbDelay / dJbCount) * 1000;
    }
    previousReceiver = inbound;
    renderTelemetry();
  }

  const resetSessionStats = (session) => {
    if (session === previousSession) return;
    previousSession = session;
    previousReceiver = null;
    previousSender = null;
    previousSenderAt = 0;
    lastSender = null;
    lastAudioPps = null;
    lastRecvMbps = '';
    lastRttMs = null;
    lastProto = '';
    lastJitterMs = null;
    lastDecoded = null;
  };

  const onStatsTick = (session, report) => {
    if (!session?.id || !isVisible(session)) return;
    resetSessionStats(session);
    if (report) applyReceiverReport(session, report);
    void readSender(session);
  };

  const current = getCurrent();
  if (current) {
    resetSessionStats(current);
    const cached = getLatestRtcStats?.(current);
    if (cached) applyReceiverReport(current, cached);
    else current.pc.getStats().then((report) => applyReceiverReport(current, report)).catch(() => {});
    void readSender(current);
  }
  if (subscribeRtcStats) {
    stopStats = subscribeRtcStats(onStatsTick);
  }

  return {
    syncDataSaverUi() {},
    dispose() {
      stopStats?.();
      stopStats = null;
    },
  };
}
