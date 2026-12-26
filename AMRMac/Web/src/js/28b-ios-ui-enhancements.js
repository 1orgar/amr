  // ==========================================================================
  // v3.1.0 iOS Client UI/UX Parity Layer for Web PWA
  // 1. 3-Tab Signal Path Inspector + Overview Pills + Stereo Master Toggle +
  //    Progressive Disclosure + Instant A/B & Blind DSP Compare + Room PEQ A/B
  // 2. Sleep Timer Engine (15/30/45/60m, End of Track, End of Album, 30s Fade-Out,
  //    External TCP Amp Auto-Standby)
  // 3. Queue Options Popover & Pure-Black OLED New Playlist Modal
  // 4. Track Actions Quick Tiles & Compact 2-Tier Detail Header Chips
  // 5. StandBy Display Modes (32-Band RTA / Minimal OLED) &
  //    Tandem OLED Burn-In Shield (60s Pixel-Shift Orbit, 6s Chrome Idle, 5m Dim)
  // 6. Scroll-Safe Horizontal Touch Swipe Actions & Floating OLED Context Menu
  // 7. Global Hardware Keyboard Shortcuts
  // ==========================================================================

  // --- 1. Signal Path 3-Tab Inspector, A/B Blind Test & Room PEQ A/B ---
  const dspAbState = {
    slotAPresetId: '',
    slotBPresetId: '',
    blindActive: false,
    blindSwapped: false,
    blindRevealed: false,
    seededOnce: false
  };

  function shortenDspPresetLabel(rawName, presetId = '') {
    const pid = String(presetId || '');
    if (pid === 'builtin_passthrough') return 'Bit-Perfect';
    if (pid === 'builtin_hq_nos_r2r') return 'HQ NOS';
    if (pid === 'builtin_dsd256_sacd') return 'DSD256 7EC';
    if (pid === 'builtin_dsd256_super_metal') return 'DSD256 Super';
    if (pid === 'builtin_dsd128_transient') return 'DSD128 Trans';
    if (pid === 'builtin_dsd64_spdif') return 'DSD64 DoP';
    const clean = translateTextToEn(String(rawName || pid || 'DSP')).replace(/^★\s*/, '').trim();
    const parenIdx = clean.indexOf('(');
    if (parenIdx > 3) {
      return clean.slice(0, parenIdx).trim();
    }
    return clean.length > 18 ? `${clean.slice(0, 17)}…` : clean;
  }

  function switchSignalPathTab(tabName) {
    const validTab = (tabName === 'dsp' || tabName === 'analysis') ? tabName : 'path';
    state.signalActiveTab = validTab;
    ['path', 'dsp', 'analysis'].forEach((key) => {
      const btn = document.getElementById(`signal-tab-btn-${key}`);
      const pane = document.getElementById(`signal-tab-pane-${key}`);
      const isSelected = key === validTab;
      if (btn) {
        btn.classList.toggle('active', isSelected);
        btn.setAttribute('aria-selected', isSelected ? 'true' : 'false');
      }
      if (pane) {
        pane.classList.toggle('hidden', !isSelected);
      }
    });
    if (validTab === 'analysis' && typeof ensureStandbyRtaAnimLoop === 'function') {
      ensureStandbyRtaAnimLoop();
    }
  }

  function getEligibleAbPresetsList() {
    const mainSelect = document.getElementById('dsp-preset-select');
    const out = [];
    if (mainSelect && mainSelect.options && mainSelect.options.length > 0) {
      Array.from(mainSelect.options).forEach((opt) => {
        if (!opt || !opt.value || opt.value === 'unsaved_custom' || opt.disabled) return;
        out.push({
          id: String(opt.value),
          label: String(opt.textContent || opt.value),
          isPassthrough: opt.value === 'builtin_passthrough',
          isNos: opt.value.includes('nos'),
          isDsd: opt.value.includes('dsd')
        });
      });
    }
    if (out.length === 0 && Array.isArray(state.dspPresets)) {
      state.dspPresets.forEach((p) => {
        if (!p || !p.id) return;
        const pid = String(p.id);
        const pMode = String(p.mode || (p.configuration && p.configuration.mode) || '');
        const isBuiltIn = Boolean(p.is_builtin !== undefined ? p.is_builtin : p.isBuiltIn);
        const rawName = String(p.name || pid);
        out.push({
          id: pid,
          label: isBuiltIn ? translateTextToEn(rawName) : `★ ${rawName}`,
          isPassthrough: pid === 'builtin_passthrough' || pMode === 'passthrough',
          isNos: pMode === 'hq_nos_pcm' || pid.includes('nos'),
          isDsd: pMode === 'sdm_dop' || pid.includes('dsd')
        });
      });
    }
    return out;
  }

  function selectDspPresetByIdFromAb(presetId) {
    const pid = String(presetId || '');
    if (!pid) return;
    if (state.allowDspPresetSelection === false) {
      showToast(IS_EN
        ? 'DSP preset selection is disabled for this device on Mac'
        : 'Выбор пресета DSP отключён для этого устройства в настройках Mac');
      return;
    }
    const mainSelect = document.getElementById('dsp-preset-select');
    if (mainSelect && Array.from(mainSelect.options).some((o) => o.value === pid && !o.disabled)) {
      mainSelect.value = pid;
      if (typeof pushDSPSettingsToServer === 'function') {
        pushDSPSettingsToServer();
        return;
      }
    }
    triggerHaptic('light');
    state.dspActivePresetId = pid;
    send({
      action: 'select_dsp_preset',
      params: { preset_id: pid }
    });
    syncDspAbCompareUI();
  }

  function syncDspAbCompareUI() {
    const card = document.getElementById('dsp-ab-compare-card');
    if (!card) return;
    const selectA = document.getElementById('dsp-ab-select-a');
    const selectB = document.getElementById('dsp-ab-select-b');
    const btnSlotA = document.getElementById('btn-dsp-ab-slot-a');
    const btnSlotB = document.getElementById('btn-dsp-ab-slot-b');
    const btnBypass = document.getElementById('btn-dsp-ab-bypass');
    const tileABadge = document.getElementById('dsp-ab-tile-a-badge');
    const tileALabel = document.getElementById('dsp-ab-tile-a-label');
    const tileBBadge = document.getElementById('dsp-ab-tile-b-badge');
    const tileBLabel = document.getElementById('dsp-ab-tile-b-label');
    const pickersWrap = document.getElementById('dsp-ab-pickers-wrap');
    const blindWrap = document.getElementById('dsp-ab-blind-wrap');
    const blindPill = document.getElementById('dsp-ab-blind-pill');
    const btnBlindToggle = document.getElementById('btn-dsp-blind-toggle');
    const revealResult = document.getElementById('dsp-ab-reveal-result');

    const eligible = getEligibleAbPresetsList();
    const nonBypass = eligible.filter((p) => !p.isPassthrough);
    const pool = nonBypass.length >= 2 ? nonBypass : eligible;
    const canCompare = pool.length >= 2 && state.allowDspPresetSelection !== false && !(state.isDlnaActive && !state.isUpnpNativeDsd);

    if (pool.length > 0) {
      const hasA = pool.some((p) => p.id === dspAbState.slotAPresetId);
      const hasB = pool.some((p) => p.id === dspAbState.slotBPresetId);
      if (!hasA) {
        const nosCand = pool.find((p) => p.isNos) || pool[0];
        dspAbState.slotAPresetId = nosCand ? nosCand.id : pool[0].id;
      }
      if (!hasB || (pool.length >= 2 && dspAbState.slotBPresetId === dspAbState.slotAPresetId)) {
        const dsdCand = pool.find((p) => p.isDsd && p.id !== dspAbState.slotAPresetId)
          || pool.find((p) => p.id !== dspAbState.slotAPresetId)
          || pool[0];
        dspAbState.slotBPresetId = dsdCand ? dsdCand.id : pool[0].id;
      }
    }

    [
      [selectA, dspAbState.slotAPresetId],
      [selectB, dspAbState.slotBPresetId]
    ].forEach(([selEl, currentId]) => {
      if (!selEl) return;
      selEl.innerHTML = '';
      pool.forEach((p) => {
        const opt = document.createElement('option');
        opt.value = p.id;
        opt.textContent = p.label;
        selEl.appendChild(opt);
      });
      if (currentId && Array.from(selEl.options).some((o) => o.value === currentId)) {
        selEl.value = currentId;
      }
      selEl.disabled = !canCompare;
    });

    const effectiveSlotAPreset = dspAbState.blindActive && dspAbState.blindSwapped
      ? dspAbState.slotBPresetId
      : dspAbState.slotAPresetId;
    const effectiveSlotBPreset = dspAbState.blindActive && dspAbState.blindSwapped
      ? dspAbState.slotAPresetId
      : dspAbState.slotBPresetId;

    const itemA = eligible.find((p) => p.id === effectiveSlotAPreset);
    const itemB = eligible.find((p) => p.id === effectiveSlotBPreset);
    const shortA = itemA ? shortenDspPresetLabel(itemA.label, itemA.id) : 'Slot A';
    const shortB = itemB ? shortenDspPresetLabel(itemB.label, itemB.id) : 'Slot B';

    const maskLabels = dspAbState.blindActive && !dspAbState.blindRevealed;
    if (tileABadge) tileABadge.textContent = maskLabels ? '? A' : 'A';
    if (tileBBadge) tileBBadge.textContent = maskLabels ? '? B' : 'B';
    if (tileALabel) tileALabel.textContent = maskLabels ? translateTextToEn('Скрыто') : shortA;
    if (tileBLabel) tileBLabel.textContent = maskLabels ? translateTextToEn('Скрыто') : shortB;

    const activeId = String(state.dspActivePresetId || 'builtin_passthrough');
    const isBypassActive = activeId === 'builtin_passthrough' || state.dspMode === 'passthrough';
    if (btnSlotA) {
      btnSlotA.disabled = !canCompare || !effectiveSlotAPreset;
      btnSlotA.classList.toggle('active', !isBypassActive && activeId === effectiveSlotAPreset);
    }
    if (btnSlotB) {
      btnSlotB.disabled = !canCompare || !effectiveSlotBPreset;
      btnSlotB.classList.toggle('active', !isBypassActive && activeId === effectiveSlotBPreset);
    }
    if (btnBypass) {
      btnBypass.disabled = state.allowDspPresetSelection === false;
      btnBypass.classList.toggle('active', isBypassActive);
    }
    if (btnBlindToggle) {
      btnBlindToggle.disabled = !canCompare;
      btnBlindToggle.classList.toggle('active', dspAbState.blindActive);
      btnBlindToggle.setAttribute('aria-pressed', dspAbState.blindActive ? 'true' : 'false');
    }
    if (blindPill) {
      blindPill.classList.toggle('hidden', !dspAbState.blindActive);
      blindPill.textContent = translateTextToEn('Слепой ВКЛ');
    }
    if (pickersWrap) {
      pickersWrap.classList.toggle('hidden', dspAbState.blindActive && !dspAbState.blindRevealed);
    }
    if (blindWrap) {
      blindWrap.classList.toggle('hidden', !dspAbState.blindActive);
    }
    if (revealResult) {
      if (dspAbState.blindActive && dspAbState.blindRevealed) {
        revealResult.textContent = `A = ${shortA} • B = ${shortB}`;
        revealResult.classList.remove('hidden');
      } else {
        revealResult.textContent = '';
        revealResult.classList.add('hidden');
      }
    }
  }

  function syncRoomPeqAbUI() {
    const section = document.getElementById('room-peq-ab-section');
    if (!section) return;
    const profiles = (state.roomAcoustic && Array.isArray(state.roomAcoustic.profiles))
      ? state.roomAcoustic.profiles
      : [];
    section.classList.toggle('hidden', profiles.length === 0);
    if (profiles.length === 0) return;

    const btnA = document.getElementById('btn-room-ab-slot-a');
    const lblA = document.getElementById('room-ab-label-a');
    const btnB = document.getElementById('btn-room-ab-slot-b');
    const lblB = document.getElementById('room-ab-label-b');
    const btnFlat = document.getElementById('btn-room-ab-flat');
    const canControl = (state.allowRoomMeasurement !== false) || (state.allowDspPresetSelection !== false);

    const profA = profiles[0];
    const profB = profiles.length >= 2 ? profiles[1] : null;
    const activeId = String((state.roomAcoustic && state.roomAcoustic.active_profile_id) || '');
    const isEnabled = Boolean(state.roomAcoustic && state.roomAcoustic.enabled);

    if (lblA && profA) lblA.textContent = String(profA.name || translateTextToEn('Профиль 1'));
    if (btnA && profA) {
      btnA.disabled = !canControl;
      btnA.classList.toggle('active', isEnabled && activeId === String(profA.id));
    }
    if (btnB) {
      btnB.classList.toggle('hidden', !profB);
      if (profB) {
        btnB.disabled = !canControl;
        if (lblB) lblB.textContent = String(profB.name || translateTextToEn('Профиль 2'));
        btnB.classList.toggle('active', isEnabled && activeId === String(profB.id));
      }
    }
    if (btnFlat) {
      btnFlat.disabled = !canControl;
      btnFlat.classList.toggle('active', !isEnabled);
    }
  }

  function syncSignalPathTabsAndOverviewUI(info = {}) {
    switchSignalPathTab(state.signalActiveTab || 'path');

    const isLocalDsp = Boolean(info.isLocalDspActive);
    const isDsd = isLocalDsp && state.dspMode === 'sdm_dop';
    const isNos = isLocalDsp && state.dspMode === 'hq_nos_pcm';
    const isLossy = Boolean(info.isLossy);

    let formatPillText = 'BIT-PERFECT';
    let formatPillTone = 'is-emerald';
    let dspCardBadgeText = 'BIT-PERFECT';
    let dspCardBadgeClass = 'authentic';
    let shortcutPresetText = 'Bit-Perfect';

    if (isDsd) {
      const mult = info.dsdMult || state.dspRate || 256;
      const modeTag = info.isUpnpNativeDsd ? 'NATIVE' : 'DOP';
      formatPillText = `DSD${mult} ${modeTag}`;
      formatPillTone = 'is-violet';
      dspCardBadgeText = `DSD${mult} • 64-BIT`;
      dspCardBadgeClass = 'authentic';
      shortcutPresetText = `DSD${mult}`;
    } else if (isNos) {
      const khz = info.rateKhz || '705.6';
      const unit = IS_EN ? 'kHz' : 'кГц';
      formatPillText = `HQ NOS ${khz} ${unit}`;
      formatPillTone = 'is-violet';
      dspCardBadgeText = `HQ NOS • ${khz}`;
      dspCardBadgeClass = 'authentic';
      shortcutPresetText = `HQ NOS ${khz}`;
    } else if (isLossy) {
      formatPillText = 'AAC 256';
      formatPillTone = 'is-amber';
      dspCardBadgeText = 'LOSSY PCM';
      dspCardBadgeClass = 'warning';
      shortcutPresetText = 'Bit-Perfect';
    } else {
      const bits = info.outBitDepth || 24;
      const khz = info.rateKhz || '44.1';
      formatPillText = `${bits}/${khz} BIT-PERFECT`;
      formatPillTone = 'is-emerald';
    }

    if (state.dspActivePresetName && state.dspActivePresetId && state.dspActivePresetId !== 'builtin_passthrough' && isLocalDsp) {
      shortcutPresetText = shortenDspPresetLabel(state.dspActivePresetName, state.dspActivePresetId);
    }

    const pillFormat = document.getElementById('signal-pill-format');
    if (pillFormat) {
      pillFormat.textContent = formatPillText;
      pillFormat.classList.remove('is-emerald', 'is-violet', 'is-amber', 'is-cyan');
      pillFormat.classList.add(formatPillTone);
    }
    const dspCardBadge = document.getElementById('signal-dsp-card-mode-badge');
    if (dspCardBadge) {
      dspCardBadge.textContent = dspCardBadgeText;
      dspCardBadge.classList.remove('authentic', 'neutral', 'warning');
      dspCardBadge.classList.add(dspCardBadgeClass);
    }
    const openDspPresetLabel = document.getElementById('signal-open-dsp-preset-label');
    if (openDspPresetLabel) {
      openDspPresetLabel.textContent = shortcutPresetText;
    }

    const hasPeq = Boolean(info.hasRoomEq || state.roomCorrectionActive);
    const hasDrc = Boolean(info.isDrcActive || state.lateNightDrcEnabled);
    const hasDeclip = Boolean(info.isDeClipActive || (state.masteringDeclipMode && state.masteringDeclipMode !== 'off'));
    const hasDeesser = Boolean(info.isDeEsserActive || (state.masteringDeesserMode && state.masteringDeesserMode !== 'off'));
    const hasAmp = Boolean(state.lockVolume100 && state.ampVolumeControlEnabled);

    const pillPeq = document.getElementById('signal-pill-peq');
    if (pillPeq) pillPeq.classList.toggle('hidden', !hasPeq);
    const pillDrc = document.getElementById('signal-pill-drc');
    if (pillDrc) pillDrc.classList.toggle('hidden', !hasDrc);
    const pillDeclip = document.getElementById('signal-pill-declip');
    if (pillDeclip) pillDeclip.classList.toggle('hidden', !hasDeclip);
    const pillDeesser = document.getElementById('signal-pill-deesser');
    if (pillDeesser) pillDeesser.classList.toggle('hidden', !hasDeesser);
    const pillAmp = document.getElementById('signal-pill-amp');
    if (pillAmp) {
      pillAmp.classList.toggle('hidden', !hasAmp);
      if (hasAmp) {
        const ampOn = state.ampPoweredOn !== false;
        pillAmp.classList.toggle('is-emerald', ampOn);
        pillAmp.classList.toggle('is-amber', !ampOn);
        pillAmp.textContent = ampOn
          ? (IS_EN ? `AMP ${Math.round(Number(state.volume) || 0)}%` : `УСИЛ. ${Math.round(Number(state.volume) || 0)}%`)
          : 'STANDBY';
      }
    }

    const masteringSummaryEl = document.getElementById('signal-mastering-summary-pill');
    if (masteringSummaryEl) {
      const tags = [];
      if (hasDeclip) tags.push('⚡️ De-Clip');
      if (hasDeesser) tags.push('💎 De-Ess');
      if (hasDrc) tags.push('🌙 DRC');
      if (tags.length === 0) {
        masteringSummaryEl.textContent = '100% Bit-Perfect';
        masteringSummaryEl.classList.remove('active');
      } else {
        masteringSummaryEl.textContent = tags.join(' · ');
        masteringSummaryEl.classList.add('active');
      }
    }

    syncDspAbCompareUI();
    syncRoomPeqAbUI();
  }

  // --- 2. Sleep Timer Engine (Countdown, End of Track, End of Album, 30s Fade-Out, Amp Standby) ---
  const sleepTimerState = {
    mode: 'off', // 'off' | 'countdown' | 'endOfTrack' | 'endOfAlbum'
    presetMinutes: 0,
    targetEndMs: 0,
    tickerId: null,
    fadeOutEnabled: (() => {
      try {
        return localStorage.getItem('amr_sleep_fade_out') !== 'false';
      } catch (_) {
        return true;
      }
    })(),
    ampStandbyEnabled: (() => {
      try {
        return localStorage.getItem('amr_sleep_amp_standby') === 'true';
      } catch (_) {
        return false;
      }
    })(),
    isFading: false,
    preFadeVolume: null,
    lastFadeSentVol: null,
    armedAlbumKey: '',
    armedAlbumName: ''
  };

  function isSleepTimerEndOfTrackActive() {
    return sleepTimerState.mode === 'endOfTrack';
  }

  function isSleepVolumeControllable() {
    return !state.lockVolume100 || Boolean(state.ampVolumeControlEnabled);
  }

  function formatSleepCountdownSeconds(totalSec) {
    const sec = Math.max(0, Math.ceil(Number(totalSec) || 0));
    const hrs = Math.floor(sec / 3600);
    const mins = Math.floor((sec % 3600) / 60);
    const rem = sec % 60;
    if (hrs > 0) {
      return `${hrs}:${String(mins).padStart(2, '0')}:${String(rem).padStart(2, '0')}`;
    }
    return `${String(mins).padStart(2, '0')}:${String(rem).padStart(2, '0')}`;
  }

  function clearSleepTimerTicker() {
    if (sleepTimerState.tickerId) {
      clearInterval(sleepTimerState.tickerId);
      sleepTimerState.tickerId = null;
    }
  }

  function restorePreFadeVolumeIfNeeded(delayMs = 0) {
    if (!sleepTimerState.isFading || sleepTimerState.preFadeVolume === null) {
      sleepTimerState.isFading = false;
      sleepTimerState.preFadeVolume = null;
      sleepTimerState.lastFadeSentVol = null;
      return;
    }
    const targetVol = sleepTimerState.preFadeVolume;
    sleepTimerState.isFading = false;
    sleepTimerState.preFadeVolume = null;
    sleepTimerState.lastFadeSentVol = null;
    const applyRestore = () => {
      if (!isSleepVolumeControllable()) return;
      state.volume = targetVol;
      if (typeof renderVolumeUI === 'function') renderVolumeUI();
      send({ action: 'set_volume', params: { volume: targetVol } });
    };
    if (delayMs > 0) {
      setTimeout(applyRestore, delayMs);
    } else {
      applyRestore();
    }
  }

  function triggerSleepAmpStandbyIfConfigured() {
    if (
      sleepTimerState.ampStandbyEnabled &&
      state.lockVolume100 &&
      state.ampVolumeControlEnabled &&
      state.ampPoweredOn !== false
    ) {
      setTimeout(() => {
        send({ action: 'set_amp_power', params: { power: false } });
      }, 260);
    }
  }

  function completeSleepTimerExecution(triggerPauseCommand) {
    clearSleepTimerTicker();
    if (triggerPauseCommand && state.playerState === 'playing') {
      send({ action: 'pause' });
    }
    restorePreFadeVolumeIfNeeded(380);
    triggerSleepAmpStandbyIfConfigured();
    sleepTimerState.mode = 'off';
    sleepTimerState.presetMinutes = 0;
    sleepTimerState.targetEndMs = 0;
    sleepTimerState.armedAlbumKey = '';
    sleepTimerState.armedAlbumName = '';
    syncSleepTimerUI();
    if (typeof syncStopAfterCurrentUI === 'function') syncStopAfterCurrentUI();
    showToast(translateTextToEn('🌙 Таймер сна завершён'), 3200);
  }

  function cancelSleepTimer(opts = {}) {
    const restoreStopAfter = opts.restoreStopAfter !== false;
    const showFeedback = opts.showFeedback !== false;
    const wasEndOfTrack = sleepTimerState.mode === 'endOfTrack';
    const wasActive = sleepTimerState.mode !== 'off';
    clearSleepTimerTicker();
    restorePreFadeVolumeIfNeeded(0);
    sleepTimerState.mode = 'off';
    sleepTimerState.presetMinutes = 0;
    sleepTimerState.targetEndMs = 0;
    sleepTimerState.armedAlbumKey = '';
    sleepTimerState.armedAlbumName = '';
    if (wasEndOfTrack && restoreStopAfter && state.stopAfterCurrent) {
      state.stopAfterCurrent = false;
      state.pendingStopAfterUntil = Date.now() + 1800;
      send({ action: 'set_stop_after_current', params: { enabled: false } });
    }
    syncSleepTimerUI();
    if (typeof syncStopAfterCurrentUI === 'function') syncStopAfterCurrentUI();
    if (wasActive && showFeedback) {
      showToast(translateTextToEn('Таймер сна отменён'));
    }
  }

  function tickSleepTimerCountdown() {
    if (sleepTimerState.mode !== 'countdown') {
      clearSleepTimerTicker();
      return;
    }
    const remainingMs = Math.max(0, sleepTimerState.targetEndMs - Date.now());
    if (remainingMs <= 0) {
      completeSleepTimerExecution(true);
      return;
    }
    if (
      sleepTimerState.fadeOutEnabled &&
      remainingMs <= 30000 &&
      state.playerState === 'playing' &&
      isSleepVolumeControllable() &&
      !state.ampMuted
    ) {
      if (!sleepTimerState.isFading) {
        const curVol = Number(state.volume);
        sleepTimerState.preFadeVolume = Math.max(1, Math.round(Number.isFinite(curVol) ? curVol : 50));
        sleepTimerState.isFading = true;
      }
      const ratio = Math.max(0.04, remainingMs / 30000);
      const nextVol = Math.max(1, Math.round((sleepTimerState.preFadeVolume || 50) * ratio));
      if (nextVol !== sleepTimerState.lastFadeSentVol) {
        sleepTimerState.lastFadeSentVol = nextVol;
        state.volume = nextVol;
        if (typeof renderVolumeUI === 'function') renderVolumeUI();
        send({ action: 'set_volume', params: { volume: nextVol } });
      }
    }
    syncSleepTimerUI();
  }

  function startSleepTimerCountdown(minutes) {
    const mins = Math.max(1, Number(minutes) || 15);
    triggerHaptic('medium');
    if (sleepTimerState.mode === 'endOfTrack' && state.stopAfterCurrent) {
      state.stopAfterCurrent = false;
      send({ action: 'set_stop_after_current', params: { enabled: false } });
    }
    restorePreFadeVolumeIfNeeded(0);
    clearSleepTimerTicker();
    sleepTimerState.mode = 'countdown';
    sleepTimerState.presetMinutes = mins;
    sleepTimerState.targetEndMs = Date.now() + mins * 60 * 1000;
    sleepTimerState.armedAlbumKey = '';
    sleepTimerState.armedAlbumName = '';
    sleepTimerState.tickerId = setInterval(tickSleepTimerCountdown, 1000);
    syncSleepTimerUI();
    if (typeof syncStopAfterCurrentUI === 'function') syncStopAfterCurrentUI();
    showToast(IS_EN ? `🌙 Sleep timer set for ${mins} min` : `🌙 Таймер сна: ${mins} мин`);
  }

  function startSleepTimerEndOfTrack() {
    if (!state.track || !state.track.name) {
      showToast(translateTextToEn('Не играет'));
      return;
    }
    triggerHaptic('medium');
    restorePreFadeVolumeIfNeeded(0);
    clearSleepTimerTicker();
    sleepTimerState.mode = 'endOfTrack';
    sleepTimerState.presetMinutes = 0;
    sleepTimerState.targetEndMs = 0;
    sleepTimerState.armedAlbumKey = '';
    sleepTimerState.armedAlbumName = '';
    state.stopAfterCurrent = true;
    state.pendingStopAfterUntil = Date.now() + 1800;
    send({ action: 'set_stop_after_current', params: { enabled: true } });
    syncSleepTimerUI();
    if (typeof syncStopAfterCurrentUI === 'function') syncStopAfterCurrentUI();
    showToast(translateTextToEn('⏸ Остановится по окончании трека'));
  }

  function startSleepTimerEndOfAlbum() {
    const curAlbum = String((state.track && state.track.album) || '').trim();
    if (!curAlbum) {
      showToast(IS_EN ? 'Current track has no album metadata' : 'У текущего трека не указан альбом');
      return;
    }
    triggerHaptic('medium');
    if (sleepTimerState.mode === 'endOfTrack' && state.stopAfterCurrent) {
      state.stopAfterCurrent = false;
      send({ action: 'set_stop_after_current', params: { enabled: false } });
    }
    restorePreFadeVolumeIfNeeded(0);
    clearSleepTimerTicker();
    sleepTimerState.mode = 'endOfAlbum';
    sleepTimerState.presetMinutes = 0;
    sleepTimerState.targetEndMs = 0;
    sleepTimerState.armedAlbumName = curAlbum;
    sleepTimerState.armedAlbumKey = normalizeAlbumMatchText(curAlbum);
    syncSleepTimerUI();
    if (typeof syncStopAfterCurrentUI === 'function') syncStopAfterCurrentUI();
    showToast(IS_EN ? `🌙 Will stop after «${curAlbum}»` : `🌙 Остановится после альбома «${curAlbum}»`);
  }

  function evaluateSleepTimerOnPlayerStateUpdate(oldTrack, newTrack, nextPlayerState) {
    if (sleepTimerState.mode === 'endOfTrack') {
      const armedGraceExpired = !state.pendingStopAfterUntil || Date.now() >= state.pendingStopAfterUntil;
      if (!state.stopAfterCurrent && armedGraceExpired) {
        if (nextPlayerState !== 'playing') {
          completeSleepTimerExecution(false);
        } else {
          cancelSleepTimer({ restoreStopAfter: false, showFeedback: false });
        }
      }
      return;
    }

    if (sleepTimerState.mode === 'endOfAlbum' && sleepTimerState.armedAlbumKey) {
      const nextName = String((newTrack && newTrack.name) || '').trim();
      const nextAlb = String((newTrack && newTrack.album) || '').trim();
      const nextAlbKey = normalizeAlbumMatchText(nextAlb);
      if (nextName && nextAlbKey !== sleepTimerState.armedAlbumKey) {
        completeSleepTimerExecution(true);
        return;
      }
      const hadPrevTrack = Boolean(oldTrack && oldTrack.name);
      const upcomingEmpty = !state.queue || !Array.isArray(state.queue.upcoming) || state.queue.upcoming.length === 0;
      if (hadPrevTrack && nextPlayerState === 'stopped' && upcomingEmpty) {
        completeSleepTimerExecution(false);
      }
    }
  }

  function syncSleepTimerUI() {
    const isActive = sleepTimerState.mode !== 'off';
    let pillLabel = '';
    let bannerReadout = '00:00';

    if (sleepTimerState.mode === 'countdown') {
      const remSec = Math.max(0, Math.ceil((sleepTimerState.targetEndMs - Date.now()) / 1000));
      const formatted = formatSleepCountdownSeconds(remSec);
      pillLabel = formatted;
      bannerReadout = formatted;
    } else if (sleepTimerState.mode === 'endOfTrack') {
      pillLabel = translateTextToEn('После трека');
      bannerReadout = translateTextToEn('После текущего трека');
    } else if (sleepTimerState.mode === 'endOfAlbum') {
      pillLabel = translateTextToEn('Конец альбома');
      bannerReadout = sleepTimerState.armedAlbumName
        ? `${translateTextToEn('Конец альбома')} • ${sleepTimerState.armedAlbumName}`
        : translateTextToEn('После текущего альбома');
    }

    const playerPill = document.getElementById('player-sleep-timer-pill');
    const playerPillText = document.getElementById('player-sleep-timer-text');
    if (playerPill) {
      playerPill.classList.toggle('hidden', !isActive);
    }
    if (playerPillText && isActive) {
      playerPillText.textContent = pillLabel;
    }

    const queueBtn = document.getElementById('btn-queue-sleep-timer');
    const queueBtnText = document.getElementById('btn-queue-sleep-timer-text');
    if (queueBtn) {
      queueBtn.classList.toggle('is-active', isActive);
    }
    if (queueBtnText) {
      queueBtnText.classList.toggle('hidden', !isActive);
      if (isActive) queueBtnText.textContent = pillLabel;
    }

    const activeBanner = document.getElementById('sleep-timer-active-banner');
    const activeReadout = document.getElementById('sleep-timer-active-readout');
    if (activeBanner) activeBanner.classList.toggle('hidden', !isActive);
    if (activeReadout) activeReadout.textContent = bannerReadout;

    document.querySelectorAll('.sleep-timer-preset-tile').forEach((tile) => {
      const mins = Number(tile.getAttribute('data-sleep-minutes') || 0);
      const tileActive = sleepTimerState.mode === 'countdown' && sleepTimerState.presetMinutes === mins;
      tile.classList.toggle('active', tileActive);
    });

    const hasTrack = Boolean(state.track && state.track.name);
    const curAlbum = String((state.track && state.track.album) || '').trim();
    const btnEndTrack = document.getElementById('btn-sleep-end-of-track');
    const endTrackCheck = document.getElementById('sleep-end-of-track-check');
    const endTrackSub = document.getElementById('sleep-end-of-track-sub');
    if (btnEndTrack) {
      btnEndTrack.disabled = !hasTrack;
      btnEndTrack.classList.toggle('active', sleepTimerState.mode === 'endOfTrack');
    }
    if (endTrackCheck) {
      endTrackCheck.classList.toggle('hidden', sleepTimerState.mode !== 'endOfTrack');
    }
    if (endTrackSub) {
      endTrackSub.textContent = hasTrack && state.track.name
        ? `${state.track.name}`
        : translateTextToEn('Мягкая остановка строго по окончании песни');
    }

    const btnEndAlbum = document.getElementById('btn-sleep-end-of-album');
    const endAlbumCheck = document.getElementById('sleep-end-of-album-check');
    const endAlbumSub = document.getElementById('sleep-end-of-album-sub');
    if (btnEndAlbum) {
      btnEndAlbum.disabled = !curAlbum;
      btnEndAlbum.classList.toggle('active', sleepTimerState.mode === 'endOfAlbum');
    }
    if (endAlbumCheck) {
      endAlbumCheck.classList.toggle('hidden', sleepTimerState.mode !== 'endOfAlbum');
    }
    if (endAlbumSub) {
      endAlbumSub.textContent = curAlbum
        ? `${curAlbum}`
        : translateTextToEn('Остановить при переходе к другому альбому');
    }

    const fadeCb = document.getElementById('sleep-fade-out-checkbox');
    if (fadeCb) fadeCb.checked = Boolean(sleepTimerState.fadeOutEnabled);

    const ampRow = document.getElementById('sleep-amp-standby-row');
    const ampCb = document.getElementById('sleep-amp-standby-checkbox');
    const ampSub = document.getElementById('sleep-amp-standby-sub');
    const hasTcpAmp = Boolean(state.lockVolume100 && state.ampVolumeControlEnabled);
    if (ampRow) ampRow.classList.toggle('hidden', !hasTcpAmp);
    if (ampCb) ampCb.checked = Boolean(sleepTimerState.ampStandbyEnabled);
    if (ampSub && state.ampModelName) {
      ampSub.textContent = IS_EN
        ? `Power off ${state.ampModelName} over TCP when playback stops`
        : `Перевести ${state.ampModelName} в Standby по TCP после остановки`;
    }
  }

  function openSleepTimerModal() {
    triggerHaptic('light');
    closeQueueOptionsPopover();
    syncSleepTimerUI();
    const modal = document.getElementById('sleep-timer-modal');
    if (modal) {
      modal.classList.remove('hidden');
      modal.setAttribute('aria-hidden', 'false');
    }
  }

  function closeSleepTimerModal() {
    const modal = document.getElementById('sleep-timer-modal');
    if (!modal || modal.classList.contains('hidden')) return;
    blurFocusedInContainer(modal);
    modal.classList.add('hidden');
    modal.setAttribute('aria-hidden', 'true');
  }

  // --- 3. Queue Options Popover & Pure-Black OLED New Playlist Modal ---
  let pendingNewPlaylistConfig = null;

  function closeQueueOptionsPopover() {
    const pop = document.getElementById('queue-options-popover');
    const btn = document.getElementById('btn-queue-options-menu');
    if (pop && !pop.classList.contains('hidden')) {
      pop.classList.add('hidden');
    }
    if (btn) {
      btn.setAttribute('aria-expanded', 'false');
    }
  }

  function toggleQueueOptionsPopover(e) {
    if (e) {
      e.preventDefault();
      e.stopPropagation();
    }
    const pop = document.getElementById('queue-options-popover');
    const btn = document.getElementById('btn-queue-options-menu');
    if (!pop) return;
    triggerHaptic('light');
    const nextOpen = pop.classList.contains('hidden');
    pop.classList.toggle('hidden', !nextOpen);
    if (btn) {
      btn.setAttribute('aria-expanded', nextOpen ? 'true' : 'false');
    }
  }

  function openNewPlaylistModal(config = {}) {
    triggerHaptic('light');
    pendingNewPlaylistConfig = {
      tracks: Array.isArray(config.tracks) ? config.tracks : [],
      isQueueSave: Boolean(config.isQueueSave)
    };
    const modal = document.getElementById('new-playlist-modal');
    const titleEl = document.getElementById('new-playlist-modal-title');
    const descEl = document.getElementById('new-playlist-modal-desc');
    const inputEl = document.getElementById('new-playlist-name-input');
    const saveBtn = document.getElementById('btn-new-playlist-save');
    if (!modal || !inputEl) return;

    if (titleEl) {
      titleEl.textContent = translateTextToEn(
        pendingNewPlaylistConfig.isQueueSave ? 'Сохранить очередь в плейлист' : 'Новый плейлист'
      );
    }
    if (descEl) {
      const cnt = pendingNewPlaylistConfig.tracks.length;
      descEl.textContent = cnt > 0
        ? `${translateTextToEn('Введите название плейлиста для сохранения в медиатеке Apple Music.')} (${formatTracksCount(cnt)})`
        : translateTextToEn('Введите название плейлиста для сохранения в медиатеке Apple Music.');
    }
    if (saveBtn) {
      saveBtn.textContent = translateTextToEn('Создать');
    }
    const fallbackDefault = IS_EN
      ? `AMR Mix ${new Date().toLocaleDateString('en-US', { month: 'short', day: 'numeric' })}`
      : `Подборка AMR ${new Date().toLocaleDateString('ru-RU', { day: '2-digit', month: '2-digit' })}`;
    inputEl.value = String(config.defaultName || '').trim() || fallbackDefault;

    modal.classList.remove('hidden');
    modal.setAttribute('aria-hidden', 'false');
    setTimeout(() => {
      try {
        inputEl.focus();
        inputEl.select();
      } catch (_) {}
    }, 40);
  }

  function closeNewPlaylistModal() {
    const modal = document.getElementById('new-playlist-modal');
    if (!modal || modal.classList.contains('hidden')) return;
    pendingNewPlaylistConfig = null;
    blurFocusedInContainer(modal);
    modal.classList.add('hidden');
    modal.setAttribute('aria-hidden', 'true');
    syncKeyboardFocusClass();
  }

  function submitNewPlaylistModal() {
    if (!pendingNewPlaylistConfig) {
      closeNewPlaylistModal();
      return;
    }
    const inputEl = document.getElementById('new-playlist-name-input');
    const cleanName = String((inputEl && inputEl.value) || '').trim();
    if (!cleanName) {
      if (inputEl) inputEl.focus();
      return;
    }
    const cfg = pendingNewPlaylistConfig;
    closeNewPlaylistModal();
    triggerHaptic('medium');

    if (cfg.isQueueSave) {
      if (dom.btnSaveQueuePlaylist) dom.btnSaveQueuePlaylist.disabled = true;
      if (dom.btnSaveQueueText) dom.btnSaveQueueText.textContent = translateTextToEn('Добавление...');
      send({
        action: 'save_queue_to_playlist',
        params: {
          name: cleanName,
          tracks: cfg.tracks
        }
      });
    } else {
      state.lastLibraryAddTarget = 'new_playlist';
      send({
        action: 'add_playlist_to_library',
        params: {
          name: cleanName,
          tracks: cfg.tracks
        }
      });
      showToast(translateTextToEn('Добавление...'));
    }
  }

  // --- 4. Track Actions Quick Tiles & Compact 2-Tier Detail Header Chips ---
  function addTrackDirectlyToLibraryOptimistic(t) {
    if (!t || !(t.name || t.trackName)) return;
    if (state.allowLibraryModification === false) return;
    triggerHaptic('medium');
    const tName = String(t.name || t.trackName || '').trim();
    const tArtist = String(t.artist || t.artistName || '').trim();
    const tAlbum = String(t.album || t.collectionName || '').trim();
    const tCatId = String(t.catalog_id || t.catalogId || t.id || t.trackId || '').trim();
    const tNumId = Number(t.numeric_id || t.numericId || 0);
    const addedPayload = {
      ...t,
      id: tCatId,
      catalog_id: tCatId,
      numeric_id: tNumId > 0 ? tNumId : undefined,
      name: tName,
      artist: tArtist,
      album: tAlbum,
      url: t.url || ''
    };
    state.lastLibraryAddTarget = 'track';
    state.lastLibraryAddTrack = addedPayload;
    t.is_local = true;
    t.in_library = true;
    recordOptimisticAddedTrackClient(addedPayload);
    send({
      action: 'add_to_library',
      params: {
        id: tCatId,
        track_id: tNumId > 0 ? tNumId : undefined,
        name: tName,
        artist: tArtist,
        album: tAlbum,
        url: t.url || ''
      }
    });
    showToast(IS_EN ? `Added «${tName}» to Library` : `«${tName}» добавлен в медиатеку`);
  }

  function renderStationQuickActionTilesUI(t, opts = {}) {
    const row = document.getElementById('station-quick-tiles-row');
    const createPlWrap = document.getElementById('station-create-playlist-wrap');
    const trackText = (t && (t.name || t.trackName)) ? String(t.name || t.trackName).trim() : '';
    if (!row) return;
    if (!trackText) {
      row.innerHTML = '';
      row.classList.add('hidden');
      if (createPlWrap) createPlWrap.classList.add('hidden');
      return;
    }

    const tiles = [];
    if (opts.isCurrentTrackContext) {
      tiles.push({
        label: translateTextToEn('После трека'),
        tone: state.stopAfterCurrent ? 'is-amber' : '',
        svg: `<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"><rect x="5" y="5" width="4.5" height="14" rx="1"/><line x1="15" y1="5" x2="15" y2="19"/><polyline points="18.5 9 15 12 18.5 15"/></svg>`,
        onClick: () => {
          toggleStopAfterCurrent();
          syncStationPickerModalUI();
        }
      });
      const sleepOn = sleepTimerState.mode !== 'off';
      tiles.push({
        label: sleepOn && sleepTimerState.mode === 'countdown'
          ? formatSleepCountdownSeconds(Math.max(0, Math.ceil((sleepTimerState.targetEndMs - Date.now()) / 1000)))
          : translateTextToEn('Таймер'),
        tone: sleepOn ? 'is-amber' : '',
        svg: `<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg>`,
        onClick: () => {
          closeStationPickerModal();
          openSleepTimerModal();
        }
      });
    } else {
      if (!opts.isAlreadyFirstNext) {
        tiles.push({
          label: translateTextToEn('Далее'),
          tone: 'is-cyan',
          svg: `<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polygon points="4 5 13 11 4 17 4 5" fill="currentColor" stroke="none"/><line x1="15" y1="6" x2="21" y2="6"/><line x1="15" y1="11" x2="21" y2="11"/><line x1="15" y1="16" x2="21" y2="16"/></svg>`,
          onClick: () => {
            closeStationPickerModal();
            enqueueSingleTrackOptimistic(t, true);
          }
        });
      }
      if (!opts.isTrackAlreadyInQueue) {
        tiles.push({
          label: translateTextToEn('В очередь'),
          tone: '',
          svg: `<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><line x1="3" y1="6" x2="15" y2="6"/><line x1="3" y1="12" x2="15" y2="12"/><line x1="3" y1="18" x2="11" y2="18"/><line x1="18" y1="13" x2="18" y2="21"/><line x1="14" y1="17" x2="22" y2="17"/></svg>`,
          onClick: () => {
            closeStationPickerModal();
            enqueueSingleTrackOptimistic(t, false);
          }
        });
      }
      if (Number.isInteger(opts.queueUpcomingIndex) && opts.queueUpcomingIndex >= 0) {
        const upIdx = opts.queueUpcomingIndex;
        tiles.push({
          label: translateTextToEn('Убрать'),
          tone: 'is-danger',
          svg: `<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>`,
          onClick: () => {
            closeStationPickerModal();
            if (typeof removeQueueTrackOptimistic === 'function') {
              removeQueueTrackOptimistic(upIdx);
            }
          }
        });
      }
    }

    if (opts.canModifyLib) {
      if (!opts.inLib) {
        tiles.push({
          label: translateTextToEn('В медиатеку'),
          tone: 'is-emerald',
          svg: `<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>`,
          onClick: () => {
            closeStationPickerModal();
            addTrackDirectlyToLibraryOptimistic(t);
          }
        });
      } else {
        tiles.push({
          label: translateTextToEn('Удалить'),
          tone: 'is-danger',
          svg: `<svg viewBox="0 0 24 24" width="17" height="17" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="3 6 5 6 21 6"/><path d="M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6"/><path d="M10 11v6M14 11v6"/></svg>`,
          onClick: () => {
            closeStationPickerModal();
            promptRemoveTrackFromLibrary(t);
          }
        });
      }
    }

    const bookletBtn = document.getElementById('btn-open-booklet');
    if (opts.isCurrentTrackContext && bookletBtn && !bookletBtn.classList.contains('hidden')) {
      tiles.push({
        label: translateTextToEn('Буклет'),
        tone: 'is-amber',
        svg: `<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M2 3h6a4 4 0 0 1 4 4v14a3 3 0 0 0-3-3H2z"/><path d="M22 3h-6a4 4 0 0 0-4 4v14a3 3 0 0 1 3-3h7z"/></svg>`,
        onClick: () => {
          closeStationPickerModal();
          openBookletViewer();
        }
      });
    }

    row.innerHTML = '';
    if (tiles.length === 0) {
      row.classList.add('hidden');
    } else {
      row.classList.remove('hidden');
      tiles.forEach((tile) => {
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = `station-quick-tile ${tile.tone || ''}`.trim();
        btn.innerHTML = `${tile.svg}<span class="station-quick-tile-label">${escapeHtml(tile.label)}</span>`;
        btn.addEventListener('click', tile.onClick);
        row.appendChild(btn);
      });
    }

    if (createPlWrap) {
      createPlWrap.classList.toggle('hidden', !opts.canModifyLib);
    }
  }

  function isMeaningfulAlbumArtistName(rawName) {
    const clean = String(rawName || '').trim();
    if (!clean || clean === '—') return false;
    const lower = clean.toLowerCase();
    return (
      lower !== 'apple music' &&
      lower !== 'various artists' &&
      lower !== 'разные артисты' &&
      lower !== 'разные исполнители'
    );
  }

  function syncArtistDetailHeaderChipsUI() {
    const toggleBtn = document.getElementById('btn-artist-toggle-source');
    const toggleText = document.getElementById('btn-artist-toggle-source-text');
    if (!toggleBtn) return;
    const det = state.currentLibraryArtistDetail;
    if (!det || !det.artist) {
      toggleBtn.classList.add('hidden');
      return;
    }
    const isLibView = Boolean(det.is_library_view);
    const hasInLib = Boolean(det.in_library || (typeof findMatchingLibraryArtist === 'function' && findMatchingLibraryArtist(det.artist)));
    if (isLibView) {
      if (toggleText) toggleText.textContent = translateTextToEn('Полная дискография');
      toggleBtn.classList.remove('hidden');
    } else if (hasInLib) {
      if (toggleText) toggleText.textContent = translateTextToEn('В моей медиатеке');
      toggleBtn.classList.remove('hidden');
    } else {
      toggleBtn.classList.add('hidden');
    }
  }

  function syncCollectionDetailHeaderChipsUI() {
    const btnArtist = document.getElementById('btn-detail-open-artist');
    const btnRadio = document.getElementById('btn-detail-artist-radio');
    const det = state.currentPlaylistDetail;
    const isAlbum = Boolean(det && det.isAlbum);
    const albObj = state.currentAlbumDetail || det;
    const artistName = isAlbum && albObj
      ? String(albObj.artist || albObj.sub || albObj.subtitle || '').trim()
      : '';
    const showArtistChips = isAlbum && isMeaningfulAlbumArtistName(artistName);
    if (btnArtist) btnArtist.classList.toggle('hidden', !showArtistChips);
    if (btnRadio) btnRadio.classList.toggle('hidden', !showArtistChips);
  }

  // --- 5. StandBy Display Modes (RTA / Minimal OLED) & Tandem OLED Burn-In Shield ---
  const standbyOledShieldState = {
    oledOrbitTimerId: null,
    lastInteractionTs: Date.now(),
    boundWakeListeners: false
  };

  function syncStandbyVisualModeUI() {
    const mode = state.standbyVisualMode === 'minimal' ? 'minimal' : 'rta';
    state.standbyVisualMode = mode;

    const sel = document.getElementById('standby-visual-mode-select');
    if (sel && sel.value !== mode) {
      sel.value = mode;
    }
    const overlay = document.getElementById('standby-tv-overlay');
    if (overlay) {
      overlay.classList.toggle('is-minimal-mode', mode === 'minimal');
    }
    const rtaBackdrop = document.getElementById('standby-rta-backdrop');
    if (rtaBackdrop && mode !== 'rta') {
      rtaBackdrop.classList.add('hidden');
    }
  }

  function applyStandbyVisualMode(nextMode, showFeedback = false) {
    const valid = nextMode === 'minimal' ? 'minimal' : 'rta';
    state.standbyVisualMode = valid;
    try {
      localStorage.setItem('amr_standby_visual_mode', valid);
    } catch (_) {}
    syncStandbyVisualModeUI();
    renderSpectralAnalysisUI();
    if (showFeedback) {
      const labelRu = valid === 'minimal' ? 'Минимализм OLED' : '32-полосный RTA спектр';
      showToast(`${translateTextToEn('Фон StandBy / TV')}: ${translateTextToEn(labelRu)}`);
    }
  }

  function cycleStandbyVisualMode() {
    triggerHaptic('light');
    const next = (state.standbyVisualMode || 'rta') === 'rta' ? 'minimal' : 'rta';
    applyStandbyVisualMode(next, true);
  }

  function syncTopSettingsPopoverModeUI(triggerBtn = null) {
    const standbyGroup = document.getElementById('standby-display-settings-group');
    const wledGroup = document.getElementById('wled-settings-fields-group');
    const badgeEl = document.getElementById('top-settings-badge');
    const titleEl = document.getElementById('top-settings-title');
    const inStandby = isStandbyOrLandscapeVisible() || Boolean(triggerBtn && triggerBtn.id === 'standby-btn-display-settings');
    const hasWled = Boolean(state.wledEnabled);

    if (standbyGroup) {
      standbyGroup.classList.toggle('hidden', !inStandby);
    }
    if (wledGroup) {
      wledGroup.classList.toggle('hidden', !hasWled);
    }
    if (badgeEl) {
      badgeEl.textContent = inStandby
        ? (hasWled ? 'STANDBY · WLED' : 'STANDBY · OLED')
        : 'WLED · AUDIO REACTIVE';
    }
    if (titleEl) {
      titleEl.textContent = translateTextToEn(
        inStandby
          ? (hasWled ? 'Экран и Подсветка' : 'Экран StandBy')
          : 'Синхронная подсветка'
      );
    }
    syncStandbyVisualModeUI();
    const oledCb = document.getElementById('standby-oled-shield-checkbox');
    if (oledCb) {
      oledCb.checked = Boolean(state.standbyOledProtection !== false);
    }
  }

  function hasOpenStandbyChildModalOrPopover() {
    const ids = [
      'top-settings-popover',
      'standby-queue-modal',
      'standby-library-modal',
      'standby-ai-modal',
      'quality-modal',
      'booklet-viewer-modal'
    ];
    return ids.some((id) => {
      const el = document.getElementById(id);
      return Boolean(el && !el.classList.contains('hidden'));
    });
  }

  function resetStandbyOledTransforms() {
    const overlay = document.getElementById('standby-tv-overlay');
    if (!overlay) return;
    overlay.classList.remove('is-chrome-idle', 'is-oled-dimmed');
    const content = overlay.querySelector('.standby-content');
    if (content) {
      content.style.transform = '';
    }
  }

  function tickStandbyOledBurnInShield() {
    const overlay = document.getElementById('standby-tv-overlay');
    if (!overlay || !isStandbyOrLandscapeVisible()) {
      resetStandbyOledTransforms();
      return;
    }
    if (state.standbyOledProtection === false) {
      resetStandbyOledTransforms();
      return;
    }

    // 60-second smooth elliptical pixel-shift orbit (±4px x ±3px)
    const now = Date.now();
    const phase = ((now % 60000) / 60000) * Math.PI * 2;
    const dx = (Math.sin(phase) * 4.0).toFixed(2);
    const dy = (Math.cos(phase) * 3.0).toFixed(2);
    const content = overlay.querySelector('.standby-content');
    if (content) {
      content.style.transform = `translate3d(${dx}px, ${dy}px, 0)`;
    }

    const idleMs = now - standbyOledShieldState.lastInteractionTs;
    const subModalOpen = hasOpenStandbyChildModalOrPopover();
    overlay.classList.toggle('is-chrome-idle', !subModalOpen && idleMs >= 6000);
    overlay.classList.toggle('is-oled-dimmed', !subModalOpen && idleMs >= 300000);
  }

  function noteStandbyUserInteraction() {
    standbyOledShieldState.lastInteractionTs = Date.now();
    const overlay = document.getElementById('standby-tv-overlay');
    if (overlay) {
      overlay.classList.remove('is-chrome-idle', 'is-oled-dimmed');
    }
  }

  function onStandbyModeVisibilityChanged(isOpen) {
    if (standbyOledShieldState.oledOrbitTimerId) {
      clearInterval(standbyOledShieldState.oledOrbitTimerId);
      standbyOledShieldState.oledOrbitTimerId = null;
    }
    if (!isOpen) {
      resetStandbyOledTransforms();
      return;
    }
    noteStandbyUserInteraction();
    syncStandbyVisualModeUI();
    standbyOledShieldState.oledOrbitTimerId = setInterval(tickStandbyOledBurnInShield, 3000);
    if (!standbyOledShieldState.boundWakeListeners && typeof window !== 'undefined') {
      standbyOledShieldState.boundWakeListeners = true;
      ['pointermove', 'pointerdown', 'touchstart', 'keydown', 'wheel'].forEach((evt) => {
        window.addEventListener(evt, () => {
          if (isStandbyOrLandscapeVisible()) {
            noteStandbyUserInteraction();
          }
        }, { passive: true });
      });
    }
  }

  // --- 6. Floating Pure-Black OLED Context Menu ---
  let contextCollectionRpcSeq = 0;
  const pendingContextCollectionRpcs = new Map();

  function interceptContextCollectionRpc(msg) {
    const reqId = msg && msg.id ? String(msg.id) : '';
    if (!reqId || !reqId.startsWith('ctx_col_') || !pendingContextCollectionRpcs.has(reqId)) {
      return false;
    }
    const entry = pendingContextCollectionRpcs.get(reqId);
    pendingContextCollectionRpcs.delete(reqId);
    if (entry.timeoutId) clearTimeout(entry.timeoutId);
    if (msg.status === 'error') {
      const errText = translateTextToEn(msg.error || (msg.data && msg.data.message) || 'Не удалось загрузить треки');
      showToast(errText);
      return true;
    }
    const payload = msg.data !== undefined ? msg.data : msg;
    if (typeof entry.onSuccess === 'function') {
      entry.onSuccess(payload);
    }
    return true;
  }

  function fetchCollectionTracksInBackground(action, params, onTracksResolved) {
    contextCollectionRpcSeq += 1;
    const reqId = `ctx_col_${Date.now()}_${contextCollectionRpcSeq}`;
    const timeoutId = setTimeout(() => {
      pendingContextCollectionRpcs.delete(reqId);
    }, 12000);

    pendingContextCollectionRpcs.set(reqId, {
      timeoutId,
      onSuccess: (data) => {
        let tracks = [];
        if (action === 'get_album') {
          const alb = (data && data.album) ? data.album : data;
          const rawTracks = (alb && Array.isArray(alb.tracks)) ? alb.tracks : [];
          const fallbackArt = (alb && (alb.artwork || alb.artwork_url)) || params.artwork || '';
          tracks = rawTracks.map((t) => ({
            ...t,
            artist: t.artist || (alb && alb.artist) || params.artist || '',
            album: t.album || (alb && alb.name) || params.name || '',
            artwork: t.artwork || t.artwork_url || fallbackArt
          }));
        } else {
          const rawTracks = (data && Array.isArray(data.tracks)) ? data.tracks : [];
          const fallbackArt = params.artwork || '';
          tracks = rawTracks.map((t) => ({
            ...t,
            artwork: t.artwork || t.artwork_url || fallbackArt
          }));
        }
        if (tracks.length === 0) {
          showToast(translateTextToEn('Нет треков'));
          return;
        }
        onTracksResolved(tracks);
      }
    });

    const sent = send({
      action,
      id: reqId,
      params
    });
    if (!sent) {
      clearTimeout(timeoutId);
      pendingContextCollectionRpcs.delete(reqId);
      showToast(IS_EN ? 'No connection to Mac server' : 'Нет соединения с сервером Mac');
    }
  }

  function closeAmrContextMenu() {
    const menu = document.getElementById('amr-context-menu');
    if (!menu || menu.classList.contains('hidden')) return;
    menu.classList.add('hidden');
    menu.setAttribute('aria-hidden', 'true');
    menu.innerHTML = '';
  }

  function openAmrContextMenu(config = {}) {
    const menu = document.getElementById('amr-context-menu');
    if (!menu) return;
    const items = Array.isArray(config.items) ? config.items.filter(Boolean) : [];
    if (items.length === 0) return;

    closeQueueOptionsPopover();
    triggerHaptic('medium');

    menu.innerHTML = '';
    if (config.title) {
      const hdr = document.createElement('div');
      hdr.className = 'amr-ctx-header';
      hdr.innerHTML = `
        <span class="amr-ctx-title">${escapeHtml(config.title)}</span>
        ${config.subtitle ? `<span class="amr-ctx-sub">${escapeHtml(config.subtitle)}</span>` : ''}
      `;
      menu.appendChild(hdr);
    }

    items.forEach((item) => {
      if (item.divider) {
        const div = document.createElement('div');
        div.className = 'amr-ctx-divider';
        menu.appendChild(div);
        return;
      }
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.setAttribute('role', 'menuitem');
      btn.className = `amr-ctx-item ${item.destructive ? 'is-destructive' : ''}`.trim();
      btn.innerHTML = `${item.svg || ''}<span>${escapeHtml(item.label || '')}</span>`;
      btn.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
        closeAmrContextMenu();
        if (typeof item.onSelect === 'function') {
          item.onSelect();
        }
      });
      menu.appendChild(btn);
    });

    menu.style.left = '12px';
    menu.style.top = '12px';
    menu.classList.remove('hidden');
    menu.setAttribute('aria-hidden', 'false');

    const vw = (typeof window !== 'undefined' && window.innerWidth) || 1024;
    const vh = (typeof window !== 'undefined' && window.innerHeight) || 768;
    const rect = menu.getBoundingClientRect ? menu.getBoundingClientRect() : { width: 240, height: 260 };
    const mw = rect.width || 240;
    const mh = rect.height || 260;
    const clampedX = Math.max(10, Math.min(vw - mw - 10, Number(config.clientX) || 40));
    const clampedY = Math.max(10, Math.min(vh - mh - 10, Number(config.clientY) || 40));
    menu.style.left = `${Math.round(clampedX)}px`;
    menu.style.top = `${Math.round(clampedY)}px`;
  }

  function bindContextMenuTrigger(el, buildMenuConfigFn, opts = {}) {
    if (!el || el.dataset.amrCtxBound === '1') return;
    el.dataset.amrCtxBound = '1';

    el.addEventListener('contextmenu', (e) => {
      if (e.target && e.target.closest && e.target.closest('input, textarea, select')) return;
      if (state.isDraggingQueueTrack) return;
      const cfg = buildMenuConfigFn();
      if (!cfg || !Array.isArray(cfg.items) || cfg.items.length === 0) return;
      e.preventDefault();
      e.stopPropagation();
      openAmrContextMenu({
        ...cfg,
        clientX: e.clientX,
        clientY: e.clientY
      });
    });

    if (opts.enableTouchLongPress) {
      let lpTimer = null;
      let startX = 0;
      let startY = 0;
      const clearLp = () => {
        if (lpTimer) {
          clearTimeout(lpTimer);
          lpTimer = null;
        }
      };
      el.addEventListener('touchstart', (e) => {
        if (!e.touches || e.touches.length !== 1) return;
        if (e.target && e.target.closest && e.target.closest('button, a')) return;
        const t = e.touches[0];
        startX = t.clientX;
        startY = t.clientY;
        clearLp();
        lpTimer = setTimeout(() => {
          lpTimer = null;
          const cfg = buildMenuConfigFn();
          if (!cfg || !Array.isArray(cfg.items) || cfg.items.length === 0) return;
          ignoreSyntheticClickUntil = Date.now() + 500;
          openAmrContextMenu({
            ...cfg,
            clientX: startX,
            clientY: startY
          });
        }, 500);
      }, { passive: true });
      el.addEventListener('touchmove', (e) => {
        if (!lpTimer || !e.touches || e.touches.length !== 1) return;
        const t = e.touches[0];
        if (Math.hypot(t.clientX - startX, t.clientY - startY) > 10) {
          clearLp();
        }
      }, { passive: true });
      el.addEventListener('touchend', clearLp);
      el.addEventListener('touchcancel', clearLp);
    }
  }

  const CTX_ICONS = {
    play: `<svg viewBox="0 0 24 24" fill="currentColor"><polygon points="6 4 20 12 6 20 6 4"/></svg>`,
    shuffle: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polyline points="16 3 21 3 21 8"/><line x1="4" y1="20" x2="21" y2="3"/><polyline points="21 16 21 21 16 21"/><line x1="15" y1="15" x2="21" y2="21"/><line x1="4" y1="4" x2="9" y2="9"/></svg>`,
    next: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><polygon points="4 5 13 11 4 17 4 5" fill="currentColor" stroke="none"/><line x1="15" y1="6" x2="21" y2="6"/><line x1="15" y1="11" x2="21" y2="11"/><line x1="15" y1="16" x2="21" y2="16"/></svg>`,
    queue: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><line x1="3" y1="6" x2="15" y2="6"/><line x1="3" y1="12" x2="15" y2="12"/><line x1="3" y1="18" x2="11" y2="18"/><line x1="18" y1="13" x2="18" y2="21"/><line x1="14" y1="17" x2="22" y2="17"/></svg>`,
    plus: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>`,
    trash: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="3 6 5 6 21 6"/><path d="M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6"/><path d="M10 11v6M14 11v6"/></svg>`,
    radio: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M4.93 19.07a10 10 0 0 1 0-14.14"/><path d="M7.76 16.24a6 6 0 0 1 0-8.48"/><circle cx="12" cy="12" r="2" fill="currentColor"/><path d="M16.24 7.76a6 6 0 0 1 0 8.48"/><path d="M19.07 4.93a10 10 0 0 1 0 14.14"/></svg>`,
    artist: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M20 21v-2a4 4 0 0 0-4-4H8a4 4 0 0 0-4 4v2"/><circle cx="12" cy="7" r="4"/></svg>`,
    album: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="10"/><circle cx="12" cy="12" r="3"/></svg>`,
    more: `<svg viewBox="0 0 24 24" fill="currentColor"><circle cx="5" cy="12" r="1.8"/><circle cx="12" cy="12" r="1.8"/><circle cx="19" cy="12" r="1.8"/></svg>`
  };

  function buildTrackContextMenuItems(trackObj, opts = {}) {
    const tName = String((trackObj && (trackObj.name || trackObj.trackName)) || '').trim();
    const tArtist = String((trackObj && (trackObj.artist || trackObj.artistName)) || '').trim();
    const tAlbum = String((trackObj && (trackObj.album || trackObj.collectionName)) || '').trim();
    if (!tName) return null;

    const items = [];
    if (typeof opts.onPlay === 'function') {
      items.push({
        label: translateTextToEn('Слушать'),
        svg: CTX_ICONS.play,
        onSelect: () => opts.onPlay()
      });
    }
    if (!opts.isNowPlayingRow) {
      items.push({
        label: translateTextToEn('Сыграть следующим'),
        svg: CTX_ICONS.next,
        onSelect: () => enqueueSingleTrackOptimistic(trackObj, true)
      });
      items.push({
        label: translateTextToEn('Добавить в очередь'),
        svg: CTX_ICONS.queue,
        onSelect: () => enqueueSingleTrackOptimistic(trackObj, false)
      });
    }
    items.push({ divider: true });
    if (tAlbum) {
      items.push({
        label: translateTextToEn('Перейти к альбому'),
        svg: CTX_ICONS.album,
        onSelect: () => openTrackAlbumForTarget(trackObj)
      });
    }
    if (isMeaningfulAlbumArtistName(tArtist)) {
      items.push({
        label: translateTextToEn('Перейти к исполнителю'),
        svg: CTX_ICONS.artist,
        onSelect: () => openArtistForTarget(trackObj, '', { source: 'catalog' })
      });
    }
    items.push({
      label: translateTextToEn('По текущей песне'),
      svg: CTX_ICONS.radio,
      onSelect: () => {
        optimisticPlay();
        markWaitingForPlayback({ isStation: true, targetName: tName });
        setUIBusy(true, `Запуск радио по треку «${tName}»...`);
        send({
          action: 'play_station',
          params: {
            type: 'track',
            query: `${tArtist} ${tName}`.trim(),
            name: tName,
            title: tName,
            artist: tArtist,
            id: String(trackObj.id || trackObj.trackId || '')
          }
        });
      }
    });
    if (state.allowLibraryModification !== false) {
      items.push({ divider: true });
      items.push({
        label: translateTextToEn('Добавить в новый плейлист…'),
        svg: CTX_ICONS.plus,
        onSelect: () => openNewPlaylistModal({
          defaultName: tName,
          tracks: [trackObj],
          isQueueSave: false
        })
      });
      const inLib = isTrackInLibraryClient(trackObj);
      if (!inLib) {
        items.push({
          label: translateTextToEn('Добавить в медиатеку'),
          svg: CTX_ICONS.plus,
          onSelect: () => addTrackDirectlyToLibraryOptimistic(trackObj)
        });
      } else {
        items.push({
          label: translateTextToEn('Удалить трек из медиатеки'),
          svg: CTX_ICONS.trash,
          destructive: true,
          onSelect: () => promptRemoveTrackFromLibrary(trackObj)
        });
      }
    }
    items.push({ divider: true });
    items.push({
      label: translateTextToEn('Действия с треком'),
      svg: CTX_ICONS.more,
      onSelect: () => openTrackActionsModal(opts.isNowPlayingRow ? null : trackObj)
    });

    return {
      title: tName,
      subtitle: [tArtist, tAlbum].filter(Boolean).join(' • '),
      items
    };
  }

  function attachTrackRowEnhancements(row, trackObj, opts = {}) {
    if (!row || !trackObj) return;
    bindContextMenuTrigger(row, () => buildTrackContextMenuItems(trackObj, opts), {
      enableTouchLongPress: false
    });
  }

  function attachQueueUpcomingRowEnhancements(row, trackObj, initialIdx) {
    if (!row || !trackObj) return;
    const resolveLiveIdx = () => {
      const parsed = Number(row.dataset.upcomingIndex);
      return Number.isInteger(parsed) && parsed >= 0 ? parsed : initialIdx;
    };

    bindContextMenuTrigger(row, () => {
      const liveIdx = resolveLiveIdx();
      const base = buildTrackContextMenuItems({ ...trackObj, _queueUpcomingIndex: liveIdx }, {
        onPlay: () => {
          optimisticPlay();
          markWaitingForPlayback({ targetName: trackObj.name || '', expectedTrackName: trackObj.name || '' });
          send({ action: 'queue_play_index', params: { index: liveIdx } });
        }
      });
      if (!base) return null;
      base.items.splice(2, 0, {
        label: translateTextToEn('Удалить из очереди'),
        svg: CTX_ICONS.trash,
        destructive: true,
        onSelect: () => removeQueueTrackOptimistic(liveIdx)
      });
      return base;
    }, { enableTouchLongPress: false });
  }

  function attachAlbumCardContextMenu(card, alb, originKey = 'library-albums', albumSource = 'catalog') {
    if (!card || !alb) return;
    bindContextMenuTrigger(card, () => {
      const albName = String(alb.name || alb.title || '').trim();
      const albArtist = String(alb.artist || alb.sub || alb.subtitle || '').trim();
      const albId = String(alb.id || alb.collectionId || '').trim();
      const albArt = alb.artwork || alb.artwork_url || '';
      if (!albName) return null;

      const matchedLib = typeof findMatchingLibraryAlbum === 'function' ? findMatchingLibraryAlbum(alb) : null;
      const inLib = Boolean(alb.in_library || alb.is_local || matchedLib);
      const items = [
        {
          label: translateTextToEn('Слушать'),
          svg: CTX_ICONS.play,
          onSelect: () => {
            optimisticPlay();
            markWaitingForPlayback({ targetName: albName });
            setUIBusy(true, 'Запуск альбома...');
            send({
              action: 'play_album',
              params: { id: albId, name: albName, artist: albArtist, shuffle: false }
            });
          }
        },
        {
          label: translateTextToEn('Перемешать'),
          svg: CTX_ICONS.shuffle,
          onSelect: () => {
            optimisticPlay();
            markWaitingForPlayback({ targetName: albName });
            setUIBusy(true, 'Перемешивание альбома...');
            send({
              action: 'play_album',
              params: { id: albId, name: albName, artist: albArtist, shuffle: true }
            });
          }
        },
        {
          label: translateTextToEn('Включить далее'),
          svg: CTX_ICONS.next,
          onSelect: () => {
            fetchCollectionTracksInBackground('get_album', {
              id: albId,
              name: albName,
              artist: albArtist,
              artwork: albArt,
              country: getActiveStorefront(),
              source: albumSource
            }, (tracks) => enqueueTrackListOptimistic(tracks, true, albName));
          }
        },
        {
          label: translateTextToEn('Добавить в очередь'),
          svg: CTX_ICONS.queue,
          onSelect: () => {
            fetchCollectionTracksInBackground('get_album', {
              id: albId,
              name: albName,
              artist: albArtist,
              artwork: albArt,
              country: getActiveStorefront(),
              source: albumSource
            }, (tracks) => enqueueTrackListOptimistic(tracks, false, albName));
          }
        }
      ];

      if (isMeaningfulAlbumArtistName(albArtist)) {
        items.push({ divider: true });
        items.push({
          label: translateTextToEn('Перейти к исполнителю'),
          svg: CTX_ICONS.artist,
          onSelect: () => openArtistDetail({ name: albArtist, artist: albArtist }, originKey, { source: 'catalog' })
        });
      }

      if (state.allowLibraryModification !== false) {
        items.push({ divider: true });
        if (!inLib) {
          items.push({
            label: translateTextToEn('Добавить в медиатеку'),
            svg: CTX_ICONS.plus,
            onSelect: () => {
              state.lastLibraryAddTarget = 'card';
              send({
                action: 'add_playlist_to_library',
                params: {
                  id: albId,
                  name: albName,
                  artist: albArtist,
                  artwork: albArt,
                  is_album: true,
                  tracks: []
                }
              });
              showToast(translateTextToEn('Добавление...'));
            }
          });
        } else {
          items.push({
            label: translateTextToEn('Удалить из медиатеки'),
            svg: CTX_ICONS.trash,
            destructive: true,
            onSelect: () => promptRemoveAlbumFromLibrary(matchedLib || alb)
          });
        }
      }

      return {
        title: albName,
        subtitle: albArtist,
        items
      };
    }, { enableTouchLongPress: true });
  }

  function attachPlaylistCardContextMenu(card, pl, _originKey = 'playlists') {
    if (!card || !pl) return;
    bindContextMenuTrigger(card, () => {
      const plName = String(pl.name || pl.title || '').trim();
      const plId = String(pl.id || '').trim();
      const plUrl = String(pl.url || '').trim();
      const plArt = pl.artwork_url || pl.artworkUrl || pl.artwork || '';
      if (!plName) return null;

      const matchedLocal = typeof findMatchingLocalPlaylist === 'function'
        ? findMatchingLocalPlaylist(plName, plId, 0, pl.catalog_id || '')
        : null;
      const isLocal = Boolean(pl.is_local || pl.in_library || matchedLocal);
      const localName = (matchedLocal && matchedLocal.name) || pl.local_name || plName;

      const buildFetchParams = () => ({
        playlist: isLocal ? localName : plName,
        id: plId,
        url: plUrl,
        is_local: isLocal,
        artwork: plArt,
        country: getActiveStorefront()
      });

      const items = [
        {
          label: translateTextToEn('Слушать'),
          svg: CTX_ICONS.play,
          onSelect: () => {
            optimisticPlay();
            markWaitingForPlayback({ targetName: plName });
            setUIBusy(true, 'Запуск плейлиста...');
            send({
              action: 'play_playlist',
              params: isLocal
                ? { playlist: localName, shuffle: false, is_local: true }
                : { playlist: plName, id: plId, url: plUrl, shuffle: false }
            });
          }
        },
        {
          label: translateTextToEn('Перемешать'),
          svg: CTX_ICONS.shuffle,
          onSelect: () => {
            optimisticPlay();
            markWaitingForPlayback({ targetName: plName });
            setUIBusy(true, 'Перемешивание...');
            send({
              action: 'play_playlist',
              params: isLocal
                ? { playlist: localName, shuffle: true, is_local: true }
                : { playlist: plName, id: plId, url: plUrl, shuffle: true }
            });
          }
        },
        {
          label: translateTextToEn('Включить далее'),
          svg: CTX_ICONS.next,
          onSelect: () => {
            fetchCollectionTracksInBackground('get_playlist_tracks', buildFetchParams(), (tracks) => {
              enqueueTrackListOptimistic(tracks, true, plName);
            });
          }
        },
        {
          label: translateTextToEn('Добавить в очередь'),
          svg: CTX_ICONS.queue,
          onSelect: () => {
            fetchCollectionTracksInBackground('get_playlist_tracks', buildFetchParams(), (tracks) => {
              enqueueTrackListOptimistic(tracks, false, plName);
            });
          }
        }
      ];

      if (state.allowLibraryModification !== false) {
        if (!isLocal) {
          items.push({ divider: true });
          items.push({
            label: translateTextToEn('В плейлисты'),
            svg: CTX_ICONS.plus,
            onSelect: () => {
              fetchCollectionTracksInBackground('get_playlist_tracks', buildFetchParams(), (tracks) => {
                state.lastLibraryAddTarget = 'card';
                send({
                  action: 'add_playlist_to_library',
                  params: {
                    id: plId,
                    name: plName,
                    artwork: plArt,
                    is_album: false,
                    tracks
                  }
                });
                showToast(translateTextToEn('Добавление...'));
              });
            }
          });
        } else if (typeof isProtectedSystemPlaylistClient === 'function' && !isProtectedSystemPlaylistClient(localName)) {
          items.push({ divider: true });
          items.push({
            label: translateTextToEn('Удалить плейлист'),
            svg: CTX_ICONS.trash,
            destructive: true,
            onSelect: () => promptRemovePlaylistFromLibrary(matchedLocal || pl)
          });
        }
      }

      return {
        title: plName,
        subtitle: pl.curator_name || translateTextToEn('Плейлист'),
        items
      };
    }, { enableTouchLongPress: true });
  }

  function attachArtistRowContextMenu(row, art, sourceMode = 'library') {
    if (!row || !art) return;
    bindContextMenuTrigger(row, () => {
      const artistName = String(art.name || art.artist || art.artistName || '').trim();
      if (!artistName) return null;
      const matchedLib = typeof findMatchingLibraryArtist === 'function' ? findMatchingLibraryArtist(artistName) : null;
      const inLib = Boolean(sourceMode === 'library' || art.in_library || matchedLib);

      const items = [
        {
          label: translateTextToEn('Радио'),
          svg: CTX_ICONS.radio,
          onSelect: () => {
            optimisticPlay();
            markWaitingForPlayback({ isStation: true, targetName: artistName });
            setUIBusy(true, `Запуск радио по артисту «${artistName}»...`);
            send({
              action: 'play_station',
              params: { type: 'artist', query: artistName, name: artistName, id: art.id || '' }
            });
          }
        },
        {
          label: translateTextToEn('Полная дискография'),
          svg: CTX_ICONS.artist,
          onSelect: () => openArtistDetail(art, sourceMode === 'library' ? 'library-artists' : 'search', { source: 'catalog' })
        }
      ];

      if (inLib && state.allowLibraryModification !== false && typeof promptRemoveArtistFromLibrary === 'function') {
        items.push({ divider: true });
        items.push({
          label: translateTextToEn('Удалить из медиатеки'),
          svg: CTX_ICONS.trash,
          destructive: true,
          onSelect: () => promptRemoveArtistFromLibrary(matchedLib || art)
        });
      }

      return {
        title: artistName,
        subtitle: translateTextToEn('Исполнитель'),
        items
      };
    }, { enableTouchLongPress: true });
  }

  // --- 7. Global Hardware Keyboard Shortcuts & Setup ---
  function handleGlobalHardwareShortcuts(e) {
    if (!e || !e.metaKey || e.ctrlKey || e.altKey) return;
    const activeEl = document.activeElement;
    if (activeEl) {
      const tag = String(activeEl.tagName || '').toUpperCase();
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || activeEl.isContentEditable) {
        return;
      }
    }
    const authOverlay = document.getElementById('device-auth-overlay');
    if (authOverlay && !authOverlay.classList.contains('hidden')) return;
    if (dom.modalAppleAuth && !dom.modalAppleAuth.classList.contains('hidden')) return;

    const keyLower = String(e.key || '').toLowerCase();
    const code = String(e.code || '');
    const standalone = typeof isStandalonePwaMode === 'function' && isStandalonePwaMode();

    // ⌘ + ArrowRight / ArrowLeft -> Next / Previous track
    if (!e.shiftKey && e.key === 'ArrowRight') {
      e.preventDefault();
      sendThrottledTransport('next');
      return;
    }
    if (!e.shiftKey && e.key === 'ArrowLeft') {
      e.preventDefault();
      sendThrottledTransport('previous');
      return;
    }

    // ⌘ + ArrowUp / ArrowDown -> Volume ±2%
    if (!e.shiftKey && (e.key === 'ArrowUp' || e.key === 'ArrowDown')) {
      if (!isSleepVolumeControllable()) return;
      e.preventDefault();
      const delta = e.key === 'ArrowUp' ? 2 : -2;
      const maxVol = (state.lockVolume100 && state.ampVolumeControlEnabled) ? (state.ampMaxVolume || 80) : 100;
      const nextVol = Math.max(0, Math.min(maxVol, Math.round((Number(state.volume) || 0) + delta)));
      state.volume = nextVol;
      if (typeof renderVolumeUI === 'function') renderVolumeUI();
      send({ action: 'set_volume', params: { volume: nextVol } });
      return;
    }

    // ⌘ + K (or ⌘ + F in standalone PWA) -> Open Search & focus input
    if (!e.shiftKey && (code === 'KeyK' || keyLower === 'k' || (standalone && (code === 'KeyF' || keyLower === 'f')))) {
      e.preventDefault();
      if (isStandbyOrLandscapeVisible()) {
        closeStandbyMode();
      }
      if (isDesktopLayout()) {
        switchDesktopTab('search');
      } else {
        switchMobileView('view-search');
      }
      setTimeout(() => {
        if (dom.searchInput) dom.searchInput.focus();
      }, 40);
      return;
    }

    // Shift + ⌘ + T (or ⌘ + T in standalone PWA) -> Toggle StandBy / TV Mode
    if ((e.shiftKey || standalone) && (code === 'KeyT' || keyLower === 't')) {
      if (window.innerWidth >= 768) {
        e.preventDefault();
        if (isStandbyOrLandscapeVisible()) {
          closeStandbyMode();
        } else {
          openStandbyMode();
        }
      }
      return;
    }

    // ⌘ + S -> Toggle Signal Path Inspector
    if (!e.shiftKey && (code === 'KeyS' || keyLower === 's')) {
      e.preventDefault();
      if (dom.qualityModal && !dom.qualityModal.classList.contains('hidden')) {
        closeQualityModal();
      } else {
        openQualityModal();
      }
      return;
    }

    // ⌘ + B -> Toggle Digital Booklet
    if (!e.shiftKey && (code === 'KeyB' || keyLower === 'b')) {
      e.preventDefault();
      const bookletModal = document.getElementById('booklet-viewer-modal');
      if (bookletModal && !bookletModal.classList.contains('hidden')) {
        closeBookletViewer();
      } else {
        const bookletBtn = document.getElementById('btn-open-booklet');
        if (bookletBtn && !bookletBtn.classList.contains('hidden')) {
          openBookletViewer();
        }
      }
      return;
    }

    // ⌘ + L -> Quick-toggle Late-Night DRC
    if (!e.shiftKey && (code === 'KeyL' || keyLower === 'l')) {
      if (state.allowDspPresetSelection === false) return;
      e.preventDefault();
      const isCurrentlyOn = Boolean(state.lateNightDrcMode && state.lateNightDrcMode !== 'off');
      const nextMode = isCurrentlyOn ? 'off' : (state.lateNightDrcProfile === 'concert' ? 'concert' : 'gentle');
      state.lateNightDrcMode = nextMode;
      state.lateNightDrcEnabled = nextMode !== 'off';
      if (typeof syncLateNightBadgeOnly === 'function') syncLateNightBadgeOnly();
      updateSignalPathDetails();
      send({ action: 'set_late_night_drc', params: { mode: nextMode, enabled: nextMode !== 'off' } });
      showToast(nextMode !== 'off'
        ? (IS_EN ? '🌙 Late-Night DRC Enabled' : '🌙 Ночной режим (DRC) включён')
        : (IS_EN ? '🌙 Late-Night DRC Off (Bit-Perfect)' : '🌙 Ночной режим выключен (Bit-Perfect)'));
      return;
    }

    // ⌘ + D -> Quick-toggle Voice Ducking (-80%)
    if (!e.shiftKey && (code === 'KeyD' || keyLower === 'd')) {
      e.preventDefault();
      const nextDucked = !state.isDucked;
      state.isDucked = nextDucked;
      send({ action: 'set_ducking', params: { enabled: nextDucked, reduction: 80.0 } });
      showToast(nextDucked
        ? (IS_EN ? '🔉 Voice Ducking Active (−80%)' : '🔉 Приглушение для разговора (−80%)')
        : (IS_EN ? '🔊 Volume Restored' : '🔊 Громкость восстановлена'));
    }
  }

  function bindDisclosureToggle(btnId, bodyId) {
    const btn = document.getElementById(btnId);
    const body = document.getElementById(bodyId);
    if (!btn || !body) return;
    btn.addEventListener('click', () => {
      triggerHaptic('light');
      const willExpand = body.classList.contains('hidden');
      body.classList.toggle('hidden', !willExpand);
      btn.setAttribute('aria-expanded', willExpand ? 'true' : 'false');
    });
  }

  function setupIOSParityEnhancements() {
    // 1. Signal Path Tabs, Stereo Master, Disclosures & A/B Compare
    ['path', 'dsp', 'analysis'].forEach((tabKey) => {
      const btn = document.getElementById(`signal-tab-btn-${tabKey}`);
      if (btn) {
        btn.addEventListener('click', () => {
          triggerHaptic('light');
          switchSignalPathTab(tabKey);
        });
      }
    });

    const btnOpenDspTab = document.getElementById('btn-signal-open-dsp-tab');
    if (btnOpenDspTab) {
      btnOpenDspTab.addEventListener('click', () => {
        triggerHaptic('light');
        switchSignalPathTab('dsp');
      });
    }

    bindDisclosureToggle('btn-toggle-mastering-drc', 'signal-mastering-disclosure-body');
    bindDisclosureToggle('btn-toggle-dsp-ab', 'dsp-ab-compare-body');
    bindDisclosureToggle('btn-toggle-room-ab', 'room-peq-ab-body');

    const abSelectA = document.getElementById('dsp-ab-select-a');
    const abSelectB = document.getElementById('dsp-ab-select-b');
    if (abSelectA) {
      abSelectA.addEventListener('change', (e) => {
        dspAbState.slotAPresetId = String(e.target.value || '');
        syncDspAbCompareUI();
      });
    }
    if (abSelectB) {
      abSelectB.addEventListener('change', (e) => {
        dspAbState.slotBPresetId = String(e.target.value || '');
        syncDspAbCompareUI();
      });
    }

    const btnAbSlotA = document.getElementById('btn-dsp-ab-slot-a');
    const btnAbSlotB = document.getElementById('btn-dsp-ab-slot-b');
    const btnAbBypass = document.getElementById('btn-dsp-ab-bypass');
    const btnBlindToggle = document.getElementById('btn-dsp-blind-toggle');
    const btnBlindReveal = document.getElementById('btn-dsp-blind-reveal');

    if (btnAbSlotA) {
      btnAbSlotA.addEventListener('click', () => {
        const targetId = (dspAbState.blindActive && dspAbState.blindSwapped)
          ? dspAbState.slotBPresetId
          : dspAbState.slotAPresetId;
        selectDspPresetByIdFromAb(targetId);
      });
    }
    if (btnAbSlotB) {
      btnAbSlotB.addEventListener('click', () => {
        const targetId = (dspAbState.blindActive && dspAbState.blindSwapped)
          ? dspAbState.slotAPresetId
          : dspAbState.slotBPresetId;
        selectDspPresetByIdFromAb(targetId);
      });
    }
    if (btnAbBypass) {
      btnAbBypass.addEventListener('click', () => {
        selectDspPresetByIdFromAb('builtin_passthrough');
      });
    }
    if (btnBlindToggle) {
      btnBlindToggle.addEventListener('click', () => {
        triggerHaptic('toggle');
        dspAbState.blindActive = !dspAbState.blindActive;
        dspAbState.blindSwapped = dspAbState.blindActive ? (Math.random() < 0.5) : false;
        dspAbState.blindRevealed = false;
        syncDspAbCompareUI();
      });
    }
    if (btnBlindReveal) {
      btnBlindReveal.addEventListener('click', () => {
        triggerHaptic('medium');
        dspAbState.blindRevealed = true;
        syncDspAbCompareUI();
      });
    }

    const btnRoomAbA = document.getElementById('btn-room-ab-slot-a');
    const btnRoomAbB = document.getElementById('btn-room-ab-slot-b');
    const btnRoomAbFlat = document.getElementById('btn-room-ab-flat');
    const selectRoomProfileForAb = (idx) => {
      const profiles = (state.roomAcoustic && Array.isArray(state.roomAcoustic.profiles))
        ? state.roomAcoustic.profiles
        : [];
      const prof = profiles[idx];
      if (!prof || !prof.id) return;
      triggerHaptic('light');
      state.roomAcoustic.active_profile_id = String(prof.id);
      state.roomAcoustic.active_profile = prof;
      state.roomAcoustic.enabled = true;
      updateRoomAcousticUI(state.roomAcoustic);
      send({ action: 'select_room_profile', params: { profile_id: String(prof.id) } });
      send({ action: 'set_room_correction_enabled', params: { enabled: true } });
    };
    if (btnRoomAbA) btnRoomAbA.addEventListener('click', () => selectRoomProfileForAb(0));
    if (btnRoomAbB) btnRoomAbB.addEventListener('click', () => selectRoomProfileForAb(1));
    if (btnRoomAbFlat) {
      btnRoomAbFlat.addEventListener('click', () => {
        triggerHaptic('light');
        state.roomAcoustic.enabled = false;
        updateRoomAcousticUI(state.roomAcoustic);
        send({ action: 'set_room_correction_enabled', params: { enabled: false } });
      });
    }

    // 2. Sleep Timer Modal & Triggers
    const btnPlayerSleepPill = document.getElementById('player-sleep-timer-pill');
    const btnQueueSleep = document.getElementById('btn-queue-sleep-timer');
    const sleepModal = document.getElementById('sleep-timer-modal');
    const btnCloseSleep = document.getElementById('btn-close-sleep-timer');
    const btnCancelSleep = document.getElementById('btn-sleep-timer-cancel');
    const btnSleepEndTrack = document.getElementById('btn-sleep-end-of-track');
    const btnSleepEndAlbum = document.getElementById('btn-sleep-end-of-album');
    const sleepFadeCb = document.getElementById('sleep-fade-out-checkbox');
    const sleepAmpCb = document.getElementById('sleep-amp-standby-checkbox');

    if (btnPlayerSleepPill) btnPlayerSleepPill.addEventListener('click', openSleepTimerModal);
    if (btnQueueSleep) btnQueueSleep.addEventListener('click', openSleepTimerModal);
    if (btnCloseSleep) btnCloseSleep.addEventListener('click', closeSleepTimerModal);
    if (sleepModal) {
      sleepModal.addEventListener('click', (e) => {
        if (e.target === sleepModal) closeSleepTimerModal();
      });
    }
    if (btnCancelSleep) {
      btnCancelSleep.addEventListener('click', () => {
        cancelSleepTimer({ restoreStopAfter: true, showFeedback: true });
      });
    }
    document.querySelectorAll('.sleep-timer-preset-tile').forEach((tile) => {
      tile.addEventListener('click', () => {
        const mins = Number(tile.getAttribute('data-sleep-minutes') || 15);
        startSleepTimerCountdown(mins);
        closeSleepTimerModal();
      });
    });
    if (btnSleepEndTrack) {
      btnSleepEndTrack.addEventListener('click', () => {
        if (sleepTimerState.mode === 'endOfTrack') {
          cancelSleepTimer();
        } else {
          startSleepTimerEndOfTrack();
          closeSleepTimerModal();
        }
      });
    }
    if (btnSleepEndAlbum) {
      btnSleepEndAlbum.addEventListener('click', () => {
        if (sleepTimerState.mode === 'endOfAlbum') {
          cancelSleepTimer();
        } else {
          startSleepTimerEndOfAlbum();
          closeSleepTimerModal();
        }
      });
    }
    if (sleepFadeCb) {
      sleepFadeCb.addEventListener('change', (e) => {
        sleepTimerState.fadeOutEnabled = Boolean(e.target.checked);
        try {
          localStorage.setItem('amr_sleep_fade_out', sleepTimerState.fadeOutEnabled ? 'true' : 'false');
        } catch (_) {}
      });
    }
    if (sleepAmpCb) {
      sleepAmpCb.addEventListener('change', (e) => {
        sleepTimerState.ampStandbyEnabled = Boolean(e.target.checked);
        try {
          localStorage.setItem('amr_sleep_amp_standby', sleepTimerState.ampStandbyEnabled ? 'true' : 'false');
        } catch (_) {}
      });
    }
    syncSleepTimerUI();

    // 3. Queue Options Menu & New Playlist Modal
    const btnQueueOpts = document.getElementById('btn-queue-options-menu');
    if (btnQueueOpts) {
      btnQueueOpts.addEventListener('click', toggleQueueOptionsPopover);
    }
    ['btn-stop-after-current', 'btn-clear-queue'].forEach((id) => {
      const el = document.getElementById(id);
      if (el) {
        el.addEventListener('click', () => closeQueueOptionsPopover());
      }
    });

    const newPlModal = document.getElementById('new-playlist-modal');
    const btnNewPlCancel = document.getElementById('btn-new-playlist-cancel');
    const btnNewPlSave = document.getElementById('btn-new-playlist-save');
    const newPlInput = document.getElementById('new-playlist-name-input');
    const btnStationCreatePl = document.getElementById('btn-station-create-playlist');

    if (btnNewPlCancel) btnNewPlCancel.addEventListener('click', closeNewPlaylistModal);
    if (btnNewPlSave) btnNewPlSave.addEventListener('click', submitNewPlaylistModal);
    if (newPlModal) {
      newPlModal.addEventListener('click', (e) => {
        if (e.target === newPlModal) closeNewPlaylistModal();
      });
    }
    if (newPlInput) {
      newPlInput.addEventListener('keydown', (e) => {
        if (e.key === 'Enter') {
          e.preventDefault();
          submitNewPlaylistModal();
        }
      });
    }
    if (btnStationCreatePl) {
      btnStationCreatePl.addEventListener('click', () => {
        const t = getActiveActionTrack();
        if (!t || !(t.name || t.trackName)) return;
        const trackTitle = String(t.name || t.trackName).trim();
        closeStationPickerModal();
        openNewPlaylistModal({
          defaultName: trackTitle,
          tracks: [t],
          isQueueSave: false
        });
      });
    }

    // 4. Compact Detail Header Chips (Artist Source Switch & Album Artist / Radio)
    const btnArtistToggleSource = document.getElementById('btn-artist-toggle-source');
    if (btnArtistToggleSource) {
      btnArtistToggleSource.addEventListener('click', () => {
        const det = state.currentLibraryArtistDetail;
        if (!det || !det.artist) return;
        const nextSource = det.is_library_view ? 'catalog' : 'library';
        openArtistDetail({
          id: det.id || '',
          name: det.artist,
          artist: det.artist,
          artwork: det.artwork || '',
          in_library: true
        }, state.artistDetailReturnOrigin || 'library-artists', { source: nextSource });
      });
    }

    const btnDetailOpenArtist = document.getElementById('btn-detail-open-artist');
    if (btnDetailOpenArtist) {
      btnDetailOpenArtist.addEventListener('click', () => {
        const albObj = state.currentAlbumDetail || state.currentPlaylistDetail;
        const artistName = albObj ? String(albObj.artist || albObj.sub || albObj.subtitle || '').trim() : '';
        if (!isMeaningfulAlbumArtistName(artistName)) return;
        openArtistDetail({ name: artistName, artist: artistName }, 'playlist-detail', { source: 'catalog' });
      });
    }

    const btnDetailArtistRadio = document.getElementById('btn-detail-artist-radio');
    if (btnDetailArtistRadio) {
      btnDetailArtistRadio.addEventListener('click', () => {
        const albObj = state.currentAlbumDetail || state.currentPlaylistDetail;
        const artistName = albObj ? String(albObj.artist || albObj.sub || albObj.subtitle || '').trim() : '';
        if (!isMeaningfulAlbumArtistName(artistName)) return;
        triggerHaptic('medium');
        optimisticPlay();
        markWaitingForPlayback({ isStation: true, targetName: artistName });
        setUIBusy(true, `Запуск радио по артисту «${artistName}»...`, btnDetailArtistRadio);
        send({
          action: 'play_station',
          params: { type: 'artist', query: artistName, name: artistName }
        });
      });
    }

    // 5. StandBy Visual Modes & OLED Burn-In Shield Controls
    const standbyVisSelect = document.getElementById('standby-visual-mode-select');
    if (standbyVisSelect) {
      standbyVisSelect.value = state.standbyVisualMode || 'rta';
      standbyVisSelect.addEventListener('change', (e) => {
        applyStandbyVisualMode(e.target.value, true);
      });
    }
    const standbyOledCb = document.getElementById('standby-oled-shield-checkbox');
    if (standbyOledCb) {
      standbyOledCb.checked = Boolean(state.standbyOledProtection !== false);
      standbyOledCb.addEventListener('change', (e) => {
        const enabled = Boolean(e.target.checked);
        state.standbyOledProtection = enabled;
        try {
          localStorage.setItem('amr_standby_oled_protection', enabled ? 'true' : 'false');
        } catch (_) {}
        triggerHaptic('toggle');
        if (!enabled) {
          resetStandbyOledTransforms();
        } else {
          noteStandbyUserInteraction();
          tickStandbyOledBurnInShield();
        }
      });
    }
    const rtaBackdropEl = document.getElementById('standby-rta-backdrop');
    if (rtaBackdropEl) {
      rtaBackdropEl.addEventListener('click', (e) => {
        e.stopPropagation();
        cycleStandbyVisualMode();
      });
    }
    syncStandbyVisualModeUI();
    if (isStandbyOrLandscapeVisible()) {
      onStandbyModeVisibilityChanged(true);
    }

    // 6. Global Outside Click / Scroll Dismissal for Context Menu & Queue Popover
    document.addEventListener('click', (e) => {
      const qPop = document.getElementById('queue-options-popover');
      if (qPop && !qPop.classList.contains('hidden')) {
        const inWrap = e.target && e.target.closest && e.target.closest('.queue-options-menu-wrap');
        if (!inWrap) closeQueueOptionsPopover();
      }
      const ctxMenu = document.getElementById('amr-context-menu');
      if (ctxMenu && !ctxMenu.classList.contains('hidden')) {
        if (!ctxMenu.contains(e.target)) closeAmrContextMenu();
      }
    });

    if (typeof window !== 'undefined') {
      window.addEventListener('scroll', () => {
        closeAmrContextMenu();
      }, { capture: true, passive: true });
      window.addEventListener('resize', () => {
        closeAmrContextMenu();
        closeQueueOptionsPopover();
      }, { passive: true });
    }

    // 7. Global Hardware Keyboard Shortcuts
    document.addEventListener('keydown', handleGlobalHardwareShortcuts);
  }
