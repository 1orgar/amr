  // ==========================================================================
  // Quick Room Frequency Response Measurement (Continuity iOS / Mac AUHAL + Auto-PEQ 64-bit)
  // ==========================================================================
  const ROOM_ISO_BANDS_HZ = [
    20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160,
    200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600,
    2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500, 16000, 20000
  ];

  let activeRoomMeasureCtx = null;
  let activeRoomMeasureStream = null;
  let activeRoomMeasureNode = null;
  let activeRoomMeasureMuteGain = null;
  let activeRoomMeasureTimer = null;
  let activeRoomPcmStreamId = '';
  let activeRoomMeasureAbortFn = null;
  let roomWsRpcSeq = 0;
  const pendingRoomWSRpcs = new Map();

  function interceptRoomAcousticWSRpc(msg) {
    if (!msg || !msg.id || !pendingRoomWSRpcs.has(String(msg.id))) {
      return false;
    }
    const reqId = String(msg.id);
    const entry = pendingRoomWSRpcs.get(reqId);
    pendingRoomWSRpcs.delete(reqId);
    clearTimeout(entry.timerId);
    if (msg.status === 'error') {
      entry.reject(new Error(msg.error || (msg.data && msg.data.message) || 'Room RPC error'));
    } else {
      entry.resolve(msg.data !== undefined ? msg.data : msg);
    }
    return true;
  }

  function requestRoomWSAction(action, params = {}, timeoutMs = 4000) {
    return new Promise((resolve, reject) => {
      if (!state.connected) {
        reject(new Error('WebSocket disconnected'));
        return;
      }
      roomWsRpcSeq += 1;
      const reqId = `room_rpc_${Date.now()}_${roomWsRpcSeq}`;
      const timerId = setTimeout(() => {
        if (pendingRoomWSRpcs.has(reqId)) {
          pendingRoomWSRpcs.delete(reqId);
          reject(new Error(`Timeout waiting for ${action}`));
        }
      }, timeoutMs);
      pendingRoomWSRpcs.set(reqId, { resolve, reject, timerId });
      const sent = send({
        id: reqId,
        action,
        params
      });
      if (sent !== true) {
        pendingRoomWSRpcs.delete(reqId);
        clearTimeout(timerId);
        reject(new Error('Failed to send WebSocket message'));
      }
    });
  }

  function packRoomPcmBinaryPacket(streamId, samplesFloat32Subarray) {
    const headerLen = 44; // 8 bytes "AMRPCM01" + 36 bytes ASCII streamId
    const byteLen = headerLen + samplesFloat32Subarray.byteLength;
    const buf = new ArrayBuffer(byteLen);
    const u8 = new Uint8Array(buf);
    const magic = 'AMRPCM01';
    for (let i = 0; i < 8; i++) {
      u8[i] = magic.charCodeAt(i);
    }
    const cleanId = String(streamId || '').slice(0, 36);
    for (let i = 0; i < cleanId.length; i++) {
      u8[8 + i] = cleanId.charCodeAt(i) & 0x7f;
    }
    const view = new DataView(buf, headerLen);
    for (let i = 0; i < samplesFloat32Subarray.length; i++) {
      view.setFloat32(i * 4, samplesFloat32Subarray[i], true);
    }
    return buf;
  }

  function canUseDirectBrowserGetUserMedia() {
    return Boolean(
      typeof window !== 'undefined' &&
      window.isSecureContext !== false &&
      typeof navigator !== 'undefined' &&
      navigator.mediaDevices &&
      typeof navigator.mediaDevices.getUserMedia === 'function'
    );
  }

  function roomDbToSvgPoints(valuesDb) {
    if (!Array.isArray(valuesDb) || valuesDb.length === 0) return '';
    const count = valuesDb.length;
    const width = 360;
    const midY = 56; // 0 dB
    const scalePerDb = 3.1; // +-16 dB fits 6..106 inside 112px viewBox
    const pts = [];
    for (let i = 0; i < count; i++) {
      const x = count > 1 ? ((i / (count - 1)) * width) : 0;
      const clampedDb = Math.max(-16, Math.min(16, Number(valuesDb[i]) || 0));
      const y = midY - clampedDb * scalePerDb;
      pts.push(`${x.toFixed(1)},${y.toFixed(1)}`);
    }
    return pts.join(' ');
  }

  function defaultHarmanTargetCurveDb() {
    return ROOM_ISO_BANDS_HZ.map((f) => {
      if (f <= 55) return 3.2;
      if (f < 180) {
        const t = Math.log10(f / 55) / Math.log10(180 / 55);
        return 3.2 * (1 - t);
      }
      if (f <= 1200) return 0;
      const oct = Math.log2(f / 1200);
      return Math.max(-3.0, -0.65 * oct);
    });
  }

  function renderRoomEqChart(profile, liveMeasuredOverrideDb = null) {
    const lineTarget = document.getElementById('room-eq-line-target');
    const lineMeasured = document.getElementById('room-eq-line-measured');
    const lineCorrected = document.getElementById('room-eq-line-corrected');
    const bandsListEl = document.getElementById('room-eq-bands-list');

    const rawTarget = profile && (profile.target_curve_db || profile.target_db);
    const rawMeasured = profile && (profile.measured_response_db || profile.measured_db);
    const rawCorrected = profile && (profile.corrected_response_db || profile.corrected_db);

    const targetArr = (Array.isArray(rawTarget) && rawTarget.length > 0)
      ? rawTarget
      : defaultHarmanTargetCurveDb();
    const measuredArr = Array.isArray(liveMeasuredOverrideDb)
      ? liveMeasuredOverrideDb
      : (Array.isArray(rawMeasured) ? rawMeasured : []);
    const correctedArr = (!liveMeasuredOverrideDb && Array.isArray(rawCorrected))
      ? rawCorrected
      : [];

    if (lineTarget) lineTarget.setAttribute('points', roomDbToSvgPoints(targetArr));
    if (lineMeasured) lineMeasured.setAttribute('points', roomDbToSvgPoints(measuredArr));
    if (lineCorrected) lineCorrected.setAttribute('points', roomDbToSvgPoints(correctedArr));

    if (bandsListEl) {
      const eqBands = (profile && Array.isArray(profile.eq_bands)) ? profile.eq_bands : [];
      if (!liveMeasuredOverrideDb && eqBands.length > 0) {
        bandsListEl.innerHTML = '';
        eqBands.forEach((b) => {
          if (!b || b.enabled === false) return;
          const f = Number(b.frequency_hz || b.frequencyHz || 0);
          const g = Number(b.gain_db || b.gainDB || 0);
          const q = Number(b.q || 1);
          const freqStr = f >= 1000 ? `${(f / 1000).toFixed(f % 1000 === 0 ? 0 : 1)}${IS_EN ? 'k' : 'к'}` : `${Math.round(f)}`;
          const pill = document.createElement('span');
          pill.className = 'room-eq-band-pill';
          pill.textContent = IS_EN
            ? `${freqStr}Hz ${g >= 0 ? '+' : ''}${g.toFixed(1)}dB Q${q.toFixed(1)}`
            : `${freqStr}Гц ${g >= 0 ? '+' : ''}${g.toFixed(1)}дБ Q${q.toFixed(1)}`;
          bandsListEl.appendChild(pill);
        });
        bandsListEl.classList.remove('hidden');
      } else {
        bandsListEl.classList.add('hidden');
        bandsListEl.innerHTML = '';
      }
    }
  }

  function updateRoomAcousticUI(raw, options = {}) {
    if (!raw || typeof raw !== 'object') return;
    const payload = (raw.room_acoustic && typeof raw.room_acoustic === 'object') ? raw.room_acoustic : raw;
    if (payload.status === 'error' && payload.message) {
      showToast(String(payload.message));
      return;
    }

    if (payload.enabled !== undefined) {
      state.roomAcoustic.enabled = Boolean(payload.enabled);
    }
    if (payload.is_test_signal_playing !== undefined) {
      state.roomAcoustic.is_test_signal_playing = Boolean(payload.is_test_signal_playing);
    }
    if (payload.is_server_measuring !== undefined) {
      state.roomAcoustic.is_server_measuring = Boolean(payload.is_server_measuring);
    }
    if (Array.isArray(payload.input_microphones)) {
      state.roomAcoustic.input_microphones = payload.input_microphones;
    }
    if (payload.active_profile_id !== undefined) {
      state.roomAcoustic.active_profile_id = String(payload.active_profile_id || '');
    }
    if (Array.isArray(payload.profiles)) {
      state.roomAcoustic.profiles = payload.profiles;
    }
    if (payload.active_profile !== undefined) {
      state.roomAcoustic.active_profile = payload.active_profile || null;
    } else if (Array.isArray(state.roomAcoustic.profiles)) {
      state.roomAcoustic.active_profile = state.roomAcoustic.profiles.find(
        (p) => p && String(p.id) === state.roomAcoustic.active_profile_id
      ) || null;
    }

    const activeProf = state.roomAcoustic.active_profile;
    state.roomIsPlayingTestSignal = Boolean(state.roomAcoustic.is_test_signal_playing);
    state.roomActiveProfileId = String(state.roomAcoustic.active_profile_id || '');
    state.roomCorrectionActive = Boolean(state.roomAcoustic.enabled && activeProf);
    state.roomProfileName = activeProf && activeProf.name ? String(activeProf.name) : '';

    // Seamless Continuity Microphone Reconnect Reconciliation:
    // If iOS showed the Continuity Microphone screen (temporarily pausing the PWA WebSocket) and the PWA just reconnected:
    if (state.roomAcoustic.is_server_measuring && !activeRoomMeasureCtx) {
      state.isMeasuringRoom = true;
      state.isServerMicMeasuring = true;
      const progWrap = document.getElementById('room-measure-progress-wrap');
      const stopBtn = document.getElementById('btn-stop-room-measure');
      if (progWrap) progWrap.classList.remove('hidden');
      if (stopBtn) stopBtn.classList.remove('hidden');
    } else if (!state.roomAcoustic.is_server_measuring && state.isServerMicMeasuring) {
      const startedMs = Number(state.serverMicMeasureStartedAt || 0);
      const completedSec = Number(payload.last_measurement_completed_at || 0);
      const activeUpdatedSec = activeProf ? Number(activeProf.updated_at || activeProf.updatedAt || 0) : 0;
      const prevUpdatedSec = Number(state.serverMicPrevUpdatedAt || 0);
      const recentServerErr = payload.last_measurement_error ? String(payload.last_measurement_error) : '';

      // Avoid prematurely clearing right after pressing Start before start_mac_room_measurement reaches Mac (< 1.2s)
      if (!startedMs || (Date.now() - startedMs > 1200) || completedSec * 1000 >= startedMs - 1000 || recentServerErr) {
        state.isMeasuringRoom = false;
        state.isServerMicMeasuring = false;
        state.serverMicMeasureStartedAt = 0;
        const progWrap = document.getElementById('room-measure-progress-wrap');
        const stopBtn = document.getElementById('btn-stop-room-measure');
        if (progWrap) progWrap.classList.add('hidden');
        if (stopBtn) stopBtn.classList.add('hidden');

        if (recentServerErr) {
          showToast(recentServerErr);
        } else if (
          (startedMs > 0 && completedSec * 1000 >= startedMs - 2000) ||
          (activeUpdatedSec > 0 && activeUpdatedSec > prevUpdatedSec + 0.01)
        ) {
          showToast(IS_EN
            ? 'Room measurement complete — Auto-PEQ profile saved & synced to iCloud'
            : 'Замер АЧХ завершён — профиль Auto-PEQ сохранён и синхронизирован с iCloud');
        }
      }
    }

    if (
      !state.roomIsPlayingTestSignal &&
      !state.roomAcoustic.is_server_measuring &&
      state.isMeasuringRoom &&
      !activeRoomMeasureCtx &&
      !state.isServerMicMeasuring &&
      (!state.nativePickerOpenedAt || (Date.now() - state.nativePickerOpenedAt > 2500))
    ) {
      state.isMeasuringRoom = false;
      state.awaitingNativeRoomFilePicker = false;
      const progWrap = document.getElementById('room-measure-progress-wrap');
      const stopBtn = document.getElementById('btn-stop-room-measure');
      if (progWrap) progWrap.classList.add('hidden');
      if (stopBtn) stopBtn.classList.add('hidden');
    }

    const badgeEl = document.getElementById('room-eq-status-badge');
    const toggleBtn = document.getElementById('btn-room-eq-toggle');
    const selectEl = document.getElementById('room-profile-select');
    const micSourceRowEl = document.getElementById('room-mic-source-row');
    const micSourceSelectEl = document.getElementById('room-mic-source-select');
    const delBtn = document.getElementById('btn-delete-room-profile');
    const descEl = document.getElementById('room-eq-desc');
    const startLabelEl = document.getElementById('btn-start-room-measure-label');
    const pinkBtnEl = document.getElementById('btn-toggle-pink-noise');
    const pinkBtnLabelEl = document.getElementById('btn-toggle-pink-noise-label');
    const uploadBtnEl = document.getElementById('btn-upload-room-audio');

    const hasProfiles = Array.isArray(state.roomAcoustic.profiles) && state.roomAcoustic.profiles.length > 0;
    const isActive = Boolean(state.roomAcoustic.enabled && activeProf);
    const canControlRoomEq = (state.allowRoomMeasurement !== false) || (state.allowDspPresetSelection !== false);

    if (badgeEl) {
      badgeEl.classList.remove('authentic', 'neutral', 'warning');
      if (state.isMeasuringRoom || state.roomAcoustic.is_test_signal_playing) {
        badgeEl.classList.add('warning');
        badgeEl.textContent = IS_EN ? 'MEASURING...' : 'ЗАМЕР АЧХ...';
      } else if (isActive) {
        badgeEl.classList.add('authentic');
        badgeEl.textContent = IS_EN ? 'ACTIVE • CLOUD' : 'АКТИВНА • CLOUD';
      } else {
        badgeEl.classList.add('neutral');
        badgeEl.textContent = hasProfiles ? (IS_EN ? 'BYPASS' : 'ВЫКЛ') : (IS_EN ? 'NO PROFILE' : 'НЕТ ЗАМЕРА');
      }
    }

    if (toggleBtn) {
      toggleBtn.disabled = !hasProfiles || !canControlRoomEq;
      toggleBtn.classList.toggle('active', isActive);
      toggleBtn.setAttribute('aria-pressed', isActive ? 'true' : 'false');
      toggleBtn.textContent = isActive ? (IS_EN ? 'On' : 'Вкл') : (IS_EN ? 'Off' : 'Выкл');
    }

    if (selectEl) {
      selectEl.innerHTML = '';
      if (!hasProfiles) {
        const emptyOpt = document.createElement('option');
        emptyOpt.value = '';
        emptyOpt.textContent = IS_EN ? 'No room profiles yet' : 'Нет профилей замера';
        selectEl.appendChild(emptyOpt);
        selectEl.disabled = true;
      } else {
        selectEl.disabled = !canControlRoomEq;
        state.roomAcoustic.profiles.forEach((p) => {
          if (!p || !p.id) return;
          const opt = document.createElement('option');
          opt.value = String(p.id);
          const bandsCnt = Array.isArray(p.eq_bands) ? p.eq_bands.length : 0;
          opt.textContent = `${p.name || (IS_EN ? 'Room' : 'Комната')} (${bandsCnt} PEQ)`;
          selectEl.appendChild(opt);
        });
        selectEl.value = state.roomActiveProfileId || '';
      }
    }

    if (delBtn) {
      delBtn.classList.toggle('hidden', !activeProf || state.allowRoomMeasurement === false);
    }

    const canLiveGetUserMedia = canUseDirectBrowserGetUserMedia();
    const serverMics = Array.isArray(state.roomAcoustic.input_microphones)
      ? state.roomAcoustic.input_microphones
        .filter((m) => m && m.uid)
        .slice()
        .sort((a, b) => {
          const aCont = Boolean(a.is_continuity_ios);
          const bCont = Boolean(b.is_continuity_ios);
          if (aCont !== bCont) return aCont ? -1 : 1;
          const aDef = Boolean(a.is_default);
          const bDef = Boolean(b.is_default);
          if (aDef !== bDef) return aDef ? -1 : 1;
          return String(a.name || a.uid).localeCompare(String(b.name || b.uid));
        })
      : [];

    if (micSourceSelectEl) {
      const prevChoice = state.selectedRoomMicSource || micSourceSelectEl.value || '';
      micSourceSelectEl.innerHTML = '';
      if (serverMics.length > 0) {
        serverMics.forEach((m) => {
          const opt = document.createElement('option');
          opt.value = `mac:${m.uid}`;
          const tag = m.is_continuity_ios
            ? (IS_EN ? ' • iOS Continuity' : ' • Continuity iOS')
            : (m.is_default ? (IS_EN ? ' • Mac Default' : ' • Mac') : '');
          opt.textContent = `${m.name || m.uid}${tag}`;
          micSourceSelectEl.appendChild(opt);
        });
      }
      if (canLiveGetUserMedia) {
        const bOpt = document.createElement('option');
        bOpt.value = 'browser';
        bOpt.textContent = IS_EN ? 'This Browser Microphone' : 'Микрофон этого устройства (браузер)';
        micSourceSelectEl.appendChild(bOpt);
      } else if (serverMics.length === 0) {
        const fallbackOpt = document.createElement('option');
        fallbackOpt.value = 'mac_default';
        fallbackOpt.textContent = IS_EN ? 'Continuity / Mac Microphone' : 'Микрофон Continuity / Mac';
        micSourceSelectEl.appendChild(fallbackOpt);
      }

      const validValues = Array.from(micSourceSelectEl.options).map((o) => o.value);
      const continuityMic = serverMics.find((m) => m && m.is_continuity_ios);
      const defMic = continuityMic || serverMics.find((m) => m && m.is_default) || serverMics[0];
      if (state.userManuallySelectedRoomMic && prevChoice && validValues.includes(prevChoice)) {
        micSourceSelectEl.value = prevChoice;
      } else if (defMic && validValues.includes(`mac:${defMic.uid}`)) {
        micSourceSelectEl.value = `mac:${defMic.uid}`;
      } else if (prevChoice && validValues.includes(prevChoice)) {
        micSourceSelectEl.value = prevChoice;
      } else if (validValues.length > 0) {
        micSourceSelectEl.value = validValues[0];
      }
      state.selectedRoomMicSource = micSourceSelectEl.value;
      micSourceSelectEl.disabled = state.allowRoomMeasurement === false || state.isMeasuringRoom;
    }
    if (micSourceRowEl) {
      micSourceRowEl.classList.toggle('hidden', state.allowRoomMeasurement === false);
    }

    if (startLabelEl) {
      startLabelEl.textContent = IS_EN ? 'Quick Mic Measure' : 'Быстрый замер микрофоном';
    }
    if (pinkBtnEl) {
      const noiseActive = Boolean(state.roomIsPlayingTestSignal && !state.isMeasuringRoom);
      pinkBtnEl.classList.toggle('active', noiseActive);
      pinkBtnEl.disabled = state.allowRoomMeasurement === false || state.isMeasuringRoom;
      if (pinkBtnLabelEl) {
        pinkBtnLabelEl.textContent = noiseActive
          ? (IS_EN ? 'Stop Noise' : 'Стоп шум')
          : (IS_EN ? 'Pink Noise' : 'Розовый шум');
      }
    }
    if (uploadBtnEl) {
      uploadBtnEl.classList.remove('hidden');
      uploadBtnEl.disabled = state.allowRoomMeasurement === false || state.isMeasuringRoom;
    }

    if (descEl && !state.isMeasuringRoom) {
      if (activeProf) {
        const preGain = Number(activeProf.preamp_gain_db !== undefined ? activeProf.preamp_gain_db : (activeProf.preampGainDB || 0));
        const micLabel = activeProf.measured_on_device || activeProf.mic_device_name || activeProf.micDeviceName || 'iOS Mic';
        descEl.textContent = isActive
          ? `Активен профиль «${activeProf.name}» (${micLabel} • Headroom ${preGain.toFixed(1)} дБ • синхронизирован с iCloud Drive).`
          : `Профиль «${activeProf.name}» сохранён в облаке (${micLabel}). Нажмите «Вкл» для активации 64-bit Auto-PEQ.`;
      } else {
        descEl.textContent = 'Сядьте в точку прослушивания с iPhone / iPad: Mac дождётся готовности микрофона, подаст эталонный розовый шум на АС и построит 64-bit Auto-PEQ фильтр с синхронизацией в iCloud.';
      }
    }

    if (!state.isMeasuringRoom) {
      renderRoomEqChart(activeProf);
    }
    if (!options.skipPermissionsSync) {
      applyDeviceCapabilityPermissionsUI({ fromRoomAcousticUI: true });
    }

    if (!options.skipSignalRefresh) {
      updateSignalPathDetails();
    }
  }

  function releaseLocalWebAudioRoomHardware() {
    if (activeRoomMeasureTimer) {
      clearInterval(activeRoomMeasureTimer);
      activeRoomMeasureTimer = null;
    }
    if (activeRoomMeasureNode) {
      try {
        if (activeRoomMeasureNode.port) activeRoomMeasureNode.port.onmessage = null;
        activeRoomMeasureNode.onaudioprocess = null;
        activeRoomMeasureNode.disconnect();
      } catch (_) {}
      activeRoomMeasureNode = null;
    }
    if (activeRoomMeasureMuteGain) {
      try { activeRoomMeasureMuteGain.disconnect(); } catch (_) {}
      activeRoomMeasureMuteGain = null;
    }
    if (activeRoomMeasureStream) {
      try {
        activeRoomMeasureStream.getTracks().forEach((tr) => tr.stop());
      } catch (_) {}
      activeRoomMeasureStream = null;
    }
    if (activeRoomMeasureCtx) {
      try { activeRoomMeasureCtx.close(); } catch (_) {}
      activeRoomMeasureCtx = null;
    }
  }

  function stopRoomMeasurementSession(sendStopToServer = true) {
    const wasServerMeasuring = Boolean(state.isServerMicMeasuring);
    const activeStreamId = activeRoomPcmStreamId;
    const abortFn = activeRoomMeasureAbortFn;
    activeRoomPcmStreamId = '';
    activeRoomMeasureAbortFn = null;
    state.isMeasuringRoom = false;
    state.isServerMicMeasuring = false;
    state.serverMicMeasureStartedAt = 0;
    state.awaitingNativeRoomFilePicker = false;
    state.nativePickerOpenedAt = 0;

    releaseLocalWebAudioRoomHardware();
    if (typeof abortFn === 'function') {
      try { abortFn(); } catch (_) {}
    }

    if (sendStopToServer && state.connected) {
      if (wasServerMeasuring) {
        send({ action: 'cancel_mac_room_measurement' });
      } else if (activeStreamId) {
        send({ action: 'abort_pwa_room_pcm_stream', params: { stream_id: activeStreamId } });
      } else {
        send({ action: 'stop_room_test_signal' });
      }
    }
    const progWrap = document.getElementById('room-measure-progress-wrap');
    const stopBtn = document.getElementById('btn-stop-room-measure');
    if (progWrap) progWrap.classList.add('hidden');
    if (stopBtn) stopBtn.classList.add('hidden');
    updateRoomAcousticUI(state.roomAcoustic, { skipSignalRefresh: true });
  }

  function openRoomAudioFilePicker() {
    if (state.allowRoomMeasurement === false) {
      showToast('Быстрое измерение АЧХ отключено для этого устройства в настройках Mac');
      return;
    }
    const fileInput = document.getElementById('room-mic-file-input');
    if (!fileInput) return;
    fileInput.value = '';
    fileInput.click();
  }

  function startServerMacMicrophoneMeasurement(micUid = '') {
    if (state.allowRoomMeasurement === false) {
      showToast('Быстрое измерение АЧХ отключено для этого устройства в настройках Mac');
      return;
    }
    const dateLabel = new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
    const outLabel = state.audioDeviceName || (IS_EN ? 'Room' : 'Комната');
    const profName = `${outLabel} (${dateLabel})`;

    const prevProf = state.roomAcoustic && state.roomAcoustic.active_profile;
    state.isMeasuringRoom = true;
    state.isServerMicMeasuring = true;
    state.serverMicMeasureStartedAt = Date.now();
    state.serverMicPrevUpdatedAt = prevProf ? Number(prevProf.updated_at || prevProf.updatedAt || 0) : 0;

    const progWrap = document.getElementById('room-measure-progress-wrap');
    const progFill = document.getElementById('room-measure-progress-fill');
    const statusTxt = document.getElementById('room-measure-status-text');
    const stopBtn = document.getElementById('btn-stop-room-measure');
    if (progWrap) progWrap.classList.remove('hidden');
    if (progFill) progFill.style.width = '5%';
    if (statusTxt) {
      statusTxt.textContent = IS_EN
        ? 'Connecting microphone & warming up stream...'
        : 'Подключение и инициализация микрофона...';
    }
    if (stopBtn) stopBtn.classList.remove('hidden');
    applyDeviceCapabilityPermissionsUI();

    const sent = send({
      action: 'start_mac_room_measurement',
      params: {
        microphone_uid: micUid,
        name: profName
      }
    });
    if (sent !== true) {
      stopRoomMeasurementSession(false);
      showToast(IS_EN ? 'No connection to AMR Mac server' : 'Нет соединения с сервером AMR на Mac');
    }
  }

  function handleServerRoomMeasurementProgress(data) {
    if (!data || typeof data !== 'object') return;
    const progWrap = document.getElementById('room-measure-progress-wrap');
    const progFill = document.getElementById('room-measure-progress-fill');
    const statusTxt = document.getElementById('room-measure-status-text');
    const stopBtn = document.getElementById('btn-stop-room-measure');

    if (data.error) {
      stopRoomMeasurementSession(false);
      showToast(String(data.error));
      return;
    }

    if (data.completed) {
      state.isMeasuringRoom = false;
      state.isServerMicMeasuring = false;
      state.serverMicMeasureStartedAt = 0;
      if (progFill) progFill.style.width = '100%';
      if (progWrap) progWrap.classList.add('hidden');
      if (stopBtn) stopBtn.classList.add('hidden');
      applyDeviceCapabilityPermissionsUI();
      showToast(IS_EN
        ? 'Room measurement complete — Auto-PEQ profile saved & synced to iCloud'
        : 'Замер АЧХ завершён — профиль Auto-PEQ сохранён и синхронизирован с iCloud');
      return;
    }

    if (data.is_measuring) {
      state.isMeasuringRoom = true;
      state.isServerMicMeasuring = true;
      if (!state.serverMicMeasureStartedAt) {
        state.serverMicMeasureStartedAt = Date.now();
      }
      if (progWrap) progWrap.classList.remove('hidden');
      if (stopBtn) stopBtn.classList.remove('hidden');
      if (progFill && Number.isFinite(Number(data.progress))) {
        progFill.style.width = `${Math.max(4, Math.min(100, Number(data.progress)))}%`;
      }
      if (statusTxt && data.status_text) {
        statusTxt.textContent = String(data.status_text);
      }
      if (Array.isArray(data.live_bands_db) && data.live_bands_db.length > 0) {
        renderRoomEqChart(null, data.live_bands_db);
      }
    }
  }

  function computeLivePreviewBandsFromAnalyser(analyser, freqBins, sampleRate) {
    analyser.getFloatFrequencyData(freqBins);
    const nyquist = sampleRate / 2;
    const binHz = nyquist / analyser.frequencyBinCount;
    const instantDb = new Array(ROOM_ISO_BANDS_HZ.length).fill(0);
    for (let b = 0; b < ROOM_ISO_BANDS_HZ.length; b++) {
      const fc = ROOM_ISO_BANDS_HZ[b];
      const fLow = fc / 1.122462;
      const fHigh = fc * 1.122462;
      const kStart = Math.max(1, Math.floor(fLow / binHz));
      const kEnd = Math.min(freqBins.length - 1, Math.ceil(fHigh / binHz));
      let powerSum = 0;
      let count = 0;
      for (let k = kStart; k <= kEnd; k++) {
        const db = freqBins[k];
        if (Number.isFinite(db) && db > -150) {
          powerSum += Math.pow(10, db / 10);
          count += 1;
        }
      }
      const avgPower = count > 0 ? (powerSum / count) : 1e-12;
      const pinkWeighted = avgPower * fc;
      instantDb[b] = 10 * Math.log10(Math.max(pinkWeighted, 1e-15));
    }
    let midSum = 0;
    let midCnt = 0;
    for (let i = 11; i <= 20; i++) {
      midSum += instantDb[i];
      midCnt += 1;
    }
    const midRef = midCnt > 0 ? (midSum / midCnt) : 0;
    return instantDb.map((v, idx) => {
      const f = ROOM_ISO_BANDS_HZ[idx];
      const memsComp = f < 45 ? Math.min(4.2, 2.8 * Math.log2(45 / Math.max(f, 18))) : 0;
      return (v - midRef) + memsComp;
    });
  }

  async function uploadFullRawPcmToServerHTTP(fullPcmBuffer, sampleRate, profName, deviceLabel, applyMems) {
    const qs = new URLSearchParams({
      sample_rate: String(Math.round(sampleRate)),
      mems: applyMems ? '1' : '0',
      name: profName,
      device_name: deviceLabel,
      device_id: state.deviceId
    });
    const resp = await fetch(`/api/room-measurement/pcm?${qs.toString()}`, {
      method: 'POST',
      headers: buildDeviceAuthHeaders({
        'Content-Type': 'application/octet-stream'
      }),
      body: fullPcmBuffer.buffer
    });
    const json = await resp.json();
    if (!resp.ok || json.status === 'error') {
      throw new Error(json.error || json.message || (IS_EN ? 'Failed to analyze PCM room stream' : 'Не удалось обработать PCM-поток замера АЧХ'));
    }
    return json;
  }

  async function startLiveWebAudioRoomMeasurement() {
    if (state.allowRoomMeasurement === false) {
      showToast('Быстрое измерение АЧХ отключено для этого устройства в настройках Mac');
      return;
    }
    const micSourceSelectEl = document.getElementById('room-mic-source-select');
    const selectedSource = (micSourceSelectEl && micSourceSelectEl.value)
      ? micSourceSelectEl.value
      : (state.selectedRoomMicSource || '');

    if (!canUseDirectBrowserGetUserMedia() || selectedSource.startsWith('mac:') || selectedSource === 'mac_default') {
      const uid = selectedSource.startsWith('mac:') ? selectedSource.slice(4) : '';
      startServerMacMicrophoneMeasurement(uid);
      return;
    }

    const progWrap = document.getElementById('room-measure-progress-wrap');
    const progFill = document.getElementById('room-measure-progress-fill');
    const statusTxt = document.getElementById('room-measure-status-text');
    const stopBtn = document.getElementById('btn-stop-room-measure');

    let cancelled = false;
    activeRoomMeasureAbortFn = () => {
      cancelled = true;
    };

    state.isMeasuringRoom = true;
    state.isServerMicMeasuring = false;
    if (progWrap) progWrap.classList.remove('hidden');
    if (progFill) progFill.style.width = '4%';
    if (stopBtn) stopBtn.classList.remove('hidden');
    if (statusTxt) {
      statusTxt.textContent = IS_EN
        ? 'Initializing browser microphone...'
        : 'Инициализация микрофона браузера...';
    }
    applyDeviceCapabilityPermissionsUI();

    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: {
          echoCancellation: false,
          noiseSuppression: false,
          autoGainControl: false,
          channelCount: 1
        }
      });
      if (cancelled || !state.isMeasuringRoom) {
        stream.getTracks().forEach((tr) => tr.stop());
        return;
      }
      activeRoomMeasureStream = stream;

      const trackLabel = (stream.getAudioTracks()[0] && stream.getAudioTracks()[0].label)
        ? String(stream.getAudioTracks()[0].label)
        : '';
      const lowerTrackLabel = trackLabel.toLowerCase();
      const isCalibrationMic = (
        lowerTrackLabel.includes('umik') ||
        lowerTrackLabel.includes('imm-6') ||
        lowerTrackLabel.includes('measurement') ||
        lowerTrackLabel.includes('earthworks') ||
        lowerTrackLabel.includes('ecm8000')
      );
      const applyMems = !isCalibrationMic;

      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      const ctx = new AudioCtx({ latencyHint: 'interactive' });
      activeRoomMeasureCtx = ctx;
      if (ctx.state === 'suspended') {
        await ctx.resume();
      }
      if (cancelled || !state.isMeasuringRoom) {
        stopRoomMeasurementSession(false);
        return;
      }

      const sampleRate = ctx.sampleRate || 48000;
      const source = ctx.createMediaStreamSource(stream);
      const analyser = ctx.createAnalyser();
      analyser.fftSize = 8192;
      analyser.smoothingTimeConstant = 0.25;
      source.connect(analyser);

      const silentGain = ctx.createGain();
      silentGain.gain.value = 0;
      silentGain.connect(ctx.destination);
      activeRoomMeasureMuteGain = silentGain;

      let onPcmChunk = null;
      let workletAttached = false;
      if (ctx.audioWorklet && typeof ctx.audioWorklet.addModule === 'function' && typeof window.AudioWorkletNode === 'function') {
        try {
          await ctx.audioWorklet.addModule('/room-pcm-worklet.js');
          if (!cancelled && state.isMeasuringRoom) {
            const workletNode = new window.AudioWorkletNode(ctx, 'amr-room-pcm-capture');
            workletNode.port.onmessage = (ev) => {
              if (onPcmChunk && ev && ev.data) {
                onPcmChunk(ev.data instanceof Float32Array ? ev.data : new Float32Array(ev.data));
              }
            };
            source.connect(workletNode);
            workletNode.connect(silentGain);
            activeRoomMeasureNode = workletNode;
            workletAttached = true;
          }
        } catch (_) {
          workletAttached = false;
        }
      }

      if (!workletAttached && !cancelled && state.isMeasuringRoom) {
        const scriptNode = ctx.createScriptProcessor(4096, 1, 1);
        scriptNode.onaudioprocess = (ev) => {
          if (!onPcmChunk) return;
          const inputData = ev.inputBuffer.getChannelData(0);
          if (inputData && inputData.length > 0) {
            onPcmChunk(new Float32Array(inputData));
          }
        };
        source.connect(scriptNode);
        scriptNode.connect(silentGain);
        activeRoomMeasureNode = scriptNode;
      }

      const ambientRms = await new Promise((resolve) => {
        let nonZeroBlocks = 0;
        let rmsAccum = 0;
        let rmsCount = 0;
        const gateStart = performance.now();

        onPcmChunk = (chunk) => {
          if (cancelled || !state.isMeasuringRoom) {
            resolve(0.0001);
            return;
          }
          let sumSq = 0;
          let peak = 0;
          for (let i = 0; i < chunk.length; i++) {
            const v = chunk[i];
            if (Number.isFinite(v)) {
              const av = Math.abs(v);
              if (av > peak) peak = av;
              sumSq += v * v;
            }
          }
          const rms = chunk.length > 0 ? Math.sqrt(sumSq / chunk.length) : 0;
          if (peak > 1e-6) {
            nonZeroBlocks += 1;
            rmsAccum += rms;
            rmsCount += 1;
          } else {
            nonZeroBlocks = 0;
          }
          if (nonZeroBlocks >= 3 || (performance.now() - gateStart) >= 3200) {
            onPcmChunk = null;
            resolve(rmsCount > 0 ? (rmsAccum / rmsCount) : 0.0001);
          }
        };

        setTimeout(() => {
          if (onPcmChunk) {
            onPcmChunk = null;
            resolve(rmsCount > 0 ? (rmsAccum / rmsCount) : 0.0001);
          }
        }, 3300);
      });

      if (cancelled || !state.isMeasuringRoom) {
        stopRoomMeasurementSession(false);
        return;
      }

      const dateLabel = new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
      const outLabel = state.audioDeviceName || (IS_EN ? 'Room' : 'Комната');
      const profName = `${outLabel} (${dateLabel})`;
      const deviceLabel = trackLabel
        ? `${state.deviceName || 'Web PWA'} (${trackLabel.slice(0, 28)})`
        : (state.deviceName || 'Web PWA Mic');
      const streamId = generateUUIDv4();
      activeRoomPcmStreamId = streamId;

      if (progFill) progFill.style.width = '10%';
      if (statusTxt) {
        statusTxt.textContent = IS_EN
          ? 'Starting calibrated Pink Noise on Mac...'
          : 'Запуск эталонного розового шума (-14 dBFS)...';
      }

      let isDlnaTransport = Boolean(state.isDlnaActive);
      try {
        const beginAck = await requestRoomWSAction('begin_pwa_room_pcm_stream', {
          stream_id: streamId,
          sample_rate: sampleRate,
          name: profName,
          device_name: deviceLabel,
          mems_compensation: applyMems,
          duration: 42
        }, 5000);
        if (beginAck && typeof beginAck.is_dlna_active === 'boolean') {
          isDlnaTransport = beginAck.is_dlna_active;
        }
      } catch (_) {
        send({
          action: 'start_room_test_signal',
          params: { duration: 42, keep_alive_on_disconnect: true }
        });
      }

      if (cancelled || !state.isMeasuringRoom) {
        stopRoomMeasurementSession(true);
        return;
      }

      const noiseAckAt = performance.now();
      const minSettleMs = isDlnaTransport ? 1650 : 750;
      const maxWaitMs = isDlnaTransport ? 4800 : 3000;
      const rt60ExtraSettleMs = 350;
      const arrivalThresholdRms = Math.max(ambientRms * 1.85, 0.00014);

      if (progFill) progFill.style.width = '16%';
      if (statusTxt) {
        statusTxt.textContent = IS_EN
          ? 'Waiting for Pink Noise acoustic arrival & room field stabilization...'
          : 'Стабилизация розового шума в комнате...';
      }

      await new Promise((resolve) => {
        let energyBlocks = 0;
        let arrivalLockedAt = 0;

        onPcmChunk = (chunk) => {
          if (cancelled || !state.isMeasuringRoom) {
            onPcmChunk = null;
            resolve();
            return;
          }
          let sumSq = 0;
          for (let i = 0; i < chunk.length; i++) {
            const v = chunk[i];
            if (Number.isFinite(v)) sumSq += v * v;
          }
          const rms = chunk.length > 0 ? Math.sqrt(sumSq / chunk.length) : 0;
          const nowMs = performance.now();
          const sinceAck = nowMs - noiseAckAt;

          if (rms >= arrivalThresholdRms) {
            energyBlocks += 1;
          } else if (energyBlocks > 0) {
            energyBlocks -= 1;
          }

          if (!arrivalLockedAt && energyBlocks >= 3 && sinceAck >= minSettleMs) {
            arrivalLockedAt = nowMs;
          }

          if ((arrivalLockedAt > 0 && (nowMs - arrivalLockedAt) >= rt60ExtraSettleMs) || sinceAck >= maxWaitMs) {
            onPcmChunk = null;
            resolve();
          }
        };

        setTimeout(() => {
          if (onPcmChunk) {
            onPcmChunk = null;
            resolve();
          }
        }, maxWaitMs + 250);
      });

      if (cancelled || !state.isMeasuringRoom) {
        stopRoomMeasurementSession(true);
        return;
      }

      const captureDurationSec = 6.0;
      const targetSamples = Math.round(sampleRate * captureDurationSec);
      const fullPcmBuffer = new Float32Array(targetSamples);
      const streamBatchSize = 16384;
      let capturedSamples = 0;
      let streamedOffset = 0;
      let streamAllChunksOk = true;
      const freqBins = new Float32Array(analyser.frequencyBinCount);

      activeRoomMeasureTimer = setInterval(() => {
        if (cancelled || !state.isMeasuringRoom) return;
        const frac = Math.min(1, capturedSamples / Math.max(1, targetSamples));
        const pct = Math.round(20 + frac * 74);
        if (progFill) progFill.style.width = `${pct}%`;
        const remSec = Math.max(0, ((targetSamples - capturedSamples) / sampleRate)).toFixed(1);
        if (statusTxt) {
          statusTxt.textContent = IS_EN
            ? `Streaming full raw PCM (${remSec}s)...`
            : `Запись полного PCM-потока (${remSec} с)...`;
        }
        const liveCurve = computeLivePreviewBandsFromAnalyser(analyser, freqBins, sampleRate);
        renderRoomEqChart(null, liveCurve);
      }, 85);

      await new Promise((resolve) => {
        onPcmChunk = (chunk) => {
          if (cancelled || !state.isMeasuringRoom) {
            onPcmChunk = null;
            resolve();
            return;
          }
          const remaining = targetSamples - capturedSamples;
          if (remaining <= 0) {
            onPcmChunk = null;
            resolve();
            return;
          }
          const toCopy = Math.min(remaining, chunk.length);
          fullPcmBuffer.set(chunk.subarray(0, toCopy), capturedSamples);
          capturedSamples += toCopy;

          while (
            streamAllChunksOk &&
            (capturedSamples - streamedOffset >= streamBatchSize || capturedSamples >= targetSamples) &&
            streamedOffset < capturedSamples
          ) {
            const endIdx = Math.min(capturedSamples, streamedOffset + streamBatchSize);
            const sub = fullPcmBuffer.subarray(streamedOffset, endIdx);
            const packet = packRoomPcmBinaryPacket(streamId, sub);
            if (typeof sendBinary === 'function' && sendBinary(packet)) {
              streamedOffset = endIdx;
            } else {
              streamAllChunksOk = false;
              break;
            }
          }

          if (capturedSamples >= targetSamples) {
            onPcmChunk = null;
            resolve();
          }
        };

        setTimeout(() => {
          if (onPcmChunk) {
            onPcmChunk = null;
            resolve();
          }
        }, Math.round(captureDurationSec * 1000) + 4000);
      });

      releaseLocalWebAudioRoomHardware();

      if (cancelled || !state.isMeasuringRoom) {
        stopRoomMeasurementSession(true);
        return;
      }

      const validPcm = capturedSamples >= targetSamples
        ? fullPcmBuffer
        : fullPcmBuffer.subarray(0, capturedSamples);

      if (validPcm.length < 24000) {
        stopRoomMeasurementSession(true);
        showToast(IS_EN
          ? 'Microphone stream interrupted before enough samples were captured'
          : 'Запись микрофона прервана — недостаточно аудиосэмплов для анализа АЧХ');
        return;
      }

      if (progFill) progFill.style.width = '96%';
      if (statusTxt) {
        statusTxt.textContent = IS_EN
          ? 'Computing 4096-pt Welch vDSP FFT...'
          : 'Расчёт 4096-pt Welch vDSP FFT...';
      }

      let finalizedPayload = null;
      if (streamAllChunksOk && streamedOffset === validPcm.length && state.connected) {
        try {
          finalizedPayload = await requestRoomWSAction('finalize_pwa_room_pcm_stream', {
            stream_id: streamId,
            expected_samples: validPcm.length,
            sample_rate: sampleRate,
            name: profName,
            device_name: deviceLabel,
            mems_compensation: applyMems
          }, 6000);
        } catch (_) {
          finalizedPayload = null;
        }
      }

      if (!finalizedPayload) {
        const uploadedJson = await uploadFullRawPcmToServerHTTP(
          validPcm,
          sampleRate,
          profName,
          deviceLabel,
          applyMems
        );
        finalizedPayload = uploadedJson.room_acoustic || uploadedJson;
      }

      activeRoomPcmStreamId = '';
      activeRoomMeasureAbortFn = null;
      state.isMeasuringRoom = false;
      if (progFill) progFill.style.width = '100%';
      if (progWrap) progWrap.classList.add('hidden');
      if (stopBtn) stopBtn.classList.add('hidden');
      updateRoomAcousticUI(finalizedPayload);
      showToast(IS_EN
        ? 'Room measurement complete — Auto-PEQ saved & synced to iCloud'
        : 'Замер АЧХ завершён — профиль Auto-PEQ сохранён и синхронизирован с iCloud');
    } catch (err) {
      stopRoomMeasurementSession(false);
      if (err && (
        err.name === 'NotAllowedError' ||
        err.name === 'PermissionDeniedError'
      )) {
        showToast(IS_EN
          ? 'Microphone access denied in browser'
          : 'Доступ к микрофону в браузере запрещён');
        return;
      }
      startServerMacMicrophoneMeasurement('');
    }
  }

  async function handleUploadedRoomAudioFile(file) {
    if (!file) {
      stopRoomMeasurementSession(true);
      return;
    }
    send({ action: 'stop_room_test_signal' });
    const progWrap = document.getElementById('room-measure-progress-wrap');
    const progFill = document.getElementById('room-measure-progress-fill');
    const statusTxt = document.getElementById('room-measure-status-text');
    if (progWrap) progWrap.classList.remove('hidden');
    if (progFill) progFill.style.width = '80%';
    if (statusTxt) {
      statusTxt.textContent = 'Расчёт 4096-pt vDSP FFT и синтез 64-bit Auto-PEQ на Mac...';
    }

    try {
      const rawName = String(file.name || 'capture.m4a');
      const dotIdx = rawName.lastIndexOf('.');
      const ext = dotIdx >= 0 ? rawName.slice(dotIdx + 1).toLowerCase() : 'm4a';
      const dateLabel = new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
      const outLabel = state.audioDeviceName || 'Комната';
      const profName = `${outLabel} (${dateLabel})`;

      const qs = new URLSearchParams({
        ext,
        name: profName,
        device_name: state.deviceName || 'iPhone / iPad Mic',
        device_id: state.deviceId
      });
      const resp = await fetch(`/api/room-measurement/analyze?${qs.toString()}`, {
        method: 'POST',
        headers: buildDeviceAuthHeaders({
          'Content-Type': file.type || 'application/octet-stream'
        }),
        body: file
      });
      const json = await resp.json();
      stopRoomMeasurementSession(false);
      if (!resp.ok || json.status === 'error') {
        showToast(json.error || json.message || 'Не удалось распознать аудиозапись микрофона');
        return;
      }
      updateRoomAcousticUI(json.room_acoustic || json);
      showToast('Профиль АЧХ комнаты создан и синхронизирован с iCloud');
    } catch (err) {
      stopRoomMeasurementSession(false);
      showToast('Ошибка отправки записи микрофона на Mac');
    }
  }

  function setupRoomAcousticControls() {
    const toggleBtn = document.getElementById('btn-room-eq-toggle');
    const selectEl = document.getElementById('room-profile-select');
    const micSourceSelectEl = document.getElementById('room-mic-source-select');
    const delBtn = document.getElementById('btn-delete-room-profile');
    const startBtn = document.getElementById('btn-start-room-measure');
    const pinkBtn = document.getElementById('btn-toggle-pink-noise');
    const uploadBtn = document.getElementById('btn-upload-room-audio');
    const stopBtn = document.getElementById('btn-stop-room-measure');
    const fileInput = document.getElementById('room-mic-file-input');

    renderRoomEqChart(null);

    if (micSourceSelectEl) {
      micSourceSelectEl.addEventListener('change', () => {
        state.userManuallySelectedRoomMic = true;
        state.selectedRoomMicSource = micSourceSelectEl.value;
      });
    }

    if (toggleBtn) {
      toggleBtn.addEventListener('click', () => {
        if (state.allowRoomMeasurement === false && state.allowDspPresetSelection === false) {
          showToast(IS_EN
            ? 'Room EQ control is disabled for this device on Mac'
            : 'Управление коррекцией комнаты отключено для этого устройства в настройках Mac');
          updateRoomAcousticUI(state.roomAcoustic);
          return;
        }
        triggerHaptic('toggle');
        const nextEnabled = !(state.roomAcoustic && state.roomAcoustic.enabled);
        send({
          action: 'set_room_correction_enabled',
          params: { enabled: nextEnabled }
        });
      });
    }

    if (selectEl) {
      selectEl.addEventListener('change', () => {
        if (state.allowRoomMeasurement === false && state.allowDspPresetSelection === false) {
          showToast(IS_EN
            ? 'Room EQ profile selection is disabled for this device on Mac'
            : 'Выбор профиля АЧХ отключён для этого устройства в настройках Mac');
          updateRoomAcousticUI(state.roomAcoustic);
          return;
        }
        if (!selectEl.value) return;
        triggerHaptic('light');
        send({
          action: 'select_room_profile',
          params: { profile_id: selectEl.value }
        });
      });
    }

    if (delBtn) {
      delBtn.addEventListener('click', () => {
        const prof = state.roomAcoustic && state.roomAcoustic.active_profile;
        if (!prof || !prof.id) return;
        triggerHaptic('light');
        send({
          action: 'delete_room_profile',
          params: { profile_id: prof.id }
        });
        showToast(`Профиль «${prof.name || 'АЧХ'}» удалён`);
      });
    }

    if (startBtn) {
      startBtn.addEventListener('click', () => {
        triggerHaptic('light');
        startLiveWebAudioRoomMeasurement();
      });
    }

    if (pinkBtn) {
      pinkBtn.addEventListener('click', () => {
        if (state.allowRoomMeasurement === false) {
          showToast('Измерение АЧХ отключено для этого устройства в настройках Mac');
          return;
        }
        triggerHaptic('toggle');
        if (state.roomIsPlayingTestSignal) {
          send({ action: 'stop_room_test_signal' });
        } else {
          send({ action: 'start_room_test_signal', params: { duration: 45, keep_alive_on_disconnect: true } });
        }
      });
    }

    if (uploadBtn) {
      uploadBtn.addEventListener('click', () => {
        triggerHaptic('light');
        openRoomAudioFilePicker();
      });
    }

    if (stopBtn) {
      stopBtn.addEventListener('click', () => {
        triggerHaptic('light');
        stopRoomMeasurementSession(true);
      });
    }

    if (fileInput) {
      fileInput.addEventListener('change', (e) => {
        state.awaitingNativeRoomFilePicker = false;
        const f = e.target.files && e.target.files[0];
        if (f) {
          handleUploadedRoomAudioFile(f);
        } else {
          stopRoomMeasurementSession(true);
        }
      });

      fileInput.addEventListener('cancel', () => {
        state.awaitingNativeRoomFilePicker = false;
        if (state.isMeasuringRoom || state.roomIsPlayingTestSignal || (state.roomAcoustic && state.roomAcoustic.is_test_signal_playing)) {
          stopRoomMeasurementSession(true);
        }
      });

      window.addEventListener('focus', () => {
        if (!state.awaitingNativeRoomFilePicker) return;
        setTimeout(() => {
          if (state.awaitingNativeRoomFilePicker && (!fileInput.files || fileInput.files.length === 0)) {
            state.awaitingNativeRoomFilePicker = false;
            if (state.isMeasuringRoom || state.roomIsPlayingTestSignal || (state.roomAcoustic && state.roomAcoustic.is_test_signal_playing)) {
              stopRoomMeasurementSession(true);
            }
          }
        }, 700);
      });
    }
  }
