  function getCanonicalTrackSignature(t) {
    if (!t) return '';
    const name = String(t.name || '').trim().toLowerCase();
    const artist = String(t.artist || '').trim().toLowerCase();
    if (name) return `${artist}|${name}`;
    const cid = String(t.catalog_id || t.catalogId || '').trim();
    if (cid && cid !== '0') return `cid:${cid}`;
    const id = String(t.id || '').trim();
    if (id && id !== '0') return `id:${id}`;
    return '';
  }

  function areTracksSameIdentity(a, b) {
    if (!a || !b) return false;
    const aCid = String(a.catalog_id || a.catalogId || '').trim();
    const bCid = String(b.catalog_id || b.catalogId || '').trim();
    if (aCid && bCid && aCid !== '0' && bCid !== '0' && aCid === bCid) {
      return true;
    }
    const aName = String(a.name || '').trim().toLowerCase();
    const bName = String(b.name || '').trim().toLowerCase();
    const aArtist = String(a.artist || '').trim().toLowerCase();
    const bArtist = String(b.artist || '').trim().toLowerCase();
    if (aName && bName && aName === bName && aArtist === bArtist) {
      return true;
    }
    const aId = String(a.id || '').trim();
    const bId = String(b.id || '').trim();
    if (aId && bId && aId !== '0' && bId !== '0' && aId === bId && (!aName || !bName || aName === bName)) {
      return true;
    }
    return false;
  }

  function updatePlayerState(data) {
    if (!data) return;

    clearTransportLoading();

    const oldTrack = state.track;
    let incomingState = data.player_state || data.playerState || 'stopped';
    let newTrack = data.track || null;

    // Guard against transient mid-switch `stopped + track:null` pulses right after starting a new track
    // (e.g. while CoreAudio switches USB DAC clock grids 44.1 <-> 96 kHz at 0:00) when the user did not stop/pause.
    if (
      !newTrack &&
      oldTrack &&
      incomingState === 'stopped' &&
      state.playerState === 'playing' &&
      !state.pendingPauseUntil &&
      state.lastTrackChangeAtMs &&
      (Date.now() - state.lastTrackChangeAtMs) < 2500 &&
      (Number(state.position) || 0) < 2.5
    ) {
      newTrack = oldTrack;
      incomingState = 'playing';
    }

    const isNewTrack = Boolean(
      (newTrack && (!oldTrack || !areTracksSameIdentity(oldTrack, newTrack))) ||
      (!newTrack && oldTrack)
    );
    if (newTrack && (!oldTrack || !areTracksSameIdentity(oldTrack, newTrack))) {
      state.lastTrackChangeAtMs = Date.now();
    }

    const incomingTrack = newTrack;
    const incomingSig = (incomingTrack && incomingTrack.name) ? `${incomingTrack.name}:${incomingTrack.artist || ''}` : '';
    const isRadioNow = Boolean(data.is_radio || data.isRadio || (data.playlist && data.playlist.includes('Станция')));
    state.isRadio = isRadioNow;

    if (incomingState !== 'playing') {
      state.pendingPauseUntil = 0;
    }

    if (state.isAiCurating) {
      // Do not dismiss the busy spinner while the Mac is still generating the AI selection
    } else if (state.waitingForPlayback && Boolean(data.amp_warming_up !== undefined ? data.amp_warming_up : state.ampWarmingUp)) {
      state.playerState = 'playing';
      const remSec = Math.max(0, Number(data.amp_warmup_remaining_sec !== undefined ? data.amp_warmup_remaining_sec : state.ampWarmupRemainingSec) || 0);
      const brand = String(data.amp_brand_name || state.ampBrandName || (IS_EN ? 'Amplifier' : 'Усилитель'));
      if (dom.busyOverlay && !dom.busyOverlay.classList.contains('hidden') && dom.busyMessage) {
        dom.busyMessage.textContent = translateTextToEn(
          remSec > 0
            ? `Включение усилителя ${brand} (${remSec} с)…`
            : `Включение усилителя ${brand}…`
        );
      }
    } else if (state.waitingForPlayback) {
      // We are waiting for a newly launched track/queue to start.
      // Do NOT dismiss spinner if player is still reporting the OLD track!
      const hasTrackChanged = Boolean(isNewTrack && incomingSig && incomingSig !== state.waitingTrackSignature);
      const matchesExpectedTrack = Boolean(
        state.waitingExpectedTrackName &&
        incomingTrack &&
        incomingTrack.name &&
        incomingTrack.name.trim().toLowerCase() === state.waitingExpectedTrackName
      );
      const isTargetPlaying = Boolean(
        state.waitingTargetName &&
        !state.waitingTrackSignature &&
        ((data.playlist && data.playlist.toLowerCase().includes(state.waitingTargetName.toLowerCase())) ||
         (incomingTrack && incomingTrack.name && incomingTrack.name.toLowerCase().includes(state.waitingTargetName.toLowerCase())))
      );
      const elapsedWaitMs = Date.now() - (state.waitingStartTime || 0);
      const hasWaitedEnough = state.waitingTrackSignature ? (elapsedWaitMs > 6000) : (elapsedWaitMs > 600);
      if ((incomingState === 'playing' && (hasTrackChanged || matchesExpectedTrack || isTargetPlaying || hasWaitedEnough)) || (isRadioNow && (state.isLaunchingStation || state.waitingIsStation))) {
        state.pendingPlayUntil = 0;
        state.pendingPauseUntil = 0;
        state.playerState = 'playing';
        state.waitingForPlayback = false;
        state.waitingTrackSignature = null;
        state.waitingExpectedTrackName = null;
        state.waitingIsStation = false;
        state.isLaunchingStation = false;
        if (state.stationLaunchTimeout) {
          clearTimeout(state.stationLaunchTimeout);
          state.stationLaunchTimeout = null;
        }
        setUIBusy(false);
      }
    } else if (state.pendingPauseUntil && Date.now() < state.pendingPauseUntil && incomingState === 'playing') {
      state.playerState = 'paused';
    } else if (incomingState === 'playing' || (isRadioNow && (state.isLaunchingStation || state.waitingIsStation))) {
      state.pendingPlayUntil = 0;
      state.playerState = 'playing';
      if (state.isLaunchingStation) {
        state.isLaunchingStation = false;
        if (state.stationLaunchTimeout) {
          clearTimeout(state.stationLaunchTimeout);
          state.stationLaunchTimeout = null;
        }
      }
    } else if (state.pendingPlayUntil && Date.now() < state.pendingPlayUntil) {
      // Keep optimistic playing state while stream is starting up
      state.playerState = 'playing';
    } else {
      state.playerState = incomingState;
    }
    state.playbackState = state.playerState;
    try {
      localStorage.setItem('amr_last_was_playing', String(state.playbackState === 'playing'));
    } catch (_) {}

    // Dynamic initial view: on first player state / status message after initial page load
    if (!state.initialViewSelected) {
      state.initialViewSelected = true;
      if (isDesktopLayout()) {
        const detailOpen = Boolean(
          (dom.playlistDetailPane && !dom.playlistDetailPane.classList.contains('hidden')) ||
          (dom.libraryArtistDetailPane && !dom.libraryArtistDetailPane.classList.contains('hidden'))
        );
        switchDesktopTab(state.desktopActiveTab || 'home', detailOpen);
      } else {
        const desiredMobileView = state.playbackState === 'playing' ? 'view-now-playing' : 'view-home';
        if (state.activeView !== desiredMobileView) {
          switchMobileView(desiredMobileView);
        } else if (desiredMobileView === 'view-home') {
          loadTrends();
        }
      }
    }

    state.duration = Number(data.duration) || 0;
    const reportedPos = Math.max(0, Number(data.position) || 0);
    if (data.is_buffering !== undefined || data.isBuffering !== undefined) {
      state.isBuffering = Boolean(data.is_buffering !== undefined ? data.is_buffering : data.isBuffering);
    } else if (state.playerState !== 'playing' || reportedPos > 0.08) {
      state.isBuffering = false;
    }
    if (data.is_stream_stalled !== undefined || data.isStreamStalled !== undefined) {
      state.isStreamStalled = Boolean(data.is_stream_stalled !== undefined ? data.is_stream_stalled : data.isStreamStalled);
    } else if (state.playerState !== 'playing' || reportedPos > 0.08) {
      state.isStreamStalled = false;
    }
    const rawStagingBuffer = data.is_staging_buffer !== undefined ? data.is_staging_buffer : data.isStagingBuffer;
    if (rawStagingBuffer !== undefined) {
      state.isStagingBuffer = Boolean(rawStagingBuffer) && state.playerState === 'playing' && reportedPos <= 0.08;
    } else if (state.playerState !== 'playing' || reportedPos > 0.08 || !state.isBuffering) {
      state.isStagingBuffer = false;
    }
    const rawLoadingStage = data.loading_stage !== undefined ? data.loading_stage : data.loadingStage;
    if (state.playerState !== 'playing' || (!state.isBuffering && !state.isStagingBuffer) || reportedPos > 0.08) {
      state.loadingStage = null;
      state.loadingStartedAtMs = 0;
    } else {
      const nextStage = state.isStagingBuffer ? 'buffer' : (rawLoadingStage || 'cloud');
      if (isNewTrack || !state.loadingStartedAtMs || (nextStage === 'buffer' && state.loadingStage !== 'buffer')) {
        state.loadingStartedAtMs = Date.now();
      }
      state.loadingStage = nextStage;
    }

    if (isNewTrack) {
      spectralPollTickCount = 0;
      state.hasStartedAdvancingForTrack = reportedPos > 0.08;
      state.lastSyncPos = reportedPos;
      state.position = reportedPos;
      state.lastSyncTime = performance.now();
      state.lastSyncPerf = state.lastSyncTime;
      if (!state.isScrubbing) {
        updateScrubberUI(reportedPos, state.duration);
      }
    } else if (!state.isScrubbing) {
      if (reportedPos > 0.08) {
        state.hasStartedAdvancingForTrack = true;
      }
      const now = performance.now();
      const incomingWarmingUp = Boolean(data.amp_warming_up !== undefined ? data.amp_warming_up : state.ampWarmingUp);
      const waitingForFirstAudioFrame = incomingWarmingUp || state.isBuffering || (!state.hasStartedAdvancingForTrack && reportedPos <= 0.08);
      if (state.playerState !== 'playing' || waitingForFirstAudioFrame) {
        state.lastSyncPos = reportedPos;
        state.position = reportedPos;
        state.lastSyncTime = now;
        state.lastSyncPerf = now;
        updateScrubberUI(reportedPos, state.duration);
      } else {
        const predictedPos = Math.min(
          state.duration,
          state.lastSyncPos + (now - state.lastSyncTime) / 1000
        );
        const diff = reportedPos - predictedPos;
        if (Math.abs(diff) > 4.0 || (reportedPos < 1.0 && predictedPos > 3.0)) {
          // Explicit seek or track skip/restart: sync immediately
          state.lastSyncPos = reportedPos;
          state.position = reportedPos;
          state.lastSyncTime = now;
          state.lastSyncPerf = now;
          updateScrubberUI(reportedPos, state.duration);
        } else {
          // Continuous smooth drift synchronization (Phase-Locked Loop):
          // Smoothly absorb clock drift without ever causing a visible jump/jitter.
          // By applying a 15% damping correction per broadcast, client clock matches
          // server clock within a fraction of a second without jitter.
          state.lastSyncPos = predictedPos + diff * 0.15;
          state.position = state.lastSyncPos;
          state.lastSyncTime = now;
          state.lastSyncPerf = now;
        }
      }
    }

    const incomingShuffle = isRadioNow ? false : Boolean(data.shuffle);
    if (isRadioNow) {
      state.shuffle = false;
      state.pendingShuffleUntil = 0;
    } else if (!state.pendingShuffleUntil || Date.now() >= state.pendingShuffleUntil) {
      state.shuffle = incomingShuffle;
    } else if (incomingShuffle === state.shuffle) {
      state.pendingShuffleUntil = 0;
    }

    let incomingRepeat = normalizeRepeatMode(data.repeat || data.repeat_mode || data.repeatMode || 'off');
    if (isRadioNow && incomingRepeat === 'all') {
      incomingRepeat = 'off';
    }
    if (!state.pendingRepeatUntil || Date.now() >= state.pendingRepeatUntil) {
      state.repeatMode = incomingRepeat;
    } else if (incomingRepeat === state.repeatMode) {
      state.pendingRepeatUntil = 0;
    }
    if (isRadioNow && state.repeatMode === 'all') {
      state.repeatMode = 'off';
      state.pendingRepeatUntil = 0;
    }
    if (data.stop_after_current !== undefined || data.stopAfterCurrent !== undefined) {
      const incomingStopAfter = data.stop_after_current !== undefined
        ? Boolean(data.stop_after_current)
        : Boolean(data.stopAfterCurrent);
      if (!state.pendingStopAfterUntil || Date.now() >= state.pendingStopAfterUntil) {
        state.stopAfterCurrent = incomingStopAfter;
      } else if (incomingStopAfter === state.stopAfterCurrent) {
        state.pendingStopAfterUntil = 0;
      }
    }
    state.audioQuality = data.audio_quality || data.audioQuality || 'Lossless (ALAC 24-bit/48kHz)';
    if (newTrack && state.pendingFavoriteUntil && Date.now() < state.pendingFavoriteUntil) {
      const incomingKey = `${newTrack.artist || ''}|${newTrack.name || ''}`;
      if (state.pendingFavoriteTrackKey === incomingKey) {
        newTrack.favorited = state.pendingFavoriteValue;
      }
    }
    state.track = newTrack;
    state.currentTrackId = (newTrack && (newTrack.id || newTrack.persistent_id || newTrack.numeric_id)) || 0;

    if (data.source_sample_rate !== undefined || data.sourceSampleRate !== undefined) {
      state.sourceSampleRate = Number(data.source_sample_rate || data.sourceSampleRate) || null;
    } else if (newTrack && (newTrack.sample_rate || newTrack.sampleRate)) {
      state.sourceSampleRate = Number(newTrack.sample_rate || newTrack.sampleRate) || null;
    }
    if (data.source_bit_depth !== undefined || data.sourceBitDepth !== undefined) {
      state.sourceBitDepth = Number(data.source_bit_depth || data.sourceBitDepth) || null;
    } else if (newTrack && (newTrack.bit_depth || newTrack.bitDepth)) {
      state.sourceBitDepth = Number(newTrack.bit_depth || newTrack.bitDepth) || null;
    }
    if (data.source_bit_rate !== undefined || data.sourceBitRate !== undefined) {
      const rawSrcBr = data.source_bit_rate !== undefined ? data.source_bit_rate : data.sourceBitRate;
      state.sourceBitRate = rawSrcBr ? Number(rawSrcBr) : null;
    } else if (newTrack && (newTrack.bit_rate || newTrack.bitRate)) {
      state.sourceBitRate = Number(newTrack.bit_rate || newTrack.bitRate) || null;
    } else if (isNewTrack) {
      state.sourceBitRate = null;
    }

    if (data.audio_device_name !== undefined || data.audioDeviceName !== undefined) {
      state.audioDeviceName = data.audio_device_name || data.audioDeviceName || '';
    }
    if (data.audio_device_sample_rate !== undefined || data.audioDeviceSampleRate !== undefined) {
      state.audioDeviceSampleRate = Number(data.audio_device_sample_rate || data.audioDeviceSampleRate) || 44100;
    }
    if (data.audio_device_bit_depth !== undefined || data.audioDeviceBitDepth !== undefined) {
      state.audioDeviceBitDepth = Number(data.audio_device_bit_depth || data.audioDeviceBitDepth) || 24;
    }
    if (data.is_bit_perfect !== undefined || data.isBitPerfect !== undefined) {
      state.isBitPerfect = data.is_bit_perfect !== undefined ? Boolean(data.is_bit_perfect) : Boolean(data.isBitPerfect);
    }
    if (data.stereo_master_enforced !== undefined || data.isStereoMasterEnforced !== undefined) {
      state.stereoMasterEnforced = data.stereo_master_enforced !== undefined
        ? Boolean(data.stereo_master_enforced)
        : Boolean(data.isStereoMasterEnforced);
    }
    if (data.is_ducked !== undefined || data.isDucked !== undefined) {
      state.isDucked = data.is_ducked !== undefined ? Boolean(data.is_ducked) : Boolean(data.isDucked);
    }
    if (data.is_clock_synced_dsp !== undefined || data.isClockSyncedDsp !== undefined) {
      state.isClockSyncedDsp = data.is_clock_synced_dsp !== undefined ? Boolean(data.is_clock_synced_dsp) : Boolean(data.isClockSyncedDsp);
    }
    if (data.dac_muting_guard_enabled !== undefined || data.isDacMutingGuardEnabled !== undefined) {
      state.dacMutingGuardEnabled = data.dac_muting_guard_enabled !== undefined ? Boolean(data.dac_muting_guard_enabled) : Boolean(data.isDacMutingGuardEnabled);
    }
    if (data.dac_muting_guard_ms !== undefined || data.dacMutingGuardMs !== undefined) {
      state.dacMutingGuardMs = Number(data.dac_muting_guard_ms || data.dacMutingGuardMs) || 100;
    }
    const prevDlnaActive = Boolean(state.isDlnaActive);
    const prevUpnpNativeDsd = Boolean(state.isUpnpNativeDsd);
    if (data.is_dlna_active !== undefined || data.isDlnaActive !== undefined) {
      state.isDlnaActive = Boolean(data.is_dlna_active !== undefined ? data.is_dlna_active : data.isDlnaActive);
      try { localStorage.setItem('amr_is_dlna_active', String(state.isDlnaActive)); } catch (_) {}
    }
    if (data.is_upnp_native_dsd !== undefined || data.isUpnpNativeDsd !== undefined) {
      state.isUpnpNativeDsd = Boolean(
        data.is_upnp_native_dsd !== undefined ? data.is_upnp_native_dsd : data.isUpnpNativeDsd
      );
      try { localStorage.setItem('amr_is_upnp_native_dsd', String(state.isUpnpNativeDsd)); } catch (_) {}
    } else if (!state.isDlnaActive) {
      state.isUpnpNativeDsd = false;
      state.isSdmLink = false;
      state.sdmLinkTransport = '';
      try { localStorage.setItem('amr_is_upnp_native_dsd', 'false'); } catch (_) {}
    }
    if (data.upnp_dsd_container || data.upnpDsdContainer) {
      state.upnpDsdContainer = String(data.upnp_dsd_container || data.upnpDsdContainer);
    }
    const dlnaActiveChanged = (Boolean(state.isDlnaActive) !== prevDlnaActive)
      || (Boolean(state.isUpnpNativeDsd) !== prevUpnpNativeDsd);
    if (data.room_correction_active !== undefined || data.roomCorrectionActive !== undefined) {
      state.roomCorrectionActive = Boolean(data.room_correction_active !== undefined ? data.room_correction_active : data.roomCorrectionActive);
    }
    if (data.room_profile_name !== undefined || data.roomProfileName !== undefined) {
      state.roomProfileName = String(data.room_profile_name || data.roomProfileName || '');
    }
    if (data.late_night_drc_profile !== undefined || data.lateNightDrcProfile !== undefined) {
      const nextProf = String(data.late_night_drc_profile !== undefined ? data.late_night_drc_profile : data.lateNightDrcProfile || 'gentle');
      if (nextProf === 'gentle' || nextProf === 'concert') {
        state.lateNightDrcProfile = nextProf;
      }
    }
    if (data.late_night_drc_enabled !== undefined || data.lateNightDrcEnabled !== undefined) {
      state.lateNightDrcEnabled = Boolean(data.late_night_drc_enabled !== undefined ? data.late_night_drc_enabled : data.lateNightDrcEnabled);
    }
    if (data.late_night_drc_mode !== undefined || data.lateNightDrcMode !== undefined) {
      const nextDrc = String(data.late_night_drc_mode !== undefined ? data.late_night_drc_mode : data.lateNightDrcMode || 'off');
      state.lateNightDrcMode = nextDrc;
      if (nextDrc === 'gentle' || nextDrc === 'concert') {
        state.lateNightDrcProfile = nextDrc;
        if (data.late_night_drc_enabled === undefined && data.lateNightDrcEnabled === undefined) {
          state.lateNightDrcEnabled = true;
        }
      } else if (data.late_night_drc_enabled === undefined && data.lateNightDrcEnabled === undefined) {
        state.lateNightDrcEnabled = false;
      }
    } else if (data.late_night_drc_enabled !== undefined || data.lateNightDrcEnabled !== undefined || data.late_night_drc_profile !== undefined || data.lateNightDrcProfile !== undefined) {
      state.lateNightDrcMode = state.lateNightDrcEnabled ? (state.lateNightDrcProfile || 'gentle') : 'off';
    }
    if (data.late_night_drc_gain_db !== undefined || data.lateNightDrcGainDb !== undefined) {
      state.lateNightDrcGainDb = Number(data.late_night_drc_gain_db !== undefined ? data.late_night_drc_gain_db : data.lateNightDrcGainDb) || 0;
    }
    syncLateNightBadgeOnly();
    if (data.mastering_declip_mode !== undefined || data.masteringDeclipMode !== undefined) {
      const nextDc = String(data.mastering_declip_mode !== undefined ? data.mastering_declip_mode : data.masteringDeclipMode || 'off');
      state.masteringDeclipMode = (nextDc === 'auto' || nextDc === 'gentle' || nextDc === 'studio') ? nextDc : 'off';
    }
    if (data.mastering_declip_restored_db !== undefined || data.masteringDeclipRestoredDb !== undefined) {
      state.masteringDeclipRestoredDb = Number(data.mastering_declip_restored_db !== undefined ? data.mastering_declip_restored_db : data.masteringDeclipRestoredDb) || 0;
    }
    if (data.mastering_deesser_mode !== undefined || data.masteringDeesserMode !== undefined) {
      const nextDe = String(data.mastering_deesser_mode !== undefined ? data.mastering_deesser_mode : data.masteringDeesserMode || 'off');
      state.masteringDeesserMode = (nextDe === 'gentle' || nextDe === 'vocal') ? nextDe : 'off';
    }
    if (data.mastering_deesser_gain_db !== undefined || data.masteringDeesserGainDb !== undefined) {
      state.masteringDeesserGainDb = Number(data.mastering_deesser_gain_db !== undefined ? data.mastering_deesser_gain_db : data.masteringDeesserGainDb) || 0;
    }
    syncMasteringRestorationBadgesOnly();
    if (data.dsp_mode !== undefined || data.dspMode !== undefined) {
      state.dspMode = data.dsp_mode || data.dspMode || 'passthrough';
    }
    if (data.dsp_configured_mode !== undefined || data.dspConfiguredMode !== undefined) {
      state.dspSelectedMode = String(
        data.dsp_configured_mode !== undefined ? data.dsp_configured_mode : data.dspConfiguredMode || 'passthrough'
      );
    }
    if (data.hires_bridge_installed !== undefined || data.hiresBridgeInstalled !== undefined) {
      state.hiresBridgeInstalled = Boolean(
        data.hires_bridge_installed !== undefined ? data.hires_bridge_installed : data.hiresBridgeInstalled
      );
    }
    if (data.dsp_badge !== undefined || data.dspBadge !== undefined) {
      state.dspBadge = data.dsp_badge || data.dspBadge || '';
    }
    if (data.dsp_profile !== undefined || data.dspProfile !== undefined) {
      state.dspProfile = data.dsp_profile || data.dspProfile || '7EC-Balanced';
    }
    if (data.dsp_output_sample_rate !== undefined || data.dspOutputSampleRate !== undefined) {
      state.dspOutputSampleRate = Number(data.dsp_output_sample_rate || data.dspOutputSampleRate) || 0;
    }
    if (data.dsp_dop_carrier_rate !== undefined || data.dspDoPCarrierRate !== undefined) {
      state.dspDoPCarrierRate = Number(data.dsp_dop_carrier_rate || data.dspDoPCarrierRate) || 0;
    }
    if (data.dsp_is_hog_mode !== undefined || data.dspIsHogMode !== undefined) {
      state.dspIsHogMode = Boolean(data.dsp_is_hog_mode !== undefined ? data.dsp_is_hog_mode : data.dspIsHogMode);
    }
    if (data.dsp_is_integer_mode !== undefined || data.dspIsIntegerMode !== undefined) {
      state.dspIsIntegerMode = Boolean(data.dsp_is_integer_mode !== undefined ? data.dsp_is_integer_mode : data.dspIsIntegerMode);
    }
    if (data.dsp_cpu_load_percent !== undefined || data.dspCpuLoadPercent !== undefined) {
      state.dspCpuLoadPercent = Number(data.dsp_cpu_load_percent !== undefined ? data.dsp_cpu_load_percent : data.dspCpuLoadPercent) || 0;
    }
    if (data.dsp_ring_buffer_fill_percent !== undefined || data.dspRingBufferFillPercent !== undefined) {
      state.dspRingBufferFillPercent = Number(data.dsp_ring_buffer_fill_percent !== undefined ? data.dsp_ring_buffer_fill_percent : data.dspRingBufferFillPercent) || 0;
    }
    if (data.dsp_trellis_order !== undefined || data.dspTrellisOrder !== undefined) {
      const nextOrder = Number(data.dsp_trellis_order !== undefined ? data.dsp_trellis_order : data.dspTrellisOrder);
      if (nextOrder > 0) state.dspTrellisOrder = nextOrder;
    }
    if (data.dsp_trellis_branches !== undefined || data.dspTrellisBranches !== undefined) {
      const nextBr = Number(data.dsp_trellis_branches !== undefined ? data.dsp_trellis_branches : data.dspTrellisBranches);
      if (nextBr > 0) state.dspTrellisBranches = nextBr;
    }
    if (data.dsp_configured_trellis_branches !== undefined || data.dspConfiguredTrellisBranches !== undefined) {
      const nextCfgBr = Number(data.dsp_configured_trellis_branches !== undefined ? data.dsp_configured_trellis_branches : data.dspConfiguredTrellisBranches);
      if (nextCfgBr > 0) state.dspConfiguredTrellisBranches = nextCfgBr;
    }
    if (data.dsp_trellis_governor_active !== undefined || data.dspTrellisGovernorActive !== undefined) {
      state.dspTrellisGovernorActive = Boolean(
        data.dsp_trellis_governor_active !== undefined ? data.dsp_trellis_governor_active : data.dspTrellisGovernorActive
      );
    }
    const hasTrackSwitched = Boolean(
      oldTrack && newTrack && !areTracksSameIdentity(oldTrack, newTrack)
    );
    const incomingSa = data.spectral_analysis || data.spectralAnalysis;
    if (hasTrackSwitched) {
      spectralPollTickCount = 0;
      const prevEnabled = incomingSa && incomingSa.is_enabled !== undefined
        ? Boolean(incomingSa.is_enabled)
        : (state.spectralAnalysis ? (state.spectralAnalysis.is_enabled !== false && state.spectralAnalysis.isEnabled !== false) : true);
      state.spectralAnalysis = Object.assign({}, incomingSa || {}, {
        is_enabled: prevEnabled,
        verdict: (incomingSa && (incomingSa.is_cached || incomingSa.isCached) && incomingSa.verdict) ? incomingSa.verdict : (prevEnabled ? 'analyzing' : 'disabled'),
        analyzed_frames_count: 0
      });
    } else if (incomingSa) {
      state.spectralAnalysis = incomingSa;
    }

    if (data.lock_volume_100 !== undefined) {
      state.lockVolume100 = Boolean(data.lock_volume_100);
      try { localStorage.setItem('amr_lock_volume_100', String(state.lockVolume100)); } catch (e) {}
    } else if (data.isVolumeLockedTo100 !== undefined) {
      state.lockVolume100 = Boolean(data.isVolumeLockedTo100);
      try { localStorage.setItem('amr_lock_volume_100', String(state.lockVolume100)); } catch (e) {}
    }

    if (data.amp_volume_control !== undefined) {
      state.ampVolumeControlEnabled = Boolean(data.amp_volume_control) && state.lockVolume100;
      try { localStorage.setItem('amr_amp_volume_control', String(state.ampVolumeControlEnabled)); } catch (_) {}
    } else if (!state.lockVolume100) {
      state.ampVolumeControlEnabled = false;
      try { localStorage.setItem('amr_amp_volume_control', 'false'); } catch (_) {}
    }
    if (data.amp_brand_name !== undefined && data.amp_brand_name) {
      state.ampBrandName = String(data.amp_brand_name);
      try { localStorage.setItem('amr_amp_brand_name', state.ampBrandName); } catch (_) {}
    }
    if (data.amp_max_volume !== undefined && Number(data.amp_max_volume) > 0) {
      state.ampMaxVolume = Number(data.amp_max_volume);
      try { localStorage.setItem('amr_amp_max_volume', String(state.ampMaxVolume)); } catch (_) {}
    }
    const prevVol = state.volume;
    const prevMute = state.ampMuted;
    if (data.amp_muted !== undefined) {
      state.ampMuted = Boolean(data.amp_muted);
      try { localStorage.setItem('amr_amp_muted', String(state.ampMuted)); } catch (_) {}
    }
    if (data.amp_connected !== undefined || data.ampConnected !== undefined) {
      state.hasReceivedAmpStatusFromServer = true;
      state.ampConnected = Boolean(data.amp_connected !== undefined ? data.amp_connected : data.ampConnected);
      if (state.ampConnected) {
        state.ampFirstDisconnectedSeenAt = 0;
        state.ampManualReconnectPendingUntil = 0;
        state.ampReconnecting = false;
        state.ampReconnectAttempt = 0;
        state.ampNextRetrySec = null;
        state.ampLastError = '';
      } else if (!state.ampFirstDisconnectedSeenAt) {
        state.ampFirstDisconnectedSeenAt = Date.now();
      }
    } else if (data.amp_volume_control === false) {
      state.hasReceivedAmpStatusFromServer = true;
      state.ampFirstDisconnectedSeenAt = 0;
      state.ampManualReconnectPendingUntil = 0;
    }
    if (data.amp_endpoint !== undefined || data.ampEndpoint !== undefined) {
      state.ampEndpoint = String(data.amp_endpoint || data.ampEndpoint || '');
    }
    if (data.amp_reconnecting !== undefined || data.ampReconnecting !== undefined) {
      state.ampReconnecting = Boolean(
        data.amp_reconnecting !== undefined ? data.amp_reconnecting : data.ampReconnecting
      );
    }
    if (data.amp_reconnect_attempt !== undefined || data.ampReconnectAttempt !== undefined) {
      const rawAtt = data.amp_reconnect_attempt !== undefined ? data.amp_reconnect_attempt : data.ampReconnectAttempt;
      state.ampReconnectAttempt = Math.max(0, Number(rawAtt) || 0);
    }
    if (data.amp_next_retry_sec !== undefined || data.ampNextRetrySec !== undefined) {
      const rawRem = data.amp_next_retry_sec !== undefined ? data.amp_next_retry_sec : data.ampNextRetrySec;
      state.ampNextRetrySec = (rawRem !== null && rawRem !== undefined && Number(rawRem) > 0)
        ? Math.max(1, Math.round(Number(rawRem)))
        : null;
    }
    if (data.amp_last_error !== undefined || data.ampLastError !== undefined) {
      state.ampLastError = String(data.amp_last_error || data.ampLastError || '').trim();
    }
    if (data.amp_volume !== undefined && data.amp_volume !== null) {
      state.ampVolume = Math.max(0, Math.min(state.ampMaxVolume || 100, Number(data.amp_volume)));
    }
    if (data.amp_soundcheck_enabled !== undefined) {
      state.ampSoundCheckEnabled = Boolean(data.amp_soundcheck_enabled);
    }
    if (data.amp_soundcheck_gain_db !== undefined) {
      state.ampSoundCheckGainDb = data.amp_soundcheck_gain_db !== null ? Number(data.amp_soundcheck_gain_db) : null;
    }
    if (data.amp_soundcheck_offset !== undefined) {
      state.ampSoundCheckOffset = data.amp_soundcheck_offset !== null ? Number(data.amp_soundcheck_offset) : 0;
    }
    if (data.amp_base_volume !== undefined && data.amp_base_volume !== null) {
      state.ampBaseVolume = Number(data.amp_base_volume);
    }
    if (data.amp_warming_up !== undefined) {
      state.ampWarmingUp = Boolean(data.amp_warming_up);
    }
    if (data.amp_warmup_remaining_sec !== undefined && data.amp_warmup_remaining_sec !== null) {
      state.ampWarmupRemainingSec = Math.max(0, Number(data.amp_warmup_remaining_sec) || 0);
    } else if (!state.ampWarmingUp) {
      state.ampWarmupRemainingSec = 0;
    }
    if (data.amp_powered_on !== undefined) {
      const incomingPow = Boolean(data.amp_powered_on);
      if (!state.pendingAmpPowerUntil || Date.now() >= state.pendingAmpPowerUntil) {
        state.ampPoweredOn = incomingPow;
      } else if (incomingPow === state.ampPoweredOn) {
        state.pendingAmpPowerUntil = 0;
      }
    }
    if (data.amp_power_on_delay_sec !== undefined && data.amp_power_on_delay_sec !== null) {
      state.ampPowerOnDelaySec = Math.max(0, Number(data.amp_power_on_delay_sec) || 0);
    }
    if (data.amp_idle_standby_sec !== undefined && data.amp_idle_standby_sec !== null) {
      state.ampIdleStandbySec = Math.max(0, Number(data.amp_idle_standby_sec) || 0);
    }

    const maxVol = (state.lockVolume100 && state.ampVolumeControlEnabled) ? (state.ampMaxVolume || 80) : 100;
    if (data.volume !== undefined && !state.isDraggingVolume) {
      state.volume = Math.max(0, Math.min(maxVol, Number(data.volume)));
      try { localStorage.setItem('amr_last_volume', String(state.volume)); } catch (_) {}
      if (state.volume >= 5) {
        state.previousVolume = state.volume;
      }
    }
    if (!state.isDraggingVolume && !(state.lockVolume100 && !state.ampVolumeControlEnabled) && state.initialViewSelected && (state.volume !== prevVol || state.ampMuted !== prevMute)) {
      triggerStandbyVolumePulse();
    }

    if (dlnaActiveChanged) {
      if (state.lastDspSettings && typeof state.lastDspSettings === 'object') {
        state.lastDspSettings = Object.assign({}, state.lastDspSettings, {
          is_dlna_active: state.isDlnaActive,
          is_upnp_native_dsd: Boolean(state.isUpnpNativeDsd)
        });
        updateDSPSettingsUI(state.lastDspSettings);
      } else {
        applyDeviceCapabilityPermissionsUI();
      }
    }

    renderNowPlaying();
    if (typeof evaluateSleepTimerOnPlayerStateUpdate === 'function') {
      evaluateSleepTimerOnPlayerStateUpdate(oldTrack, newTrack, state.playerState);
    }
    if (typeof syncHiResBridgeRequirementBannerUI === 'function') {
      syncHiResBridgeRequirementBannerUI();
    }
    if (dom.qualityModal && !dom.qualityModal.classList.contains('hidden')) {
      updateSignalPathDetails();
    }
  }

  function formatTime(seconds) {
    if (isNaN(seconds) || seconds < 0) return '0:00';
    const mins = Math.floor(seconds / 60);
    const secs = Math.floor(seconds % 60);
    return `${mins}:${secs < 10 ? '0' : ''}${secs}`;
  }

  function getArtworkSrc(track) {
    if (!track) return 'apple-touch-icon.svg';
    if (track.artworkUrl && track.artworkUrl.length > 5) {
      return appendDeviceIdToUrl(track.artworkUrl);
    }
    if (track.artwork_url && track.artwork_url.length > 5) {
      return appendDeviceIdToUrl(track.artwork_url);
    }
    if (track.artwork && track.artwork.length > 5) {
      return appendDeviceIdToUrl(track.artwork);
    }
    if (track.artwork_data_base64) {
      return `data:image/jpeg;base64,${track.artwork_data_base64}`;
    }
    if (track.is_local && track.id && Number(track.id) > 0) {
      return appendDeviceIdToUrl(`/api/artwork/track?id=${track.id}`);
    }
    if (track.name) {
      const q = new URLSearchParams();
      q.set('name', track.name);
      if (track.artist) q.set('artist', track.artist);
      if (track.album) q.set('album', track.album);
      const rawCid = String(track.catalog_id || track.catalogId || track.id || '').trim();
      const numericCid = /^\d{7,}$/.test(rawCid)
        ? rawCid
        : (rawCid.startsWith('catalog:') ? rawCid.slice(8).trim() : '');
      if (/^\d{7,}$/.test(numericCid)) {
        q.set('cid', numericCid);
      }
      return appendDeviceIdToUrl(`/api/artwork/search?${q.toString()}`);
    }
    if (track.id && Number(track.id) > 0) {
      return appendDeviceIdToUrl(`/api/artwork/track?id=${track.id}`);
    }
    return appendDeviceIdToUrl('/api/artwork');
  }
