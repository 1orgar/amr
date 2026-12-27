  function setupBookletViewerControls() {
    const btnOpenNowPlaying = document.getElementById('btn-open-booklet');
    const btnOpenStandby = document.getElementById('standby-btn-booklet');
    const btnOpenDetail = document.getElementById('btn-detail-booklet');
    const btnClose = document.getElementById('btn-close-booklet');

    if (btnOpenNowPlaying) {
      btnOpenNowPlaying.addEventListener('click', () => {
        closeStationPickerModal();
        openBookletViewer();
      });
    }
    if (btnOpenStandby) {
      btnOpenStandby.addEventListener('click', () => openBookletViewer());
    }
    if (btnOpenDetail) {
      btnOpenDetail.addEventListener('click', () => {
        const det = state.currentPlaylistDetail;
        if (det && det.isAlbum) {
          openBookletViewer({
            album: det.name || det.title || '',
            artist: det.artist || det.sub || det.subtitle || '',
            albumId: det.id || ''
          });
        } else {
          openBookletViewer();
        }
      });
    }
    if (btnClose) btnClose.addEventListener('click', closeBookletViewer);

    window.addEventListener('resize', () => {
      if (bookletState.isOpen) {
        syncBookletViewerLayoutMode();
      }
    });

    document.addEventListener('keydown', (e) => {
      if (bookletState.isOpen && e.key === 'Escape') {
        e.preventDefault();
        closeBookletViewer();
      }
    });
  }

  // --- Device Authorization & Top-Left AMR Info / Lock Screen Controller ---
  function applyLockScreenControlsSetting(enabled, options = {}) {
    const boolVal = Boolean(enabled);
    state.lockScreenControls = boolVal;
    writePersistentCookie('amr_lock_screen', boolVal ? 'true' : 'false');
    try {
      localStorage.setItem('amr_lock_screen_controls', boolVal ? 'true' : 'false');
    } catch (e) {}

    const lockCheckbox = document.getElementById('amr-lock-screen-checkbox');
    if (lockCheckbox && lockCheckbox.checked !== boolVal) {
      lockCheckbox.checked = boolVal;
    }

    if (!boolVal || (state.deviceAuthChecked && !state.deviceAuthorized)) {
      teardownMediaSessionAndSilentAudio();
    } else {
      initSilentAudio();
      setupMediaSession(true);
      updateMediaSession();
      if (state.playerState === 'playing') {
        syncSilentAudio(true);
      }
    }

    if (options.syncServer && state.connected) {
      send({
        action: 'update_device_settings',
        params: {
          device_id: state.deviceId,
          lock_screen_controls: boolVal
        }
      });
    }

    if (options.showFeedback) {
      showToast(boolVal ? 'Экран блокировки включён' : 'Экран блокировки выключен');
    }
    syncDeviceInfoUI();
  }

  function syncDeviceInfoUI() {
    const commitBadgeEl = document.getElementById('amr-info-commit-badge');
    const commitDetailsEl = document.getElementById('amr-info-commit-details');
    const summaryEl = document.getElementById('amr-info-device-summary');
    const deviceUidMetaEl = document.getElementById('amr-info-device-uid');
    const nameInput = document.getElementById('amr-device-name-input');
    const lockCheckbox = document.getElementById('amr-lock-screen-checkbox');
    const lockNodeDot = document.getElementById('amr-lock-node-dot');
    const lockStateBadge = document.getElementById('amr-lock-state-badge');
    const authOverlay = document.getElementById('device-auth-overlay');
    const authShortIdEl = document.getElementById('auth-device-short-id');
    const authNameInput = document.getElementById('auth-device-name-input');
    const authFullIdEl = document.getElementById('auth-device-full-id');

    const commitHash = state.gitCommit || '7278dab';
    const commitDate = state.gitCommitDate || '2026-11-04';
    if (commitBadgeEl) {
      commitBadgeEl.textContent = commitHash;
    }
    if (commitDetailsEl) {
      commitDetailsEl.textContent = translateTextToEn(`Последний коммит: ${commitHash} (${commitDate}) • Pure Swift Server`);
    }

    const shortId = state.deviceShortId || computeShortDeviceId(state.deviceId);
    if (summaryEl) {
      summaryEl.textContent = `ID: ${shortId}`;
    }
    if (deviceUidMetaEl) {
      const dacStatus = state.allowDacSelection !== false
        ? (IS_EN ? 'DAC: On' : 'ЦАП: Вкл')
        : (IS_EN ? 'DAC: Off' : 'ЦАП: Закрыт');
      const dspStatus = state.allowDspPresetSelection !== false
        ? (IS_EN ? 'DSP: On' : 'DSP: Вкл')
        : (IS_EN ? 'DSP: Off' : 'DSP: Закрыт');
      const libStatus = state.allowLibraryModification !== false
        ? ''
        : (IS_EN ? ' • Lib: Read-Only' : ' • Медиатека: Чтение');
      deviceUidMetaEl.textContent = `UID: ${state.deviceId} • ${dacStatus} • ${dspStatus}${libStatus}`;
    }
    if (nameInput && document.activeElement !== nameInput) {
      nameInput.value = state.deviceName;
    }
    const isLockOn = Boolean(state.lockScreenControls);
    if (lockCheckbox) {
      lockCheckbox.checked = isLockOn;
    }
    if (lockNodeDot) {
      lockNodeDot.classList.toggle('active', isLockOn);
    }
    if (lockStateBadge) {
      lockStateBadge.textContent = translateTextToEn(isLockOn ? 'АКТИВНО' : 'ОТКЛЮЧЕНО');
      lockStateBadge.classList.toggle('highlight-green', isLockOn);
    }
    const volStepCheckbox = document.getElementById('amr-vol-step-buttons-checkbox');
    const volStepNodeDot = document.getElementById('amr-vol-step-node-dot');
    const volStepStateBadge = document.getElementById('amr-vol-step-state-badge');
    const isVolStepOn = Boolean(state.showVolumeStepButtons);
    if (volStepCheckbox) {
      volStepCheckbox.checked = isVolStepOn;
    }
    if (volStepNodeDot) {
      volStepNodeDot.classList.toggle('active', isVolStepOn);
    }
    if (volStepStateBadge) {
      volStepStateBadge.textContent = translateTextToEn(isVolStepOn ? 'ВКЛ' : 'СКРЫТО');
      volStepStateBadge.classList.toggle('highlight-green', isVolStepOn);
    }
    if (authShortIdEl) {
      authShortIdEl.textContent = shortId;
    }
    if (authNameInput && document.activeElement !== authNameInput) {
      authNameInput.value = state.deviceName;
    }
    if (authFullIdEl) {
      authFullIdEl.textContent = `UID: ${state.deviceId}`;
    }

    if (authOverlay) {
      if (!state.deviceAuthorized) {
        authOverlay.classList.remove('hidden');
        authOverlay.setAttribute('aria-hidden', 'false');
        if (dom.modalAppleAuth) {
          blurFocusedInContainer(dom.modalAppleAuth);
          dom.modalAppleAuth.classList.add('hidden');
          dom.modalAppleAuth.setAttribute('aria-hidden', 'true');
        }
      } else {
        if (authNameInput && document.activeElement === authNameInput) {
          authNameInput.blur();
        }
        blurFocusedInContainer(authOverlay);
        authOverlay.classList.add('hidden');
        authOverlay.setAttribute('aria-hidden', 'true');
        syncKeyboardFocusClass();
      }
    }
    syncSoftwareUpdateUI();
  }

  function handleSoftwareUpdateStatus(data, actionType) {
    if (!data || typeof data !== 'object') return;
    const prevAvail = Boolean(state.softwareUpdate.update_available);
    state.softwareUpdateLoaded = true;
    if (data.current_version) {
      state.softwareUpdate.current_version = String(data.current_version);
    }
    if (data.latest_version) {
      state.softwareUpdate.latest_version = String(data.latest_version);
    }
    if (data.phase) {
      state.softwareUpdate.phase = String(data.phase);
    }
    if (typeof data.update_available === 'boolean') {
      state.softwareUpdate.update_available = data.update_available;
    }
    if (typeof data.is_busy === 'boolean') {
      state.softwareUpdate.is_busy = data.is_busy;
    }
    if (typeof data.progress === 'number' && Number.isFinite(data.progress)) {
      state.softwareUpdate.progress = Math.max(0, Math.min(1, data.progress));
    }
    if (typeof data.can_install_remotely === 'boolean') {
      state.softwareUpdate.can_install_remotely = data.can_install_remotely;
    }
    state.softwareUpdate.cannot_install_reason = data.cannot_install_reason ? String(data.cannot_install_reason) : '';
    state.softwareUpdate.error = data.error ? String(data.error) : '';
    if (data.release && typeof data.release === 'object') {
      state.softwareUpdate.release = data.release;
    }

    syncSoftwareUpdateUI();

    const isManualCheckAck = (actionType === 'check_for_updates' || actionType === 'check_software_update');
    if (isManualCheckAck && state.softwareUpdate.phase === 'up_to_date' && !state.softwareUpdate.update_available) {
      showToast(translateTextToEn('Установлена актуальная версия AMR'));
    } else if (isManualCheckAck && state.softwareUpdate.update_available) {
      state.lastNotifiedUpdateVersion = String(state.softwareUpdate.latest_version || '');
      showToast(translateTextToEn(`Доступна новая версия: AMR v${state.softwareUpdate.latest_version}`));
    } else if (isManualCheckAck && state.softwareUpdate.phase === 'error' && state.softwareUpdate.error) {
      showToast(translateTextToEn(state.softwareUpdate.error));
    } else if (!prevAvail && state.softwareUpdate.update_available && state.lastNotifiedUpdateVersion !== state.softwareUpdate.latest_version) {
      state.lastNotifiedUpdateVersion = String(state.softwareUpdate.latest_version || '');
      showToast(translateTextToEn(`Доступна новая версия: AMR v${state.softwareUpdate.latest_version}`));
    }
  }

  function syncSoftwareUpdateUI() {
    const sw = state.softwareUpdate || {};
    const curVer = sw.current_version || '3.1.1';
    const latestVer = sw.latest_version || curVer;
    const phase = sw.phase || 'idle';
    const hasUpdate = Boolean(sw.update_available);
    const isBusy = Boolean(sw.is_busy) || ['checking', 'downloading', 'verifying', 'installing', 'restarting'].includes(phase);
    const pct = Math.max(0, Math.min(100, Math.round((Number(sw.progress) || 0) * 100)));
    const canModifyDevice = (state.allowLibraryModification !== false && state.allowDacSelection !== false);
    const canInstallServer = (sw.can_install_remotely !== false);
    const canRemoteInstall = hasUpdate && canModifyDevice && canInstallServer;
    const rel = (sw.release && typeof sw.release === 'object') ? sw.release : null;
    const relTitleSuffix = (rel && rel.title && rel.title !== `v${latestVer}`) ? ` — ${rel.title}` : '';

    document.querySelectorAll('.brand-ver').forEach(el => {
      el.textContent = `v${curVer}`;
    });
    const modalTag = document.getElementById('amr-info-modal-tag');
    if (modalTag) modalTag.textContent = `AMR v${curVer}`;
    const verifiedTitle = document.getElementById('amr-info-verified-title');
    if (verifiedTitle) verifiedTitle.textContent = `AMR — Audio & Music Remote v${curVer}`;

    const brandDot = document.getElementById('brand-update-dot');
    const mobileBrandDot = document.getElementById('mobile-brand-update-dot');
    if (brandDot) brandDot.classList.toggle('hidden', !hasUpdate);
    if (mobileBrandDot) mobileBrandDot.classList.toggle('hidden', !hasUpdate);

    const defaultMeta = translateTextToEn('Проверяется по SHA-256 и нотаризации Apple • перезапуск без предупреждений macOS');
    let badgeText = translateTextToEn('АКТУАЛЬНО');
    let badgeGreen = true;
    let titleText = translateTextToEn(`Установлена актуальная версия v${curVer}`);
    let metaText = defaultMeta;
    let showProgress = false;
    let progressWidth = 0;

    if (phase === 'checking') {
      badgeText = translateTextToEn('ПРОВЕРКА…');
      badgeGreen = false;
      titleText = translateTextToEn('Проверка обновлений на GitHub Releases…');
    } else if (phase === 'downloading') {
      badgeText = `${translateTextToEn('ЗАГРУЗКА')} ${pct}%`;
      badgeGreen = true;
      titleText = translateTextToEn(`Загрузка AMR v${latestVer} (${pct}%)…`);
      showProgress = true;
      progressWidth = Math.max(3, pct);
    } else if (phase === 'verifying') {
      badgeText = translateTextToEn('ПРОВЕРКА ПОДПИСИ');
      badgeGreen = true;
      titleText = translateTextToEn('Проверка SHA-256, цифровой подписи Apple и Gatekeeper…');
      showProgress = true;
      progressWidth = 100;
    } else if (phase === 'installing' || phase === 'restarting') {
      badgeText = translateTextToEn('ПЕРЕЗАПУСК');
      badgeGreen = true;
      titleText = translateTextToEn(`Установка AMR v${latestVer} и перезапуск сервера…`);
      metaText = translateTextToEn('Сервер перезапускается — связь восстановится автоматически через несколько секунд…');
      showProgress = true;
      progressWidth = 100;
    } else if (phase === 'error' && sw.error) {
      badgeText = translateTextToEn('ОШИБКА');
      badgeGreen = false;
      titleText = translateTextToEn(sw.error);
    } else if (hasUpdate) {
      badgeText = `v${latestVer}`;
      badgeGreen = true;
      titleText = translateTextToEn(`Доступна новая версия: AMR v${latestVer}${relTitleSuffix}`);
      if (!canModifyDevice) {
        metaText = translateTextToEn('Удалённое обновление недоступно для этого устройства (режим чтения)');
      } else if (!canInstallServer && sw.cannot_install_reason) {
        metaText = translateTextToEn(sw.cannot_install_reason);
      } else if (rel && rel.notes_summary) {
        const firstNoteLine = String(rel.notes_summary).split('\n')[0];
        metaText = firstNoteLine || defaultMeta;
      }
    }

    // 1. Update #amr-info-popover node
    const infoDot = document.getElementById('amr-sw-update-node-dot');
    const infoBadge = document.getElementById('amr-sw-update-badge');
    const infoTitle = document.getElementById('amr-sw-update-title');
    const infoMeta = document.getElementById('amr-sw-update-meta');
    const infoProgTrack = document.getElementById('amr-sw-update-progress-track');
    const infoProgFill = document.getElementById('amr-sw-update-progress-fill');
    const btnCheck = document.getElementById('btn-amr-check-updates');
    const btnInstall = document.getElementById('btn-amr-install-update');

    if (infoDot) infoDot.classList.toggle('active', phase !== 'error');
    if (infoBadge) {
      infoBadge.textContent = badgeText;
      infoBadge.classList.toggle('highlight-green', badgeGreen);
    }
    if (infoTitle) infoTitle.textContent = titleText;
    if (infoMeta) infoMeta.textContent = metaText;
    if (infoProgTrack) infoProgTrack.classList.toggle('hidden', !showProgress);
    if (infoProgFill) infoProgFill.style.width = `${progressWidth}%`;
    if (btnCheck) btnCheck.disabled = isBusy;
    if (btnInstall) {
      const showInstallInModal = canRemoteInstall || ['downloading', 'verifying', 'installing', 'restarting'].includes(phase);
      btnInstall.classList.toggle('hidden', !showInstallInModal);
      btnInstall.disabled = isBusy;
      btnInstall.textContent = translateTextToEn(`Обновить до v${latestVer}`);
    }

    // 2. Update Home Screen Software Update Banner (#home-software-update-banner)
    const homeBanner = document.getElementById('home-software-update-banner');
    const homeTitle = document.getElementById('home-sw-update-title');
    const homeBadge = document.getElementById('home-sw-update-badge');
    const homeSubtext = document.getElementById('home-sw-update-subtext');
    const homeProgTrack = document.getElementById('home-sw-update-progress-track');
    const homeProgFill = document.getElementById('home-sw-update-progress-fill');
    const homeInstallBtn = document.getElementById('btn-home-sw-update-install');
    const homeInstallLabel = document.getElementById('btn-home-sw-update-install-label');

    const showHomeBanner = hasUpdate || ['downloading', 'verifying', 'installing', 'restarting'].includes(phase);
    if (homeBanner) {
      homeBanner.classList.toggle('hidden', !showHomeBanner);
    }
    if (showHomeBanner) {
      if (homeTitle) homeTitle.textContent = titleText;
      if (homeBadge) homeBadge.textContent = badgeText;
      if (homeSubtext) homeSubtext.textContent = metaText;
      if (homeProgTrack) homeProgTrack.classList.toggle('hidden', !showProgress);
      if (homeProgFill) homeProgFill.style.width = `${progressWidth}%`;
      if (homeInstallBtn) {
        const showHomeInstall = canRemoteInstall || ['downloading', 'verifying', 'installing', 'restarting'].includes(phase);
        homeInstallBtn.classList.toggle('hidden', !showHomeInstall);
        homeInstallBtn.disabled = isBusy;
      }
      if (homeInstallLabel) {
        homeInstallLabel.textContent = translateTextToEn(`Обновить до v${latestVer}`);
      }
    }
  }

  function handleDeviceAuthStatus(data) {
    if (!data || typeof data !== 'object') return;

    if (data.git_commit) {
      state.gitCommit = String(data.git_commit);
    }
    if (data.git_commit_date) {
      state.gitCommitDate = String(data.git_commit_date);
    }
    if (data.device_id) {
      const incomingId = String(data.device_id).toLowerCase();
      if (state.supersededFreshDeviceId && incomingId === state.supersededFreshDeviceId.toLowerCase() && state.deviceId !== incomingId) {
        return;
      }
      state.deviceId = incomingId;
      if (!state.deviceIdWasFreshlyGenerated) {
        persistUidToSecureStore(state.deviceId);
      }
    }
    state.deviceShortId = data.short_id || computeShortDeviceId(state.deviceId);

    if (data.device_secret || data.deviceSecret) {
      persistDeviceSecret(data.device_secret || data.deviceSecret);
    }

    if (data.device_name && String(data.device_name).trim()) {
      state.deviceName = String(data.device_name).trim();
      try { localStorage.setItem('amr_device_name', state.deviceName); } catch (e) {}
    }

    if (typeof data.authorized === 'boolean') {
      state.deviceAuthorized = data.authorized;
      state.deviceAuthChecked = true;
    } else if (typeof data.is_authorized === 'boolean') {
      state.deviceAuthorized = data.is_authorized;
      state.deviceAuthChecked = true;
    }

    if (state.deviceAuthorized) {
      clearInviteTokenFromClient();
    }

    if (typeof data.allow_dac_selection === 'boolean') {
      state.allowDacSelection = data.allow_dac_selection;
    }
    if (typeof data.allow_dsp_preset_selection === 'boolean') {
      state.allowDspPresetSelection = data.allow_dsp_preset_selection;
    }
    if (typeof data.allow_room_measurement === 'boolean') {
      state.allowRoomMeasurement = data.allow_room_measurement;
      if (!state.allowRoomMeasurement && state.isMeasuringRoom) {
        stopRoomMeasurementSession(true);
      }
    }
    if (typeof data.allow_late_night_mode === 'boolean') {
      state.allowLateNightMode = data.allow_late_night_mode;
    }
    if (typeof data.allow_library_modification === 'boolean') {
      state.allowLibraryModification = data.allow_library_modification;
    } else if (typeof data.allowLibraryModification === 'boolean') {
      state.allowLibraryModification = data.allowLibraryModification;
    }

    if (typeof data.lock_screen_controls === 'boolean') {
      applyLockScreenControlsSetting(data.lock_screen_controls, { syncServer: false, showFeedback: false });
    } else if (state.deviceAuthorized) {
      if (state.lockScreenControls) {
        initSilentAudio();
        setupMediaSession(true);
        updateMediaSession();
      }
    } else {
      teardownMediaSessionAndSilentAudio();
    }

    if (!state.deviceAuthorized) {
      state.initialAuthFetched = false;
    }

    applyDeviceCapabilityPermissionsUI();
    syncDeviceInfoUI();

    // Load library and Apple ID / MusicKit status ONLY after device is authorized.
    // Note: register_device / device approval already pushes player_state_changed, ai_curator_settings,
    // dsp_settings, tv_library_config, and queue; avoid duplicate startup RPC bursts!
    if (state.deviceAuthorized && !state.initialAuthFetched && state.connected) {
      state.initialAuthFetched = true;
      const authTime = Date.now();
      if (typeof flushPendingAppleUserToken === 'function') {
        flushPendingAppleUserToken();
      }
      flushPendingPreOpenQueue();
      send({ action: 'get_user_token_status' });
      send({ action: 'get_developer_token' });
      send({ action: 'get_audio_devices' });
      send({ action: 'get_wled_settings' });
      send({ action: 'get_info' });
      send({ action: 'get_playlists' });
      send({ action: 'get_library_albums' });
      send({ action: 'get_account_status' });
      state.librarySongsLoaded = false;
      state.libraryArtistsLoaded = false;
      if (state.libraryRecent) {
        state.libraryRecent.loaded = false;
      }
      if (state.activeTab === 'library' && typeof switchLibrarySubtab === 'function') {
        switchLibrarySubtab(state.libraryTab || 'recent', false);
      }

      setTimeout(() => {
        if (state.connected && state.deviceAuthorized) {
          loadTrends();
        }
      }, 120);

      setTimeout(() => {
        if (!state.connected || !state.deviceAuthorized) return;
        if (!state.lastPlayerStateReceivedAt || state.lastPlayerStateReceivedAt < authTime - 2000) {
          send({ action: 'get_status' });
        }
        if (!state.lastQueueReceivedAt || state.lastQueueReceivedAt < authTime - 2000) {
          send({ action: 'get_queue' });
        }
        if (!state.lastAiSettingsReceivedAt || state.lastAiSettingsReceivedAt < authTime - 2000) {
          send({ action: 'get_ai_curator_settings' });
        }
        if (!state.lastDspSettings) {
          send({ action: 'get_dsp_settings' });
        }
        if (!state.tvLibraryConfigLoaded) {
          send({ action: 'get_tv_library_config' });
        }
        if (!state.softwareUpdateLoaded) {
          send({ action: 'get_software_update_status' });
        }
      }, 900);
    }
  }

  function handleShareAccessQR(data) {
    if (!data || typeof data !== 'object') return;
    const shareUrl = String(data.share_url || data.base_url || window.location.origin);
    const qrDataUrl = data.qr_data_url;
    state.shareAccessUrl = shareUrl;

    const qrPanel = document.getElementById('amr-share-qr-panel');
    const qrImg = document.getElementById('amr-share-qr-img');
    const urlText = document.getElementById('amr-share-url-text');
    const btnNativeShare = document.getElementById('btn-native-share-link');

    if (qrImg && typeof qrDataUrl === 'string' && qrDataUrl.startsWith('data:image/png;base64,')) {
      qrImg.src = qrDataUrl;
    }
    if (urlText) {
      urlText.textContent = shareUrl;
    }
    if (btnNativeShare) {
      btnNativeShare.classList.toggle('hidden', typeof navigator.share !== 'function');
    }
    if (qrPanel) {
      qrPanel.classList.remove('hidden');
    }
  }

  function setupAmrInfoAndDeviceAuthControls() {
    const btnBrand = document.getElementById('btn-brand-info');
    const mobileBtnBrand = document.getElementById('mobile-btn-brand-info');
    const popover = document.getElementById('amr-info-popover');
    const btnClose = document.getElementById('btn-close-amr-info');
    const lockCheckbox = document.getElementById('amr-lock-screen-checkbox');
    const nameInput = document.getElementById('amr-device-name-input');
    const authNameInput = document.getElementById('auth-device-name-input');
    const btnShareAccessQr = document.getElementById('btn-share-access-qr');
    const btnShareAccessLabel = document.getElementById('amr-share-access-btn-label');
    const qrPanel = document.getElementById('amr-share-qr-panel');
    const btnCopyShareLink = document.getElementById('btn-copy-share-link');
    const btnNativeShareLink = document.getElementById('btn-native-share-link');
    const btnAmrCheckUpdates = document.getElementById('btn-amr-check-updates');
    const btnAmrInstallUpdate = document.getElementById('btn-amr-install-update');
    const btnHomeSwUpdateInstall = document.getElementById('btn-home-sw-update-install');
    const btnHomeSwUpdateDetails = document.getElementById('btn-home-sw-update-details');

    syncDeviceInfoUI();

    const triggerRemoteInstall = (e) => {
      if (e) e.stopPropagation();
      if (!state.connected) return;
      showToast(translateTextToEn('Запуск обновления сервера AMR…'));
      send({ action: 'install_software_update' });
    };

    if (btnAmrCheckUpdates) {
      btnAmrCheckUpdates.addEventListener('click', (e) => {
        e.stopPropagation();
        if (!state.connected) return;
        state.softwareUpdate.phase = 'checking';
        state.softwareUpdate.is_busy = true;
        syncSoftwareUpdateUI();
        send({ action: 'check_for_updates' });
      });
    }
    if (btnAmrInstallUpdate) {
      btnAmrInstallUpdate.addEventListener('click', triggerRemoteInstall);
    }
    if (btnHomeSwUpdateInstall) {
      btnHomeSwUpdateInstall.addEventListener('click', triggerRemoteInstall);
    }
    if (btnHomeSwUpdateDetails && popover) {
      btnHomeSwUpdateDetails.addEventListener('click', (e) => {
        e.stopPropagation();
        syncDeviceInfoUI();
        popover.classList.remove('hidden');
        popover.setAttribute('aria-hidden', 'false');
        syncKeyboardFocusClass();
      });
    }

    const togglePopover = (e) => {
      if (e) e.stopPropagation();
      if (!popover) return;
      const topSettings = document.getElementById('top-settings-popover');
      if (topSettings) {
        blurFocusedInContainer(topSettings);
        topSettings.classList.add('hidden');
        topSettings.setAttribute('aria-hidden', 'true');
      }
      syncDeviceInfoUI();
      if (!popover.classList.contains('hidden')) {
        blurFocusedInContainer(popover);
      }
      popover.classList.toggle('hidden');
      popover.setAttribute('aria-hidden', popover.classList.contains('hidden') ? 'true' : 'false');
      syncKeyboardFocusClass();
    };

    if (btnBrand) btnBrand.addEventListener('click', togglePopover);
    if (mobileBtnBrand) mobileBtnBrand.addEventListener('click', togglePopover);
    if (btnClose && popover) {
      btnClose.addEventListener('click', () => {
        blurFocusedInContainer(popover);
        popover.classList.add('hidden');
        popover.setAttribute('aria-hidden', 'true');
        syncKeyboardFocusClass();
      });
    }

    if (popover) {
      popover.addEventListener('click', (e) => {
        if (e.target === popover) {
          blurFocusedInContainer(popover);
          popover.classList.add('hidden');
          popover.setAttribute('aria-hidden', 'true');
          syncKeyboardFocusClass();
        }
      });
    }

    if (btnShareAccessQr && qrPanel) {
      btnShareAccessQr.addEventListener('click', (e) => {
        e.stopPropagation();
        const isCurrentlyHidden = qrPanel.classList.contains('hidden');
        if (isCurrentlyHidden) {
          qrPanel.classList.remove('hidden');
          btnShareAccessQr.classList.add('active');
          if (btnShareAccessLabel) {
            btnShareAccessLabel.textContent = translateTextToEn('Скрыть QR-код');
          }
          send({ action: 'get_share_access_qr' });
        } else {
          qrPanel.classList.add('hidden');
          btnShareAccessQr.classList.remove('active');
          if (btnShareAccessLabel) {
            btnShareAccessLabel.textContent = translateTextToEn('Поделиться доступом');
          }
        }
      });
    }

    if (btnCopyShareLink) {
      btnCopyShareLink.addEventListener('click', (e) => {
        e.stopPropagation();
        const urlToCopy = state.shareAccessUrl || window.location.origin;
        const onCopied = () => showToast('Ссылка для подключения скопирована');
        if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
          navigator.clipboard.writeText(urlToCopy).then(onCopied).catch(() => {
            const ta = document.createElement('textarea');
            ta.setAttribute('readonly', '');
            ta.value = urlToCopy;
            ta.style.position = 'fixed';
            ta.style.opacity = '0';
            document.body.appendChild(ta);
            ta.select();
            try { document.execCommand('copy'); } catch (err) {}
            ta.blur();
            document.body.removeChild(ta);
            syncKeyboardFocusClass();
            onCopied();
          });
        } else {
          const ta = document.createElement('textarea');
          ta.setAttribute('readonly', '');
          ta.value = urlToCopy;
          ta.style.position = 'fixed';
          ta.style.opacity = '0';
          document.body.appendChild(ta);
          ta.select();
          try { document.execCommand('copy'); } catch (err) {}
          ta.blur();
          document.body.removeChild(ta);
          syncKeyboardFocusClass();
          onCopied();
        }
      });
    }

    if (btnNativeShareLink) {
      btnNativeShareLink.addEventListener('click', (e) => {
        e.stopPropagation();
        const urlToShare = state.shareAccessUrl || window.location.origin;
        if (typeof navigator.share === 'function') {
          navigator.share({
            title: 'AMR — Audio & Music Remote',
            text: translateTextToEn('Поделиться доступом'),
            url: urlToShare
          }).catch(() => {});
        }
      });
    }

    if (lockCheckbox) {
      lockCheckbox.addEventListener('change', (e) => {
        applyLockScreenControlsSetting(e.target.checked, { syncServer: true, showFeedback: true });
      });
    }

    const volStepCheckbox = document.getElementById('amr-vol-step-buttons-checkbox');
    if (volStepCheckbox) {
      volStepCheckbox.addEventListener('change', (e) => {
        const nextVal = Boolean(e.target.checked);
        state.showVolumeStepButtons = nextVal;
        try {
          localStorage.setItem('amr_show_vol_step_buttons', nextVal ? 'true' : 'false');
        } catch (_) {}
        triggerHaptic('toggle');
        syncDeviceInfoUI();
        renderVolumeUI();
        showToast(translateTextToEn(
          nextVal
            ? 'Кнопки громкости − / + включены'
            : 'Кнопки громкости − / + скрыты'
        ));
      });
    }

    const commitDeviceName = (rawVal) => {
      const trimmed = String(rawVal || '').trim();
      if (!trimmed || trimmed === state.deviceName) return;
      state.deviceName = trimmed;
      try { localStorage.setItem('amr_device_name', trimmed); } catch (e) {}
      syncDeviceInfoUI();
      if (state.connected) {
        send({
          action: 'update_device_settings',
          params: {
            device_id: state.deviceId,
            device_name: trimmed
          }
        });
      }
      showToast('Имя устройства сохранено');
    };

    [nameInput, authNameInput].forEach((inp) => {
      if (!inp) return;
      inp.addEventListener('change', (e) => commitDeviceName(e.target.value));
      inp.addEventListener('keydown', (e) => {
        if (e.key === 'Enter') {
          e.preventDefault();
          inp.blur();
          commitDeviceName(inp.value);
        }
      });
    });
  }

  function bindGenreCards() {
    document.querySelectorAll('#search-landing .genre-card[data-genre]').forEach(card => {
      card.addEventListener('click', () => {
        const genre = card.getAttribute('data-genre');
        if (genre) {
          dom.searchInput.value = genre;
          state.searchQuery = genre;
          state.searchScope = 'all';
          if (dom.filterChips) {
            dom.filterChips.forEach(c => c.classList.toggle('active', c.dataset.scope === 'all'));
          }
          dom.btnClearSearch.classList.remove('hidden');
          executeSearch(genre, 'all');
        }
      });
    });

    const homeGenresHeader = document.querySelector('#home-genres-section .home-section-header-link');
    if (homeGenresHeader && dom.homeGenresGrid) {
      homeGenresHeader.addEventListener('click', () => {
        dom.homeGenresGrid.scrollIntoView({ behavior: 'smooth', block: 'start' });
      });
    }
  }

  // Keep standalone shell geometry synchronized across BFCache restores and software keyboard dismissal
  // without ever mutating <meta name="viewport"> (which causes startup screen jerks and touch-offset bugs).
  syncStandaloneShellGeometry();

  window.addEventListener('pageshow', () => {
    syncStandaloneShellGeometry();
  }, { passive: true });

  document.addEventListener('focusout', () => {
    if (!isStandalonePwaMode()) return;
    setTimeout(() => {
      syncStandaloneShellGeometry();
      if (document.body && !document.body.classList.contains('keyboard-open') && window.scrollY !== 0) {
        try { window.scrollTo(0, 0); } catch (_) {}
      }
    }, 80);
  }, { passive: true });

  // Initialize
  setupAmrInfoAndDeviceAuthControls();
  setupMediaSession();
  setupArtworkSwipeGestures();
  setupMiniPlayerGestures();
  setupStandbyAndWledControls();
  setupDSPControls();
  setupRoomAcousticControls();
  setupBookletViewerControls();
  if (typeof setupIOSParityEnhancements === 'function') {
    setupIOSParityEnhancements();
  }
  renderHeroCarousel({});
  renderHomeStations(DEFAULT_STATIONS);
  renderHomeGenres(DEFAULT_GENRES);
  bindGenreCards();
  renderVolumeUI();
  if (!isDesktopLayout()) {
    let cachedWasPlaying = true;
    try {
      const rawPlaying = localStorage.getItem('amr_last_was_playing');
      if (rawPlaying !== null) {
        cachedWasPlaying = (rawPlaying === 'true');
      }
    } catch (_) {}
    if (!cachedWasPlaying) {
      switchMobileView('view-home', true);
    }
  }
  handleResize({ force: true });
  requestAnimationFrame(() => {
    if (document.body) {
      document.body.classList.add('app-ready');
    }
  });
  recoverOrPersistDeviceUidBeforeConnect().finally(() => {
    connectWebSocket();
  });
