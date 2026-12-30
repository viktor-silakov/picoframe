import { api } from './api.js';
import { resolveOfferMaxSize } from './display-mode.js';
import { t } from './i18n.js';
import { canSwapCtrlCmd } from './input.js';
import { formatDropSummary } from './rtc-stats.js';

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
  onClipboardToggle,
  getViewOnly,
  setViewOnly,
  getCurtain,
  setCurtain,
  getCurtainGlass,
  setCurtainGlass,
  onBgPowerSaveChange,
  onTakeScreenshot,
  onToggleRecording,
  getRecordingState,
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
      session.appliedBgFps = mode.fps;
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

  const toggleGrid = el('div', null, 'engToggleGrid');
  if (!touchViewer) {
    segmentedField(
      toggleGrid,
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

  const checkField = (parent, id, label, checked, title, onChange) => {
    const row = el('label', null, 'field engCheckField');
    if (title) row.title = title;
    const box = document.createElement('input');
    box.type = 'checkbox';
    box.id = id;
    box.className = 'engCheckbox';
    box.checked = Boolean(checked);
    box.addEventListener('change', () => onChange(box.checked, box));
    row.append(el('span', label), box);
    parent.append(row);
    return box;
  };

  checkField(toggleGrid, 'statsHudToggle', t('panel.statsHud'), prefs.hud, '', (checked) => {
    const currentPrefs = getPrefs();
    if (!currentPrefs) return;
    currentPrefs.hud = checked;
    save();
    refreshHud();
  });

  checkField(
    toggleGrid,
    'muteHostAudioToggle',
    'Mute host',
    prefs.muteHostAudio,
    'Mute speakers on the remote Mac while streaming audio to this viewer',
    (checked) => {
      const currentPrefs = getPrefs();
      if (!currentPrefs) return;
      const nextMuteHost = Boolean(checked);
      currentPrefs.muteHostAudio = nextMuteHost;
      save();
      updateLiveStream?.({ muteHostAudio: nextMuteHost }, (session) => {
        session.muteHostAudio = nextMuteHost;
      });
    },
  );

  checkField(
    toggleGrid,
    'sharedClipboardToggle',
    'Shared clipboard',
    prefs.sharedClipboard !== false,
    'Sync clipboard text automatically between this device and the remote Mac',
    (checked) => {
      const currentPrefs = getPrefs();
      if (!currentPrefs) return;
      const nextClip = Boolean(checked);
      currentPrefs.sharedClipboard = nextClip;
      save();
      onClipboardToggle?.(nextClip);
      updateLiveStream?.({ clipboardSync: nextClip }, (session) => {
        session.clipboardSync = nextClip;
      });
    },
  );

  checkField(
    toggleGrid,
    'viewOnlyToggle',
    'View only',
    getViewOnly?.(),
    'Observe the remote desktop without sending mouse or keyboard input',
    (checked) => {
      setViewOnly?.(checked);
    },
  );

  if (host?.platform === 'macos') {
    const curtainCheck = checkField(
      toggleGrid,
      'privacyCurtainToggle',
      'Privacy curtain',
      getCurtain?.(),
      'Black out the remote Mac physical display (Ctrl+Opt+Esc on host to exit)',
      () => {
        setCurtain?.(curtainCheck.checked);
      },
    );
    checkField(
      toggleGrid,
      'curtainGlassToggle',
      'Glass curtain',
      getCurtainGlass?.(),
      'Show a heavily blurred live picture on the remote Mac instead of black. Black hides more.',
      (checked) => {
        void setCurtainGlass?.(checked);
      },
    );
  }

  checkField(
    toggleGrid,
    'lockOnDisconnectToggle',
    'Lock on exit',
    prefs.lockOnDisconnect,
    'Lock the remote host when this session disconnects',
    (checked) => {
      const currentPrefs = getPrefs();
      if (!currentPrefs) return;
      const nextLock = Boolean(checked);
      currentPrefs.lockOnDisconnect = nextLock;
      save();
      updateLiveStream?.({ lockOnDisconnect: nextLock }, (session) => {
        session.lockOnDisconnect = nextLock;
      });
    },
  );

  checkField(
    toggleGrid,
    'bgPowerSaveToggle',
    'BG power save',
    prefs.bgPowerSave !== false,
    'Lower stream FPS when this window is unfocused or occluded',
    (checked) => {
      const currentPrefs = getPrefs();
      if (!currentPrefs) return;
      currentPrefs.bgPowerSave = Boolean(checked);
      save();
      onBgPowerSaveChange?.();
    },
  );

  if (canSwapCtrlCmd(host?.platform, touchViewer)) {
    segmentedField(
      toggleGrid,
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
      toggleGrid,
      t('panel.hdr'),
      [
        ['off', t('panel.off')],
        ['on', t('panel.on')],
      ],
      prefs.hdr ? 'on' : 'off',
      (v) => preference('hdr', v === 'on'),
    );
  }

  wrap.append(toggleGrid);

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
  const telemetryGrid = el('div', null, 'engTelemetryGrid');
  function metricCard(label, extraClass = '') {
    const card = el('div', null, extraClass ? `engMetric ${extraClass}` : 'engMetric');
    const lbl = el('div', label, 'engMetricLabel');
    const main = el('div', '—', 'engMetricMain');
    const sub = el('div', '', 'engMetricSub');
    card.append(lbl, main, sub);
    telemetryGrid.append(card);
    return { card, main, sub };
  }
  const transportCard = metricCard('Transport');
  const videoCard = metricCard('Video');
  const freezesCard = metricCard('Freezes');
  const lossCard = metricCard('Loss & Recovery');
  const bitrateCard = metricCard('Bitrate');
  const pipelineCard = metricCard('Pipeline');

  const audioBar = el('div', null, 'engAudioBar');
  const audioLabel = el('span', 'Audio', 'engMetricLabel');
  const audioMain = el('span', '—', 'engAudioVal');
  audioBar.append(audioLabel, audioMain);
  telemetryGrid.append(audioBar);
  wrap.append(telemetryGrid);

  // --- ACTIONS ---
  sectionHeader(wrap, 'Actions');
  const sysActionDefs = [
    ['Lock', 'lock', 'Host locked'],
    ['Wake', 'wake', 'Display woken'],
    ...(host?.platform === 'macos' || !host?.platform
      ? [
          ['Spaces', 'mission-control', 'Mission Control toggled'],
          ['Spotlight', 'spotlight', 'Spotlight toggled'],
        ]
      : []),
  ];
  const sysActionRow = el('div', null, 'engActionRow');
  for (const [label, action, okToast] of sysActionDefs) {
    const btn = el('button', label, 'engActionBtn');
    btn.type = 'button';
    btn.onclick = async () => {
      btn.disabled = true;
      try {
        await api('/api/system/action', 'POST', { action });
        showToast?.(okToast, 1800);
      } catch (err) {
        showToast?.(err?.message || `${label} failed`, 2400);
      } finally {
        btn.disabled = false;
      }
    };
    sysActionRow.append(btn);
  }
  wrap.append(sysActionRow);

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

  // --- CAPTURE ---
  sectionHeader(wrap, 'Capture');
  const captureRow = el('div', null, 'engActionRow');
  const screenshotBtn = el('button', 'Screenshot', 'engActionBtn');
  screenshotBtn.id = 'screenshotBtn';
  screenshotBtn.type = 'button';
  screenshotBtn.onclick = () => {
    onTakeScreenshot?.();
  };
  const recState = getRecordingState?.() || { active: false, label: 'Record' };
  const recordBtn = el('button', recState.active ? recState.label : 'Record', 'engActionBtn');
  recordBtn.id = 'recordBtn';
  recordBtn.type = 'button';
  if (recState.active) recordBtn.classList.add('is-recording');
  recordBtn.onclick = () => {
    onToggleRecording?.();
  };
  captureRow.append(screenshotBtn, recordBtn);
  wrap.append(captureRow);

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
  let lastAudioLost = null;
  let lastAudioJitterMs = null;
  let lastRecvMbps = null;
  let lastRttMs = null;
  let lastProto = '';
  let lastNetJitterMs = null;
  let lastJitterMs = null;
  let lastDecodeMs = null;
  let lastDecoded = null;
  let lastCodec = '';
  let lastRes = '';
  let lastFps = null;
  let lastDropped = null;
  let lastFreezeCount = null;
  let lastFreezeSec = null;
  let activeFreezeCount = 0;
  let activeFreezeSec = 0;
  let lastFreezeBumpAt = 0;
  let synthFreezeCount = 0;
  let synthFreezeSec = 0;
  let lastPacketsLost = null;
  let lastLossPct = null;
  let lastNack = null;
  let lastPli = null;
  let lastKeyFrames = null;

  const isVisible = (session) =>
    document.visibilityState === 'visible' &&
    session === getCurrent() &&
    panel.open &&
    wrap.isConnected;

  const join = (...values) => values.filter(Boolean).join(' · ');

  const setTone = (node, tone) => {
    node.classList.toggle('is-warn', tone === 'warn');
    node.classList.toggle('is-bad', tone === 'bad');
  };

  function renderTelemetry() {
    // 1. Transport
    const protoText = lastProto ? lastProto.toUpperCase() : (lastSender?.iceNominated ? 'ICE' : '');
    const rttText = Number.isFinite(lastRttMs) ? `${Math.round(lastRttMs)} ms RTT` : '';
    transportCard.main.textContent = join(protoText, rttText) || 'Connecting…';
    transportCard.sub.textContent = Number.isFinite(lastNetJitterMs)
      ? `net jitter ${lastNetJitterMs.toFixed(1)} ms`
      : '—';
    setTone(
      transportCard.main,
      !Number.isFinite(lastRttMs) ? '' : lastRttMs >= 150 ? 'bad' : lastRttMs >= 80 ? 'warn' : '',
    );

    // 2. Video
    const decodeCap = getCurrent()?.decodeFpsCap ?? null;
    const codecText = (lastCodec || lastSender?.codec || '').toUpperCase();
    const fpsText = Number.isFinite(lastFps)
      ? `${Math.round(lastFps)} fps`
      : (lastSender?.fps ? `${lastSender.fps} fps` : '');
    videoCard.main.textContent = join(fpsText, codecText) || 'Waiting…';
    const decodeCapText = Number.isFinite(decodeCap) ? `CPU cap ${decodeCap} fps` : '';
    videoCard.sub.textContent = join(lastRes, decodeCapText) || '—';

    // 3. Freezes
    const hasNativeFreeze = Number.isFinite(lastFreezeCount);
    const fCount = hasNativeFreeze ? activeFreezeCount : synthFreezeCount;
    const fSec = hasNativeFreeze ? activeFreezeSec : synthFreezeSec;
    const fDurText = fSec >= 10 ? `${fSec.toFixed(1)}s` : `${fSec.toFixed(2)}s`;
    freezesCard.main.textContent = `${fCount} · ${fDurText}`;
    const dropText = formatDropSummary(lastDropped, lastPacketsLost, decodeCap);
    const avgFreezeText = fCount > 0 ? `avg ${Math.round((fSec / fCount) * 1000)} ms` : 'smooth';
    freezesCard.sub.textContent = join(dropText, avgFreezeText);
    const sinceFreezeMs = lastFreezeBumpAt > 0 ? (performance.now() - lastFreezeBumpAt) : Infinity;
    setTone(freezesCard.main, sinceFreezeMs < 5000 ? 'bad' : sinceFreezeMs < 30000 ? 'warn' : '');

    // 4. Loss & Recovery
    const lossPctText = Number.isFinite(lastLossPct) ? `${lastLossPct.toFixed(1)}%` : '0.0%';
    const lostCntText = Number.isFinite(lastPacketsLost) ? `${lastPacketsLost} lost` : '0 lost';
    lossCard.main.textContent = `${lossPctText} (${lostCntText})`;
    const recParts = [];
    if (Number.isFinite(lastNack)) recParts.push(`nack ${lastNack}`);
    if (Number.isFinite(lastPli)) recParts.push(`pli ${lastPli}`);
    if (Number.isFinite(lastKeyFrames)) recParts.push(`kf ${lastKeyFrames}`);
    lossCard.sub.textContent = recParts.join(' · ') || '—';
    setTone(
      lossCard.main,
      !Number.isFinite(lastLossPct) ? '' : lastLossPct >= 3 ? 'bad' : lastLossPct >= 0.5 ? 'warn' : '',
    );

    // 5. Bitrate
    const rxText = Number.isFinite(lastRecvMbps) ? `${lastRecvMbps.toFixed(1)} Mbps rx` : '—';
    bitrateCard.main.textContent = rxText;
    const encText = Number.isFinite(lastSender?.appliedBitrateKbps) && lastSender.appliedBitrateKbps > 0
      ? `enc ${(lastSender.appliedBitrateKbps / 1000).toFixed(1)}M`
      : (Number.isFinite(lastSender?.targetBitrateBps) && lastSender.targetBitrateBps > 0
        ? `bwe ${(lastSender.targetBitrateBps / 1e6).toFixed(1)}M`
        : '');
    const capText = Number.isFinite(lastSender?.maxBitrateKbps) && lastSender.maxBitrateKbps > 0
      ? `cap ${(lastSender.maxBitrateKbps / 1000).toFixed(0)}M`
      : '';
    bitrateCard.sub.textContent = join(encText, capText) || '—';

    // 6. Pipeline (Jitter Buffer + Decode Time + TX/Dec frames)
    const jbText = Number.isFinite(lastJitterMs) ? `jb ${lastJitterMs.toFixed(1)} ms` : '';
    const decMsText = Number.isFinite(lastDecodeMs) ? `dec ${lastDecodeMs.toFixed(1)} ms` : '';
    pipelineCard.main.textContent = join(jbText, decMsText) || '—';
    const framesText = lastSender?.framesSent != null && lastDecoded != null
      ? `tx ${lastSender.framesSent} / dec ${lastDecoded}`
      : (lastDecoded != null ? `dec ${lastDecoded}` : '');
    pipelineCard.sub.textContent = framesText || '—';
    setTone(
      pipelineCard.main,
      Number.isFinite(lastDecodeMs) && lastDecodeMs >= 16 ? 'warn' : '',
    );

    // 7. Audio bar
    if (lastSender) {
      if (!lastSender.audioEnabled) {
        audioMain.textContent = 'OFF · 0 pkt/s';
      } else {
        const rateText = Number.isFinite(lastAudioPps)
          ? `Opus · ${Math.round(lastAudioPps)} pkt/s`
          : `Opus · ${lastSender.audioPacketsSent ?? 0} pkts`;
        const aJbText = Number.isFinite(lastAudioJitterMs) ? `jb ${lastAudioJitterMs.toFixed(1)} ms` : '';
        const aLostText = Number.isFinite(lastAudioLost) && lastAudioLost > 0 ? `${lastAudioLost} lost` : '';
        const hostMutedText = lastSender.hostAudioMuted ? 'host muted' : '';
        audioMain.textContent = join(rateText, aJbText, aLostText, hostMutedText);
      }
    } else {
      audioMain.textContent = '—';
    }
  }

  async function readSender(session) {
    if (samplingSender || !session?.id || session.pc.connectionState !== 'connected' || !isVisible(session)) return;
    samplingSender = true;
    const hadSessionCurtain = Boolean(session.curtain);
    try {
      const record = await api('/api/sessions/' + encodeURIComponent(session.id) + '/stats');
      if (!isVisible(session)) return;
      if (hadSessionCurtain && record?.hostCurtainActive === false && getCurtain?.()) {
        session.curtain = false;
        setCurtain?.(false, { syncHost: false });
        showToast?.('Privacy curtain exited on host', 3000);
      }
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
    let inbound = null;
    let audioInbound = null;
    for (const r of report.values()) {
      if (r.type !== 'inbound-rtp') continue;
      if (r.kind === 'video' || r.mediaType === 'video') inbound = r;
      else if (r.kind === 'audio' || r.mediaType === 'audio') audioInbound = r;
    }
    if (audioInbound) {
      lastAudioLost = Number.isFinite(audioInbound.packetsLost) ? audioInbound.packetsLost : null;
      lastAudioJitterMs = Number.isFinite(audioInbound.jitter) ? audioInbound.jitter * 1000 : null;
    }
    if (!inbound) return;
    const codec = report.get(inbound.codecId)?.mimeType?.split('/')[1] || '';
    const transport = report.get(inbound.transportId);
    const pair = transport ? report.get(transport.selectedCandidatePairId) : null;
    const localCand = pair ? report.get(pair.localCandidateId) : null;
    const remoteCand = pair ? report.get(pair.remoteCandidateId) : null;
    const proto = localCand?.protocol || remoteCand?.protocol || '';
    lastProto = proto === 'tcp' ? 'ICE-TCP' : proto === 'udp' ? 'UDP' : proto;
    lastRttMs = Number.isFinite(pair?.currentRoundTripTime) ? pair.currentRoundTripTime * 1000 : null;
    lastNetJitterMs = Number.isFinite(inbound.jitter) ? inbound.jitter * 1000 : null;
    lastCodec = codec;
    lastRes = inbound.frameWidth && inbound.frameHeight ? `${inbound.frameWidth}×${inbound.frameHeight}` : '';
    lastFps = Number.isFinite(inbound.framesPerSecond) ? inbound.framesPerSecond : null;
    lastDropped = Number.isFinite(inbound.framesDropped) ? inbound.framesDropped : null;
    lastDecoded = Number.isFinite(inbound.framesDecoded) ? inbound.framesDecoded : null;
    lastPacketsLost = Number.isFinite(inbound.packetsLost) ? inbound.packetsLost : null;
    lastNack = Number.isFinite(inbound.nackCount) ? inbound.nackCount : null;
    lastPli = Number.isFinite(inbound.pliCount) ? inbound.pliCount : null;
    lastKeyFrames = Number.isFinite(inbound.keyFramesDecoded) ? inbound.keyFramesDecoded : null;

    let dDecFrames = 0;
    let dLost = 0;
    let dDropped = 0;
    if (previousReceiver) {
      const dt = (inbound.timestamp - previousReceiver.timestamp) / 1000;
      const bits = (inbound.bytesReceived - previousReceiver.bytesReceived) * 8;
      if (dt > 0 && bits >= 0) lastRecvMbps = bits / 1e6 / dt;
      const dJbDelay = (inbound.jitterBufferDelay ?? 0) - (previousReceiver.jitterBufferDelay ?? 0);
      const dJbCount = (inbound.jitterBufferEmittedCount ?? 0) - (previousReceiver.jitterBufferEmittedCount ?? 0);
      if (dJbCount > 0 && dJbDelay >= 0) lastJitterMs = (dJbDelay / dJbCount) * 1000;
      const dDecTime = (inbound.totalDecodeTime ?? 0) - (previousReceiver.totalDecodeTime ?? 0);
      dDecFrames = (inbound.framesDecoded ?? 0) - (previousReceiver.framesDecoded ?? 0);
      if (dDecFrames > 0 && dDecTime >= 0) lastDecodeMs = (dDecTime / dDecFrames) * 1000;
      dLost = Math.max(0, (inbound.packetsLost ?? 0) - (previousReceiver.packetsLost ?? 0));
      dDropped = Math.max(0, (inbound.framesDropped ?? 0) - (previousReceiver.framesDropped ?? 0));
      const dRecv = Math.max(0, (inbound.packetsReceived ?? 0) - (previousReceiver.packetsReceived ?? 0));
      const dTot = dLost + dRecv;
      if (dTot > 0) lastLossPct = (dLost / dTot) * 100;
      else if (dLost === 0 && dt > 0) lastLossPct = 0;
      if (!Number.isFinite(inbound.freezeCount) && dt >= 0.4 && dDecFrames === 0 && dRecv > 0) {
        synthFreezeCount += 1;
        synthFreezeSec += dt;
        lastFreezeBumpAt = performance.now();
      }
    }
    if (Number.isFinite(inbound.freezeCount)) {
      const curSec = Number.isFinite(inbound.totalFreezesDuration) ? inbound.totalFreezesDuration : 0;
      if (lastFreezeCount !== null && inbound.freezeCount > lastFreezeCount) {
        const dFrz = inbound.freezeCount - lastFreezeCount;
        const dSec = lastFreezeSec !== null ? Math.max(0, curSec - lastFreezeSec) : 0;
        const isActiveStream = (lastFps !== null && lastFps >= 8) || dDecFrames >= 5 || dLost > 0 || dDropped > 0 || (lastRttMs !== null && lastRttMs >= 80);
        if (isActiveStream) {
          activeFreezeCount += dFrz;
          activeFreezeSec += dSec;
          lastFreezeBumpAt = performance.now();
        }
      }
      lastFreezeCount = inbound.freezeCount;
      lastFreezeSec = curSec;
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
    lastAudioLost = null;
    lastAudioJitterMs = null;
    lastRecvMbps = null;
    lastRttMs = null;
    lastProto = '';
    lastNetJitterMs = null;
    lastJitterMs = null;
    lastDecodeMs = null;
    lastDecoded = null;
    lastCodec = '';
    lastRes = '';
    lastFps = null;
    lastDropped = null;
    lastFreezeCount = null;
    lastFreezeSec = null;
    activeFreezeCount = 0;
    activeFreezeSec = 0;
    lastFreezeBumpAt = 0;
    synthFreezeCount = 0;
    synthFreezeSec = 0;
    lastPacketsLost = null;
    lastLossPct = null;
    lastNack = null;
    lastPli = null;
    lastKeyFrames = null;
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
