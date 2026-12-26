  // =========================================================================
  // APPLE DIGITAL BOOKLET VIEWER (OFFICIAL APPLE PDF READER)
  // - Desktop / Tablet Landscape: Replaces right column (.inline-right-pane)
  // - StandBy TV & Mobile Portrait: Fullscreen (.fullscreen-mode)
  // - Pages rendered sequentially on the full width of the area
  // =========================================================================

  const bookletState = {
    isOpen: false,
    info: null,
    targetAlbum: '',
    targetArtist: '',
    targetAlbumId: '',
    lastCheckedTrackKey: '',
    returnContext: null
  };

  function syncSearchBookletReturnUI() {
    const btn = dom.btnBackSearchBooklet || document.getElementById('btn-back-search-booklet');
    if (!btn) return;
    const show = Boolean(state.searchReturnToBooklet && bookletState.returnContext);
    btn.classList.toggle('hidden', !show);
    const span = btn.querySelector('span');
    if (span) {
      span.textContent = translateTextToEn('Буклет');
    }
  }

  function clearBookletReturnContext() {
    bookletState.returnContext = null;
    state.searchReturnToBooklet = false;
    syncSearchBookletReturnUI();
  }

  const bookletAvailabilityCache = new Map();

  function openRawBookletPdf(rawPdfUrl) {
    if (!rawPdfUrl || typeof rawPdfUrl !== 'string') return;
    const trimmed = rawPdfUrl.trim();
    if (!trimmed.startsWith('/api/') && !trimmed.startsWith('https://')) return;
    window.open(trimmed, '_blank', 'noopener,noreferrer');
  }

  function makeBookletCacheKey(album, artist) {
    return `${(artist || '').trim().toLowerCase()}|${(album || '').trim().toLowerCase()}`;
  }

  function syncBookletViewerLayoutMode() {
    const modal = document.getElementById('booklet-viewer-modal');
    if (!modal) return;

    const isTvOrMobileLandscape = isStandbyOrLandscapeVisible();
    const isDesktopTwoCol = isDesktopLayout() && !isTvOrMobileLandscape;

    if (isDesktopTwoCol) {
      modal.classList.add('inline-right-pane');
      modal.classList.remove('fullscreen-mode');
      const rightPane = document.querySelector('.content-panel-wrapper');
      if (rightPane) {
        const rect = rightPane.getBoundingClientRect();
        if (rect.width > 100 && rect.left > 0) {
          modal.style.left = `${Math.round(rect.left)}px`;
        } else {
          modal.style.left = '';
        }
      }
    } else {
      modal.classList.add('fullscreen-mode');
      modal.classList.remove('inline-right-pane');
      modal.style.left = '';
    }

    const btnOpenNowPlaying = document.getElementById('btn-open-booklet');
    if (btnOpenNowPlaying) {
      btnOpenNowPlaying.classList.toggle('active', bookletState.isOpen);
    }
  }

  async function fetchBookletInfoCached({ album, artist, albumId = '', trackName = '', refresh = false }) {
    const cleanAlbum = (album || '').trim();
    const cleanArtist = (artist || '').trim();
    if (!cleanAlbum) return null;

    const cacheKey = makeBookletCacheKey(cleanAlbum, cleanArtist);
    if (!refresh && bookletAvailabilityCache.has(cacheKey)) {
      return bookletAvailabilityCache.get(cacheKey);
    }

    const qs = new URLSearchParams({
      album: cleanAlbum,
      artist: cleanArtist,
      album_id: albumId || '',
      track: trackName || '',
      refresh: refresh ? '1' : '0',
      device_id: state.deviceId || ''
    });
    const resp = await fetch(`/api/booklet/info?${qs.toString()}`, {
      cache: 'no-store',
      headers: buildDeviceAuthHeaders()
    });
    if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
    const info = await resp.json();
    setBoundedMapValue(bookletAvailabilityCache, cacheKey, info, 200);
    return info;
  }

  async function syncCurrentTrackBookletAvailability() {
    const btnOpenNowPlaying = document.getElementById('btn-open-booklet');
    const btnOpenStandby = document.getElementById('standby-btn-booklet');
    const moreDot = dom.moreBookletDot || document.getElementById('more-booklet-dot');
    const bookletSub = document.getElementById('station-opt-booklet-sub');
    const t = state.track;
    const album = t && t.album ? t.album.trim() : '';
    const artist = t && t.artist ? t.artist.trim() : '';

    if (!album) {
      bookletState.lastCheckedTrackKey = '';
      if (btnOpenNowPlaying) btnOpenNowPlaying.classList.add('hidden');
      if (btnOpenStandby) btnOpenStandby.classList.add('hidden');
      if (moreDot) moreDot.classList.add('hidden');
      if (bookletState.isOpen && !bookletState.targetAlbumId) {
        closeBookletViewer();
      }
      return;
    }

    const key = makeBookletCacheKey(album, artist);
    if (key === bookletState.lastCheckedTrackKey && bookletAvailabilityCache.has(key)) {
      const cached = bookletAvailabilityCache.get(key);
      const isAvail = Boolean(cached && cached.available && cached.page_count > 0);
      if (btnOpenNowPlaying) btnOpenNowPlaying.classList.toggle('hidden', !isAvail);
      if (btnOpenStandby) btnOpenStandby.classList.toggle('hidden', !isAvail);
      if (moreDot) moreDot.classList.toggle('hidden', !isAvail);
      if (bookletSub && isAvail) {
        bookletSub.textContent = `${album} • ${cached.page_count} стр.`;
      }
      if (bookletState.isOpen && !bookletState.targetAlbumId && bookletState.targetAlbum !== album) {
        if (isAvail) {
          bookletState.targetAlbum = album;
          bookletState.targetArtist = artist;
          fetchAndRenderBooklet({ album, artist, trackName: (t && t.name) || '' });
        } else {
          closeBookletViewer();
        }
      }
      return;
    }

    bookletState.lastCheckedTrackKey = key;
    if (btnOpenNowPlaying) btnOpenNowPlaying.classList.add('hidden');
    if (btnOpenStandby) btnOpenStandby.classList.add('hidden');
    if (moreDot) moreDot.classList.add('hidden');

    try {
      const info = await fetchBookletInfoCached({
        album,
        artist,
        trackName: (t && t.name) || ''
      });
      if (bookletState.lastCheckedTrackKey !== key) return;
      const isAvail = Boolean(info && info.available && info.page_count > 0);
      if (btnOpenNowPlaying) btnOpenNowPlaying.classList.toggle('hidden', !isAvail);
      if (btnOpenStandby) btnOpenStandby.classList.toggle('hidden', !isAvail);
      if (moreDot) moreDot.classList.toggle('hidden', !isAvail);
      if (bookletSub && isAvail) {
        bookletSub.textContent = `${album} • ${info.page_count} стр.`;
      }
      if (bookletState.isOpen && !bookletState.targetAlbumId && bookletState.targetAlbum !== album) {
        if (isAvail) {
          bookletState.targetAlbum = album;
          bookletState.targetArtist = artist;
          fetchAndRenderBooklet({ album, artist, trackName: (t && t.name) || '' });
        } else {
          closeBookletViewer();
        }
      }
    } catch (err) {
      if (btnOpenNowPlaying) btnOpenNowPlaying.classList.add('hidden');
      if (btnOpenStandby) btnOpenStandby.classList.add('hidden');
      if (moreDot) moreDot.classList.add('hidden');
      if (bookletState.isOpen && !bookletState.targetAlbumId && bookletState.targetAlbum !== album) {
        closeBookletViewer();
      }
    }
  }

  async function syncDetailAlbumBookletAvailability(alb) {
    const btnDetailBooklet = document.getElementById('btn-detail-booklet');
    if (!btnDetailBooklet || !alb) return;
    btnDetailBooklet.classList.add('hidden');

    const album = (alb.name || alb.title || '').trim();
    const artist = (alb.artist || alb.sub || alb.subtitle || '').trim();
    const albumId = alb.id || '';
    if (!album) return;

    try {
      const info = await fetchBookletInfoCached({ album, artist, albumId });
      const curDet = state.currentPlaylistDetail;
      if (!curDet || !curDet.isAlbum || (curDet.name || curDet.title || '').trim() !== album) return;
      const isAvail = Boolean(info && info.available && info.page_count > 0);
      btnDetailBooklet.classList.toggle('hidden', !isAvail);
    } catch (err) {
      btnDetailBooklet.classList.add('hidden');
    }
  }

  async function openBookletViewer(customTarget = null) {
    triggerHaptic('light');
    const modal = document.getElementById('booklet-viewer-modal');
    if (!modal) return;

    const isReturningFromCredit = Boolean(customTarget && customTarget.isReturningFromCredit);
    if (!isReturningFromCredit) {
      clearBookletReturnContext();
    }

    const album = (customTarget && customTarget.album)
      || (state.track && state.track.album)
      || '';
    const artist = (customTarget && customTarget.artist)
      || (state.track && state.track.artist)
      || '';
    const albumId = (customTarget && customTarget.albumId) || '';
    const trackName = (state.track && state.track.name) || '';
    const restoreScrollTop = (customTarget && Number(customTarget.restoreScrollTop) > 0)
      ? Number(customTarget.restoreScrollTop)
      : 0;
    const preloadedInfo = (customTarget && customTarget.preloadedInfo && customTarget.preloadedInfo.available)
      ? customTarget.preloadedInfo
      : null;

    if (!album) {
      showToast('У текущего трека нет буклета Apple Music');
      return;
    }

    // If clicking the Now Playing booklet button while it's already open for this album, toggle close
    if (!customTarget && bookletState.isOpen && bookletState.targetAlbum === album) {
      closeBookletViewer();
      return;
    }

    bookletState.isOpen = true;
    bookletState.targetAlbum = album;
    bookletState.targetArtist = artist;
    bookletState.targetAlbumId = albumId;

    const btnOpenNowPlaying = document.getElementById('btn-open-booklet');
    const btnOpenStandby = document.getElementById('standby-btn-booklet');
    if (!customTarget || (!albumId && state.track && state.track.album === album)) {
      if (btnOpenNowPlaying) btnOpenNowPlaying.classList.add('active');
      if (btnOpenStandby) btnOpenStandby.classList.add('active');
    }

    syncBookletViewerLayoutMode();
    modal.classList.remove('hidden');
    modal.setAttribute('aria-hidden', 'false');

    const loadingEl = document.getElementById('booklet-loading');
    const listEl = document.getElementById('booklet-pages-list');
    const viewport = document.getElementById('booklet-viewport');

    if (preloadedInfo) {
      if (loadingEl) loadingEl.classList.add('hidden');
      applyBookletInfo(preloadedInfo);
      if (viewport) {
        viewport.scrollTop = restoreScrollTop;
        requestAnimationFrame(() => {
          viewport.scrollTop = restoreScrollTop;
        });
      }
      return;
    }

    if (loadingEl) loadingEl.classList.remove('hidden');
    if (listEl) listEl.innerHTML = '';
    if (viewport) viewport.scrollTop = 0;

    await fetchAndRenderBooklet({ album, artist, albumId, trackName, refresh: false });
    if (viewport && restoreScrollTop > 0) {
      viewport.scrollTop = restoreScrollTop;
      requestAnimationFrame(() => {
        viewport.scrollTop = restoreScrollTop;
      });
    }
  }

  function closeBookletViewer() {
    const modal = document.getElementById('booklet-viewer-modal');
    if (!modal) return;
    blurFocusedInContainer(modal);
    bookletState.isOpen = false;
    modal.classList.add('hidden');
    modal.setAttribute('aria-hidden', 'true');
    const btnOpenNowPlaying = document.getElementById('btn-open-booklet');
    if (btnOpenNowPlaying) {
      btnOpenNowPlaying.classList.remove('active');
    }
    const btnOpenStandby = document.getElementById('standby-btn-booklet');
    if (btnOpenStandby) {
      btnOpenStandby.classList.remove('active');
    }
  }

  async function fetchAndRenderBooklet({ album, artist, albumId = '', trackName = '', refresh = false }) {
    const loadingEl = document.getElementById('booklet-loading');
    try {
      const info = await fetchBookletInfoCached({ album, artist, albumId, trackName, refresh });
      if (!info || !info.available || !info.pages || info.pages.length === 0) {
        closeBookletViewer();
        showToast('Для этого альбома нет официального буклета в Apple Music');
        return;
      }
      applyBookletInfo(info);
    } catch (err) {
      console.warn('Booklet load error:', err);
      closeBookletViewer();
      showToast('Не удалось загрузить цифровой буклет Apple Music');
    } finally {
      if (loadingEl) loadingEl.classList.add('hidden');
    }
  }

  function appendDeviceIdToUrl(url) {
    if (!url || typeof url !== 'string') return url || '';
    const trimmed = url.trim();
    if (!trimmed.startsWith('/api/') || /[?&]device_id=/.test(trimmed)) return trimmed;
    const hashIdx = trimmed.indexOf('#');
    const base = hashIdx >= 0 ? trimmed.slice(0, hashIdx) : trimmed;
    const hash = hashIdx >= 0 ? trimmed.slice(hashIdx) : '';
    const sep = base.includes('?') ? '&' : '?';
    return `${base}${sep}device_id=${encodeURIComponent(state.deviceId || '')}${hash}`;
  }

  function applyBookletInfo(info) {
    if (!info || !info.available || !info.pages || info.pages.length === 0) return;
    bookletState.info = {
      ...info,
      pdf_url: info.pdf_url ? appendDeviceIdToUrl(info.pdf_url) : info.pdf_url
    };
    renderBookletSequentialPages();
  }

  function parseBookletCreditEntry(rawEntry) {
    const cleaned = String(rawEntry || '').replace(/\s+/g, ' ').trim();
    if (!cleaned) return null;
    const parenMatch = cleaned.match(/^(.+?)\s*\(([^()]+)\)\s*$/);
    if (parenMatch && parenMatch[1].trim()) {
      return {
        name: parenMatch[1].trim(),
        role: parenMatch[2].trim()
      };
    }
    const sepMatch = cleaned.match(/^([^—–:]+?)\s*(?:—|–|:)\s*(.+)$/);
    if (sepMatch && sepMatch[1].trim() && sepMatch[2].trim()) {
      return {
        name: sepMatch[1].trim(),
        role: sepMatch[2].trim()
      };
    }
    return { name: cleaned, role: '' };
  }

  function splitBookletComposers(composerStr) {
    const raw = String(composerStr || '').trim();
    if (!raw) return [];
    return raw
      .split(/\s*(?:,|;|\/|&|\band\b|\bи\b)\s*/i)
      .map(part => parseBookletCreditEntry(part))
      .filter(Boolean);
  }

  function cleanLabelOrStudioQuery(rawStr) {
    let s = String(rawStr || '')
      .replace(/^[℗©\s0-9-]+/, '')
      .replace(/\b(under exclusive license.*|all rights reserved.*|a division of.*|inc\.?|llc\.?|ltd\.?|corp\.?)\b/gi, '')
      .replace(/\s+/g, ' ')
      .replace(/^[,.\-–—\s]+|[,.\-–—\s]+$/g, '')
      .trim();
    return s || String(rawStr || '').trim();
  }

  function renderBookletCreditChipHtml(name, role = '', kind = 'person') {
    const cleanName = String(name || '').trim();
    if (!cleanName || cleanName === '—') return '';
    const cleanRole = String(role || '').trim();
    const kindClass = (kind === 'studio' || kind === 'label' || kind === 'sample') ? ` is-${kind}` : '';
    const tipText = translateTextToEn('Нажмите на участника, студию или лейбл для перехода к работам');
    return `<button type="button" class="booklet-credit-chip${kindClass}" data-credit-query="${escapeHtml(cleanName)}" data-credit-kind="${escapeHtml(kind)}" title="${escapeHtml(`${cleanName} — ${tipText}`)}">` +
      `<span class="booklet-credit-chip-name">${escapeHtml(cleanName)}</span>` +
      (cleanRole ? `<span class="booklet-credit-chip-role">(${escapeHtml(cleanRole)})</span>` : '') +
      `</button>`;
  }

  function resolveUnderlyingOriginBeforeBookletLeave() {
    if (dom.playlistDetailPane && !dom.playlistDetailPane.classList.contains('hidden') && state.currentPlaylistDetail) {
      return 'playlist-detail';
    }
    if (dom.libraryArtistDetailPane && !dom.libraryArtistDetailPane.classList.contains('hidden') && state.currentLibraryArtistDetail) {
      return 'artist-detail';
    }
    return (typeof resolveCurrentBrowseOrigin === 'function') ? resolveCurrentBrowseOrigin() : 'library';
  }

  function restoreUnderlyingViewBeforeBookletReopen(origin, savedArtistSnapshot = null, savedPlaylistSnapshot = null) {
    if (dom.libraryArtistDetailPane) dom.libraryArtistDetailPane.classList.add('hidden');
    if (origin === 'playlist-detail' && dom.playlistDetailPane) {
      if (savedPlaylistSnapshot && savedPlaylistSnapshot.detail) {
        const curDet = state.currentPlaylistDetail;
        const curKey = `${(curDet && curDet.id) || ''}|${(curDet && (curDet.name || curDet.title)) || ''}`;
        const snapDet = savedPlaylistSnapshot.detail;
        const snapKey = `${snapDet.id || ''}|${snapDet.name || snapDet.title || ''}`;
        if (!curDet || curKey !== snapKey) {
          if (snapDet.isAlbum) {
            openAlbumDetail(snapDet, savedPlaylistSnapshot.returnOrigin || 'library', {
              source: savedPlaylistSnapshot.albumSource || 'catalog'
            });
          } else {
            openPlaylistDetail(snapDet, savedPlaylistSnapshot.returnOrigin || 'playlists');
          }
          return;
        }
        state.detailReturnOrigin = savedPlaylistSnapshot.returnOrigin || 'library';
        syncDetailBackLabel(state.detailReturnOrigin);
      }
      if (state.currentPlaylistDetail) {
        navigateToView('view-library', 'library', true);
        if (dom.playlistsBrowsePane) dom.playlistsBrowsePane.classList.add('hidden');
        dom.playlistDetailPane.classList.remove('hidden');
        syncNavHighlightForDetailOrigin(state.detailReturnOrigin || 'library');
        return;
      }
    }
    if (origin === 'artist-detail' && savedArtistSnapshot && dom.libraryArtistDetailPane) {
      state.currentLibraryArtistDetail = savedArtistSnapshot.detail;
      state.artistDetailReturnOrigin = savedArtistSnapshot.returnOrigin || 'library-artists';
      state.currentArtistSource = savedArtistSnapshot.source || 'catalog';
      updateLibraryArtistDetail(savedArtistSnapshot.detail);
      navigateToView('view-library', 'library', true);
      syncArtistDetailBackLabel(state.artistDetailReturnOrigin);
      if (dom.playlistsBrowsePane) dom.playlistsBrowsePane.classList.add('hidden');
      if (dom.playlistDetailPane) dom.playlistDetailPane.classList.add('hidden');
      dom.libraryArtistDetailPane.classList.remove('hidden');
      return;
    }
    if (origin === 'playlists') {
      showLibraryBrowsePane();
      navigateToView('view-playlists', 'playlists', true);
    } else if (origin === 'queue') {
      showLibraryBrowsePane();
      navigateToView('view-queue', 'queue', true);
    } else if (origin === 'search') {
      showLibraryBrowsePane();
      navigateToView('view-search', 'search', true);
    } else if (origin === 'player') {
      showLibraryBrowsePane();
      if (!isDesktopLayout()) {
        switchMobileView('view-now-playing', true);
      } else {
        syncNavHighlightForDetailOrigin('library');
      }
    } else if (origin === 'home-grid') {
      showLibraryBrowsePane();
      navigateToView('view-home', 'home', true);
      if (dom.viewHome) dom.viewHome.classList.remove('active');
      if (dom.sectionGridView) {
        dom.sectionGridView.classList.remove('hidden');
        dom.sectionGridView.classList.add('active');
      }
    } else if (origin === 'home') {
      showLibraryBrowsePane();
      navigateToView('view-home', 'home', true);
    } else if (origin === 'library-recent') {
      showLibraryBrowsePane();
      navigateToView('view-library', 'library', true);
      switchLibrarySubtab('recent', false);
      syncNavHighlightForDetailOrigin('library-recent');
    } else if (origin === 'library-albums') {
      showLibraryBrowsePane();
      navigateToView('view-library', 'library', true);
      switchLibrarySubtab('albums', false);
      syncNavHighlightForDetailOrigin('library-albums');
    } else if (origin === 'library-songs') {
      showLibraryBrowsePane();
      navigateToView('view-library', 'library', true);
      switchLibrarySubtab('songs', false);
      syncNavHighlightForDetailOrigin('library-songs');
    } else {
      showLibraryBrowsePane();
      navigateToView('view-library', 'library', true);
      switchLibrarySubtab('artists', false);
      syncNavHighlightForDetailOrigin('library-artists');
    }
  }

  function returnToSavedBookletViewer() {
    const ctx = bookletState.returnContext;
    clearBookletReturnContext();
    if (!ctx || !ctx.album) return;
    triggerHaptic('light');
    restoreUnderlyingViewBeforeBookletReopen(
      ctx.underlyingOrigin || 'library',
      ctx.savedArtistSnapshot || null,
      ctx.savedPlaylistSnapshot || null
    );
    if (ctx.wasStandbyManual) {
      document.body.classList.add('standby-manual-mode');
      state.standbyManual = true;
    }
    openBookletViewer({
      album: ctx.album,
      artist: ctx.artist,
      albumId: ctx.albumId,
      preloadedInfo: ctx.info || null,
      restoreScrollTop: ctx.scrollTop || 0,
      isReturningFromCredit: true
    });
  }

  if (dom.btnBackSearchBooklet) {
    dom.btnBackSearchBooklet.addEventListener('click', () => {
      returnToSavedBookletViewer();
    });
  }

  function navigateFromBookletCredit(targetQuery, kind = 'person') {
    const rawQ = String(targetQuery || '').trim();
    if (!rawQ || rawQ === '—') return;
    triggerHaptic('light');

    const viewport = document.getElementById('booklet-viewport');
    const underlyingOrigin = resolveUnderlyingOriginBeforeBookletLeave();
    const savedArtistSnapshot = (underlyingOrigin === 'artist-detail' && state.currentLibraryArtistDetail)
      ? {
        detail: { ...state.currentLibraryArtistDetail },
        returnOrigin: state.artistDetailReturnOrigin,
        source: state.currentArtistSource
      }
      : null;
    const savedPlaylistSnapshot = (underlyingOrigin === 'playlist-detail' && state.currentPlaylistDetail)
      ? {
        detail: { ...state.currentPlaylistDetail },
        returnOrigin: state.detailReturnOrigin || 'library',
        albumSource: state.currentAlbumSource || 'catalog'
      }
      : null;
    bookletState.returnContext = {
      album: bookletState.targetAlbum || (bookletState.info && bookletState.info.album) || (state.track && state.track.album) || '',
      artist: bookletState.targetArtist || (bookletState.info && bookletState.info.artist) || (state.track && state.track.artist) || '',
      albumId: bookletState.targetAlbumId || (bookletState.info && bookletState.info.album_id) || '',
      info: bookletState.info || null,
      scrollTop: viewport ? viewport.scrollTop : 0,
      underlyingOrigin,
      savedArtistSnapshot,
      savedPlaylistSnapshot,
      wasStandbyManual: Boolean(document.body.classList.contains('standby-manual-mode'))
    };

    closeBookletViewer();
    if (document.body.classList.contains('standby-manual-mode') && typeof exitManualStandbyMode === 'function') {
      exitManualStandbyMode();
    } else if (document.body.classList.contains('standby-manual-mode')) {
      document.body.classList.remove('standby-manual-mode');
      state.standbyManual = false;
    }

    if (kind === 'studio' || kind === 'label' || kind === 'sample') {
      const searchQ = (kind === 'label') ? cleanLabelOrStudioQuery(rawQ) : rawQ;
      if (typeof navigateToCatalogSearchQuery === 'function') {
        navigateToCatalogSearchQuery(searchQ, { fromBooklet: true });
      }
      return;
    }

    const lower = rawQ.toLowerCase();
    if (lower === 'various artists' || lower === 'разные артисты' || lower === 'разные исполнители' || lower === 'apple music') {
      if (typeof navigateToCatalogSearchQuery === 'function') {
        navigateToCatalogSearchQuery(rawQ, { fromBooklet: true });
      }
      return;
    }

    openArtistDetail(
      { name: rawQ, artist: rawQ },
      'booklet',
      { source: 'catalog', fallbackToSearchOnEmpty: true }
    );
  }

  function buildBookletCreditsMatrixElement(info, ed) {
    if (!ed || typeof ed !== 'object') return null;
    const tracks = Array.isArray(ed.tracks) ? ed.tracks : [];
    const recordLabel = String(ed.record_label || (info && info.record_label) || '').trim();

    const addGroupedCredit = (map, entry, kind = 'person') => {
      if (!entry || !entry.name) return;
      const cleanName = entry.name.trim();
      if (!cleanName || cleanName === '—') return;
      const key = cleanName.toLowerCase();
      if (!map.has(key)) {
        map.set(key, { name: cleanName, roles: new Set(), kind });
      }
      const bucket = map.get(key);
      if (entry.role) {
        entry.role.split(/\s*[,;/]\s*/).map(r => r.trim()).filter(Boolean).forEach((r) => {
          if (bucket.roles.size < 3) bucket.roles.add(r);
        });
      }
    };

    const prodMap = new Map();
    const writerMap = new Map();
    const musicianMap = new Map();
    const studioLabelMap = new Map();

    tracks.forEach((t) => {
      if (t.composer) {
        splitBookletComposers(t.composer).forEach(c => addGroupedCredit(writerMap, c, 'person'));
      }
      if (Array.isArray(t.producers)) {
        t.producers.forEach(p => addGroupedCredit(prodMap, parseBookletCreditEntry(p), 'person'));
      }
      if (Array.isArray(t.vocals)) {
        t.vocals.forEach(v => addGroupedCredit(musicianMap, parseBookletCreditEntry(v), 'person'));
      }
      if (Array.isArray(t.instruments)) {
        t.instruments.forEach(inst => addGroupedCredit(musicianMap, parseBookletCreditEntry(inst), 'person'));
      }
      if (Array.isArray(t.studios)) {
        t.studios.forEach((st) => {
          const parsed = parseBookletCreditEntry(st);
          if (parsed) addGroupedCredit(studioLabelMap, parsed, 'studio');
        });
      }
    });

    if (recordLabel) {
      const cleanLbl = cleanLabelOrStudioQuery(recordLabel);
      if (cleanLbl) {
        addGroupedCredit(studioLabelMap, { name: cleanLbl, role: IS_EN ? 'Label' : 'Лейбл' }, 'label');
      }
    }

    const groups = [
      { label: translateTextToEn('ПРОДЮСИРОВАНИЕ, ЗАПИСЬ И МАСТЕРИНГ'), map: prodMap },
      { label: translateTextToEn('АВТОРЫ И КОМПОЗИТОРЫ'), map: writerMap },
      { label: translateTextToEn('МУЗЫКАНТЫ И ВОКАЛ'), map: musicianMap },
      { label: translateTextToEn('СТУДИИ И ЛЕЙБЛ'), map: studioLabelMap }
    ].filter(g => g.map.size > 0);

    if (groups.length === 0) return null;

    const card = document.createElement('div');
    card.className = 'booklet-credits-matrix-card';
    const groupsHtml = groups.map((g) => {
      const chips = Array.from(g.map.values())
        .slice(0, 36)
        .map(item => renderBookletCreditChipHtml(item.name, Array.from(item.roles).join(', '), item.kind))
        .filter(Boolean)
        .join('');
      return `
        <div class="booklet-credits-group">
          <div class="booklet-credits-group-label">${escapeHtml(g.label)}</div>
          <div class="booklet-credit-chips-wrap">${chips}</div>
        </div>
      `;
    }).join('');

    card.innerHTML = `
      <div class="booklet-credits-matrix-header">
        <span class="booklet-credits-matrix-kicker">${escapeHtml(translateTextToEn('УЧАСТНИКИ ЗАПИСИ И СТУДИЙНАЯ КОМАНДА'))}</span>
        <span class="booklet-credits-matrix-hint">${escapeHtml(translateTextToEn('Нажмите на участника, студию или лейбл для перехода к работам'))}</span>
      </div>
      <div class="booklet-credits-matrix-grid">${groupsHtml}</div>
    `;
    return card;
  }

  function bindBookletInteractiveElements(container, info) {
    if (!container || container.dataset.boundBookletCredits === '1') return;
    container.dataset.boundBookletCredits = '1';
    container.addEventListener('click', (e) => {
      const chipBtn = e.target.closest('[data-credit-query]');
      if (chipBtn) {
        e.preventDefault();
        e.stopPropagation();
        const q = chipBtn.getAttribute('data-credit-query') || '';
        const kind = chipBtn.getAttribute('data-credit-kind') || 'person';
        navigateFromBookletCredit(q, kind);
        return;
      }

      const trackBtn = e.target.closest('[data-booklet-track-index]');
      if (trackBtn) {
        e.preventDefault();
        e.stopPropagation();
        const curInfo = bookletState.info || info || {};
        const trackIdx = Math.max(1, Number(trackBtn.getAttribute('data-booklet-track-index')) || 1);
        const trackTitle = trackBtn.getAttribute('data-booklet-track-title') || '';
        const albumName = curInfo.album || bookletState.targetAlbum || '';
        const artistName = curInfo.artist || bookletState.targetArtist || '';
        const albumId = curInfo.album_id || bookletState.targetAlbumId || '';
        if (!albumName) return;
        triggerHaptic('medium');
        if (!isDesktopLayout() || isStandbyOrLandscapeVisible()) {
          closeBookletViewer();
        }
        optimisticPlay();
        markWaitingForPlayback({ targetName: trackTitle || albumName, expectedTrackName: trackTitle });
        setUIBusy(true, 'Запуск трека...');
        send({
          action: 'play_album',
          params: {
            id: albumId,
            name: albumName,
            artist: artistName,
            track_index: trackIdx,
            shuffle: false
          }
        });
      }
    });
  }

  function renderBookletSequentialPages() {
    const listEl = document.getElementById('booklet-pages-list');
    const info = bookletState.info;
    if (!listEl || !info || !info.pages) return;

    listEl.innerHTML = '';
    bindBookletInteractiveElements(listEl, info);

    // When structured editorial data is present (non-scanned PDF), render native responsive HTML
    // using the system / PWA font stack & rem sizes so mobile text is crisp and comfortable to read.
    if (info.editorial && !info.is_original_pdf) {
      renderNativeEditorialBookletDOM(listEl, info, info.editorial);
      return;
    }

    info.pages.forEach((p, idx) => {
      const card = document.createElement('div');
      card.className = 'booklet-seq-page-card';

      const img = document.createElement('img');
      img.className = 'booklet-seq-page-img';
      img.src = appendDeviceIdToUrl(p.image_url);
      img.alt = p.title || `Страница ${idx + 1}`;
      img.loading = idx < 2 ? 'eager' : 'lazy';

      card.appendChild(img);
      listEl.appendChild(card);
    });

    if (info.editorial) {
      const matrixCard = buildBookletCreditsMatrixElement(info, info.editorial);
      if (matrixCard) {
        const creditsSec = document.createElement('section');
        creditsSec.className = 'booklet-native-page';
        creditsSec.appendChild(matrixCard);
        listEl.appendChild(creditsSec);
      }
    }
  }

  function renderNativeEditorialBookletDOM(container, info, ed) {
    const albumName = info.album || bookletState.targetAlbum || '';
    const artistName = info.artist || bookletState.targetArtist || '';
    const releaseDate = ed.release_date || info.release_date || '';
    const recordLabel = ed.record_label || info.record_label || '';
    const copyright = ed.copyright || info.copyright || '';
    const genre = ed.genre || '';
    const isADM = Boolean(ed.is_mastered_for_itunes);
    const traits = Array.isArray(ed.audio_traits) ? ed.audio_traits : [];
    const tracks = Array.isArray(ed.tracks) ? ed.tracks : [];
    const paras = Array.isArray(ed.editorial_paragraphs) ? ed.editorial_paragraphs : [];
    const coverSrc = appendDeviceIdToUrl(ed.artwork_url || (state.track ? getArtworkSrc(state.track) : 'apple-touch-icon.svg'));
    const totalSections = 2 + (tracks.length > 0 ? 1 : 0);

    const isClickableMainArtist = Boolean(
      artistName &&
      artistName !== '—' &&
      artistName.toLowerCase() !== 'apple music' &&
      artistName.toLowerCase() !== 'various artists' &&
      artistName.toLowerCase() !== 'разные артисты' &&
      artistName.toLowerCase() !== 'разные исполнители'
    );
    const coverArtistHtml = isClickableMainArtist
      ? `<button type="button" class="booklet-native-album-artist booklet-clickable-artist" data-credit-query="${escapeHtml(artistName)}" data-credit-kind="person" title="${escapeHtml(translateTextToEn(`Перейти к исполнителю «${artistName}»`))}">${escapeHtml(artistName)}</button>`
      : `<div class="booklet-native-album-artist">${escapeHtml(artistName)}</div>`;

    // 1. Cover Section
    const coverSec = document.createElement('section');
    coverSec.className = 'booklet-native-page';
    const metaParts = [];
    if (genre) metaParts.push(genre);
    if (releaseDate) metaParts.push(String(releaseDate).slice(0, 4));
    if (tracks.length > 0) {
      metaParts.push(IS_EN ? `${tracks.length} tracks` : `${tracks.length} композиций`);
    }
    const summaryQuote = ed.summary_quote || '';
    const badgeLabel = isADM ? 'APPLE DIGITAL MASTER' : 'APPLE MUSIC EDITION';

    coverSec.innerHTML = `
      <div class="booklet-native-topbar">
        <span class="booklet-native-kicker">APPLE MUSIC • DIGITAL BOOKLET</span>
        <span class="booklet-native-edition-badge">${escapeHtml(badgeLabel)}</span>
      </div>
      <div class="booklet-native-cover-wrap">
        <img class="booklet-native-cover-img" src="${escapeHtml(coverSrc)}" alt="${escapeHtml(albumName)}" loading="eager">
        <div class="booklet-native-cover-meta">
          <h1 class="booklet-native-album-title">${escapeHtml(albumName)}</h1>
          ${coverArtistHtml}
          ${metaParts.length ? `<div class="booklet-native-album-sub">${escapeHtml(metaParts.join('  •  '))}</div>` : ''}
          ${summaryQuote ? `<p class="booklet-native-quote">${escapeHtml(summaryQuote)}</p>` : ''}
        </div>
      </div>
      <div class="booklet-native-footer">
        <span>${escapeHtml(recordLabel || copyright)}</span>
        <span>${IS_EN ? `PAGE 1 / ${totalSections}` : `СТР. 1 / ${totalSections}`}</span>
      </div>
    `;
    container.appendChild(coverSec);

    // 2. Editorial & Release Specs + Aggregated Studio Credits Matrix Section
    const edSec = document.createElement('section');
    edSec.className = 'booklet-native-page';
    const totalSec = Math.round(tracks.reduce((acc, t) => acc + (Number(t.duration_seconds) || 0), 0));
    const runtimeStr = tracks.length > 0
      ? (IS_EN
        ? `${Math.floor(totalSec / 60)} min ${String(totalSec % 60).padStart(2, '0')} sec (${tracks.length} tracks)`
        : `${Math.floor(totalSec / 60)} мин ${String(totalSec % 60).padStart(2, '0')} сек (${tracks.length} треков)`)
      : '—';
    const masteringStr = isADM
      ? 'Apple Digital Master • Lossless'
      : (traits.length > 0 ? traits.join(', ') : 'Apple Music Lossless');

    const specs = [
      { label: IS_EN ? 'ARTIST' : 'ИСПОЛНИТЕЛЬ', value: artistName || '—', creditKind: isClickableMainArtist ? 'person' : '' },
      { label: IS_EN ? 'RELEASE DATE' : 'ДАТА РЕЛИЗА', value: releaseDate || '—', creditKind: '' },
      { label: IS_EN ? 'GENRE' : 'ЖАНР', value: genre || '—', creditKind: '' },
      { label: IS_EN ? 'RECORD LABEL' : 'ЛЕЙБЛ / ИЗДАТЕЛЬ', value: recordLabel || '—', creditKind: recordLabel ? 'label' : '' },
      { label: IS_EN ? 'RUNTIME' : 'ХРОНОМЕТРАЖ', value: runtimeStr, creditKind: '' },
      { label: IS_EN ? 'APPLE MASTERING' : 'МАСТЕРИНГ APPLE', value: masteringStr, creditKind: '' }
    ];

    const parasHtml = paras.map(p => `<p class="booklet-native-para">${escapeHtml(p)}</p>`).join('');
    const specsHtml = specs.map((s) => {
      const valHtml = s.creditKind
        ? `<button type="button" class="booklet-clickable-artist" data-credit-query="${escapeHtml(s.value)}" data-credit-kind="${escapeHtml(s.creditKind)}">${escapeHtml(s.value)}</button>`
        : escapeHtml(s.value);
      return `
        <div class="booklet-native-spec-item">
          <span class="booklet-native-spec-label">${escapeHtml(s.label)}</span>
          <span class="booklet-native-spec-value">${valHtml}</span>
        </div>
      `;
    }).join('');

    edSec.innerHTML = `
      <div class="booklet-native-sec-header">
        <div class="booklet-native-kicker">${IS_EN ? 'ALBUM STORY, RECORDING & CONCEPT' : 'ИСТОРИЯ СОЗДАНИЯ, ЗАПИСЬ И КОНЦЕПЦИЯ АЛЬБОМА'}</div>
        <h2 class="booklet-native-sec-title">${escapeHtml(albumName)}</h2>
        <div class="booklet-native-sec-sub">${escapeHtml(artistName)}</div>
      </div>
      ${parasHtml ? `<div class="booklet-native-body">${parasHtml}</div>` : ''}
      <div class="booklet-native-specs-card">${specsHtml}</div>
      <div class="booklet-credits-matrix-slot"></div>
      <div class="booklet-native-footer">
        <span>${escapeHtml(copyright || recordLabel)}</span>
        <span>${IS_EN ? `PAGE 2 / ${totalSections}` : `СТР. 2 / ${totalSections}`}</span>
      </div>
    `;
    const matrixSlot = edSec.querySelector('.booklet-credits-matrix-slot');
    const matrixEl = buildBookletCreditsMatrixElement(info, ed);
    if (matrixSlot && matrixEl) {
      matrixSlot.appendChild(matrixEl);
    } else if (matrixSlot) {
      matrixSlot.remove();
    }
    container.appendChild(edSec);

    // 3. Track-by-Track & Interactive Credits Section
    if (tracks.length > 0) {
      const trkSec = document.createElement('section');
      trkSec.className = 'booklet-native-page';

      const tracksHtml = tracks.map((t, idx) => {
        const trackNumber = Number(t.number) > 0 ? Number(t.number) : (idx + 1);
        const numStr = String(trackNumber).padStart(2, '0');
        const durSec = Math.round(Number(t.duration_seconds) || 0);
        const durStr = durSec > 0
          ? `${Math.floor(durSec / 60)}:${String(durSec % 60).padStart(2, '0')}`
          : '—';
        const badges = [];
        if (t.artist) badges.push(t.artist);
        if (t.audio_badge) badges.push(t.audio_badge);
        if (t.isrc) badges.push(`ISRC: ${t.isrc}`);

        const creditRows = [];
        if (t.composer) {
          const compChips = splitBookletComposers(t.composer)
            .map(c => renderBookletCreditChipHtml(c.name, c.role, 'person'))
            .filter(Boolean)
            .join('');
          if (compChips) {
            creditRows.push({
              label: IS_EN ? 'WRITERS & COMPOSERS' : 'АВТОРЫ И КОМПОЗИТОРЫ',
              chipsHtml: compChips
            });
          }
        }
        if (Array.isArray(t.producers) && t.producers.length > 0) {
          const prodChips = t.producers
            .map(p => parseBookletCreditEntry(p))
            .filter(Boolean)
            .map(c => renderBookletCreditChipHtml(c.name, c.role, 'person'))
            .filter(Boolean)
            .join('');
          if (prodChips) {
            creditRows.push({
              label: IS_EN ? 'PRODUCTION & ARRANGEMENT' : 'ПРОДЮСИРОВАНИЕ И АРАНЖИРОВКА',
              chipsHtml: prodChips
            });
          }
        }
        if (Array.isArray(t.vocals) && t.vocals.length > 0) {
          const vocChips = t.vocals
            .map(v => parseBookletCreditEntry(v))
            .filter(Boolean)
            .map(c => renderBookletCreditChipHtml(c.name, c.role, 'person'))
            .filter(Boolean)
            .join('');
          if (vocChips) {
            creditRows.push({
              label: IS_EN ? 'VOCALS' : 'ВОКАЛ',
              chipsHtml: vocChips
            });
          }
        }
        if (Array.isArray(t.instruments) && t.instruments.length > 0) {
          const instChips = t.instruments
            .map(inst => parseBookletCreditEntry(inst))
            .filter(Boolean)
            .map(c => renderBookletCreditChipHtml(c.name, c.role, 'person'))
            .filter(Boolean)
            .join('');
          if (instChips) {
            creditRows.push({
              label: IS_EN ? 'INSTRUMENTS & MUSICIANS' : 'ИНСТРУМЕНТЫ И МУЗЫКАНТЫ',
              chipsHtml: instChips
            });
          }
        }
        if (Array.isArray(t.samples) && t.samples.length > 0) {
          const sampChips = t.samples
            .map(s => parseBookletCreditEntry(s))
            .filter(Boolean)
            .map(c => renderBookletCreditChipHtml(c.name, c.role, 'sample'))
            .filter(Boolean)
            .join('');
          if (sampChips) {
            creditRows.push({
              label: IS_EN ? 'SAMPLES & INTERPOLATIONS' : 'СЭМПЛЫ И ЦИТАТЫ',
              chipsHtml: sampChips
            });
          }
        }
        if (Array.isArray(t.studios) && t.studios.length > 0) {
          const studioChips = t.studios
            .map(st => parseBookletCreditEntry(st))
            .filter(Boolean)
            .map(c => renderBookletCreditChipHtml(c.name, c.role, 'studio'))
            .filter(Boolean)
            .join('');
          if (studioChips) {
            creditRows.push({
              label: IS_EN ? 'RECORDING STUDIOS' : 'СТУДИИ ЗАПИСИ',
              chipsHtml: studioChips
            });
          }
        }

        const creditsHtml = creditRows.length > 0
          ? `<div class="booklet-native-track-credits">${creditRows.map(r => `
              <div class="booklet-native-credit-row">
                <span class="booklet-native-credit-label">${escapeHtml(r.label)}:</span>
                <span class="booklet-credit-chips-wrap">${r.chipsHtml}</span>
              </div>
            `).join('')}</div>`
          : '';

        const playTip = translateTextToEn('Воспроизвести трек из этого альбома');
        return `
          <article class="booklet-native-track-card">
            <div class="booklet-native-track-top">
              <div class="booklet-native-track-title-wrap">
                <span class="booklet-native-track-num">${escapeHtml(numStr)}</span>
                <button type="button" class="booklet-clickable-track-btn" data-booklet-track-index="${trackNumber}" data-booklet-track-title="${escapeHtml(t.title || '')}" title="${escapeHtml(playTip)}">
                  <span class="booklet-track-play-glyph">▶</span>
                  <span class="booklet-native-track-title">${escapeHtml(t.title || '')}</span>
                </button>
              </div>
              <span class="booklet-native-track-dur">${escapeHtml(durStr)}</span>
            </div>
            ${badges.length ? `<div class="booklet-native-track-badges">${escapeHtml(badges.join('   •   '))}</div>` : ''}
            ${t.commentary ? `<p class="booklet-native-track-comm">${escapeHtml(t.commentary)}</p>` : ''}
            ${creditsHtml}
          </article>
        `;
      }).join('');

      trkSec.innerHTML = `
        <div class="booklet-native-sec-header">
          <div class="booklet-native-kicker">${IS_EN ? 'TRACK-BY-TRACK GUIDE & CREDITS' : 'ПОЛНОЕ ОПИСАНИЕ ПО КОМПОЗИЦИЯМ • TRACK-BY-TRACK & CREDITS'}</div>
          <h2 class="booklet-native-sec-title">${escapeHtml(albumName)}</h2>
          <div class="booklet-native-sec-sub">${escapeHtml(artistName)}</div>
        </div>
        <div class="booklet-native-tracks-list">${tracksHtml}</div>
        <div class="booklet-native-footer">
          <span>${escapeHtml(copyright || recordLabel)}</span>
          <span>${IS_EN ? `PAGE 3 / ${totalSections}` : `СТР. 3 / ${totalSections}`}</span>
        </div>
      `;
      container.appendChild(trkSec);
    }
  }
