  function clearTransportLoading() {
    if (transportLoadingTimer) {
      clearTimeout(transportLoadingTimer);
      transportLoadingTimer = null;
    }
    dom.btnNext?.classList.remove('btn-loading');
    dom.miniBtnNext?.classList.remove('btn-loading');
    dom.btnPrev?.classList.remove('btn-loading');
    dom.btnPlayPause?.classList.remove('btn-loading');
    dom.miniBtnPlayPause?.classList.remove('btn-loading');
  }

  let lastNextActionTime = 0;
  let lastPrevActionTime = 0;
  function sendThrottledTransport(action) {
    const now = Date.now();
    if (action === 'next') {
      if (now - lastNextActionTime < 400) return;
      lastNextActionTime = now;
    } else if (action === 'previous') {
      if (now - lastPrevActionTime < 150) return;
      lastPrevActionTime = now;
    } else {
      if (now - lastNextActionTime < 400) return;
      lastNextActionTime = now;
    }
    setTransportLoading(action);
    triggerHaptic('medium');
    send({ action });
  }

  dom.btnPlayPause.addEventListener('click', togglePlayPause);
  dom.miniBtnPlayPause.addEventListener('click', togglePlayPause);

  // Desktop Spacebar shortcut for Play/Pause
  document.addEventListener('keydown', (e) => {
    if (e.code !== 'Space') return;
    const tag = document.activeElement?.tagName;
    if (['INPUT', 'TEXTAREA', 'BUTTON', 'SELECT'].includes(tag) || document.activeElement?.isContentEditable) return;
    const authOverlay = document.getElementById('device-auth-overlay');
    if (authOverlay && !authOverlay.classList.contains('hidden')) return;
    if (dom.modalAppleAuth && !dom.modalAppleAuth.classList.contains('hidden')) return;
    e.preventDefault();
    togglePlayPause();
  });

  dom.btnNext.addEventListener('click', () => sendThrottledTransport('next'));
  dom.miniBtnNext.addEventListener('click', (e) => {
    e.stopPropagation();
    sendThrottledTransport('next');
  });

  dom.btnPrev.addEventListener('click', () => sendThrottledTransport('previous'));

  function normalizeRepeatMode(val) {
    const m = String(val || '').trim().toLowerCase();
    if (m === 'one' || m === '1' || m === 'track') return 'one';
    if (m === 'all') return 'all';
    return 'off';
  }

  function toggleShuffleOptimistic() {
    if (state.isRadio) {
      showToast(IS_EN ? 'Shuffle is unavailable on Radio' : 'Перемешивание недоступно для радио');
      return;
    }
    triggerHaptic('toggle');
    const nextShuffle = !state.shuffle;
    state.shuffle = nextShuffle;
    state.pendingShuffleUntil = Date.now() + 3000;
    renderNowPlaying();
    if (isStandbyOrLandscapeVisible()) syncStandbyAndMotionCoverUI();
    send({
      action: 'set_shuffle',
      params: { enabled: nextShuffle }
    });
    showToast(nextShuffle
      ? (IS_EN ? '🔀 Shuffle Enabled' : '🔀 Перемешивание включено')
      : (IS_EN ? 'Shuffle Off' : 'Перемешивание выключено'));
  }

  dom.btnShuffle.addEventListener('click', toggleShuffleOptimistic);

  function applyRepeatModeOptimistic(nextMode) {
    let cleanMode = normalizeRepeatMode(nextMode);
    if (state.isRadio && cleanMode === 'all') {
      cleanMode = 'off';
    }
    state.repeatMode = cleanMode;
    state.repeatRequestSeq = (state.repeatRequestSeq || 0) + 1;
    const reqSeq = state.repeatRequestSeq;
    state.pendingRepeatUntil = Date.now() + 3000;
    renderNowPlaying();
    if (isStandbyOrLandscapeVisible()) syncStandbyAndMotionCoverUI();
    send({
      action: 'set_repeat',
      params: { mode: cleanMode, req_seq: reqSeq }
    });
    if (cleanMode === 'one') {
      showToast(IS_EN ? '🔂 Repeat One Track' : '🔂 Зациклен 1 трек');
    } else if (cleanMode === 'all') {
      showToast(IS_EN ? '🔁 Repeat Queue' : '🔁 Повтор очереди');
    } else {
      showToast(IS_EN ? 'Repeat Off' : 'Повтор выключен');
    }
  }

  function cycleRepeatMode() {
    triggerHaptic('toggle');
    const modes = state.isRadio ? ['off', 'one'] : ['off', 'all', 'one'];
    const curMode = normalizeRepeatMode(state.repeatMode);
    const curIdx = modes.indexOf(curMode);
    const nextIdx = ((curIdx >= 0 ? curIdx : 0) + 1) % modes.length;
    applyRepeatModeOptimistic(modes[nextIdx]);
  }

  dom.btnRepeat.addEventListener('click', cycleRepeatMode);

  let toastTimerId = 0;

  function showToast(message, durationMs = 1900) {
    if (!message) return;
    let hud = document.getElementById('amr-toast-hud');
    if (!hud) {
      hud = document.createElement('div');
      hud.id = 'amr-toast-hud';
      hud.className = 'amr-toast-hud';
      hud.setAttribute('role', 'status');
      hud.setAttribute('aria-live', 'polite');
      document.body.appendChild(hud);
    }
    hud.textContent = translateTextToEn(String(message));
    if (toastTimerId) clearTimeout(toastTimerId);
    requestAnimationFrame(() => {
      hud.classList.add('visible');
    });
    toastTimerId = setTimeout(() => {
      hud.classList.remove('visible');
    }, durationMs);
  }

  function handleToggleFavorite(e) {
    if (e) e.stopPropagation();
    triggerHaptic('toggle');

    const t = state.track;
    const currentFav = Boolean(t && t.favorited);
    const nextFav = !currentFav;

    if (t) {
      t.favorited = nextFav;
      state.pendingFavoriteUntil = Date.now() + 3500;
      state.pendingFavoriteTrackKey = `${t.artist || ''}|${t.name || ''}`;
      state.pendingFavoriteValue = nextFav;
    }

    const sbFavBtn = document.getElementById('standby-btn-favorite');
    [dom.btnFavorite, dom.miniBtnFavorite, sbFavBtn].forEach(btn => {
      if (!btn) return;
      btn.classList.toggle('active', nextFav);
      if (!nextFav) {
        btn.classList.remove('unpop-anim');
        void btn.offsetWidth;
        btn.classList.add('unpop-anim');
      } else {
        btn.classList.remove('unpop-anim');
      }
    });

    showToast(nextFav ? '★ Добавлено в избранное' : '☆ Удалено из избранного');
    send({
      action: 'favorite',
      params: { favorited: nextFav }
    });
  }

  dom.btnFavorite.addEventListener('click', handleToggleFavorite);

  if (dom.miniBtnFavorite) {
    dom.miniBtnFavorite.addEventListener('click', handleToggleFavorite);
  }

  dom.btnReconnect.addEventListener('click', () => {
    triggerHaptic('light');
    connectWebSocket();
  });

  // --- Signal Path Inspector (Roon-like Pipeline) ---
  function updateSignalPathDetails() {
    const t = state.track;
    const quality = state.audioQuality || 'Lossless (ALAC 24-bit/48kHz)';
    const up = quality.toUpperCase();
    const isCdnStall = Boolean(state.isStreamStalled) || up.includes('ОЖИДАНИЕ CDN');
    const isBufferingStream = !isCdnStall && (Boolean(state.isBuffering) || up.includes('ЗАПУСК ИЗ ОБЛАКА') || up.includes('STARTING CLOUD STREAM') || up.includes('БУФЕРИЗАЦИЯ') || up.includes('ОПРЕДЕЛЕНИЕ'));
    const isSpatialAtmos = up.includes('ATMOS') || up.includes('DOLBY') || up.includes('SPATIAL');
    const isLossy = up.includes('AAC') || up.includes('MP3') || isSpatialAtmos;
    const devRateHz = state.audioDeviceSampleRate || 44100;
    const rateKhz = (devRateHz / 1000).toFixed(1).replace(/\.0$/, '');
    const outBitDepth = isLossy ? 16 : (state.audioDeviceBitDepth || (devRateHz >= 48000 ? 24 : 16));

    let formatBadge = 'ALAC Lossless';
    if (isCdnStall) {
      formatBadge = IS_EN ? 'CDN Timeout' : 'Таймаут CDN';
    } else if (isBufferingStream) {
      formatBadge = IS_EN ? 'Buffering…' : 'Буферизация…';
    } else if (isSpatialAtmos) {
      formatBadge = 'Dolby Atmos';
    } else if (up.includes('192') || up.includes('HI-RES')) {
      formatBadge = 'ALAC Hi-Res';
    } else if (isLossy) {
      formatBadge = 'AAC 256k';
    } else if (up.includes('LOSSLESS') || up.includes('ALAC')) {
      formatBadge = 'ALAC Lossless';
    }

    // Parse source sample rate, bit depth, and bitrate for Bit-Perfect & DSP verification
    const rateMatch = quality.match(/(\d+(?:\.\d+)?)\s*(?:kHz|кГц)/i);
    const sourceRateHz = state.sourceSampleRate
      || (rateMatch ? Math.round(parseFloat(rateMatch[1]) * 1000) : null)
      || (t && (t.sample_rate || t.sampleRate) ? Number(t.sample_rate || t.sampleRate) : null);
    const depthMatch = quality.match(/(\d+)-(?:bit|бит)/i);
    const sourceBitDepth = state.sourceBitDepth
      || (depthMatch ? parseInt(depthMatch[1], 10) : null)
      || (t && (t.bit_depth || t.bitDepth) ? Number(t.bit_depth || t.bitDepth) : null);
    const brMatch = quality.match(/(\d+)\s*(?:kbps|кбит\/с)/i);
    const sourceBitRateKbps = state.sourceBitRate
      || (brMatch ? parseInt(brMatch[1], 10) : null)
      || (t && (t.bit_rate || t.bitRate) ? Number(t.bit_rate || t.bitRate) : null)
      || (isLossy ? 256 : null);

    const activeDev = (state.audioDevices || []).find(d => state.audioDeviceName && d.name === state.audioDeviceName)
      || (state.audioDevices || []).find(d => d.isDefault || d.is_default);
    const isNetworkRenderer = Boolean(
      state.isDlnaActive ||
      (activeDev && (
        activeDev.type === 'dlna' ||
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
    const rawUpnpCont = String(state.upnpDsdContainer || (activeDev && (activeDev.preferredDSDContainer || activeDev.preferred_dsd_container)) || '').toLowerCase();
    const isUpnpNativeDsd = Boolean(
      isNetworkDspCapable &&
      rawUpnpCont !== 'dop_s32_le' &&
      rawUpnpCont !== 's32_le' &&
      (state.isUpnpNativeDsd || (activeDev && (activeDev.supportsNativeDSD || activeDev.supports_native_dsd)))
    );
    const isLocalDspActive = (!isNetworkRenderer || isNetworkDspCapable) && (state.dspMode === 'sdm_dop' || state.dspMode === 'hq_nos_pcm');
    const srcRateVal = sourceRateHz || 44100;
    const srcBitsVal = sourceBitDepth || (isLossy ? 16 : (srcRateVal >= 48000 ? 24 : 16));
    const srcBitratePerCh = srcRateVal * srcBitsVal;
    const outDspRateHz = Number(state.dspOutputSampleRate) || 0;
    const badgeDsdMatch = String(state.dspBadge || '').match(/DSD(\d+)/i);
    const dsdMult = outDspRateHz >= 2822400
      ? Math.round(outDspRateHz / ((outDspRateHz % 48000 === 0) ? 48000 : 44100))
      : (badgeDsdMatch ? Number(badgeDsdMatch[1]) : (Number(state.dspRate) || 256));
    const policyNorm = String(state.dspClockPolicy || 'adaptiveDualGrid');
    const policyLower = policyNorm.toLowerCase();
    const uses48kDsdGrid = (srcRateVal % 48000 === 0) && (
      policyLower === 'forcedualgriddop' ||
      policyLower === 'force_dual_grid_dop' ||
      ((policyLower === 'adaptivedualgrid' || policyLower === 'adaptive_dual_grid') && isUpnpNativeDsd)
    );
    const dsdBaseGrid = uses48kDsdGrid ? 48000 : 44100;
    const dsdClockHz = outDspRateHz >= 2822400 ? outDspRateHz : (dsdMult * dsdBaseGrid);
    const dsdFallbackToPcm = state.dspMode === 'sdm_dop' && outDspRateHz > 0 && outDspRateHz < 2822400;
    const isInsufficientDsd = Boolean(
      isLocalDspActive &&
      state.dspMode === 'sdm_dop' &&
      !isLossy &&
      (
        dsdFallbackToPcm ||
        dsdClockHz < srcBitratePerCh ||
        (dsdClockHz / srcRateVal) < 32 ||
        (dsdMult <= 64 && srcRateVal > 48000)
      )
    );

    const ratesMatch = !sourceRateHz || Math.abs(sourceRateHz - devRateHz) <= 500;
    const depthsMatch = !sourceBitDepth || outBitDepth >= sourceBitDepth;
    const isPreDspActive = Boolean(
      (state.lateNightDrcMode && state.lateNightDrcMode !== 'off') ||
      state.lateNightDrcEnabled ||
      (state.masteringDeclipMode && state.masteringDeclipMode !== 'off') ||
      (state.masteringDeesserMode && state.masteringDeesserMode !== 'off') ||
      state.roomCorrectionActive ||
      (state.roomAcoustic && state.roomAcoustic.enabled && state.roomAcoustic.active_profile)
    );
    const isClockSynced64BitDsp = !isLocalDspActive && !isLossy && isPreDspActive && (Boolean(state.isClockSyncedDsp) || ratesMatch);
    const isHardwareMatched = isLocalDspActive
      ? !isInsufficientDsd
      : (isClockSynced64BitDsp || ((state.isBitPerfect !== false) && ratesMatch && depthsMatch));
    const isVerified = isHardwareMatched && !isLossy;

    const sa = state.spectralAnalysis || {};
    const saEnabled = sa.is_enabled !== false && sa.isEnabled !== false && sa.verdict !== 'disabled';
    const saVerdict = saEnabled ? (sa.verdict || 'analyzing') : '';
    const analyzedFrames = Number(sa.analyzed_frames_count !== undefined ? sa.analyzed_frames_count : (sa.analyzedFramesCount || 0));
    const isPendingValidation = Boolean(
      saEnabled && (!saVerdict || saVerdict === 'analyzing' || (state.playerState !== 'playing' && analyzedFrames === 0))
    );
    const isSpectralFake = !isPendingValidation && (saVerdict === 'upsampled' || saVerdict === 'lossy_transcode' || saVerdict === 'lossy_upscaled');
    const isSpectralZeroPad = !isPendingValidation && saVerdict === 'zero_padded';

    // Detect active Lossy -> Lossless/Hi-Res and Lossless -> Hi-Res conversions immediately
    const isLossyToLosslessOrHiRes = Boolean(
      isLossy && (
        isLocalDspActive ||
        devRateHz > (sourceRateHz || 44100) + 500 ||
        (Number(state.audioDeviceBitDepth) > 16 && !ratesMatch)
      )
    );
    const isDspLosslessToHiRes = Boolean(
      !isLossy && isLocalDspActive && srcRateVal <= 48500 && !isInsufficientDsd
    );
    const isCoreAudioLosslessToHiRes = Boolean(
      !isLossy && !isLocalDspActive && srcRateVal <= 48500 && devRateHz > 48500
    );

    // Color the play icon (.icon-dac) inside quality badges according to quality match, active conversion, or spectral mismatch
    const sbDacBadge = document.getElementById('standby-dac-badge');
    const qualityBadges = [dom.audioQualityBadge, dom.mobileDacBadge, dom.desktopDacBadge, sbDacBadge].filter(Boolean);
    const srcKhzShort = (srcRateVal / 1000).toFixed(1).replace(/\.0$/, '');
    const outSummaryLabel = isLocalDspActive
      ? (state.dspMode === 'sdm_dop' ? `DSD${dsdMult}` : `NOS ${((Number(state.dspDoPCarrierRate || state.dspOutputSampleRate || 705600)) / 1000).toFixed(1).replace(/\.0$/, '')} ${IS_EN ? 'kHz' : 'кГц'}`)
      : `${outBitDepth}-${IS_EN ? 'bit' : 'бит'} / ${rateKhz} ${IS_EN ? 'kHz' : 'кГц'}`;

    qualityBadges.forEach(badge => {
      badge.classList.remove('quality-ok', 'quality-warn', 'quality-bad', 'quality-convert');
      if (isCdnStall) {
        badge.classList.add('quality-warn');
        badge.title = IS_EN
          ? 'Music.app receives 0 bytes from Apple Music CDN (aod.itunes.apple.com) — check DNS (1.1.1.1 / 8.8.8.8) or network route'
          : 'Music.app не получает аудиопоток с CDN Apple Music (aod.itunes.apple.com) — проверьте DNS (1.1.1.1 / 8.8.8.8) или маршрут сети';
      } else if (!isBufferingStream) {
        if (isSpectralFake) {
          badge.classList.add('quality-bad');
          badge.title = IS_EN
            ? 'Spectral alert: lossy transcode or fake Hi-Res container detected'
            : 'Спектральное предупреждение: обнаружен транскод из Lossy или апсемплинг в Hi-Res';
        } else if (isLossyToLosslessOrHiRes) {
          badge.classList.add('quality-warn');
          badge.title = IS_EN
            ? `Lossy → Lossless/Hi-Res conversion (${formatBadge} → ${outSummaryLabel})`
            : `Конвертация Lossy → Lossless/Hi-Res (${formatBadge} → ${outSummaryLabel})`;
        } else if (isCoreAudioLosslessToHiRes) {
          badge.classList.add('quality-warn');
          badge.title = IS_EN
            ? `Lossless → Hi-Res conversion (${srcBitsVal}/${srcKhzShort} → ${outSummaryLabel})`
            : `Конвертация Lossless → Hi-Res (${srcBitsVal}/${srcKhzShort} кГц → ${outSummaryLabel})`;
        } else if (isSpectralZeroPad || (!isLossy && !isHardwareMatched)) {
          badge.classList.add('quality-warn');
          badge.title = IS_EN ? 'Sample rate / bit-depth conversion active' : 'Активно преобразование частоты или разрядности';
        } else if (isDspLosslessToHiRes) {
          badge.classList.add('quality-convert');
          badge.title = IS_EN
            ? `Lossless → Hi-Res 64-bit DSP conversion (${srcBitsVal}/${srcKhzShort} kHz → ${outSummaryLabel})`
            : `Конвертация Lossless → Hi-Res 64-бит DSP (${srcBitsVal}-бит/${srcKhzShort} кГц → ${outSummaryLabel})`;
        } else if (!isPendingValidation) {
          badge.classList.add('quality-ok');
          badge.title = IS_EN ? 'Stream & DAC Signal Path' : 'Параметры потока и ЦАП';
        } else {
          badge.title = IS_EN ? 'Stream & DAC Signal Path' : 'Параметры потока и ЦАП';
        }
      } else {
        badge.title = IS_EN ? 'Buffering Apple Music stream…' : 'Буферизация потока Apple Music…';
      }
    });

    // Sync TV / StandBy spectral verification pill badge
    const sbSpectralBadge = document.getElementById('standby-spectral-badge');
    if (sbSpectralBadge) {
      sbSpectralBadge.classList.toggle('hidden', !saEnabled);
      if (saEnabled) {
        const tvVerdict = isPendingValidation ? 'analyzing' : saVerdict;
        const sRate = Number(sa.sample_rate || sa.sampleRate || devRateHz);
        const tvBadgeMap = {
          verified_hires: sRate > 48000 ? '✓ TRUE HI-RES' : '✓ TRUE 24-BIT',
          verified_lossless: '✓ TRUE LOSSLESS',
          upsampled: '⚠ FAKE HI-RES • 22K CUT',
          lossy_transcode: '⚠ LOSSY TRANSCODE',
          lossy_upscaled: '⚠ UPSCALE 128→256K',
          zero_padded: '⚠ ZERO-PADDED 16→24',
          aac_lossy: '✓ AAC 256 KBPS',
          analyzing: 'FFT АНАЛИЗ...'
        };
        sbSpectralBadge.textContent = tvBadgeMap[tvVerdict] || 'FFT АНАЛИЗ...';
        sbSpectralBadge.classList.remove('authentic', 'warning', 'bad', 'neutral');
        if (tvVerdict === 'upsampled' || tvVerdict === 'lossy_transcode' || tvVerdict === 'lossy_upscaled') {
          sbSpectralBadge.classList.add('bad');
        } else if (tvVerdict === 'zero_padded') {
          sbSpectralBadge.classList.add('warning');
        } else if (tvVerdict === 'aac_lossy' || tvVerdict === 'analyzing') {
          sbSpectralBadge.classList.add('neutral');
        } else {
          sbSpectralBadge.classList.add('authentic');
        }
      }
    }

    const isModalOpen = Boolean(dom.qualityModal && !dom.qualityModal.classList.contains('hidden'));
    if (!isModalOpen) {
      renderSpectralAnalysisUI();
      return;
    }

    const srcKhzFormatted = (srcRateVal / 1000).toFixed(1).replace(/\.0$/, '');
    const pcmKbps = Math.round((srcRateVal * srcBitsVal * 2) / 1000);
    const formatKbps = (kbps) => {
      const s = String(Math.round(kbps));
      return s.length > 3 ? `${s.slice(0, -3)}\u202F${s.slice(-3)}` : s;
    };
    const kbpsUnit = IS_EN ? 'kbps' : 'кбит/с';
    const bitUnit = IS_EN ? 'bit' : 'бит';
    const khzUnit = IS_EN ? 'kHz' : 'кГц';

    const trellisBranchesFromOrder = (ord) => (ord === 1 ? 4 : (ord === 4 ? 8 : (ord === 16 ? 32 : 16)));
    const ruBranchesWord = (n) => {
      const mod100 = Math.abs(Math.round(n)) % 100;
      const mod10 = mod100 % 10;
      if (mod100 >= 11 && mod100 <= 19) return 'ветвей';
      if (mod10 === 1) return 'ветвь';
      if (mod10 >= 2 && mod10 <= 4) return 'ветви';
      return 'ветвей';
    };
    const activeTrellisOrder = Number(state.dspTrellisOrder) || 8;
    const activeTrellisBranches = Number(state.dspTrellisBranches) || trellisBranchesFromOrder(activeTrellisOrder);
    const configuredTrellisBranches = Number(state.dspConfiguredTrellisBranches) || trellisBranchesFromOrder(Number(state.dspConfiguredTrellisOrder) || activeTrellisOrder);
    const isTrellisGovStepped = Boolean(state.dspTrellisGovernorActive) && configuredTrellisBranches > activeTrellisBranches;
    const activeBranchesLabel = IS_EN
      ? `${activeTrellisBranches} branches`
      : `${activeTrellisBranches} ${ruBranchesWord(activeTrellisBranches)}`;
    const pillBranchesLabel = isTrellisGovStepped
      ? (IS_EN ? `${activeTrellisBranches}/${configuredTrellisBranches} branches` : `${activeTrellisBranches}/${configuredTrellisBranches} ветвей`)
      : activeBranchesLabel;
    const detailBranchesLabel = isTrellisGovStepped
      ? (IS_EN
        ? `${activeTrellisBranches} of ${configuredTrellisBranches} branches (Auto)`
        : `${activeTrellisBranches} из ${configuredTrellisBranches} ветвей (Авто)`)
      : activeBranchesLabel;

    const signalNodeSourceEl = document.getElementById('signal-node-source');
    if (signalNodeSourceEl) {
      signalNodeSourceEl.classList.toggle('dsp-origin-highlight', Boolean(isLocalDspActive));
    }

    if (dom.signalSourceBadge) {
      if (!isCdnStall && !isBufferingStream && isLocalDspActive) {
        dom.signalSourceBadge.textContent = isSpatialAtmos
          ? 'Dolby Atmos'
          : (isLossy
            ? `${up.includes('MP3') ? 'MP3' : 'AAC'} ${sourceBitRateKbps || 256} ${kbpsUnit}`
            : `ALAC ${srcBitsVal}/${srcKhzFormatted}`);
      } else {
        dom.signalSourceBadge.textContent = formatBadge;
      }
    }
    if (dom.signalSourceTitle) {
      dom.signalSourceTitle.textContent = t ? `${t.name} — ${t.artist}` : 'Apple Music';
    }

    const originSpecsEl = document.getElementById('signal-source-origin-specs');
    if (originSpecsEl) {
      originSpecsEl.textContent = '';
      if (!isCdnStall && !isBufferingStream) {
        const makePill = (cls, text) => {
          const span = document.createElement('span');
          span.className = `signal-origin-pill ${cls}`;
          span.textContent = text;
          return span;
        };
        const codecLabel = isSpatialAtmos
          ? 'DOLBY ATMOS (DOWNMIX)'
          : (isLossy
            ? (up.includes('MP3') ? 'MP3 LOSSY' : 'AAC LOSSY')
            : (srcRateVal > 48000 ? 'ALAC HI-RES' : 'ALAC LOSSLESS'));
        originSpecsEl.appendChild(makePill(isLossy ? 'lossy' : 'lossless', codecLabel));
        originSpecsEl.appendChild(makePill('res', `${srcBitsVal}-${bitUnit} / ${srcKhzFormatted} ${khzUnit}`));
        if (isSpatialAtmos) {
          originSpecsEl.appendChild(makePill('bitrate', `E-AC-3 ~${sourceBitRateKbps || 768} ${kbpsUnit}`));
        } else if (isLossy) {
          originSpecsEl.appendChild(makePill('bitrate', `${sourceBitRateKbps || 256} ${kbpsUnit}`));
        } else if (sourceBitRateKbps && sourceBitRateKbps > 320) {
          originSpecsEl.appendChild(makePill('bitrate', `${formatKbps(sourceBitRateKbps)} ${kbpsUnit} (PCM ${formatKbps(pcmKbps)})`));
        } else {
          originSpecsEl.appendChild(makePill('bitrate', `PCM ${formatKbps(pcmKbps)} ${kbpsUnit}`));
        }
        if (isLocalDspActive) {
          if (state.dspMode === 'sdm_dop') {
            originSpecsEl.appendChild(makePill('dsp-arrow', `→ DSD${dsdMult} • ${pillBranchesLabel}`));
          } else {
            const nosRate = Number(state.dspDoPCarrierRate || state.dspOutputSampleRate || 705600);
            const mult = Math.max(1, Math.round(nosRate / srcRateVal));
            originSpecsEl.appendChild(makePill('dsp-arrow', `→ ${mult}× NOS`));
          }
        }
      }
    }

    if (dom.signalSourceDetails) {
      if (isCdnStall) {
        dom.signalSourceDetails.textContent = IS_EN
          ? 'HLS stream timeout from Apple Music CDN (aod.itunes.apple.com) — 0 PCM frames in CoreAudio'
          : 'Таймаут загрузки HLS-потока с CDN Apple Music (aod.itunes.apple.com) — 0 кадров PCM в CoreAudio';
      } else if (isBufferingStream) {
        dom.signalSourceDetails.textContent = IS_EN
          ? 'Buffering Apple Music stream (waiting for decoder start)…'
          : 'Буферизация потока Apple Music (ожидание старта декодера)…';
      } else if (isLocalDspActive) {
        dom.signalSourceDetails.textContent = isSpatialAtmos
          ? (IS_EN
            ? `Dolby Atmos E-AC-3 object stream → 48 kHz stereo downmix → 64-bit FP64 DSP engine`
            : `Поток Dolby Atmos (E-AC-3) → даунмикс в стерео 48 кГц → подача в 64-битный движок DSP`)
          : (isLossy
            ? (IS_EN
              ? `Original lossy stream (${sourceBitRateKbps || 256} kbps) → 64-bit FP64 DSP engine`
              : `Исходный сжатый поток (${sourceBitRateKbps || 256} кбит/с) → подача в 64-битный движок DSP`)
            : (IS_EN
              ? `Original lossless master (${srcBitsVal}-bit / ${srcKhzFormatted} kHz) → 64-bit FP64 DSP engine`
              : `Исходный Lossless-мастер (${srcBitsVal}-бит / ${srcKhzFormatted} кГц) → подача в 64-битный движок DSP`));
      } else {
        dom.signalSourceDetails.textContent = isSpatialAtmos
          ? (IS_EN ? 'Dolby Atmos (E-AC-3) → 48 kHz stereo downmix' : 'Dolby Atmos (E-AC-3) → стерео-даунмикс 48 кГц')
          : (isLossy ? 'AAC 256 kbps → Декодирование в PCM 16-бит / 44.1 кГц' : quality);
      }
    }
    if (dom.signalDacRate) {
      dom.signalDacRate.textContent = `${rateKhz} кГц`;
    }

    const isSdmLink = Boolean(
      state.isSdmLink ||
      (activeDev && (activeDev.isSDMLink || activeDev.is_sdm_link))
    );
    const sdmModeLabel = (String(state.sdmLinkTransport || (activeDev && (activeDev.sdmLinkTransport || activeDev.sdm_link_transport)) || 'udp-iso').toLowerCase() === 'tcp')
      ? 'TCP'
      : 'UDP-ISO';
    const sdmWireLabel = String(
      state.sdmLinkWireFormat || state.upnpDsdContainer || (activeDev && (activeDev.preferredDSDContainer || activeDev.preferred_dsd_container)) || 'dsd_u32_be'
    ).toUpperCase();
    const topo = state.signalPathTopology || {};
    const dacOverrideName = String(topo.dac_name_override || '').trim();
    const dacConnOverride = String(topo.dac_connection_label || '').trim();
    const isBuiltInMacAudio = Boolean(
      !isNetworkRenderer &&
      !dacOverrideName &&
      ((activeDev && activeDev.transportType === 'builtin') || state.dspActiveOutputTransport === 'builtin')
    );
    const dacBadge = document.querySelector('#signal-node-dac .signal-node-badge');
    if (dacBadge) {
      if (isSdmLink) {
        dacBadge.textContent = `SDM-LINK ${sdmModeLabel}`;
      } else if (isUpnpNativeDsd) {
        dacBadge.textContent = IS_EN ? 'NETWORK DSD ENDPOINT' : 'СЕТЕВОЙ DSD ЭНДПОИНТ';
      } else if (isNetworkRenderer) {
        const isBluOS = (activeDev && activeDev.protocol === 'bluos') || (state.audioDeviceName && state.audioDeviceName.includes('Bluesound'));
        dacBadge.textContent = isBluOS
          ? (IS_EN ? 'NETWORK STREAMER' : 'СЕТЕВОЙ СТРИМЕР')
          : (IS_EN ? 'NETWORK DAC' : 'СЕТЕВОЙ ЦАП');
      } else if (isBuiltInMacAudio) {
        dacBadge.textContent = IS_EN ? 'BUILT-IN MAC AUDIO' : 'ВСТРОЕННЫЙ АУДИОВЫХОД';
      } else {
        dacBadge.textContent = IS_EN ? 'OUTPUT DAC' : 'ВЫХОДНОЙ ЦАП';
      }
    }
    const rawCoreAudioName = state.audioDeviceName || 'Аудиовыход macOS';
    if (dom.signalDacName) {
      dom.signalDacName.textContent = dacOverrideName || rawCoreAudioName;
    }
    const upnpContainerExt = String(
      state.upnpDsdContainer || (activeDev && (activeDev.preferredDSDContainer || activeDev.preferred_dsd_container)) || 'dff'
    ).toLowerCase();
    if (dom.signalDacDetails) {
      let baseDacDetail = '';
      if (isUpnpNativeDsd && isLocalDspActive) {
        if (state.dspMode === 'sdm_dop') {
          const dsdMhz = (dsdClockHz / 1000000).toFixed(2);
          if (isSdmLink) {
            baseDacDetail = IS_EN
              ? `SDM-Link ${sdmModeLabel} Native DSD (${sdmWireLabel} • 1-bit / ${dsdMhz} MHz) • Direct ALSA DMA`
              : `SDM-Link ${sdmModeLabel} Native DSD (${sdmWireLabel} • 1-бит / ${dsdMhz} МГц) • Прямой ALSA DMA`;
          } else {
            baseDacDetail = IS_EN
              ? `UPnP Native DSD (.${upnpContainerExt} • 1-bit / ${dsdMhz} MHz) • AMR NAA / MPD`
              : `UPnP Native DSD (.${upnpContainerExt} • 1-бит / ${dsdMhz} МГц) • AMR NAA / MPD`;
          }
        } else {
          const nosRateVal = Number(state.dspOutputSampleRate || state.dspDoPCarrierRate || 705600);
          const nosKhzVal = (nosRateVal / 1000).toFixed(1).replace(/\.0$/, '');
          if (isSdmLink) {
            baseDacDetail = IS_EN
              ? `SDM-Link ${sdmModeLabel} HQ NOS PCM (${sdmWireLabel} / ${nosKhzVal} kHz) • Direct ALSA DMA`
              : `SDM-Link ${sdmModeLabel} HQ NOS PCM (${sdmWireLabel} / ${nosKhzVal} кГц) • Прямой ALSA DMA`;
          } else {
            baseDacDetail = IS_EN
              ? `UPnP HQ NOS PCM (24-bit WAV / ${nosKhzVal} kHz) • AMR NAA / MPD`
              : `UPnP HQ NOS PCM (24-бит WAV / ${nosKhzVal} кГц) • AMR NAA / MPD`;
          }
        }
      } else if (isNetworkRenderer) {
        const isBluOS = (activeDev && activeDev.protocol === 'bluos') || (state.audioDeviceName && state.audioDeviceName.includes('Bluesound'));
        if (isSdmLink) {
          baseDacDetail = IS_EN
            ? `SDM-Link ${sdmModeLabel} Bit-Perfect PCM • ${outBitDepth}-bit / ${rateKhz} kHz • Direct ALSA DMA`
            : `SDM-Link ${sdmModeLabel} Bit-Perfect PCM • ${outBitDepth}-бит / ${rateKhz} кГц • Прямой ALSA DMA`;
        } else if (isLossy) {
          const protoName = isBluOS ? 'BluOS PCM Stream' : 'DLNA / UPnP';
          baseDacDetail = `Сетевой PCM стриминг (${protoName}) • ${outBitDepth}-бит / ${rateKhz} кГц`;
        } else {
          const isHiRes = devRateHz > 48000;
          const protoName = isBluOS ? (isHiRes ? 'BluOS Hi-Res Stream' : 'BluOS Lossless Stream') : (isUpnpNativeDsd ? 'UPnP Native DSD Ready' : 'DLNA / UPnP');
          const streamLabel = isHiRes ? 'Сетевой Hi-Res стриминг' : 'Сетевой Lossless стриминг';
          baseDacDetail = `${streamLabel} (${protoName}) • ${outBitDepth}-бит / ${rateKhz} кГц`;
        }
      } else {
        baseDacDetail = `Прямое подключение macOS CoreAudio HAL (${outBitDepth}-бит / ${rateKhz} кГц)`;
      }
      const connPrefix = dacConnOverride
        ? (IS_EN ? `Input: ${dacConnOverride} • ` : `Вход: ${dacConnOverride} • `)
        : '';
      const hwSuffix = (dacOverrideName && state.audioDeviceName && dacOverrideName.toLowerCase() !== state.audioDeviceName.toLowerCase())
        ? `\nCoreAudio: ${state.audioDeviceName}`
        : '';
      dom.signalDacDetails.textContent = `${connPrefix}${baseDacDetail}${hwSuffix}`;
    }
    const signalEngineBadge = document.getElementById('signal-engine-badge');
    const signalEngineName = document.getElementById('signal-engine-name');
    const signalEngineMeta = document.getElementById('signal-engine-details') || document.querySelector('#signal-node-engine .signal-node-meta');
    const dspTelemPill = document.getElementById('dsp-telemetry-pill');
    const dspTelemText = document.getElementById('dsp-telemetry-text');

    const dspPresetSubEl = document.getElementById('dsp-preset-subtitle');
    if (dspPresetSubEl) {
      if (isNetworkRenderer && !isUpnpNativeDsd) {
        dspPresetSubEl.textContent = IS_EN
          ? 'PCM-only network streamer active: Bit-Perfect PCM (DSD/NOS presets unavailable)'
          : 'Активен PCM-плеер BluOS / DLNA: передаётся Bit-Perfect PCM (DSD/NOS не поддерживаются)';
      } else if (state.dspActivePresetSubtitle) {
        dspPresetSubEl.textContent = translateTextToEn(state.dspActivePresetSubtitle);
      }
    }

    const isDeClipActive = Boolean(state.masteringDeclipMode && state.masteringDeclipMode !== 'off');
    const deClipShort = state.masteringDeclipMode === 'studio'
      ? (IS_EN ? 'Studio De-Clip' : 'Студийный De-Clip')
      : (state.masteringDeclipMode === 'gentle'
        ? (IS_EN ? 'Gentle De-Clip' : 'Деликатный De-Clip')
        : (IS_EN ? 'Smart De-Clip' : 'Авто De-Clip'));
    const deClipSuffix = isDeClipActive ? ` • ⚡️ ${deClipShort}` : '';

    const isDeEsserActive = Boolean(state.masteringDeesserMode && state.masteringDeesserMode !== 'off');
    const deEsserShort = state.masteringDeesserMode === 'vocal'
      ? 'Weiss De-Esser'
      : (IS_EN ? 'Gentle De-Esser' : 'Деликатный De-Esser');
    const deEsserSuffix = isDeEsserActive ? ` • 💎 ${deEsserShort}` : '';

    const roomEqSuffix = (state.roomCorrectionActive || (state.roomAcoustic && state.roomAcoustic.enabled && state.roomAcoustic.active_profile))
      ? ` • Room EQ (${state.roomProfileName || (state.roomAcoustic.active_profile && state.roomAcoustic.active_profile.name) || 'Auto-PEQ'})`
      : '';
    const isDrcActive = Boolean((state.lateNightDrcMode && state.lateNightDrcMode !== 'off') || state.lateNightDrcEnabled);
    const drcModeShort = state.lateNightDrcMode === 'concert'
      ? (IS_EN ? 'Night Concert' : 'Ночной концерт')
      : (IS_EN ? 'Gentle DRC' : 'Деликатный DRC');
    const drcSuffix = isDrcActive ? ` • 🌙 ${drcModeShort}` : '';
    const allPreDspSuffixes = `${deClipSuffix}${deEsserSuffix}${roomEqSuffix}${drcSuffix}`;
    const anyPreDspNodeActive = Boolean(isDeClipActive || isDeEsserActive || roomEqSuffix || isDrcActive);
    syncMasteringRestorationBadgesOnly();
    syncLateNightBadgeOnly();

    if (isLocalDspActive) {
      const isDSD = (state.dspMode === 'sdm_dop');
      const mhz = ((dsdClockHz || state.dspOutputSampleRate || 11289600) / 1000000).toFixed(2);
      const nosOrDopRateHz = isUpnpNativeDsd && !isDSD
        ? (state.dspOutputSampleRate || 705600)
        : (state.dspDoPCarrierRate || state.dspOutputSampleRate || 705600);
      const dopKhz = (nosOrDopRateHz / 1000).toFixed(1).replace(/\.0$/, '');
      if (signalEngineBadge) {
        signalEngineBadge.textContent = isDSD
          ? (isUpnpNativeDsd ? `${mhz} МГц · Native` : `${mhz} МГц · 1-Bit`)
          : `${dopKhz} кГц · NOS`;
      }
      if (signalEngineName) {
        const presetLabel = (state.dspActivePresetName && state.dspActivePresetId !== 'unsaved_custom')
          ? state.dspActivePresetName
          : (isDSD ? `AMR 7th-Order SDM (${state.dspProfile || '7EC-Balanced'})` : 'AMR HQ NOS PCM Engine (LNS15 Shaper)');
        signalEngineName.textContent = translateTextToEn(presetLabel);
      }
      if (signalEngineMeta) {
        const kernLabel = (state.dspOversamplerBackend === 'metalOverlapSave') ? 'Sinc-M 262k FP64' : 'AMX 64k FP64';
        const phaseLabel = (state.dspPhaseMode === 'minimumPhase') ? 'Min-Phase' : 'Lin-Phase';
        const trellisMeta = (activeTrellisOrder === 1)
          ? `Trellis M=1 • ${detailBranchesLabel}`
          : `Trellis M=${activeTrellisOrder} • ${detailBranchesLabel}, L=20`;
        const nosModeKey = String(state.dspNosDitherMode || 'lns15');
        const nosBits = Number(state.dspNosTargetBits)
          || ((nosModeKey === 'lns15_r2r20' || nosModeKey === 'ns9_r2r20') ? 20 : 24);
        const nosShaperText = (nosModeKey === 'tpdf')
          ? 'Linear TPDF Dither'
          : ((nosModeKey === 'ns9_r2r20') ? 'Gerzon-Craven NS9 (-38 dB)' : 'Gerzon-Craven LNS15 (-48 dB)');
        const zohTag = (state.dspZohCompensation !== false) ? ' • ZOH sinc⁻¹' : '';
        const ladderTag = (nosBits === 20) ? ' R2R' : '';
        const dsdTransportTail = isUpnpNativeDsd
          ? `UPnP Native DSD (.${upnpContainerExt} • ${mhz} ${IS_EN ? 'MHz' : 'МГц'})`
          : `DoP (${dopKhz} ${khzUnit})`;
        const baseMeta = isDSD
          ? `${kernLabel} (${phaseLabel}) → ${trellisMeta} (${state.dspProfile || '7EC-Balanced'}) → ${dsdTransportTail}`
          : `${kernLabel} (${phaseLabel}${zohTag}) → ${nosShaperText} (${dopKhz} ${khzUnit} / ${nosBits}-${bitUnit}${ladderTag})`;
        signalEngineMeta.textContent = `${baseMeta}${allPreDspSuffixes}`;
      }
      if (dom.signalDacRate) {
        dom.signalDacRate.textContent = isDSD
          ? (isUpnpNativeDsd ? `Native DSD${dsdMult}` : `DoP ${dopKhz} ${khzUnit}`)
          : `${dopKhz} ${khzUnit}`;
      }
      if (dspTelemPill && dspTelemText) {
        dspTelemPill.classList.remove('hidden');
        const hogTxt = state.dspIsHogMode ? 'Hog Mode' : 'Shared';
        const intTxt = state.dspIsIntegerMode ? 'Integer' : 'Float';
        const branchSeg = isDSD ? ` • ${detailBranchesLabel}` : '';
        const cpuTxt = Number(state.dspCpuLoadPercent || 0).toFixed(1);
        const bufTxt = Math.round(Number(state.dspRingBufferFillPercent || 0));
        if (isUpnpNativeDsd) {
          dspTelemText.textContent = isDSD
            ? `🟢 UPnP Native DSD${dsdMult} (.${upnpContainerExt})${branchSeg} • CPU ${cpuTxt}%`
            : `🟢 UPnP HQ NOS (${dopKhz} ${khzUnit} WAV) • CPU ${cpuTxt}%`;
        } else {
          dspTelemText.textContent = `🟢 ${hogTxt} • ${intTxt}${branchSeg} • CPU ${cpuTxt}% • ${IS_EN ? 'Buffer' : 'Буфер'} ${bufTxt}%`;
        }
      }
    } else {
      if (signalEngineBadge) signalEngineBadge.textContent = '0.0 dB FS';
      if (signalEngineName) signalEngineName.textContent = 'AMR CoreAudio Engine';
      if (dspTelemPill) dspTelemPill.classList.add('hidden');
      if (signalEngineMeta) {
        if (isNetworkRenderer) {
          const baseDlna = isLossy
            ? 'CoreAudio Process Tap • Декодирование AAC → PCM 16-бит / 44.1 кГц'
            : (anyPreDspNodeActive
              ? 'CoreAudio Process Tap (64-bit Pre-DSP) • Бесконечный PCM поток'
              : 'CoreAudio Process Tap (Bit-Perfect) • Бесконечный PCM поток');
          signalEngineMeta.textContent = `${baseDlna}${allPreDspSuffixes}`;
        } else {
          const guardLabel = state.dacMutingGuardEnabled === true
            ? `DAC Muting Guard (${state.dacMutingGuardMs || 100} мс)`
            : 'Bypass микшера';
          const ampLabel = (state.lockVolume100 && state.ampVolumeControlEnabled)
            ? `${state.ampBrandName || 'AMP'} TCP Vol ${state.ampMuted ? 'MUTE' : state.volume}`
            : (anyPreDspNodeActive ? '64-bit DSP' : 'Zero DSP');
          signalEngineMeta.textContent = isLossy
            ? `CoreAudio HAL • Декодирование AAC → PCM 16-бит / 44.1 кГц${allPreDspSuffixes}`
            : `${anyPreDspNodeActive ? 'CoreAudio 64-bit Lock' : 'Bit-Perfect 100% Lock'} • ${guardLabel} • ${ampLabel}${allPreDspSuffixes}`;
        }
      }
    }
    const signalVerifiedCard = document.querySelector('#quality-modal .signal-verified-card');
    const signalVerifiedTitle = document.querySelector('#quality-modal .signal-verified-title');
    const signalVerifiedDesc = document.querySelector('#quality-modal .signal-verified-desc');
    const shouldHideDspBanner = isLocalDspActive && !isSpatialAtmos && !isInsufficientDsd && !isSpectralFake && !isSpectralZeroPad;
    const hasTopWarning = isLocalDspActive
      ? (isSpatialAtmos || isInsufficientDsd || isSpectralFake || isSpectralZeroPad)
      : (!isVerified || isSpatialAtmos || isSpectralFake || isSpectralZeroPad);
    if (signalVerifiedCard) {
      signalVerifiedCard.classList.toggle('hidden', shouldHideDspBanner);
      signalVerifiedCard.classList.toggle('warning', hasTopWarning);
    }
    if (!shouldHideDspBanner && signalVerifiedTitle && signalVerifiedDesc) {
      if (isSpatialAtmos) {
        signalVerifiedTitle.textContent = IS_EN ? 'Dolby Atmos Downmix (48 kHz)' : 'Даунмикс Dolby Atmos (48 кГц)';
        signalVerifiedDesc.textContent = IS_EN
          ? 'Playing a lossy Dolby Atmos (E-AC-3) stream downmixed to 48 kHz (e.g. from an offline Spatial download). Remove the Spatial download or play the stereo ALAC master for Bit-Perfect output.'
          : 'Воспроизводится сжатый поток Dolby Atmos (E-AC-3) с даунмиксом в 48 кГц (например, из старой офлайн-загрузки). Для чистого Bit-Perfect стерео удалите Spatial-загрузку в Music.app.';
      } else if (saVerdict === 'lossy_upscaled') {
        signalVerifiedTitle.textContent = 'Обнаружен апскейл Lossy (128 → 256 kbps)';
        signalVerifiedDesc.textContent = sa.verdict_description || sa.verdictDescription || 'Спектр жестко обрезан ниже 16.5 кГц — низкобитрейтный исходник (MP3/AAC 128 kbps) перекодирован в AAC 256 kbps.';
      } else if (saVerdict === 'lossy_transcode') {
        signalVerifiedTitle.textContent = 'Обнаружен транскод из Lossy (MP3 / AAC)';
        signalVerifiedDesc.textContent = sa.verdict_description || sa.verdictDescription || 'Внутри контейнера ALAC Lossless обнаружен жесткий срез ВЧ, характерный для сжатия с потерями.';
      } else if (saVerdict === 'upsampled') {
        signalVerifiedTitle.textContent = 'Обнаружен апсемплинг (Fake Hi-Res)';
        signalVerifiedDesc.textContent = sa.verdict_description || sa.verdictDescription || 'Поток передается в Hi-Res контейнере, но спектр ограничен частотой CD (22.05 кГц).';
      } else if (saVerdict === 'zero_padded') {
        signalVerifiedTitle.textContent = 'Zero-Padded контейнер (16-бит в 24-бит)';
        signalVerifiedDesc.textContent = sa.verdict_description || sa.verdictDescription || 'Младшие 8 бит в 24-битном потоке пустые — реальный динамический диапазон составляет 16 бит.';
      } else if (isLocalDspActive && isInsufficientDsd) {
        const srcKhz = (srcRateVal / 1000).toFixed(1).replace(/\.0$/, '');
        const recDsd = srcRateVal >= 176400 ? 'DSD256' : 'DSD128 / DSD256';
        signalVerifiedTitle.textContent = `Недостаточная частота DSD${dsdMult} для источника (${srcBitsVal}/${srcKhz})`;
        signalVerifiedDesc.textContent = `Поток источника (${srcBitsVal}-бит / ${srcKhz} кГц) превышает оптимальную полосу однобитного режима DSD${dsdMult}. Выберите ${recDsd} для раскрытия битрейта без потерь.`;
      } else if (isClockSynced64BitDsp) {
        const activeDspParts = [];
        if (isDeClipActive) {
          activeDspParts.push(`⚡️ ${deClipShort}`);
        }
        if (isDeEsserActive) {
          activeDspParts.push(`💎 ${deEsserShort}`);
        }
        if (roomEqSuffix) {
          const profName = state.roomProfileName || (state.roomAcoustic && state.roomAcoustic.active_profile && state.roomAcoustic.active_profile.name) || 'Auto-PEQ';
          activeDspParts.push(`Room EQ «${profName}»`);
        }
        if (isDrcActive) {
          activeDspParts.push(`🌙 ${drcModeShort}`);
        }
        signalVerifiedTitle.textContent = `64-bit DSP • Синхронная частота (${outBitDepth}/${rateKhz})`;
        signalVerifiedDesc.textContent = `Частота ЦАП (${rateKhz} кГц) синхронизирована 1:1 с потоком без передискретизации. Активна 64-битная обработка (${activeDspParts.join(' + ')}).`;
      } else if (isVerified) {
        signalVerifiedTitle.textContent = 'Bit-Perfect Verified';
        if (isNetworkRenderer) {
          signalVerifiedDesc.textContent = `Hi-Res PCM поток (${outBitDepth}-бит / ${rateKhz} кГц) захватывается напрямую из Music.app и передается на сетевой рендерер без передискретизации.`;
        } else {
          signalVerifiedDesc.textContent = `Частота ЦАП (${rateKhz} кГц) аппаратно синхронизирована с потоком. Деградация разрядности исключена.`;
        }
      } else if (isLossy) {
        signalVerifiedTitle.textContent = 'Lossy Stream (AAC 256 kbps)';
        signalVerifiedDesc.textContent = 'Воспроизводится сжатый поток AAC 256 kbps (полоса до ~19.5 кГц). Для Bit-Perfect переключитесь на ALAC Lossless.';
      } else {
        const srcKhz = sourceRateHz ? (sourceRateHz / 1000).toFixed(1).replace(/\.0$/, '') : rateKhz;
        const srcBits = sourceBitDepth || (srcRateVal >= 48000 ? 24 : 16);
        if (srcBits === outBitDepth && srcKhz === rateKhz) {
          signalVerifiedTitle.textContent = `Системный микшер macOS (${outBitDepth}/${rateKhz})`;
          signalVerifiedDesc.textContent = `Частота и разрядность совпадают (${outBitDepth}-бит / ${rateKhz} кГц), но поток проходит через микшер macOS CoreAudio.`;
        } else if (srcKhz === rateKhz) {
          signalVerifiedTitle.textContent = `Преобразование разрядности (${srcBits}-бит → ${outBitDepth}-бит @ ${rateKhz} кГц)`;
          signalVerifiedDesc.textContent = `Частота дискретизации синхронизирована 1:1 (${rateKhz} кГц) без передискретизации; выполняется квантование разрядности (${srcBits}-бит → ${outBitDepth}-бит).`;
        } else {
          signalVerifiedTitle.textContent = `Передискретизация (${srcBits}/${srcKhz} → ${outBitDepth}/${rateKhz})`;
          signalVerifiedDesc.textContent = `Частота дискретизации источника (${srcBits}-бит / ${srcKhz} кГц) пересчитывается в режим вывода (${outBitDepth}-бит / ${rateKhz} кГц).`;
        }
      }
    }
    renderCustomSignalPathNodes({
      isLocalDspActive,
      isUpnpNativeDsd,
      dsdMult,
      outBitDepth,
      rateKhz,
      khzUnit,
      bitUnit
    });
    syncSignalPathAmpNode();
    syncHiResBridgeRequirementBannerUI();
    if (typeof syncSignalPathTabsAndOverviewUI === 'function') {
      syncSignalPathTabsAndOverviewUI({
        isLocalDspActive,
        isUpnpNativeDsd,
        dsdMult,
        dsdClockHz,
        outBitDepth,
        rateKhz,
        khzUnit,
        bitUnit,
        isVerified,
        isLossy,
        isDeClipActive,
        isDeEsserActive,
        isDrcActive,
        hasRoomEq: Boolean(roomEqSuffix)
      });
    }
    renderSpectralAnalysisUI();
  }

  const SIGNAL_TOPO_ROLE_META = {
    ddc: {
      badgeRu: 'DDC КОНВЕРТЕР',
      badgeEn: 'DDC CONVERTER',
      shortRu: 'DDC',
      shortEn: 'DDC',
      defaultPlacement: 'before_dac',
      defaultConn: 'USB → I²S'
    },
    reclocker: {
      badgeRu: 'МАСТЕР-КЛОК / РЕКЛОКЕР',
      badgeEn: 'MASTER CLOCK / RECLOCKER',
      shortRu: 'Клок',
      shortEn: 'Clock',
      defaultPlacement: 'before_dac',
      defaultConn: 'USB 2.0 • OCXO'
    },
    streamer: {
      badgeRu: 'ЦИФРОВОЙ ТРАНСПОРТ',
      badgeEn: 'DIGITAL BRIDGE',
      shortRu: 'Транспорт',
      shortEn: 'Bridge',
      defaultPlacement: 'before_dac',
      defaultConn: 'Ethernet → USB'
    },
    dac: {
      badgeRu: 'ВНЕШНИЙ ЦАП',
      badgeEn: 'EXTERNAL DAC',
      shortRu: 'ЦАП',
      shortEn: 'DAC',
      defaultPlacement: 'after_dac',
      defaultConn: 'I²S LVDS'
    },
    preamp: {
      badgeRu: 'ПРЕДУСИЛИТЕЛЬ',
      badgeEn: 'PREAMPLIFIER',
      shortRu: 'Пред',
      shortEn: 'Preamp',
      defaultPlacement: 'after_dac',
      defaultConn: 'XLR Balanced'
    },
    power_amp: {
      badgeRu: 'УСИЛИТЕЛЬ МОЩНОСТИ',
      badgeEn: 'POWER AMPLIFIER',
      shortRu: 'Мощник',
      shortEn: 'Power Amp',
      defaultPlacement: 'after_amp',
      defaultConn: 'XLR Balanced'
    },
    integrated_amp: {
      badgeRu: 'ИНТЕГРАЛЬНЫЙ УСИЛИТЕЛЬ',
      badgeEn: 'INTEGRATED AMPLIFIER',
      shortRu: 'Усилитель',
      shortEn: 'Amp',
      defaultPlacement: 'after_dac',
      defaultConn: 'XLR / RCA'
    },
    headphone_amp: {
      badgeRu: 'УСИЛИТЕЛЬ НАУШНИКОВ',
      badgeEn: 'HEADPHONE AMPLIFIER',
      shortRu: 'Усил. наушн.',
      shortEn: 'Head-Amp',
      defaultPlacement: 'after_dac',
      defaultConn: 'XLR Balanced'
    },
    speakers: {
      badgeRu: 'АКУСТИКА / НАУШНИКИ',
      badgeEn: 'OUTPUT TRANSDUCERS',
      shortRu: 'Акустика',
      shortEn: 'Speakers',
      defaultPlacement: 'after_amp',
      defaultConn: 'Speaker Cable'
    },
    custom: {
      badgeRu: 'УСТРОЙСТВО ТРАКТА',
      badgeEn: 'SIGNAL STAGE',
      shortRu: 'Узел',
      shortEn: 'Stage',
      defaultPlacement: 'after_dac',
      defaultConn: 'XLR / RCA'
    }
  };

  function getSignalStageRoleMeta(role) {
    return SIGNAL_TOPO_ROLE_META[String(role || '').toLowerCase()] || SIGNAL_TOPO_ROLE_META.custom;
  }

  let lastRenderedCustomSignalKey = '';

  function renderCustomSignalPathNodes(ctx) {
    const slotBefore = dom.signalCustomBeforeDac || document.getElementById('signal-custom-before-dac');
    const slotAfterDac = dom.signalCustomAfterDac || document.getElementById('signal-custom-after-dac');
    const slotAfterAmp = dom.signalCustomAfterAmp || document.getElementById('signal-custom-after-amp');
    if (!slotBefore && !slotAfterDac && !slotAfterAmp) return;

    const topo = state.signalPathTopology || {};
    const allNodes = Array.isArray(topo.nodes) ? topo.nodes : [];
    const enabledNodes = allNodes.filter((n) => n && n.enabled !== false && String(n.name || '').trim());

    const liveRateLabel = ctx.isLocalDspActive
      ? (state.dspMode === 'sdm_dop'
        ? (ctx.isUpnpNativeDsd ? `Native DSD${ctx.dsdMult}` : `DoP DSD${ctx.dsdMult}`)
        : `${((Number(state.dspDoPCarrierRate || state.dspOutputSampleRate || 705600)) / 1000).toFixed(1).replace(/\.0$/, '')} ${ctx.khzUnit} NOS`)
      : `${ctx.outBitDepth}-${ctx.bitUnit} / ${ctx.rateKhz} ${ctx.khzUnit}`;

    const cacheKey = `${IS_EN ? 'en' : 'ru'}|${liveRateLabel}|${JSON.stringify(enabledNodes)}`;
    if (cacheKey === lastRenderedCustomSignalKey) {
      return;
    }
    lastRenderedCustomSignalKey = cacheKey;

    [slotBefore, slotAfterDac, slotAfterAmp].forEach((slot) => {
      if (slot) slot.innerHTML = '';
    });
    if (enabledNodes.length === 0) return;

    const buildStageFragment = (node) => {
      const frag = document.createDocumentFragment();
      const connEl = document.createElement('div');
      connEl.className = 'signal-connector';
      connEl.innerHTML = '<div class="signal-connector-line"></div>';
      frag.appendChild(connEl);

      const meta = getSignalStageRoleMeta(node.role);
      const placement = String(node.placement || meta.defaultPlacement);
      const isDigitalBefore = placement === 'before_dac';
      const connText = String(node.connection || meta.defaultConn).trim();
      const customNote = String(node.details || '').trim();
      const defaultDesc = isDigitalBefore
        ? (IS_EN ? `Digital stage • ${liveRateLabel}` : `Цифровой каскад • ${liveRateLabel}`)
        : (node.role === 'dac'
          ? (IS_EN ? `D/A Conversion • ${liveRateLabel}` : `Цифро-аналоговое преобразование • ${liveRateLabel}`)
          : (IS_EN ? 'Analog signal stage' : 'Аналоговый каскад тракта'));

      const card = document.createElement('div');
      card.className = 'signal-node is-custom-stage';
      card.innerHTML = `
        <div class="signal-node-dot ${isDigitalBefore ? 'visual-stage' : 'visual-analog'}"></div>
        <div class="signal-node-main">
          <div class="signal-node-top">
            <span class="signal-node-badge">${escapeHtml(IS_EN ? meta.badgeEn : meta.badgeRu)}</span>
            <span class="signal-node-format">${escapeHtml(connText)}</span>
          </div>
          <div class="signal-node-name" data-dynamic-text="true">${escapeHtml(String(node.name).trim())}</div>
          <div class="signal-node-meta">${escapeHtml(customNote ? `${defaultDesc} • ${customNote}` : defaultDesc)}</div>
        </div>
      `;
      frag.appendChild(card);
      return frag;
    };

    enabledNodes.forEach((node) => {
      const meta = getSignalStageRoleMeta(node.role);
      const placement = String(node.placement || meta.defaultPlacement);
      const targetSlot = placement === 'before_dac'
        ? slotBefore
        : (placement === 'after_amp' ? slotAfterAmp : slotAfterDac);
      if (targetSlot) {
        targetSlot.appendChild(buildStageFragment(node));
      }
    });
  }

  function handleSignalPathTopologyMessage(data) {
    if (!data || typeof data !== 'object') return;
    const rawNodes = Array.isArray(data.nodes) ? data.nodes : [];
    state.signalPathTopology = {
      device_uid: String(data.device_uid || '').trim(),
      device_name: String(data.device_name || '').trim(),
      nodes: rawNodes.map((n) => ({
        id: String((n && n.id) || `stage-${Math.random().toString(36).slice(2, 9)}`),
        role: String((n && n.role) || 'custom'),
        name: String((n && n.name) || '').trim(),
        connection: String((n && n.connection) || '').trim(),
        details: String((n && n.details) || '').trim(),
        placement: String((n && n.placement) || 'after_dac'),
        enabled: !n || n.enabled !== false
      })).filter((n) => Boolean(n.name)),
      dac_name_override: String(data.dac_name_override || '').trim(),
      dac_connection_label: String(data.dac_connection_label || '').trim(),
      amp_role: String(data.amp_role || 'integrated_amp').trim().toLowerCase(),
      amp_name_override: String(data.amp_name_override || '').trim(),
      amp_connection_label: String(data.amp_connection_label || '').trim()
    };
    state.signalPathTopologyLoaded = true;
    lastRenderedCustomSignalKey = '';
    updateSignalPathDetails();
  }

  function syncHiResBridgeRequirementBannerUI() {
    const activeDev = (state.audioDevices || []).find(
      (d) => d && (d.name === state.audioDeviceName || d.isDefault || d.is_default)
    );
    const isNetworkRenderer = Boolean(
      state.isDlnaActive ||
      (activeDev && (
        activeDev.type === 'dlna' ||
        activeDev.isNetwork ||
        activeDev.is_network ||
        activeDev.protocol === 'dlna' ||
        activeDev.protocol === 'bluos' ||
        activeDev.protocol === 'upnp_native_dsd'
      ))
    );
    const selectedOrActiveMode = (state.dspSelectedMode && state.dspSelectedMode !== 'passthrough')
      ? state.dspSelectedMode
      : (state.dspMode || 'passthrough');
    const isNosOrDsdSelected = !isNetworkRenderer && (selectedOrActiveMode === 'sdm_dop' || selectedOrActiveMode === 'hq_nos_pcm');
    const needsDriverInstall = isNosOrDsdSelected && (state.hiresBridgeInstalled === false);

    const bannerEl = dom.dspHiResBridgeBanner || document.getElementById('dsp-hires-bridge-banner');
    const bannerTitleEl = dom.dspHiResBridgeTitle || document.getElementById('dsp-hires-bridge-title');
    const bannerDescEl = dom.dspHiResBridgeDesc || document.getElementById('dsp-hires-bridge-desc');
    if (bannerEl) {
      bannerEl.classList.toggle('hidden', !needsDriverInstall);
      if (needsDriverInstall) {
        if (bannerTitleEl) {
          const rawTitle = selectedOrActiveMode === 'sdm_dop'
            ? 'Для DSD (DoP) требуется драйвер AMR Hi-Res (192/384 кГц)'
            : 'Для HQ NOS PCM требуется драйвер AMR Hi-Res (192/384 кГц)';
          bannerTitleEl.textContent = translateTextToEn(rawTitle);
        }
        if (bannerDescEl) {
          bannerDescEl.textContent = translateTextToEn(
            'Для захвата 176.4 / 192 кГц без урезания до 96 кГц в Hog Mode откройте «Настройки → Гибридный DSP» на Mac и нажмите «Установить драйвер…».'
          );
        }
      }
    }

    const pillEl = dom.playerHiResBridgePill || document.getElementById('player-hires-bridge-pill');
    const pillTextEl = dom.playerHiResBridgePillText || document.getElementById('player-hires-bridge-pill-text');
    if (pillEl) {
      pillEl.classList.toggle('hidden', !needsDriverInstall);
      if (needsDriverInstall && pillTextEl) {
        pillTextEl.textContent = translateTextToEn('Установите драйвер AMR Hi-Res на Mac');
      }
    }
  }

  let spectralPollTimer = null;
  let spectralPollIntervalMs = 0;
  let spectralRpcInFlightAt = 0;
  let standbyRtaRafId = null;
  let lastStandbyRtaFrameMs = 0;
  let cachedStandbyRtaBackdrop = null;
  let cachedStandbyRtaBarsWrap = null;
  let standbyRtaBarEls = [];
  const standbyRtaBarCount = 64;
  const standbyRtaUnsmoothed = new Float32Array(standbyRtaBarCount);
  const standbyRtaCurrent = new Float32Array(standbyRtaBarCount).fill(0.03);
  const standbyRtaTarget = new Float32Array(standbyRtaBarCount).fill(0.03);
  const standbyRtaVelocity = new Float32Array(standbyRtaBarCount).fill(0.0);
  const standbyRtaRendered = new Float32Array(standbyRtaBarCount).fill(-1);
  const standbyRtaClassState = new Uint8Array(standbyRtaBarCount).fill(255);

  let cachedSpectralModalBarsWrap = null;
  let spectralModalRtaBarEls = [];
  const spectralModalRtaBarCount = 32;
  const spectralModalRtaCurrent = new Float32Array(spectralModalRtaBarCount).fill(0.06);
  const spectralModalRtaTarget = new Float32Array(spectralModalRtaBarCount).fill(0.06);
  const spectralModalRtaRendered = new Float32Array(spectralModalRtaBarCount).fill(-1);
  const spectralModalRtaClassState = new Uint8Array(spectralModalRtaBarCount).fill(255);

  function stepStandbyRtaAnimation(nowMs) {
    const sa = state.spectralAnalysis || {};
    const saEnabled = sa.is_enabled !== false && sa.isEnabled !== false && sa.verdict !== 'disabled';
    const showStandby = saEnabled && isStandbyOrLandscapeVisible() && standbyRtaBarEls.length === standbyRtaBarCount;
    const showModal = saEnabled && Boolean(dom.qualityModal && !dom.qualityModal.classList.contains('hidden')) && spectralModalRtaBarEls.length === spectralModalRtaBarCount;
    if (!showStandby && !showModal) {
      standbyRtaRafId = null;
      return;
    }

    const ts = nowMs || performance.now();
    // Pace GPU scale3d transforms at locked ~60fps (15ms) for zero-judder motion on 60Hz TVs & 120Hz ProMotion
    if (ts - lastStandbyRtaFrameMs < 15) {
      standbyRtaRafId = requestAnimationFrame(stepStandbyRtaAnimation);
      return;
    }
    lastStandbyRtaFrameMs = ts;

    // Decay targets to floor if playback paused or spectral stream stalled (>1.2s)
    const spectralStale = (ts - (state.lastSpectralUpdateAt || 0)) > 1200;
    const shouldDecayToFloor = (state.playerState !== 'playing') || spectralStale;
    let hasMotion = false;

    if (showStandby) {
      for (let i = 0; i < standbyRtaBarCount; i++) {
        if (shouldDecayToFloor && standbyRtaTarget[i] > 0.03) {
          standbyRtaTarget[i] = Math.max(0.03, standbyRtaTarget[i] * 0.86);
          if (standbyRtaTarget[i] > 0.032) hasMotion = true;
        }
        const tgt = Math.max(0.025, Math.min(0.96, standbyRtaTarget[i]));
        const cur = standbyRtaCurrent[i];
        const diff = tgt - cur;
        const factor = diff > 0 ? 0.36 : 0.19;
        standbyRtaVelocity[i] = standbyRtaVelocity[i] * 0.42 + diff * factor;
        const nextVal = Math.max(0.025, Math.min(0.96, cur + standbyRtaVelocity[i]));
        standbyRtaCurrent[i] = nextVal;

        if (Math.abs(diff) > 0.0025 || Math.abs(standbyRtaVelocity[i]) > 0.0018) {
          hasMotion = true;
        }
        if (Math.abs(nextVal - standbyRtaRendered[i]) > 0.0025) {
          standbyRtaRendered[i] = nextVal;
          const bar = standbyRtaBarEls[i];
          if (bar) bar.style.transform = `scale3d(1, ${nextVal.toFixed(3)}, 1)`;
        }
      }
    }

    if (showModal) {
      for (let i = 0; i < spectralModalRtaBarCount; i++) {
        if (shouldDecayToFloor && spectralModalRtaTarget[i] > 0.06) {
          spectralModalRtaTarget[i] = Math.max(0.06, spectralModalRtaTarget[i] * 0.86);
          if (spectralModalRtaTarget[i] > 0.062) hasMotion = true;
        }
        const tgt = Math.max(0.06, Math.min(1.0, spectralModalRtaTarget[i]));
        const cur = spectralModalRtaCurrent[i];
        const diff = tgt - cur;
        const step = diff * (diff > 0 ? 0.44 : 0.24);
        const nextVal = Math.max(0.06, Math.min(1.0, cur + step));
        spectralModalRtaCurrent[i] = nextVal;

        if (Math.abs(diff) > 0.003) {
          hasMotion = true;
        }
        if (Math.abs(nextVal - spectralModalRtaRendered[i]) > 0.0025) {
          spectralModalRtaRendered[i] = nextVal;
          const bar = spectralModalRtaBarEls[i];
          if (bar) bar.style.transform = `scale3d(1, ${nextVal.toFixed(3)}, 1)`;
        }
      }
    }

    if (hasMotion) {
      standbyRtaRafId = requestAnimationFrame(stepStandbyRtaAnimation);
    } else {
      standbyRtaRafId = null;
    }
  }
