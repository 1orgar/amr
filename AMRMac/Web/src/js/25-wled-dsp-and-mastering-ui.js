  function pushWledSettingsToServer() {
    const modeSel = document.getElementById('wled-mode-select');
    const idleSel = document.getElementById('wled-idle-timeout-select');
    const mode = modeSel ? modeSel.value : 'ambilight';
    const params = { mode };
    if (idleSel) {
      const parsedIdle = parseInt(idleSel.value, 10);
      if (!Number.isNaN(parsedIdle)) {
        params.idle_auto_off_seconds = parsedIdle;
      }
    }

    send({
      action: 'set_wled_settings',
      params
    });
  }

  function updateDSPSettingsUI(data) {
    if (!data || typeof data !== 'object') return;
    state.lastDspSettings = Object.assign({}, data);
    if (data.is_dlna_active !== undefined) {
      state.isDlnaActive = Boolean(data.is_dlna_active);
    }
    if (data.room_acoustic && typeof data.room_acoustic === 'object') {
      updateRoomAcousticUI(data.room_acoustic, { skipSignalRefresh: true });
    }
    if (data.late_night_drc && typeof data.late_night_drc === 'object') {
      updateLateNightDRCUI(data.late_night_drc, { skipSignalRefresh: true });
    }
    if (data.mastering_restoration && typeof data.mastering_restoration === 'object') {
      updateMasteringRestorationUI(data.mastering_restoration, { skipSignalRefresh: true });
    }
    if (data.mode !== undefined) {
      const nextMode = String(data.mode || 'passthrough');
      state.dspMode = nextMode;
      state.dspSelectedMode = nextMode;
    }
    if (data.hires_bridge_installed !== undefined) {
      state.hiresBridgeInstalled = Boolean(data.hires_bridge_installed);
    }
    if (data.dsd_rate !== undefined) state.dspRate = Number(data.dsd_rate) || 256;
    if (data.profile !== undefined) {
      const p = String(data.profile || 'balanced');
      state.dspProfileKey = p;
      state.dspProfile = (p === 'transient') ? '7EC-Transient' : ((p === 'superWide') ? '7EC-Super' : '7EC-Balanced');
    }
    if (data.clock_policy !== undefined) state.dspClockPolicy = String(data.clock_policy || 'adaptiveDualGrid');
    if (data.oversampler_backend !== undefined) state.dspOversamplerBackend = String(data.oversampler_backend || 'accelerateAMX');
    if (data.oversampler_taps !== undefined) state.dspOversamplerTaps = Number(data.oversampler_taps) || 65536;
    if (data.phase_mode !== undefined) state.dspPhaseMode = String(data.phase_mode || 'linearPhase');
    if (data.nos_dither_mode !== undefined) state.dspNosDitherMode = String(data.nos_dither_mode || 'lns15');
    if (data.nos_target_bits !== undefined) state.dspNosTargetBits = Number(data.nos_target_bits) || 24;
    if (data.zoh_compensation !== undefined) state.dspZohCompensation = Boolean(data.zoh_compensation);
    if (data.trellis_order !== undefined) {
      const cfgOrder = Number(data.trellis_order) || 8;
      state.dspConfiguredTrellisOrder = cfgOrder;
      if (data.active_trellis_order === undefined) {
        state.dspTrellisOrder = cfgOrder;
      }
      if (data.configured_trellis_branches === undefined) {
        state.dspConfiguredTrellisBranches = (cfgOrder === 1) ? 4 : ((cfgOrder === 4) ? 8 : ((cfgOrder === 16) ? 32 : 16));
      }
      if (data.trellis_branches === undefined) {
        state.dspTrellisBranches = state.dspConfiguredTrellisBranches;
      }
    }
    if (data.active_trellis_order !== undefined) {
      state.dspTrellisOrder = Number(data.active_trellis_order) || state.dspConfiguredTrellisOrder || 8;
    }
    if (data.trellis_branches !== undefined) {
      state.dspTrellisBranches = Number(data.trellis_branches) || 16;
    }
    if (data.configured_trellis_branches !== undefined) {
      state.dspConfiguredTrellisBranches = Number(data.configured_trellis_branches) || state.dspTrellisBranches || 16;
    }
    if (data.trellis_governor_active !== undefined) {
      state.dspTrellisGovernorActive = Boolean(data.trellis_governor_active);
    }
    if (data.output_sample_rate !== undefined) state.dspOutputSampleRate = Number(data.output_sample_rate) || 0;
    if (data.dop_carrier_rate !== undefined) state.dspDoPCarrierRate = Number(data.dop_carrier_rate) || 0;
    if (data.is_hog_mode !== undefined) state.dspIsHogMode = Boolean(data.is_hog_mode);
    if (data.is_integer_mode !== undefined) state.dspIsIntegerMode = Boolean(data.is_integer_mode);
    if (data.cpu_load_percent !== undefined) state.dspCpuLoadPercent = Number(data.cpu_load_percent) || 0;
    if (data.ring_buffer_fill_percent !== undefined) state.dspRingBufferFillPercent = Number(data.ring_buffer_fill_percent) || 0;

    if (data.usb_dac_available !== undefined) state.usbDacAvailable = Boolean(data.usb_dac_available);
    if (data.unselected_usb_dac_name !== undefined) state.unselectedUsbDacName = String(data.unselected_usb_dac_name || '');
    if (data.supports_nos_pcm !== undefined) state.dspSupportsNos = Boolean(data.supports_nos_pcm);
    if (data.supports_dsd_dop !== undefined) state.dspSupportsDsd = Boolean(data.supports_dsd_dop);
    if (data.max_dsd_rate !== undefined) state.dspMaxDsdRate = Number(data.max_dsd_rate) || 0;
    if (data.active_output_transport !== undefined) state.dspActiveOutputTransport = String(data.active_output_transport || '');
    if (data.is_upnp_native_dsd !== undefined) state.isUpnpNativeDsd = Boolean(data.is_upnp_native_dsd);
    if (data.is_sdm_link !== undefined) state.isSdmLink = Boolean(data.is_sdm_link);
    if (data.sdm_link_transport !== undefined) state.sdmLinkTransport = String(data.sdm_link_transport || '');
    if (data.sdm_link_wire_format !== undefined) state.sdmLinkWireFormat = String(data.sdm_link_wire_format || '');
    if (data.sdm_link_buffer_permille !== undefined) state.sdmLinkBufferPermille = Number(data.sdm_link_buffer_permille) || 0;
    if (data.upnp_dsd_container !== undefined) state.upnpDsdContainer = String(data.upnp_dsd_container || 'dff');
    if (data.upnp_dsd_mime !== undefined) state.upnpDsdMime = String(data.upnp_dsd_mime || 'audio/x-dff');

    if (data.active_preset_id !== undefined) {
      state.dspActivePresetId = String(data.active_preset_id || 'builtin_passthrough');
    }
    if (data.active_preset_name !== undefined) {
      state.dspActivePresetName = String(data.active_preset_name || '');
    }
    if (data.active_preset_subtitle !== undefined) {
      state.dspActivePresetSubtitle = String(data.active_preset_subtitle || '');
    }
    if (Array.isArray(data.presets)) {
      state.dspPresets = data.presets;
    }

    const activeDev = Array.isArray(state.audioDevices)
      ? state.audioDevices.find((d) => d && (d.isDefault || d.is_default))
      : null;
    const isNetDev = Boolean(
      state.isDlnaActive ||
      (activeDev && (
        activeDev.isNetwork ||
        activeDev.is_network ||
        activeDev.protocol === 'dlna' ||
        activeDev.protocol === 'bluos' ||
        activeDev.protocol === 'upnp_native_dsd'
      ))
    );
    const isNetworkDspCapable = Boolean(
      state.isUpnpNativeDsd ||
      state.isSdmLink ||
      state.dspActiveOutputTransport === 'upnp_native_dsd' ||
      (activeDev && (activeDev.protocol === 'upnp_native_dsd' || activeDev.supportsNOS || activeDev.supports_nos || activeDev.supportsDSDDoP || activeDev.supports_dsd_dop))
    );
    const rawCont = String(state.upnpDsdContainer || (activeDev && (activeDev.preferredDSDContainer || activeDev.preferred_dsd_container)) || '').toLowerCase();
    const isUpnpNativeDsd = Boolean(
      isNetworkDspCapable &&
      rawCont !== 'dop_s32_le' &&
      rawCont !== 's32_le' &&
      (state.isUpnpNativeDsd || (activeDev && (activeDev.supportsNativeDSD || activeDev.supports_native_dsd)))
    );
    const isBlockedNetDev = isNetDev && !isNetworkDspCapable;
    const devSupportsNos = state.dspSupportsNos !== undefined
      ? Boolean(state.dspSupportsNos)
      : Boolean(activeDev ? (activeDev.supportsNOS || activeDev.supports_nos) : isUpnpNativeDsd);
    const devSupportsDsd = state.dspSupportsDsd !== undefined
      ? Boolean(state.dspSupportsDsd)
      : Boolean(activeDev ? (activeDev.supportsDSDDoP || activeDev.supports_dsd_dop) : isUpnpNativeDsd);
    const hasEligibleUsbDac = state.usbDacAvailable !== undefined
      ? Boolean(state.usbDacAvailable)
      : (devSupportsNos || devSupportsDsd);

    if (!isBlockedNetDev && devSupportsDsd && state.dspMode === 'sdm_dop') {
      const outRate = Number(state.dspOutputSampleRate) || 0;
      let effDsdMult = Number(state.dspRate) || 256;
      if (outRate >= 2822400) {
        const gridBase = (outRate % 48000 === 0) ? 48000 : 44100;
        effDsdMult = Math.max(64, Math.round(outRate / gridBase));
      } else if (Number(state.dspMaxDsdRate) >= 64) {
        effDsdMult = Math.min(effDsdMult, Number(state.dspMaxDsdRate));
      }
      state.dspBadge = `DSD${effDsdMult} ${isUpnpNativeDsd ? 'Native' : 'DoP'} · ${state.dspProfile || '7EC-Balanced'}`;
    } else if (!isBlockedNetDev && devSupportsNos && state.dspMode === 'hq_nos_pcm') {
      const khz = ((state.dspDoPCarrierRate || state.dspOutputSampleRate || 705600) / 1000).toFixed(1).replace(/\.0$/, '');
      const nosModeKey = String(state.dspNosDitherMode || 'lns15');
      const shaperShort = (nosModeKey === 'tpdf')
        ? 'TPDF'
        : ((nosModeKey === 'ns9_r2r20') ? 'NS9 20-bit' : ((nosModeKey === 'lns15_r2r20') ? 'LNS15 20-bit' : 'LNS15'));
      state.dspBadge = `HQ NOS PCM · ${shaperShort} · ${khz} ${IS_EN ? 'kHz' : 'кГц'}`;
    } else {
      state.dspBadge = '';
    }

    const isPresetSupportedByHardware = (p) => {
      if (!p) return false;
      const pid = String(p.id || '');
      if (pid === 'builtin_passthrough') return true;
      const pMode = String(p.mode || (p.configuration && p.configuration.mode) || '');
      if (pMode === 'passthrough' || pMode === 'bitPerfectPassthrough') return true;
      if (pMode === 'hq_nos_pcm') return devSupportsNos;
      if (pMode === 'sdm_dop') {
        if (!devSupportsDsd) return false;
        const pDsdRate = Number(p.dsd_rate || (p.configuration && p.configuration.dsdRate) || 0);
        const maxDsd = Number(state.dspMaxDsdRate) || (isUpnpNativeDsd ? 512 : 0);
        if (pDsdRate > 256) {
          return maxDsd >= pDsdRate;
        }
        return maxDsd === 0 || pDsdRate <= maxDsd;
      }
      return hasEligibleUsbDac;
    };

    const presetSel = document.getElementById('dsp-preset-select');
    if (presetSel) {
      if (Array.isArray(state.dspPresets) && state.dspPresets.length > 0) {
        presetSel.innerHTML = '';
        state.dspPresets.forEach((p) => {
          if (!p || !p.id) return;
          const opt = document.createElement('option');
          opt.value = String(p.id);
          const isBuiltIn = Boolean(p.is_builtin !== undefined ? p.is_builtin : p.isBuiltIn);
          const rawName = String(p.name || p.id);
          opt.textContent = isBuiltIn ? translateTextToEn(rawName) : `★ ${rawName}`;
          opt.disabled = isBlockedNetDev || !isPresetSupportedByHardware(p);
          presetSel.appendChild(opt);
        });
        const targetId = String(state.dspActivePresetId || '');
        const matchingOpt = targetId
          ? Array.from(presetSel.options).find((o) => o.value === targetId)
          : null;
        const needsUnsavedFallback = !isBlockedNetDev && hasEligibleUsbDac && (
          targetId === 'unsaved_custom' || (matchingOpt && matchingOpt.disabled)
        );
        if (needsUnsavedFallback && !Array.from(presetSel.options).some((o) => o.value === 'unsaved_custom')) {
          const customOpt = document.createElement('option');
          customOpt.value = 'unsaved_custom';
          customOpt.disabled = true;
          customOpt.textContent = `✏️ ${translateTextToEn(state.dspActivePresetName || 'Пользовательский режим')}`;
          presetSel.appendChild(customOpt);
        }
      }
      if (isBlockedNetDev || !hasEligibleUsbDac) {
        presetSel.value = 'builtin_passthrough';
        presetSel.disabled = true;
      } else if (state.dspActivePresetId) {
        const chosenOpt = Array.from(presetSel.options).find((o) => o.value === String(state.dspActivePresetId));
        presetSel.value = (chosenOpt && !chosenOpt.disabled) ? state.dspActivePresetId : 'unsaved_custom';
        presetSel.disabled = (state.allowDspPresetSelection === false);
      }
    }

    const subEl = document.getElementById('dsp-preset-subtitle');
    if (subEl) {
      if (isBlockedNetDev) {
        subEl.textContent = IS_EN
          ? 'PCM-only network streamer active: Bit-Perfect PCM (DSD/NOS presets unavailable)'
          : 'Активен PCM-плеер BluOS / DLNA: передаётся Bit-Perfect PCM (DSD/NOS не поддерживаются)';
      } else if (!hasEligibleUsbDac) {
        if (state.unselectedUsbDacName) {
          subEl.textContent = IS_EN
            ? `External DAC '${state.unselectedUsbDacName}' is connected, but not selected as Default Output — select it in Audio Output to unlock DSD & HQ NOS`
            : `Внешний ЦАП «${state.unselectedUsbDacName}» подключён, но не выбран по умолчанию — выберите его в «Аудиовыход» для разблокировки DSD и HQ NOS`;
        } else {
          subEl.textContent = IS_EN
            ? 'No external USB DAC or Native-DSD UPnP endpoint selected: DSD and HQ NOS require a USB DAC or UPnP Native DSD renderer'
            : 'Не выбран внешний USB ЦАП или UPnP Native DSD эндпоинт: режимы DSD и HQ NOS доступны для USB ЦАП и UPnP Native DSD рендереров';
        }
      } else if (state.dspActivePresetSubtitle) {
        subEl.textContent = translateTextToEn(state.dspActivePresetSubtitle);
      }
    }

    applyDeviceCapabilityPermissionsUI();
    renderNowPlaying();
    updateSignalPathDetails();
    if (typeof syncHiResBridgeRequirementBannerUI === 'function') {
      syncHiResBridgeRequirementBannerUI();
    }
  }

  function pushDSPSettingsToServer() {
    const isUpnpNativeDsd = Boolean(
      state.isUpnpNativeDsd || state.dspActiveOutputTransport === 'upnp_native_dsd'
    );
    if (state.isDlnaActive && !isUpnpNativeDsd) {
      const presetSel = document.getElementById('dsp-preset-select');
      if (presetSel) presetSel.value = 'builtin_passthrough';
      showToast(IS_EN
        ? 'DSP presets are disabled when outputting to PCM-only BluOS / DLNA network players'
        : 'Выбор пресета DSP отключён при выводе на PCM-плеер BluOS / DLNA');
      return;
    }
    const presetSel = document.getElementById('dsp-preset-select');
    if (!presetSel || !presetSel.value || presetSel.value === 'unsaved_custom') return;
    if (presetSel.value !== 'builtin_passthrough' && state.usbDacAvailable === false && !isUpnpNativeDsd) {
      presetSel.value = 'builtin_passthrough';
      showToast(IS_EN
        ? 'DSD & HQ NOS modes require an external USB DAC or Native-DSD UPnP endpoint'
        : 'Режимы DSD и HQ NOS доступны для внешних USB ЦАП и UPnP Native DSD рендереров');
      return;
    }
    if (state.allowDspPresetSelection === false) {
      if (state.dspActivePresetId) {
        presetSel.value = state.dspActivePresetId;
      }
      showToast(IS_EN ? 'DSP preset selection is disabled for this device on Mac' : 'Выбор пресета DSP отключён для этого устройства в настройках Mac');
      return;
    }
    triggerHaptic('light');
    if (presetSel.value === 'builtin_passthrough') {
      state.dspSelectedMode = 'passthrough';
    } else {
      const matchedPreset = Array.isArray(state.dspPresets)
        ? state.dspPresets.find((p) => p && String(p.id) === String(presetSel.value))
        : null;
      const pMode = String(
        (matchedPreset && (matchedPreset.mode || (matchedPreset.configuration && matchedPreset.configuration.mode))) ||
        (String(presetSel.value).includes('nos') ? 'hq_nos_pcm' : 'sdm_dop')
      );
      state.dspSelectedMode = (pMode === 'hq_nos_pcm' || pMode === 'sdm_dop') ? pMode : 'sdm_dop';
      if (state.hiresBridgeInstalled === false && !isUpnpNativeDsd) {
        showToast('⚠️ Установите драйвер AMR Hi-Res в «Настройках → Гибридный DSP» на Mac для захвата 192 кГц', 4200);
      }
    }
    if (typeof syncHiResBridgeRequirementBannerUI === 'function') {
      syncHiResBridgeRequirementBannerUI();
    }
    send({
      action: 'select_dsp_preset',
      params: {
        preset_id: presetSel.value
      }
    });
  }

  function defaultLateNightSubtitle(mode) {
    if (mode === 'gentle') {
      return translateTextToEn('Мягкий подъём тихих деталей (до +6 дБ) с гейтом шума -63 dBFS для джаза, вокала и акустики.');
    }
    if (mode === 'concert') {
      return translateTextToEn('Глубокий контроль оркестровых пианиссимо и тутти (до +9.5 дБ, -1.0 dBTP) для классики и саундтреков.');
    }
    return translateTextToEn('Прямой 100% Bit-Perfect тракт без динамической обработки сигнала.');
  }

  function syncLateNightBadgeOnly() {
    const badgeEl = document.getElementById('late-night-gain-badge');
    const selectEl = document.getElementById('late-night-drc-select');
    const subEl = document.getElementById('late-night-drc-subtitle');

    const mode = (state.lateNightDrcMode === 'gentle' || state.lateNightDrcMode === 'concert')
      ? state.lateNightDrcMode
      : 'off';
    const isEnabled = mode !== 'off';
    state.lateNightDrcEnabled = isEnabled;
    state.lateNightDrcMode = mode;
    if (isEnabled) {
      state.lateNightDrcProfile = mode;
    }

    if (selectEl && selectEl.value !== mode && Array.from(selectEl.options).some(o => o.value === mode)) {
      selectEl.value = mode;
    }
    if (subEl) {
      subEl.textContent = (isEnabled && state.lateNightDrcSubtitle)
        ? translateTextToEn(state.lateNightDrcSubtitle)
        : defaultLateNightSubtitle(mode);
    }
    if (!badgeEl) return;
    if (!isEnabled) {
      badgeEl.classList.remove('active');
      badgeEl.textContent = '100% Bit-Perfect';
    } else {
      badgeEl.classList.add('active');
      const g = Number(state.lateNightDrcGainDb) || 0;
      if (Math.abs(g) >= 0.15 && state.playerState === 'playing') {
        const sign = g >= 0 ? '+' : '';
        badgeEl.textContent = `64-bit • ${sign}${g.toFixed(1)} dB`;
      } else {
        badgeEl.textContent = mode === 'concert'
          ? (IS_EN ? 'ACTIVE • CONCERT' : 'АКТИВЕН • КОНЦЕРТ')
          : (IS_EN ? 'ACTIVE • GENTLE' : 'АКТИВЕН • ДЕЛИКАТНЫЙ');
      }
    }
  }

  function updateLateNightDRCUI(data, opts = {}) {
    if (!data || typeof data !== 'object') return;
    if (data.profile !== undefined) {
      const nextProf = String(data.profile || 'gentle');
      if (nextProf === 'gentle' || nextProf === 'concert') {
        state.lateNightDrcProfile = nextProf;
      }
    }
    if (data.enabled !== undefined) {
      state.lateNightDrcEnabled = Boolean(data.enabled);
    }
    if (data.mode !== undefined) {
      const nextMode = String(data.mode || 'off');
      if (nextMode === 'gentle' || nextMode === 'concert') {
        state.lateNightDrcProfile = nextMode;
        state.lateNightDrcEnabled = true;
        state.lateNightDrcMode = nextMode;
      } else {
        state.lateNightDrcEnabled = false;
        state.lateNightDrcMode = 'off';
      }
    } else {
      state.lateNightDrcMode = state.lateNightDrcEnabled ? (state.lateNightDrcProfile || 'gentle') : 'off';
    }
    if (data.subtitle !== undefined) {
      state.lateNightDrcSubtitle = String(data.subtitle || '');
    } else if (data.profile_subtitle !== undefined && state.lateNightDrcEnabled) {
      state.lateNightDrcSubtitle = String(data.profile_subtitle || '');
    }
    if (data.current_gain_db !== undefined) {
      state.lateNightDrcGainDb = Number(data.current_gain_db) || 0;
    }
    syncLateNightBadgeOnly();
    const anyPreStillActive = Boolean(
      state.lateNightDrcEnabled ||
      (state.masteringDeclipMode && state.masteringDeclipMode !== 'off') ||
      (state.masteringDeesserMode && state.masteringDeesserMode !== 'off') ||
      state.roomCorrectionActive ||
      (state.roomAcoustic && state.roomAcoustic.enabled && state.roomAcoustic.active_profile)
    );
    state.isClockSyncedDsp = anyPreStillActive;
    if (!anyPreStillActive && state.isBitPerfect === false) {
      state.isBitPerfect = undefined;
    }
    applyDeviceCapabilityPermissionsUI();
    if (!opts.skipSignalRefresh) {
      renderNowPlaying();
      updateSignalPathDetails();
    }
  }

  function pushLateNightDRCToServer() {
    const drcSel = document.getElementById('late-night-drc-select');
    if (!drcSel) return;
    if (state.allowLateNightMode === false) {
      drcSel.value = state.lateNightDrcMode || 'off';
      showToast(IS_EN ? 'Late-Night DRC access is disabled for this device on Mac' : 'Доступ к ночному режиму отключён для этого устройства в настройках Mac');
      return;
    }
    const nextMode = (drcSel.value === 'gentle' || drcSel.value === 'concert') ? drcSel.value : 'off';
    state.lateNightDrcMode = nextMode;
    state.lateNightDrcEnabled = nextMode !== 'off';
    if (nextMode !== 'off') {
      state.lateNightDrcProfile = nextMode;
    }
    state.lateNightDrcSubtitle = '';
    triggerHaptic('light');
    syncLateNightBadgeOnly();
    send({
      action: 'set_late_night_drc',
      params: {
        mode: nextMode
      }
    });
    if (nextMode === 'off') {
      showToast(IS_EN ? '🌙 Late-Night DRC Off (100% Bit-Perfect)' : '🌙 Ночной режим выключен (100% Bit-Perfect)');
    } else if (nextMode === 'concert') {
      showToast(IS_EN ? '🌙 Night Concert Mode enabled' : '🌙 Включён режим «Ночной концерт»');
    } else {
      showToast(IS_EN ? '🌙 Gentle Late-Night DRC enabled' : '🌙 Включён деликатный ночной режим');
    }
  }

  function defaultDeClipSubtitle(mode) {
    if (mode === 'auto') {
      return IS_EN
        ? 'Automatically reconstructs shaved 0 dBFS brickwall plateaus on compressed masters while leaving DR11+ audiophile recordings untouched.'
        : 'Автоматически достраивает срезанные «полки» кирпичного лимитера на зажатых ремастерах, не вмешиваясь в чистые записи DR11+.';
    }
    if (mode === 'gentle') {
      return IS_EN
        ? 'Smooth 64-bit cubic Hermite transient peak restoration up to +2.8 dB with C1 slope continuity.'
        : 'Деликатная 64-битная кубическая Эрмитова реконструкция транзиентов до +2.8 дБ с гладкой сшивкой склонов.';
    }
    if (mode === 'studio') {
      return IS_EN
        ? 'Deep mastering crest reconstruction up to +4.2 dB for heavily clipped Loudness War (DR4–DR7) rock, metal & pop remasters.'
        : 'Глубокое восстановление динамических пиков до +4.2 дБ для жёстко зажатых ремастеров «Войны громкости» (DR4–DR7).';
    }
    return IS_EN
      ? '100% Bit-Perfect passthrough without waveform peak reconstruction.'
      : 'Прямой 100% Bit-Perfect тракт без реконструкции срезанных верхушек волны.';
  }

  function defaultDeEsserSubtitle(mode) {
    if (mode === 'gentle') {
      return IS_EN
        ? 'Level-independent relative detector (7.0 kHz) taming piercing glare up to -3.5 dB on planar headphones and bright tweeters while preserving cymbal air.'
        : 'Относительный детектор в духе Weiss DAC501 (7.0 кГц): смягчает колкие сибилянты до -3.5 дБ на планарах и ярких АС, сохраняя воздух тарелок.';
    }
    if (mode === 'vocal') {
      return IS_EN
        ? 'Mastering-grade relative sibilance control (6.5 kHz, up to -6.0 dB, 0.8 ms attack) eliminating harsh vocal spikes at any volume.'
        : 'Студийное подавление резких вокальных «с/ц/ш» (6.5 кГц, до -6.0 дБ, атака 0.8 мс) с одинаковой точностью на шёпоте и в тутти.';
    }
    return IS_EN
      ? '100% Bit-Perfect passthrough without high-frequency dynamic sibilance control.'
      : 'Прямой 100% Bit-Perfect тракт без динамического подавления сибилянтов.';
  }

  function syncMasteringRestorationBadgesOnly() {
    const dcBadge = document.getElementById('declip-gain-badge');
    const dcSelect = document.getElementById('mastering-declip-select');
    const dcSub = document.getElementById('mastering-declip-subtitle');
    const dcLabel = document.getElementById('signal-declip-label');

    const dcMode = (state.masteringDeclipMode === 'auto' || state.masteringDeclipMode === 'gentle' || state.masteringDeclipMode === 'studio')
      ? state.masteringDeclipMode
      : 'off';
    state.masteringDeclipMode = dcMode;

    if (dcLabel && IS_EN) {
      dcLabel.textContent = '⚡️ Mastering De-Clipper';
    }
    if (dcSelect) {
      if (IS_EN) {
        const enMap = {
          off: 'Off (100% Bit-Perfect)',
          auto: 'Auto — Smart Guard (DR ≤ 10)',
          gentle: 'Gentle (up to +2.8 dB peaks)',
          studio: 'Studio Restoration (up to +4.2 dB)'
        };
        Array.from(dcSelect.options).forEach(opt => {
          if (enMap[opt.value]) opt.textContent = enMap[opt.value];
        });
      }
      if (dcSelect.value !== dcMode && Array.from(dcSelect.options).some(o => o.value === dcMode)) {
        dcSelect.value = dcMode;
      }
    }
    if (dcSub) {
      dcSub.textContent = (dcMode !== 'off' && state.masteringDeclipSubtitle)
        ? translateTextToEn(state.masteringDeclipSubtitle)
        : defaultDeClipSubtitle(dcMode);
    }
    if (dcBadge) {
      if (dcMode === 'off') {
        dcBadge.classList.remove('active');
        dcBadge.textContent = '100% Bit-Perfect';
      } else {
        dcBadge.classList.add('active');
        const restored = Number(state.masteringDeclipRestoredDb) || 0;
        if (dcMode === 'auto' && state.masteringDeclipAutoBypassed) {
          dcBadge.textContent = IS_EN ? 'DR11+ • BYPASS' : 'DR11+ • ЧИСТЫЙ';
        } else if (restored >= 0.1 && state.playerState === 'playing') {
          dcBadge.textContent = `64-bit • +${restored.toFixed(1)} dB`;
        } else {
          dcBadge.textContent = dcMode === 'studio'
            ? (IS_EN ? 'ACTIVE • STUDIO' : 'АКТИВЕН • СТУДИЯ')
            : (dcMode === 'gentle'
              ? (IS_EN ? 'ACTIVE • GENTLE' : 'АКТИВЕН • ДЕЛИКАТНЫЙ')
              : (IS_EN ? 'SMART GUARD' : 'УМНАЯ ЗАЩИТА'));
        }
      }
    }

    const deBadge = document.getElementById('deesser-gain-badge');
    const deSelect = document.getElementById('mastering-deesser-select');
    const deSub = document.getElementById('mastering-deesser-subtitle');
    const deLabel = document.getElementById('signal-deesser-label');

    const deMode = (state.masteringDeesserMode === 'gentle' || state.masteringDeesserMode === 'vocal')
      ? state.masteringDeesserMode
      : 'off';
    state.masteringDeesserMode = deMode;

    if (deLabel && IS_EN) {
      deLabel.textContent = '💎 Weiss Dynamic De-Esser';
    }
    if (deSelect) {
      if (IS_EN) {
        const enDeMap = {
          off: 'Off (100% Bit-Perfect)',
          gentle: 'Gentle — Planars / Bright HF (up to -3.5 dB)',
          vocal: 'Weiss Studio — Harsh Sibilance (up to -6.0 dB)'
        };
        Array.from(deSelect.options).forEach(opt => {
          if (enDeMap[opt.value]) opt.textContent = enDeMap[opt.value];
        });
      }
      if (deSelect.value !== deMode && Array.from(deSelect.options).some(o => o.value === deMode)) {
        deSelect.value = deMode;
      }
    }
    if (deSub) {
      deSub.textContent = (deMode !== 'off' && state.masteringDeesserSubtitle)
        ? translateTextToEn(state.masteringDeesserSubtitle)
        : defaultDeEsserSubtitle(deMode);
    }
    if (deBadge) {
      if (deMode === 'off') {
        deBadge.classList.remove('active');
        deBadge.textContent = '100% Bit-Perfect';
      } else {
        deBadge.classList.add('active');
        const gr = Number(state.masteringDeesserGainDb) || 0;
        if (Math.abs(gr) >= 0.15 && state.playerState === 'playing') {
          deBadge.textContent = `64-bit • ${gr <= 0 ? '' : '-'}${gr.toFixed(1)} dB`;
        } else {
          deBadge.textContent = deMode === 'vocal'
            ? (IS_EN ? 'ACTIVE • WEISS' : 'АКТИВЕН • WEISS')
            : (IS_EN ? 'ACTIVE • GENTLE' : 'АКТИВЕН • ДЕЛИКАТНЫЙ');
        }
      }
    }
  }

  function updateMasteringRestorationUI(data, opts = {}) {
    if (!data || typeof data !== 'object') return;
    if (data.declip_mode !== undefined) {
      const m = String(data.declip_mode || 'off');
      state.masteringDeclipMode = (m === 'auto' || m === 'gentle' || m === 'studio') ? m : 'off';
    }
    if (data.declip_subtitle !== undefined) {
      state.masteringDeclipSubtitle = String(data.declip_subtitle || '');
    }
    if (data.restored_peak_db !== undefined) {
      state.masteringDeclipRestoredDb = Number(data.restored_peak_db) || 0;
    }
    if (data.reconstructed_clips_count !== undefined) {
      state.masteringDeclipClipsCount = Number(data.reconstructed_clips_count) || 0;
    }
    if (data.auto_bypassed_clean_master !== undefined) {
      state.masteringDeclipAutoBypassed = Boolean(data.auto_bypassed_clean_master);
    }
    if (data.deesser_mode !== undefined) {
      const m = String(data.deesser_mode || 'off');
      state.masteringDeesserMode = (m === 'gentle' || m === 'vocal') ? m : 'off';
    }
    if (data.deesser_subtitle !== undefined) {
      state.masteringDeesserSubtitle = String(data.deesser_subtitle || '');
    }
    if (data.deesser_gain_db !== undefined) {
      state.masteringDeesserGainDb = Number(data.deesser_gain_db) || 0;
    }
    syncMasteringRestorationBadgesOnly();
    applyDeviceCapabilityPermissionsUI();
    if (!opts.skipSignalRefresh) {
      renderNowPlaying();
      updateSignalPathDetails();
    }
  }

  function pushMasteringDeClipToServer() {
    const sel = document.getElementById('mastering-declip-select');
    if (!sel) return;
    if (state.allowDspPresetSelection === false) {
      sel.value = state.masteringDeclipMode || 'off';
      showToast(IS_EN ? 'DSP parameters access is locked for this device on Mac' : 'Управление параметрами DSP отключено для этого устройства в настройках Mac');
      return;
    }
    const nextMode = (sel.value === 'auto' || sel.value === 'gentle' || sel.value === 'studio') ? sel.value : 'off';
    state.masteringDeclipMode = nextMode;
    state.masteringDeclipSubtitle = '';
    triggerHaptic('light');
    syncMasteringRestorationBadgesOnly();
    send({
      action: 'set_mastering_restoration',
      params: {
        declip_mode: nextMode
      }
    });
    if (nextMode === 'off') {
      showToast(IS_EN ? '⚡️ De-Clipper Off (100% Bit-Perfect)' : '⚡️ Реставратор клиппинга выключен');
    } else if (nextMode === 'studio') {
      showToast(IS_EN ? '⚡️ Studio Mastering De-Clipper enabled' : '⚡️ Включена студийная реставрация пиков');
    } else if (nextMode === 'gentle') {
      showToast(IS_EN ? '⚡️ Gentle De-Clipper enabled' : '⚡️ Включён деликатный реставратор пиков');
    } else {
      showToast(IS_EN ? '⚡️ Auto Smart Guard De-Clipper enabled' : '⚡️ Включён умный реставратор клиппинга');
    }
  }

  function pushMasteringDeEsserToServer() {
    const sel = document.getElementById('mastering-deesser-select');
    if (!sel) return;
    if (state.allowDspPresetSelection === false) {
      sel.value = state.masteringDeesserMode || 'off';
      showToast(IS_EN ? 'DSP parameters access is locked for this device on Mac' : 'Управление параметрами DSP отключено для этого устройства в настройках Mac');
      return;
    }
    const nextMode = (sel.value === 'gentle' || sel.value === 'vocal') ? sel.value : 'off';
    state.masteringDeesserMode = nextMode;
    state.masteringDeesserSubtitle = '';
    triggerHaptic('light');
    syncMasteringRestorationBadgesOnly();
    send({
      action: 'set_mastering_restoration',
      params: {
        deesser_mode: nextMode
      }
    });
    if (nextMode === 'off') {
      showToast(IS_EN ? '💎 Weiss De-Esser Off (100% Bit-Perfect)' : '💎 Де-эссер выключен (100% Bit-Perfect)');
    } else if (nextMode === 'vocal') {
      showToast(IS_EN ? '💎 Weiss Studio De-Esser enabled' : '💎 Включён студийный Weiss De-Esser');
    } else {
      showToast(IS_EN ? '💎 Gentle Planar De-Esser enabled' : '💎 Включён деликатный De-Esser для планаров/ВЧ');
    }
  }

  function setupDSPControls() {
    const presetSel = document.getElementById('dsp-preset-select');
    if (presetSel) {
      presetSel.addEventListener('change', pushDSPSettingsToServer);
    }
    const deClipSel = document.getElementById('mastering-declip-select');
    if (deClipSel) {
      deClipSel.addEventListener('change', pushMasteringDeClipToServer);
    }
    const deEsserSel = document.getElementById('mastering-deesser-select');
    if (deEsserSel) {
      deEsserSel.addEventListener('change', pushMasteringDeEsserToServer);
    }
    const drcSel = document.getElementById('late-night-drc-select');
    if (drcSel) {
      drcSel.addEventListener('change', pushLateNightDRCToServer);
    }
  }
