  function openTrackAlbumForTarget(targetTrack, explicitOrigin = '') {
    const t = targetTrack || state.track;
    const albumName = t && (t.album || t.collectionName) ? String(t.album || t.collectionName).trim() : '';
    if (!albumName) return;
    triggerHaptic('light');
    if (typeof bookletState !== 'undefined' && bookletState.isOpen) {
      closeBookletViewer();
    }
    const art = getArtworkSrc(t);
    const origin = explicitOrigin || resolveCurrentBrowseOrigin();
    openAlbumDetail({
      id: t.album_id || t.collectionId || '',
      name: albumName,
      artist: (t && (t.artist || t.artistName)) ? (t.artist || t.artistName) : '',
      artwork: art,
      url: ''
    }, origin, { source: 'catalog' });
  }

  function openCurrentTrackAlbum() {
    openTrackAlbumForTarget(state.track, isDesktopLayout() ? resolveCurrentBrowseOrigin() : 'player');
  }

  function openArtistForTarget(targetTrackOrArtist, explicitOrigin = '', opts = {}) {
    const isStr = typeof targetTrackOrArtist === 'string';
    const rawArtist = isStr
      ? targetTrackOrArtist
      : ((targetTrackOrArtist && (targetTrackOrArtist.artist || targetTrackOrArtist.artistName || targetTrackOrArtist.name)) || '');
    const artistName = String(rawArtist || '').trim();
    if (!artistName || artistName.toLowerCase() === 'apple music') return;
    triggerHaptic('light');
    if (typeof bookletState !== 'undefined' && bookletState.isOpen) {
      closeBookletViewer();
    }
    if (typeof isStandbyQueueModalOpen === 'function' && isStandbyQueueModalOpen()) {
      closeStandbyQueueModal();
    }
    const origin = explicitOrigin || resolveCurrentBrowseOrigin();
    const artistId = (!isStr && targetTrackOrArtist && (targetTrackOrArtist.artist_id || targetTrackOrArtist.artistId))
      ? String(targetTrackOrArtist.artist_id || targetTrackOrArtist.artistId)
      : '';
    const artwork = (!isStr && targetTrackOrArtist && targetTrackOrArtist.type === 'artist')
      ? (targetTrackOrArtist.artwork || targetTrackOrArtist.artwork_url || '')
      : '';
    openArtistDetail(
      { id: artistId, name: artistName, artist: artistName, artwork },
      origin,
      { source: (opts && opts.source) || 'catalog' }
    );
  }

  function openCurrentTrackArtist() {
    if (!state.track || !state.track.artist) return;
    openArtistForTarget(state.track, isDesktopLayout() ? resolveCurrentBrowseOrigin() : 'player', { source: 'catalog' });
  }

  function normalizeQueueTrackPayload(t) {
    if (!t) return null;
    const rawId = String(t.id || t.track_id || t.trackId || t.catalog_id || t.catalogId || '').trim();
    const numId = Number(t.numeric_id || t.numericId || 0);
    const catId = String(t.catalog_id || t.catalogId || (Number(rawId) >= 1000000 ? rawId : '') || '').trim();
    const art = t.artwork_url || t.artwork || getArtworkSrc(t) || '';
    return {
      id: rawId || (numId > 0 ? String(numId) : ''),
      numeric_id: numId > 0 ? numId : undefined,
      catalog_id: catId || undefined,
      name: String(t.name || t.trackName || '').trim(),
      artist: String(t.artist || t.artistName || '').trim(),
      album: String(t.album || t.collectionName || '').trim(),
      duration: Number(t.duration) || (t.trackTimeMillis ? Math.round(t.trackTimeMillis / 1000) : 0),
      url: t.url || t.trackViewUrl || '',
      artwork: art,
      artwork_url: art,
      is_local: Boolean(t.is_local || t.isLocal)
    };
  }

  function enqueueSingleTrackOptimistic(rawTrack, playNext) {
    if (!rawTrack) return;
    if (playNext && Number.isInteger(rawTrack._queueUpcomingIndex) && rawTrack._queueUpcomingIndex >= 0) {
      const upIdx = rawTrack._queueUpcomingIndex;
      const tTitle = String(rawTrack.name || rawTrack.trackName || '').trim();
      if (upIdx > 0 && typeof moveQueueTrackOptimistic === 'function') {
        moveQueueTrackOptimistic(upIdx, 0);
      }
      if (tTitle) {
        showToast(translateTextToEn(`«${tTitle}» сыграет следующим`));
      }
      return;
    }
    const payload = normalizeQueueTrackPayload(rawTrack);
    if (!payload || !payload.name) return;
    triggerHaptic('medium');
    const actionName = playNext ? 'queue_play_next' : 'queue_add';
    if (typeof sendOptimisticQueueMutation === 'function') {
      sendOptimisticQueueMutation(actionName, { track: payload }, (upcoming) => {
        if (playNext) {
          upcoming.unshift(payload);
        } else {
          upcoming.push(payload);
        }
      });
    } else {
      send({ action: actionName, params: { track: payload } });
    }
    showToast(translateTextToEn(
      playNext
        ? `«${payload.name}» сыграет следующим`
        : `«${payload.name}» добавлен в очередь`
    ));
  }

  function enqueueTrackListOptimistic(rawTracks, playNext, collectionLabel = '') {
    if (!Array.isArray(rawTracks) || rawTracks.length === 0) return;
    const payloads = rawTracks.map(normalizeQueueTrackPayload).filter(x => x && x.name);
    if (payloads.length === 0) return;
    triggerHaptic('medium');
    const actionName = playNext ? 'queue_play_next' : 'queue_add';
    if (typeof sendOptimisticQueueMutation === 'function') {
      sendOptimisticQueueMutation(actionName, { tracks: payloads }, (upcoming) => {
        if (playNext) {
          upcoming.unshift(...payloads);
        } else {
          upcoming.push(...payloads);
        }
      });
    } else {
      send({ action: actionName, params: { tracks: payloads } });
    }
    const summaryLabel = collectionLabel || formatTracksCount(payloads.length);
    showToast(translateTextToEn(
      playNext
        ? `В очередь (след.): ${summaryLabel}`
        : `Добавлено в очередь: ${summaryLabel}`
    ));
  }

  function syncStopAfterCurrentUI() {
    const armed = Boolean(state.stopAfterCurrent);
    const hideDuplicateStopPill = typeof isSleepTimerEndOfTrackActive === 'function' && isSleepTimerEndOfTrackActive();
    if (dom.playerStopAfterPill) {
      dom.playerStopAfterPill.classList.toggle('hidden', !armed || hideDuplicateStopPill);
    }
    const queueArmedDot = document.getElementById('queue-options-armed-dot');
    if (queueArmedDot) {
      queueArmedDot.classList.toggle('hidden', !armed);
    }
    if (dom.btnStopAfterCurrent) {
      dom.btnStopAfterCurrent.classList.toggle('active', armed);
      dom.btnStopAfterCurrent.setAttribute('aria-pressed', armed ? 'true' : 'false');
    }
    const sbStopBtn = document.getElementById('btn-standby-stop-after-current');
    if (sbStopBtn) {
      sbStopBtn.classList.toggle('active', armed);
      sbStopBtn.setAttribute('aria-pressed', armed ? 'true' : 'false');
    }
    if (dom.btnModalStopAfterCurrent) {
      dom.btnModalStopAfterCurrent.classList.toggle('is-armed', armed);
      if (dom.stationOptStopAfterTitle) {
        dom.stationOptStopAfterTitle.textContent = translateTextToEn(
          armed ? 'Отменить остановку после трека' : 'Остановить после текущего трека'
        );
      }
      if (dom.stationOptStopAfterSub) {
        dom.stationOptStopAfterSub.textContent = translateTextToEn(
          armed ? 'Активно — воспроизведение остановится в конце песни' : 'Мягкая остановка строго по окончании песни'
        );
      }
    }
    if (typeof renderCurrentQueueTrack === 'function' && dom.queueCurrentTrack) {
      renderCurrentQueueTrack(dom.queueCurrentTrack);
    }
    if (typeof isStandbyQueueModalOpen === 'function' && isStandbyQueueModalOpen()) {
      renderStandbyQueueModal({ force: true });
    }
  }

  function toggleStopAfterCurrent(explicitVal) {
    triggerHaptic('toggle');
    const nextVal = (typeof explicitVal === 'boolean') ? explicitVal : !state.stopAfterCurrent;
    state.stopAfterCurrent = nextVal;
    state.pendingStopAfterUntil = Date.now() + 1800;
    syncStopAfterCurrentUI();
    send({
      action: 'set_stop_after_current',
      params: { enabled: nextVal }
    });
    showToast(translateTextToEn(
      nextVal
        ? '⏸ Остановится по окончании трека'
        : '▶ Остановка после трека отменена'
    ));
  }

  if (dom.btnGoToAlbum) {
    dom.btnGoToAlbum.addEventListener('click', () => {
      const target = getActiveActionTrack();
      const origin = state.actionTargetTrack ? resolveCurrentBrowseOrigin() : (isDesktopLayout() ? resolveCurrentBrowseOrigin() : 'player');
      closeStationPickerModal();
      openTrackAlbumForTarget(target, origin);
    });
  }

  if (dom.btnGoToArtist) {
    dom.btnGoToArtist.addEventListener('click', () => {
      const target = getActiveActionTrack();
      const origin = state.actionTargetTrack ? resolveCurrentBrowseOrigin() : (isDesktopLayout() ? resolveCurrentBrowseOrigin() : 'player');
      closeStationPickerModal();
      openArtistForTarget(target, origin, { source: 'catalog' });
    });
  }

  if (dom.playerArtist) {
    dom.playerArtist.addEventListener('click', openCurrentTrackArtist);
  }

  if (dom.playerAlbum) {
    dom.playerAlbum.addEventListener('click', openCurrentTrackAlbum);
  }

  if (dom.playerStopAfterPill) {
    dom.playerStopAfterPill.addEventListener('click', () => {
      toggleStopAfterCurrent(false);
    });
  }

  if (dom.btnStopAfterCurrent) {
    dom.btnStopAfterCurrent.addEventListener('click', () => {
      toggleStopAfterCurrent();
    });
  }

  const btnStandbyStopAfter = document.getElementById('btn-standby-stop-after-current');
  if (btnStandbyStopAfter) {
    btnStandbyStopAfter.addEventListener('click', () => {
      toggleStopAfterCurrent();
    });
  }

  if (dom.btnTrackPlayNext) {
    dom.btnTrackPlayNext.addEventListener('click', () => {
      const target = getActiveActionTrack();
      closeStationPickerModal();
      enqueueSingleTrackOptimistic(target, true);
    });
  }

  if (dom.btnTrackAddQueue) {
    dom.btnTrackAddQueue.addEventListener('click', () => {
      const target = getActiveActionTrack();
      closeStationPickerModal();
      enqueueSingleTrackOptimistic(target, false);
    });
  }

  if (dom.btnTrackRemoveFromQueue) {
    dom.btnTrackRemoveFromQueue.addEventListener('click', () => {
      const target = getActiveActionTrack();
      const upIdx = (target && Number.isInteger(target._queueUpcomingIndex)) ? target._queueUpcomingIndex : -1;
      closeStationPickerModal();
      if (upIdx >= 0 && typeof removeQueueTrackOptimistic === 'function') {
        removeQueueTrackOptimistic(upIdx);
      }
    });
  }

  if (dom.btnModalStopAfterCurrent) {
    dom.btnModalStopAfterCurrent.addEventListener('click', () => {
      closeStationPickerModal();
      toggleStopAfterCurrent();
    });
  }

  function triggerAiMixFromTrack(targetTrack) {
    triggerHaptic('medium');
    const t = targetTrack || state.track;
    closeStationPickerModal();
    const trackName = (t && (t.name || t.trackName)) ? String(t.name || t.trackName).trim() : '';
    const artistName = (t && (t.artist || t.artistName)) ? String(t.artist || t.artistName).trim() : '';
    const albumName = (t && (t.album || t.collectionName)) ? String(t.album || t.collectionName).trim() : '';
    if (!trackName) {
      showToast(translateTextToEn('Сначала запустите трек для ИИ-подбора по вайбу'));
      return;
    }
    const sbAiVibeBtn = document.getElementById('standby-btn-ai-track-vibe');
    [dom.btnAiTrackVibe, sbAiVibeBtn].forEach((b) => {
      if (!b) return;
      b.classList.add('loading-pulse');
      setTimeout(() => b.classList.remove('loading-pulse'), 2200);
    });
    state.isAiCurating = true;
    state.pendingStandbyAiAutoPlay = true;
    state.aiCurateReqSeq = (state.aiCurateReqSeq || 0) + 1;
    state.lastAiCurateSentAt = Date.now();
    const reqId = state.aiCurateReqSeq;
    setUIBusy(true, translateTextToEn(`✨ ИИ-подбор по вайбу «${trackName}»...`));
    send({
      action: 'ai_curate_from_track',
      request_id: reqId,
      params: {
        name: trackName,
        artist: artistName,
        album: albumName,
        country: getActiveStorefront(),
        auto_play: true,
        request_id: reqId
      }
    });
  }

  function triggerAiMixFromCurrentTrack() {
    triggerAiMixFromTrack(state.track);
  }

  if (dom.btnAiTrackVibe) {
    dom.btnAiTrackVibe.addEventListener('click', () => triggerAiMixFromTrack(state.track));
  }

  if (dom.btnAiMixByTrack) {
    dom.btnAiMixByTrack.addEventListener('click', () => triggerAiMixFromTrack(getActiveActionTrack()));
  }

  if (dom.btnSonicBridgeByTrack) {
    dom.btnSonicBridgeByTrack.addEventListener('click', () => {
      triggerHaptic('light');
      const t = getActiveActionTrack();
      const trackText = (t && (t.name || t.trackName)) ? String(t.name || t.trackName).trim() : '';
      const artistText = (t && (t.artist || t.artistName)) ? String(t.artist || t.artistName).trim() : '';
      if (!trackText) {
        showToast(IS_EN ? 'Start a track first to launch Sonic Bridge' : 'Сначала запустите трек для старта Sonic Bridge');
        return;
      }
      closeStationPickerModal();
      state.sonicBridgeFrom = artistText ? `${artistText} — ${trackText}` : trackText;
      openSonicBridgeTab(true);
    });
  }

  function syncStationPickerModalUI() {
    const t = getActiveActionTrack();
    const trackText = (t && (t.name || t.trackName)) ? String(t.name || t.trackName).trim() : '';
    const artistText = (t && (t.artist || t.artistName)) ? String(t.artist || t.artistName).trim() : '';
    const albumText = (t && (t.album || t.collectionName)) ? String(t.album || t.collectionName).trim() : '';

    if (dom.stationModalTrackBanner) {
      dom.stationModalTrackBanner.classList.toggle('hidden', !trackText);
      if (trackText) {
        if (dom.stationModalTrackArt) {
          delete dom.stationModalTrackArt.dataset.fallbackApplied;
          dom.stationModalTrackArt.dataset.fallbackIcon = 'apple-touch-icon.svg';
          dom.stationModalTrackArt.src = getArtworkSrc(t);
        }
        if (dom.stationModalTrackTitle) dom.stationModalTrackTitle.textContent = trackText;
        if (dom.stationModalTrackSub) {
          dom.stationModalTrackSub.textContent = [artistText, albumText].filter(Boolean).join(' • ') || 'Apple Music';
        }
      }
    }

    const isCurrentTrackContext = Boolean(
      !state.actionTargetTrack ||
      (state.track && t && tracksMatchClient(state.track, t) && !Number.isInteger(t._queueUpcomingIndex))
    );
    const upcomingQueue = Array.isArray(state.queue && state.queue.upcoming) ? state.queue.upcoming : [];
    const isInUpcomingQueue = Boolean(
      t && trackText && (
        Number.isInteger(t._queueUpcomingIndex) ||
        upcomingQueue.some((q) => tracksMatchClient(q, t))
      )
    );
    const isAlreadyFirstNext = Boolean(
      t && trackText && (
        (Number.isInteger(t._queueUpcomingIndex) && t._queueUpcomingIndex === 0) ||
        (!Number.isInteger(t._queueUpcomingIndex) && upcomingQueue.length > 0 && tracksMatchClient(upcomingQueue[0], t))
      )
    );
    const queueUpcomingIndex = (t && Number.isInteger(t._queueUpcomingIndex) && t._queueUpcomingIndex >= 0)
      ? t._queueUpcomingIndex
      : -1;
    const isTrackAlreadyInQueue = Boolean(isCurrentTrackContext || isInUpcomingQueue);

    if (dom.btnTrackPlayNext) {
      const hidePlayNext = !trackText || isCurrentTrackContext || isAlreadyFirstNext;
      dom.btnTrackPlayNext.disabled = hidePlayNext;
      dom.btnTrackPlayNext.classList.toggle('hidden', hidePlayNext);
    }
    if (dom.btnTrackAddQueue) {
      const hideAddQueue = !trackText || isTrackAlreadyInQueue;
      dom.btnTrackAddQueue.disabled = hideAddQueue;
      dom.btnTrackAddQueue.classList.toggle('hidden', hideAddQueue);
    }
    if (dom.btnTrackRemoveFromQueue) {
      const showRemoveFromQueue = Boolean(trackText && queueUpcomingIndex >= 0);
      dom.btnTrackRemoveFromQueue.disabled = !showRemoveFromQueue;
      dom.btnTrackRemoveFromQueue.classList.toggle('hidden', !showRemoveFromQueue);
    }
    if (dom.btnModalStopAfterCurrent) {
      const hasActivePlayback = Boolean(state.track && state.track.name);
      dom.btnModalStopAfterCurrent.classList.toggle('hidden', !(isCurrentTrackContext && hasActivePlayback));
      dom.btnModalStopAfterCurrent.classList.toggle('is-armed', Boolean(state.stopAfterCurrent));
      if (dom.stationOptStopAfterTitle) {
        dom.stationOptStopAfterTitle.textContent = translateTextToEn(
          state.stopAfterCurrent ? 'Отменить остановку после трека' : 'Остановить после текущего трека'
        );
      }
      if (dom.stationOptStopAfterSub) {
        dom.stationOptStopAfterSub.textContent = translateTextToEn(
          state.stopAfterCurrent ? 'Активно — воспроизведение остановится в конце песни' : 'Мягкая остановка строго по окончании песни'
        );
      }
    }

    const canModifyLib = state.allowLibraryModification !== false;
    const inLib = Boolean(t && trackText && isTrackInLibraryClient(t));
    if (dom.btnAddTrackLibrary) {
      dom.btnAddTrackLibrary.classList.toggle('hidden', !canModifyLib || !trackText || inLib);
    }
    if (dom.btnRemoveTrackLibrary) {
      dom.btnRemoveTrackLibrary.classList.toggle('hidden', !canModifyLib || !trackText || !inLib);
    }

    const hasValidArtist = Boolean(artistText && artistText.toLowerCase() !== 'apple music');
    if (dom.btnGoToArtist) {
      dom.btnGoToArtist.disabled = !hasValidArtist;
      dom.btnGoToArtist.classList.toggle('hidden', !hasValidArtist);
      if (dom.stationOptCatalogArtistName) {
        dom.stationOptCatalogArtistName.textContent = artistText || '—';
      }
    }

    const libArtist = artistText ? findMatchingLibraryArtist(artistText) : null;
    const artistInLib = Boolean(libArtist || (inLib && artistText));
    if (dom.btnGoToLibraryArtist) {
      dom.btnGoToLibraryArtist.classList.toggle('hidden', !artistInLib);
      if (dom.stationOptLibArtistName) {
        dom.stationOptLibArtistName.textContent = artistText || '—';
      }
    }
    if (dom.btnRemoveArtistLibrary) {
      dom.btnRemoveArtistLibrary.classList.toggle('hidden', !canModifyLib || !artistInLib);
      if (dom.stationOptRemoveArtistSub) {
        const cnt = libArtist && libArtist.track_count ? Number(libArtist.track_count) : 0;
        dom.stationOptRemoveArtistSub.textContent = cnt > 0
          ? `${artistText} • ${formatTracksCount(cnt)}`
          : (artistText || '—');
      }
    }

    const btnOpenBookletModal = document.getElementById('btn-open-booklet');
    if (btnOpenBookletModal && state.actionTargetTrack) {
      const curAlb = (state.track && state.track.album) ? state.track.album.trim().toLowerCase() : '';
      if (!albumText || albumText.toLowerCase() !== curAlb) {
        btnOpenBookletModal.classList.add('hidden');
      }
    }

    if (dom.stationOptAlbumName) {
      dom.stationOptAlbumName.textContent = albumText || translateTextToEn('Не указан');
    }
    if (dom.btnGoToAlbum) {
      dom.btnGoToAlbum.disabled = !albumText;
    }
    if (dom.btnAiMixByTrack) {
      dom.btnAiMixByTrack.disabled = !trackText;
      dom.btnAiMixByTrack.classList.toggle('hidden', !state.aiCuratorEnabled);
    }
    if (dom.stationOptAiVibeSub) {
      dom.stationOptAiVibeSub.textContent = trackText
        ? `${artistText ? artistText + ' — ' : ''}${trackText}`
        : translateTextToEn('Бесконечная волна 20+ треков по атмосфере');
    }
    if (dom.btnSonicBridgeByTrack) {
      dom.btnSonicBridgeByTrack.disabled = !trackText;
      dom.btnSonicBridgeByTrack.classList.toggle('hidden', !state.aiCuratorEnabled);
    }
    if (dom.stationOptSonicBridgeSub) {
      dom.stationOptSonicBridgeSub.textContent = trackText
        ? `${artistText ? artistText + ' — ' : ''}${trackText} → ...`
        : translateTextToEn('Плавный ИИ-маршрут к другому треку или артисту');
    }
    if (dom.stationOptTrackName) {
      dom.stationOptTrackName.textContent = trackText || translateTextToEn('Не играет');
    }
    if (dom.stationOptArtistName) {
      dom.stationOptArtistName.textContent = artistText || 'Apple Music';
    }
    if (dom.btnStationByTrack) {
      dom.btnStationByTrack.disabled = !trackText;
    }
    if (dom.btnStationByArtist) {
      dom.btnStationByArtist.disabled = !artistText;
    }
    if (typeof renderStationQuickActionTilesUI === 'function') {
      renderStationQuickActionTilesUI(t, {
        isCurrentTrackContext,
        isAlreadyFirstNext,
        isTrackAlreadyInQueue,
        queueUpcomingIndex,
        canModifyLib,
        inLib
      });
    }
  }

  function openTrackActionsModal(customTrack = null) {
    triggerHaptic('light');
    state.actionTargetTrack = customTrack || null;
    if (!state.librarySongsLoaded && state.connected && state.deviceAuthorized) {
      send({ action: 'get_library_songs' });
    }
    if (!state.libraryArtistsLoaded && state.connected && state.deviceAuthorized) {
      send({ action: 'get_library_artists' });
    }
    syncStationPickerModalUI();
    if (!customTrack) {
      syncCurrentTrackBookletAvailability();
    }
    if (dom.stationPickerModal) {
      dom.stationPickerModal.classList.remove('hidden');
      dom.stationPickerModal.setAttribute('aria-hidden', 'false');
      const modalBody = dom.stationPickerModal.querySelector('.modal-body');
      if (modalBody) modalBody.scrollTop = 0;
    }
  }

  if (dom.btnCreateStation) {
    dom.btnCreateStation.addEventListener('click', () => {
      openTrackActionsModal(null);
    });
  }

  if (dom.btnAddTrackLibrary) {
    dom.btnAddTrackLibrary.addEventListener('click', () => {
      const t = getActiveActionTrack();
      if (!t || !(t.name || t.trackName)) return;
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
      closeStationPickerModal();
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
    });
  }

  if (dom.btnRemoveTrackLibrary) {
    dom.btnRemoveTrackLibrary.addEventListener('click', () => {
      const t = getActiveActionTrack();
      closeStationPickerModal();
      if (t) {
        promptRemoveTrackFromLibrary(t);
      }
    });
  }

  if (dom.btnGoToLibraryArtist) {
    dom.btnGoToLibraryArtist.addEventListener('click', () => {
      const t = getActiveActionTrack();
      const artistName = t ? String(t.artist || t.artistName || '').trim() : '';
      closeStationPickerModal();
      if (!artistName) return;
      const libArt = findMatchingLibraryArtist(artistName) || { name: artistName };
      navigateToView('view-library', 'library', true);
      switchLibrarySubtab('artists', false);
      openLibraryArtistDetail(libArt);
    });
  }

  if (dom.btnRemoveArtistLibrary) {
    dom.btnRemoveArtistLibrary.addEventListener('click', () => {
      const t = getActiveActionTrack();
      const artistName = t ? String(t.artist || t.artistName || '').trim() : '';
      closeStationPickerModal();
      if (!artistName) return;
      const libArt = findMatchingLibraryArtist(artistName) || { name: artistName };
      promptRemoveArtistFromLibrary(libArt);
    });
  }

  if (dom.btnCloseStationModal) {
    dom.btnCloseStationModal.addEventListener('click', closeStationPickerModal);
  }

  if (dom.stationPickerModal) {
    dom.stationPickerModal.addEventListener('click', (e) => {
      if (e.target === dom.stationPickerModal) {
        closeStationPickerModal();
      }
    });
  }

  if (dom.btnStationByTrack) {
    dom.btnStationByTrack.addEventListener('click', () => {
      triggerHaptic('medium');
      const t = getActiveActionTrack();
      closeStationPickerModal();
      const trackName = t ? String(t.name || t.trackName || '').trim() : '';
      const artistName = t ? String(t.artist || t.artistName || '').trim() : '';
      if (!trackName) return;
      markWaitingForPlayback({ isStation: true, targetName: trackName });
      setUIBusy(true, `Запуск радио по треку «${trackName}»...`);
      send({
        action: 'play_station',
        params: {
          type: 'track',
          title: trackName,
          artist: artistName,
          name: `Станция «${trackName}»`
        }
      });
    });
  }

  if (dom.btnStationByArtist) {
    dom.btnStationByArtist.addEventListener('click', () => {
      triggerHaptic('medium');
      const t = getActiveActionTrack();
      closeStationPickerModal();
      const artistName = t ? String(t.artist || t.artistName || '').trim() : '';
      if (!artistName) return;
      markWaitingForPlayback({ isStation: true, targetName: artistName });
      setUIBusy(true, `Запуск радио по артисту «${artistName}»...`);
      send({
        action: 'play_station',
        params: {
          type: 'artist',
          artist: artistName,
          name: `Станция «${artistName}»`
        }
      });
    });
  }

  dom.qualityModal.addEventListener('click', (e) => {
    if (e.target === dom.qualityModal) {
      closeQualityModal();
    }
  });

  // --- Volume Control & Settings Listeners ---
  let lastVolumeSendTime = 0;
  let volumeSendTimeout = null;

  function sendThrottledVolume(val) {
    const isExtAmpMode = Boolean(state.lockVolume100 && state.ampVolumeControlEnabled);
    if (state.lockVolume100 && !isExtAmpMode) {
      return;
    }
    if (isExtAmpMode && !isExternalAmpVolumeInteractive()) {
      return;
    }
    const maxVol = isExtAmpMode ? Math.max(1, Math.min(100, Number(state.ampMaxVolume) || 80)) : 100;
    const vol = Math.max(0, Math.min(maxVol, Math.round(Number(val) || 0)));
    state.volume = vol;
    try { localStorage.setItem('amr_last_volume', String(vol)); } catch (_) {}
    if (vol >= 5) {
      state.previousVolume = vol;
    }
    if (vol > 0 && isExtAmpMode) {
      state.ampMuted = false;
      try { localStorage.setItem('amr_amp_muted', 'false'); } catch (_) {}
    }

    const pct = Math.max(0, Math.min(100, (vol / maxVol) * 100));
    const labelStr = `${vol}%`;

    if (dom.volumeTrackFill) dom.volumeTrackFill.style.width = `${pct}%`;
    if (dom.volumeThumb) dom.volumeThumb.style.left = `${pct}%`;
    if (dom.volumeLevelText) dom.volumeLevelText.textContent = labelStr;
    updateStandbyLoupePosition(vol, pct, vol === 0);
    if (dom.standbyVolumeText) dom.standbyVolumeText.textContent = labelStr;
    if (dom.standbyBtnVolumeMute) dom.standbyBtnVolumeMute.classList.toggle('muted', vol === 0);
    syncSignalPathAmpNode();
    updateVolumeIcon(Math.round(pct));
    triggerStandbyVolumePulse();

    const now = Date.now();
    const throttleMs = state.isDlnaActive ? 45 : 75;
    if (now - lastVolumeSendTime >= throttleMs) {
      lastVolumeSendTime = now;
      send({ action: 'set_volume', params: { volume: vol } });
    } else {
      if (volumeSendTimeout) clearTimeout(volumeSendTimeout);
      volumeSendTimeout = setTimeout(() => {
        lastVolumeSendTime = Date.now();
        send({ action: 'set_volume', params: { volume: vol } });
      }, throttleMs);
    }
  }

  function handleMuteToggleClick() {
    const isExtAmpMode = Boolean(state.lockVolume100 && state.ampVolumeControlEnabled);
    if (state.lockVolume100 && !isExtAmpMode) {
      return;
    }
    if (isExtAmpMode && !isExternalAmpVolumeInteractive()) {
      return;
    }
    triggerHaptic('toggle');
    triggerStandbyVolumePulse();
    if (isExtAmpMode) {
      state.ampMuted = !state.ampMuted;
      renderVolumeUI();
      send({ action: 'toggle_amp_mute', params: { muted: state.ampMuted } });
      return;
    }
    if (state.volume > 0) {
      state.previousVolume = state.volume;
      sendThrottledVolume(0);
    } else {
      const restore = state.previousVolume > 0 ? state.previousVolume : 50;
      sendThrottledVolume(restore);
    }
  }

  if (dom.volumeInput) {
    dom.volumeInput.addEventListener('input', (e) => {
      if (state.lockVolume100 && state.ampVolumeControlEnabled && !isExternalAmpVolumeInteractive()) {
        renderVolumeUI();
        return;
      }
      state.isDraggingVolume = true;
      if (dom.standbyVolumeInput) dom.standbyVolumeInput.value = e.target.value;
      sendThrottledVolume(e.target.value);
    });

    const finishVolScrub = (e) => {
      if (state.lockVolume100 && state.ampVolumeControlEnabled && !isExternalAmpVolumeInteractive()) {
        state.isDraggingVolume = false;
        renderVolumeUI();
        return;
      }
      state.isDraggingVolume = false;
      if (e && e.target && e.target.value !== undefined) {
        sendThrottledVolume(e.target.value);
      }
      renderVolumeUI();
      triggerHaptic('light');
    };

    dom.volumeInput.addEventListener('change', finishVolScrub);
    dom.volumeInput.addEventListener('pointerup', () => { state.isDraggingVolume = false; renderVolumeUI(); });
    dom.volumeInput.addEventListener('touchend', () => { state.isDraggingVolume = false; renderVolumeUI(); }, { passive: true });
    dom.volumeInput.addEventListener('pointercancel', () => { state.isDraggingVolume = false; renderVolumeUI(); });
    dom.volumeInput.addEventListener('touchcancel', () => { state.isDraggingVolume = false; renderVolumeUI(); }, { passive: true });
  }

  if (dom.standbyVolumeInput) {
    dom.standbyVolumeInput.addEventListener('pointerdown', () => {
      if (state.lockVolume100 && state.ampVolumeControlEnabled && !isExternalAmpVolumeInteractive()) return;
      state.isDraggingVolume = true;
      showStandbyVolumeLoupe(0);
    });
    dom.standbyVolumeInput.addEventListener('touchstart', () => {
      if (state.lockVolume100 && state.ampVolumeControlEnabled && !isExternalAmpVolumeInteractive()) return;
      state.isDraggingVolume = true;
      showStandbyVolumeLoupe(0);
    }, { passive: true });

    dom.standbyVolumeInput.addEventListener('input', (e) => {
      if (state.lockVolume100 && state.ampVolumeControlEnabled && !isExternalAmpVolumeInteractive()) {
        renderVolumeUI();
        return;
      }
      state.isDraggingVolume = true;
      showStandbyVolumeLoupe(0);
      if (dom.volumeInput) dom.volumeInput.value = e.target.value;
      sendThrottledVolume(e.target.value);
    });

    const finishStandbyVolScrub = (e) => {
      if (state.lockVolume100 && state.ampVolumeControlEnabled && !isExternalAmpVolumeInteractive()) {
        state.isDraggingVolume = false;
        renderVolumeUI();
        return;
      }
      state.isDraggingVolume = false;
      if (e && e.target && e.target.value !== undefined) {
        sendThrottledVolume(e.target.value);
      }
      renderVolumeUI();
      showStandbyVolumeLoupe(750);
      triggerHaptic('light');
    };

    dom.standbyVolumeInput.addEventListener('change', finishStandbyVolScrub);
    dom.standbyVolumeInput.addEventListener('pointerup', () => {
      state.isDraggingVolume = false;
      renderVolumeUI();
      showStandbyVolumeLoupe(750);
    });
    dom.standbyVolumeInput.addEventListener('touchend', () => {
      state.isDraggingVolume = false;
      renderVolumeUI();
      showStandbyVolumeLoupe(750);
    }, { passive: true });
    dom.standbyVolumeInput.addEventListener('pointercancel', () => {
      state.isDraggingVolume = false;
      renderVolumeUI();
      showStandbyVolumeLoupe(750);
    });
    dom.standbyVolumeInput.addEventListener('touchcancel', () => {
      state.isDraggingVolume = false;
      renderVolumeUI();
      showStandbyVolumeLoupe(750);
    }, { passive: true });
  }

  if (dom.btnVolumeMute) {
    dom.btnVolumeMute.addEventListener('click', handleMuteToggleClick);
  }
  if (dom.standbyBtnVolumeMute) {
    dom.standbyBtnVolumeMute.addEventListener('click', handleMuteToggleClick);
  }

  function stepVolumeOptimistic(delta, fromStandby = false) {
    const isExtAmpMode = Boolean(state.lockVolume100 && state.ampVolumeControlEnabled);
    if (state.lockVolume100 && !isExtAmpMode) {
      return;
    }
    if (isExtAmpMode && !isExternalAmpVolumeInteractive()) {
      return;
    }
    triggerHaptic('light');
    const maxVol = isExtAmpMode ? Math.max(1, Math.min(100, Number(state.ampMaxVolume) || 80)) : 100;
    const curVol = Math.max(0, Math.min(maxVol, Math.round(Number(state.volume) || 0)));
    const nextVol = Math.max(0, Math.min(maxVol, curVol + delta));
    state.volume = nextVol;
    try { localStorage.setItem('amr_last_volume', String(nextVol)); } catch (_) {}
    if (nextVol >= 5) {
      state.previousVolume = nextVol;
    }
    if (nextVol > 0 && isExtAmpMode) {
      state.ampMuted = false;
      try { localStorage.setItem('amr_amp_muted', 'false'); } catch (_) {}
    }
    if (dom.volumeInput) dom.volumeInput.value = String(nextVol);
    if (dom.standbyVolumeInput) dom.standbyVolumeInput.value = String(nextVol);
    renderVolumeUI();
    triggerStandbyVolumePulse();
    if (fromStandby) {
      showStandbyVolumeLoupe(900);
    }
    send({ action: 'step_volume', params: { delta } });
  }

  function toggleAmpPowerOptimistic() {
    const isExtAmpMode = Boolean(state.lockVolume100 && state.ampVolumeControlEnabled);
    if (!isExtAmpMode) return;
    triggerHaptic('toggle');
    const nextOn = state.ampPoweredOn === false;
    state.ampPoweredOn = nextOn;
    state.pendingAmpPowerUntil = Date.now() + 2500;
    if (!nextOn) {
      state.ampWarmingUp = false;
      state.ampWarmupRemainingSec = 0;
    }
    renderVolumeUI();
    syncTrackLoadingIndicatorUI();
    triggerStandbyVolumePulse();
    const brand = state.ampBrandName || (IS_EN ? 'Amplifier' : 'Усилитель');
    showToast(
      nextOn
        ? (IS_EN ? `⚡ Powering on ${brand}…` : `⚡ Включение усилителя ${brand}…`)
        : (IS_EN ? `⏻ ${brand} switched to Standby` : `⏻ Усилитель ${brand} переведён в Standby`),
      2200
    );
    send({ action: 'set_amp_power', params: { on: nextOn } });
  }

  if (dom.btnVolStepDown) {
    dom.btnVolStepDown.addEventListener('click', () => stepVolumeOptimistic(-1, false));
  }
  if (dom.btnVolStepUp) {
    dom.btnVolStepUp.addEventListener('click', () => stepVolumeOptimistic(1, false));
  }
  if (dom.standbyBtnVolDown) {
    dom.standbyBtnVolDown.addEventListener('click', () => stepVolumeOptimistic(-1, true));
  }
  if (dom.standbyBtnVolUp) {
    dom.standbyBtnVolUp.addEventListener('click', () => stepVolumeOptimistic(1, true));
  }
  if (dom.btnAmpPower) {
    dom.btnAmpPower.addEventListener('click', toggleAmpPowerOptimistic);
  }
  if (dom.standbyBtnAmpPower) {
    dom.standbyBtnAmpPower.addEventListener('click', toggleAmpPowerOptimistic);
  }
  if (dom.btnSignalAmpPower) {
    dom.btnSignalAmpPower.addEventListener('click', toggleAmpPowerOptimistic);
  }

  function triggerManualAmpReconnect() {
    triggerHaptic('medium');
    state.ampManualReconnectPendingUntil = Date.now() + 1800;
    if (typeof syncSignalPathAmpNode === 'function') {
      syncSignalPathAmpNode();
    }
    if (typeof syncAmpOfflineBannerUI === 'function') {
      syncAmpOfflineBannerUI();
    }
    send({ action: 'reconnect_amp' });
    setTimeout(() => {
      if (state.ampManualReconnectPendingUntil && Date.now() >= state.ampManualReconnectPendingUntil) {
        state.ampManualReconnectPendingUntil = 0;
        if (typeof syncSignalPathAmpNode === 'function') {
          syncSignalPathAmpNode();
        }
        if (typeof syncAmpOfflineBannerUI === 'function') {
          syncAmpOfflineBannerUI();
        }
      }
    }, 1850);
  }

  if (dom.btnHomeAmpReconnect) {
    dom.btnHomeAmpReconnect.addEventListener('click', triggerManualAmpReconnect);
  }
  if (dom.btnPlayerAmpReconnect) {
    dom.btnPlayerAmpReconnect.addEventListener('click', triggerManualAmpReconnect);
  }
  if (dom.btnSignalAmpReconnect) {
    dom.btnSignalAmpReconnect.addEventListener('click', triggerManualAmpReconnect);
  }

