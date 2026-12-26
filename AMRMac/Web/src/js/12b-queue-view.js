  // --- Queue View Handling (Previous, Now Playing, Upcoming & Optimistic Queue Revision) ---
  const lastQueueListKey = { upcoming: '', history: '' };
  let lastCurrentQueueTrackKey = '';

  function refreshQueueSubtitleAndContainers(force = false) {
    if (force) {
      lastQueueListKey.upcoming = '';
      lastQueueListKey.history = '';
      lastCurrentQueueTrackKey = '';
    }
    const upcoming = Array.isArray(state.queue.upcoming) ? state.queue.upcoming : [];
    const history = Array.isArray(state.queue.history) ? state.queue.history : [];
    const playlistName = state.queue.playlist || '';

    const isGenericPl = !playlistName || playlistName === 'Музыка' || playlistName === 'Music' || playlistName === 'Apple Music' || playlistName === 'Очередь';
    const plPrefix = (!isGenericPl && playlistName !== 'Очередь AMR')
      ? `${translateTextToEn(playlistName)} · `
      : (playlistName === 'Очередь AMR' ? (IS_EN ? 'AMR Queue · ' : 'Очередь AMR · ') : '');
    if (dom.queueSubtitle) {
      if (IS_EN) {
        dom.queueSubtitle.textContent = history.length > 0
          ? `${plPrefix}${upcoming.length} up next · ${history.length} previous`
          : `${plPrefix}${upcoming.length} tracks in queue`;
      } else {
        dom.queueSubtitle.textContent = history.length > 0
          ? `${plPrefix}${upcoming.length} далее · ${history.length} ранее`
          : `${plPrefix}${upcoming.length} треков в очереди`;
      }
    }

    renderQueueHistorySection(history);
    renderCurrentQueueTrack(dom.queueCurrentTrack);
    renderQueueList(dom.queueUpcomingList, upcoming, 'upcoming');
    syncStandbyQueueBadge();
    if (isStandbyQueueModalOpen()) {
      renderStandbyQueueModal({ force });
    }
  }

  function sendOptimisticQueueMutation(action, params, mutator) {
    const nextUpcoming = Array.isArray(state.queue.upcoming) ? [...state.queue.upcoming] : [];
    if (typeof mutator === 'function') {
      mutator(nextUpcoming);
    }
    state.queue.upcoming = nextUpcoming;
    state.queue.totalTracks = (Array.isArray(state.queue.history) ? state.queue.history.length : 0)
      + (state.track && state.track.name ? 1 : 0)
      + nextUpcoming.length;

    state.queueMutationSeq = (state.queueMutationSeq || 0) + 1;
    const mutId = state.queueMutationSeq;
    state.lastSentQueueMutationId = mutId;
    state.pendingQueueMutations = (state.pendingQueueMutations || 0) + 1;
    state.lastQueueMutationSentAt = Date.now();

    refreshQueueSubtitleAndContainers(true);

    send({
      action,
      params: {
        ...(params || {}),
        client_mutation_id: mutId
      }
    });
  }

  function handleQueueMutationAck(data) {
    if (data && data.queue_revision !== undefined) {
      const ackRev = Number(data.queue_revision);
      if (Number.isFinite(ackRev) && ackRev > 0) {
        state.queue.revision = Math.max(state.queue.revision || 0, ackRev);
      }
    }
    const ackMutId = (data && data.client_mutation_id !== undefined) ? Number(data.client_mutation_id) : null;
    if (ackMutId !== null && Number.isFinite(ackMutId)) {
      if (ackMutId >= (state.lastSentQueueMutationId || 0)) {
        state.pendingQueueMutations = 0;
      } else {
        state.pendingQueueMutations = Math.max(0, (state.pendingQueueMutations || 1) - 1);
      }
    } else {
      state.pendingQueueMutations = Math.max(0, (state.pendingQueueMutations || 1) - 1);
    }
  }

  function moveQueueTrackOptimistic(fromIdx, toIdx) {
    const upcoming = Array.isArray(state.queue.upcoming) ? state.queue.upcoming : [];
    if (fromIdx < 0 || fromIdx >= upcoming.length || toIdx < 0 || toIdx >= upcoming.length || fromIdx === toIdx) {
      return;
    }
    triggerHaptic('light');
    sendOptimisticQueueMutation('queue_move', { from: fromIdx, to: toIdx }, (list) => {
      const [moved] = list.splice(fromIdx, 1);
      if (moved) {
        list.splice(toIdx, 0, moved);
      }
    });
  }

  function removeQueueTrackOptimistic(idx) {
    const upcoming = Array.isArray(state.queue.upcoming) ? state.queue.upcoming : [];
    if (idx < 0 || idx >= upcoming.length) return;
    triggerHaptic('light');
    sendOptimisticQueueMutation('queue_remove', { index: idx }, (list) => {
      list.splice(idx, 1);
    });
  }

  function clearQueueOptimistic() {
    triggerHaptic('light');
    sendOptimisticQueueMutation('queue_clear', {}, (list) => {
      list.length = 0;
    });
    showToast(translateTextToEn('Очередь очищена'));
  }

  function updateQueue(data) {
    if (!data) return;

    if (state.isDraggingQueueTrack) {
      state.deferredQueuePayloadDuringDrag = data;
      return;
    }
    state.deferredQueuePayloadDuringDrag = null;

    if (data.stop_after_current !== undefined || data.stopAfterCurrent !== undefined) {
      const incomingStop = data.stop_after_current !== undefined
        ? Boolean(data.stop_after_current)
        : Boolean(data.stopAfterCurrent);
      if (!state.pendingStopAfterUntil || Date.now() >= state.pendingStopAfterUntil) {
        state.stopAfterCurrent = incomingStop;
      } else if (incomingStop === state.stopAfterCurrent) {
        state.pendingStopAfterUntil = 0;
      }
      if (typeof syncStopAfterCurrentUI === 'function') {
        syncStopAfterCurrentUI();
      }
    }

    const incomingRev = (data.revision !== undefined && data.revision !== null) ? Number(data.revision) : 0;
    const mutationInFlight = (state.pendingQueueMutations || 0) > 0 && (Date.now() - (state.lastQueueMutationSentAt || 0)) < 2500;
    if (mutationInFlight && incomingRev > 0 && state.queue.revision > 0 && incomingRev <= state.queue.revision) {
      return;
    }
    if (!mutationInFlight && incomingRev > 0 && state.queue.revision > 0 && incomingRev < state.queue.revision) {
      return;
    }
    if (incomingRev > 0) {
      state.queue.revision = incomingRev;
    }

    const upcoming = data.upcoming_tracks || data.upcomingTracks || [];
    const history = data.history_tracks || data.historyTracks || [];
    const currentIdx = data.current_index || data.currentIndex || 0;
    const total = data.total_tracks || data.totalTracks || upcoming.length;
    const playlistName = data.playlist || state.queue.playlist || '';

    state.queue.upcoming = upcoming;
    state.queue.history = history;
    state.queue.currentIndex = currentIdx;
    state.queue.totalTracks = total;
    state.queue.playlist = playlistName;

    refreshQueueSubtitleAndContainers(false);
  }

  function renderQueueHistorySection(history) {
    if (!dom.queueHistoryGroup || !dom.queueHistoryList) return;
    if (!Array.isArray(history) || history.length === 0) {
      dom.queueHistoryGroup.style.display = 'none';
      dom.queueHistoryList.innerHTML = '';
      lastQueueListKey.history = '';
      return;
    }
    dom.queueHistoryGroup.style.display = 'block';

    // Backend `history[0]` is the most recently played track (`curIdx - 1`);
    // always display ALL played tracks chronologically top-to-bottom so the last played track sits directly above NOW PLAYING.
    const chronological = history.map((t, idx) => ({ track: t, historyIdx: idx })).reverse();
    const key = chronological.map(({ track: t, historyIdx }) => `${historyIdx}:${t.id || t.numeric_id || t.numericId || ''}:${t.name}:${t.artist}:${t.artwork || t.artwork_url || ''}`).join('|');
    if (key === lastQueueListKey.history) {
      return;
    }
    lastQueueListKey.history = key;

    dom.queueHistoryList.innerHTML = '';
    chronological.forEach(({ track: t, historyIdx }) => {
      const row = document.createElement('div');
      row.className = 'track-row history-track-row';
      const artSrc = getArtworkSrc(t);
      const dur = formatTime(t.duration || 0);
      const artistStr = t.artist || (IS_EN ? 'Unknown Artist' : 'Неизвестный исполнитель');
      const canLinkArtist = Boolean(t.artist && String(t.artist).trim().toLowerCase() !== 'apple music');
      row.innerHTML = `
        <img class="track-thumb" src="${escapeHtml(artSrc)}" alt="" loading="lazy" data-fallback-icon="apple-touch-icon.svg">
        <div class="track-details">
          <span class="track-row-title">${escapeHtml(t.name || (IS_EN ? 'Untitled' : 'Без названия'))}</span>
          <span class="track-row-artist ${canLinkArtist ? 'queue-artist-link' : ''}">${escapeHtml(artistStr)}</span>
        </div>
        <span class="track-row-dur">${dur}</span>
      `;
      if (canLinkArtist) {
        const artLinkEl = row.querySelector('.queue-artist-link');
        if (artLinkEl) {
          artLinkEl.title = translateTextToEn(`Перейти к исполнителю «${t.artist}»`);
          artLinkEl.addEventListener('click', (e) => {
            e.preventDefault();
            e.stopPropagation();
            openArtistForTarget(t, 'queue', { source: 'catalog' });
          });
        }
      }
      row.appendChild(createTrackRowActionButtons({ ...t }, { showDirectDelete: false }));
      row.addEventListener('click', () => {
        optimisticPlay();
        markWaitingForPlayback({ targetName: t.name || '', expectedTrackName: t.name || '' });
        setUIBusy(true, IS_EN ? 'Switching track...' : 'Переход к треку...');
        send({ action: 'play_history_index', index: historyIdx, params: { index: historyIdx } });
      });
      if (typeof attachTrackRowEnhancements === 'function') {
        attachTrackRowEnhancements(row, { ...t }, {
          allowSwipe: false,
          onPlay: () => {
            optimisticPlay();
            markWaitingForPlayback({ targetName: t.name || '', expectedTrackName: t.name || '' });
            setUIBusy(true, IS_EN ? 'Switching track...' : 'Переход к треку...');
            send({ action: 'play_history_index', index: historyIdx, params: { index: historyIdx } });
          }
        });
      }
      dom.queueHistoryList.appendChild(row);
    });
  }

  function renderCurrentQueueTrack(container) {
    if (!container) return;
    const cur = state.track;
    if (!cur || !cur.name) {
      if (dom.queueCurrentGroup) dom.queueCurrentGroup.style.display = 'none';
      container.innerHTML = '';
      lastCurrentQueueTrackKey = '';
      return;
    }
    if (dom.queueCurrentGroup) dom.queueCurrentGroup.style.display = 'block';

    const artSrc = getArtworkSrc(cur);
    const dur = formatTime(cur.duration || state.duration || 0);
    const stopArmed = Boolean(state.stopAfterCurrent);
    const key = `${cur.id || ''}|${cur.name}|${cur.artist}|${artSrc}|${stopArmed ? '1' : '0'}`;

    if (key === lastCurrentQueueTrackKey) {
      const durEl = container.querySelector('.track-row-dur');
      if (durEl && durEl.textContent !== dur) durEl.textContent = dur;
      return;
    }
    lastCurrentQueueTrackKey = key;

    const artistStr = cur.artist || (IS_EN ? 'Unknown Artist' : 'Неизвестный исполнитель');
    const canLinkArtist = Boolean(cur.artist && String(cur.artist).trim().toLowerCase() !== 'apple music');
    const stopBadgeHtml = stopArmed
      ? `<span class="queue-stop-after-badge" title="${escapeHtml(translateTextToEn('Нажмите, чтобы отменить остановку после текущего трека'))}">⏸ ${escapeHtml(translateTextToEn('После трека'))}</span>`
      : '';

    container.innerHTML = '';
    const row = document.createElement('div');
    row.className = 'track-row now-playing-row';
    row.innerHTML = `
      <img class="track-thumb" src="${escapeHtml(artSrc)}" alt="" loading="lazy" data-fallback-icon="apple-touch-icon.svg">
      <div class="track-details">
        <span class="track-row-title">${escapeHtml(cur.name || (IS_EN ? 'Untitled' : 'Без названия'))}</span>
        <span class="track-row-artist ${canLinkArtist ? 'queue-artist-link' : ''}">${escapeHtml(artistStr)}</span>
      </div>
      ${stopBadgeHtml}
      <span class="track-row-dur">${dur}</span>
    `;
    if (canLinkArtist) {
      const artLinkEl = row.querySelector('.queue-artist-link');
      if (artLinkEl) {
        artLinkEl.title = translateTextToEn(`Перейти к исполнителю «${cur.artist}»`);
        artLinkEl.addEventListener('click', (e) => {
          e.preventDefault();
          e.stopPropagation();
          openArtistForTarget(cur, 'queue', { source: 'catalog' });
        });
      }
    }
    const stopBadgeEl = row.querySelector('.queue-stop-after-badge');
    if (stopBadgeEl) {
      stopBadgeEl.style.cursor = 'pointer';
      stopBadgeEl.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
        toggleStopAfterCurrent(false);
      });
    }
    row.appendChild(createTrackRowActionButtons(null, { showDirectDelete: false }));
    if (typeof attachTrackRowEnhancements === 'function') {
      attachTrackRowEnhancements(row, cur, { allowSwipe: false, isNowPlayingRow: true });
    }
    container.appendChild(row);
  }

  const QUEUE_DRAG_GRIP_SVG = `
    <svg viewBox="0 0 18 18" width="16" height="16" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" aria-hidden="true">
      <line x1="3.5" y1="5" x2="14.5" y2="5"/>
      <line x1="3.5" y1="9" x2="14.5" y2="9"/>
      <line x1="3.5" y1="13" x2="14.5" y2="13"/>
    </svg>
  `;

  function findQueueScrollParent(el) {
    let cur = el ? el.parentElement : null;
    while (cur && cur !== document.body && cur !== document.documentElement) {
      if (typeof window !== 'undefined' && typeof window.getComputedStyle === 'function') {
        const st = window.getComputedStyle(cur);
        const oy = st ? st.overflowY : '';
        if ((oy === 'auto' || oy === 'scroll' || oy === 'overlay') && cur.scrollHeight > cur.clientHeight + 4) {
          return cur;
        }
      }
      cur = cur.parentElement;
    }
    return document.scrollingElement || document.documentElement;
  }

  function bindQueueContainerDragReorder(container, rowSelector) {
    if (!container || container.dataset.boundQueueDrag === '1') return;
    container.dataset.boundQueueDrag = '1';

    let activeDrag = null;
    let pendingLongPress = null;

    function cancelPendingLongPress() {
      if (pendingLongPress) {
        if (pendingLongPress.timerId) {
          clearTimeout(pendingLongPress.timerId);
        }
        pendingLongPress = null;
      }
    }

    function stopAutoScroll() {
      if (activeDrag && activeDrag.autoScrollRaf) {
        cancelAnimationFrame(activeDrag.autoScrollRaf);
        activeDrag.autoScrollRaf = 0;
      }
    }

    function updateDragPositionAtClientY(clientY) {
      if (!activeDrag) return;
      const containerRect = container.getBoundingClientRect();
      const pointerRelY = clientY - containerRect.top;
      const rawDy = pointerRelY - activeDrag.startPointerRelY;
      const dy = Math.max(activeDrag.minDy, Math.min(activeDrag.maxDy, rawDy));

      activeDrag.sourceRow.style.transform = `translate3d(0, ${dy}px, 0) scale(1.012)`;

      const virtualCenterY = activeDrag.relMids[activeDrag.fromIdx] + dy;
      let resolvedToIdx = activeDrag.fromIdx;
      if (dy > 0) {
        for (let i = activeDrag.fromIdx + 1; i < activeDrag.rows.length; i++) {
          if (virtualCenterY > activeDrag.relMids[i]) {
            resolvedToIdx = i;
          } else {
            break;
          }
        }
      } else if (dy < 0) {
        for (let i = activeDrag.fromIdx - 1; i >= 0; i--) {
          if (virtualCenterY < activeDrag.relMids[i]) {
            resolvedToIdx = i;
          } else {
            break;
          }
        }
      }

      const stepPx = activeDrag.shiftStepPx;
      for (let i = 0; i < activeDrag.rows.length; i++) {
        if (i === activeDrag.fromIdx) continue;
        const rowEl = activeDrag.rows[i];
        let shiftY = 0;
        if (activeDrag.fromIdx < resolvedToIdx && i > activeDrag.fromIdx && i <= resolvedToIdx) {
          shiftY = -stepPx;
        } else if (activeDrag.fromIdx > resolvedToIdx && i >= resolvedToIdx && i < activeDrag.fromIdx) {
          shiftY = stepPx;
        }
        rowEl.style.transform = shiftY !== 0 ? `translate3d(0, ${shiftY}px, 0)` : '';
      }

      if (resolvedToIdx !== activeDrag.currentToIdx) {
        activeDrag.currentToIdx = resolvedToIdx;
        triggerHaptic('light');
      }
    }

    function runAutoScrollStep() {
      if (!activeDrag) return;
      const sp = activeDrag.scrollParent;
      const y = activeDrag.lastClientY;
      const edgePx = 56;
      let delta = 0;

      if (sp && sp !== document.documentElement && sp !== document.body && sp.getBoundingClientRect) {
        const bounds = sp.getBoundingClientRect();
        if (y < bounds.top + edgePx) {
          delta = -Math.ceil(((bounds.top + edgePx - y) / edgePx) * 12);
        } else if (y > bounds.bottom - edgePx) {
          delta = Math.ceil(((y - (bounds.bottom - edgePx)) / edgePx) * 12);
        }
        if (delta !== 0) {
          const prev = sp.scrollTop;
          sp.scrollTop += delta;
          if (sp.scrollTop !== prev) {
            updateDragPositionAtClientY(y);
          }
        }
      } else if (typeof window !== 'undefined') {
        const vh = window.innerHeight || 0;
        if (y < edgePx) {
          delta = -Math.ceil(((edgePx - y) / edgePx) * 12);
        } else if (vh > 0 && y > vh - edgePx) {
          delta = Math.ceil(((y - (vh - edgePx)) / edgePx) * 12);
        }
        if (delta !== 0) {
          window.scrollBy(0, delta);
          updateDragPositionAtClientY(y);
        }
      }

      if (delta !== 0 && activeDrag) {
        activeDrag.autoScrollRaf = requestAnimationFrame(runAutoScrollStep);
      } else if (activeDrag) {
        activeDrag.autoScrollRaf = 0;
      }
    }

    function detachWindowListeners() {
      if (typeof window === 'undefined') return;
      window.removeEventListener('pointermove', onWindowPointerMove);
      window.removeEventListener('pointerup', onWindowPointerUp);
      window.removeEventListener('pointercancel', onWindowPointerCancel);
      window.removeEventListener('touchmove', onWindowTouchMove);
      window.removeEventListener('touchend', onWindowTouchEnd);
      window.removeEventListener('touchcancel', onWindowTouchCancel);
    }

    function finishDrag(commitMove) {
      cancelPendingLongPress();
      if (!activeDrag) return;
      const finished = activeDrag;
      activeDrag = null;
      detachWindowListeners();
      if (finished.autoScrollRaf) {
        cancelAnimationFrame(finished.autoScrollRaf);
      }
      finished.rows.forEach((r) => {
        r.classList.remove('is-dragging-source', 'is-drag-shifted', 'queue-drop-above', 'queue-drop-below');
        r.style.transform = '';
      });
      container.classList.remove('is-queue-dragging');
      try {
        if (finished.handle && finished.pointerId !== null && finished.handle.hasPointerCapture && finished.handle.hasPointerCapture(finished.pointerId)) {
          finished.handle.releasePointerCapture(finished.pointerId);
        }
      } catch (_) {}

      state.isDraggingQueueTrack = false;
      state.suppressQueueRowClickUntil = Date.now() + 340;

      const didMove = Boolean(commitMove && finished.currentToIdx !== finished.fromIdx);
      if (didMove) {
        state.deferredQueuePayloadDuringDrag = null;
        moveQueueTrackOptimistic(finished.fromIdx, finished.currentToIdx);
      } else if (state.deferredQueuePayloadDuringDrag) {
        const deferred = state.deferredQueuePayloadDuringDrag;
        state.deferredQueuePayloadDuringDrag = null;
        updateQueue(deferred);
      }
    }

    function startActiveDragSession({ sourceRow, handle, pointerId, clientY }) {
      const rows = Array.from(container.querySelectorAll(rowSelector));
      if (rows.length <= 1) return false;
      const fromIdx = Number(sourceRow.dataset.upcomingIndex);
      if (!Number.isInteger(fromIdx) || fromIdx < 0 || fromIdx >= rows.length) return false;

      if (activeDrag) {
        finishDrag(false);
      }
      cancelPendingLongPress();

      const containerRect = container.getBoundingClientRect();
      const relTops = [];
      const heights = [];
      const relMids = [];
      for (let i = 0; i < rows.length; i++) {
        const rect = rows[i].getBoundingClientRect();
        const rTop = rect.top - containerRect.top;
        const rH = rect.height || 52;
        relTops.push(rTop);
        heights.push(rH);
        relMids.push(rTop + rH * 0.5);
        if (i !== fromIdx) {
          rows[i].classList.add('is-drag-shifted');
        }
      }

      const shiftStepPx = (fromIdx + 1 < rows.length)
        ? Math.max(24, relTops[fromIdx + 1] - relTops[fromIdx])
        : Math.max(24, relTops[fromIdx] - relTops[fromIdx - 1]);
      const minDy = (relTops[0] - relTops[fromIdx]) - 8;
      const lastIdx = rows.length - 1;
      const maxDy = ((relTops[lastIdx] + heights[lastIdx]) - (relTops[fromIdx] + heights[fromIdx])) + 8;

      state.isDraggingQueueTrack = true;
      container.classList.add('is-queue-dragging');
      sourceRow.classList.add('is-dragging-source');
      triggerHaptic('medium');

      activeDrag = {
        pointerId,
        handle: handle || null,
        sourceRow,
        rows,
        fromIdx,
        currentToIdx: fromIdx,
        relTops,
        relMids,
        shiftStepPx,
        minDy,
        maxDy,
        startPointerRelY: clientY - containerRect.top,
        lastClientY: clientY,
        scrollParent: findQueueScrollParent(container),
        autoScrollRaf: 0
      };

      if (typeof window !== 'undefined') {
        window.addEventListener('pointermove', onWindowPointerMove, { passive: false });
        window.addEventListener('pointerup', onWindowPointerUp, { passive: false });
        window.addEventListener('pointercancel', onWindowPointerCancel);
        window.addEventListener('touchmove', onWindowTouchMove, { passive: false });
        window.addEventListener('touchend', onWindowTouchEnd, { passive: false });
        window.addEventListener('touchcancel', onWindowTouchCancel);
      }
      return true;
    }

    function onWindowPointerMove(e) {
      if (pendingLongPress && e.pointerId === pendingLongPress.pointerId) {
        if (Math.hypot(e.clientX - pendingLongPress.startX, e.clientY - pendingLongPress.startY) > 9) {
          cancelPendingLongPress();
        }
        return;
      }
      if (!activeDrag || (activeDrag.pointerId !== null && e.pointerId !== activeDrag.pointerId)) return;
      if (e.cancelable) e.preventDefault();
      activeDrag.lastClientY = e.clientY;
      updateDragPositionAtClientY(e.clientY);
      if (!activeDrag.autoScrollRaf) {
        activeDrag.autoScrollRaf = requestAnimationFrame(runAutoScrollStep);
      }
    }

    function onWindowPointerUp(e) {
      cancelPendingLongPress();
      if (!activeDrag || (activeDrag.pointerId !== null && e.pointerId !== activeDrag.pointerId)) return;
      if (e.cancelable) e.preventDefault();
      stopAutoScroll();
      updateDragPositionAtClientY(e.clientY);
      finishDrag(true);
    }

    function onWindowPointerCancel(e) {
      cancelPendingLongPress();
      if (!activeDrag || (activeDrag.pointerId !== null && e.pointerId !== activeDrag.pointerId)) return;
      stopAutoScroll();
      finishDrag(false);
    }

    function onWindowTouchMove(e) {
      if (pendingLongPress && e.touches && e.touches.length === 1) {
        const t = e.touches[0];
        if (Math.hypot(t.clientX - pendingLongPress.startX, t.clientY - pendingLongPress.startY) > 9) {
          cancelPendingLongPress();
        }
        return;
      }
      if (!activeDrag) return;
      if (e.cancelable) e.preventDefault();
      const touch = (e.touches && e.touches[0]) || (e.changedTouches && e.changedTouches[0]);
      if (!touch) return;
      activeDrag.lastClientY = touch.clientY;
      updateDragPositionAtClientY(touch.clientY);
      if (!activeDrag.autoScrollRaf) {
        activeDrag.autoScrollRaf = requestAnimationFrame(runAutoScrollStep);
      }
    }

    function onWindowTouchEnd(e) {
      cancelPendingLongPress();
      if (!activeDrag) return;
      if (e.cancelable) e.preventDefault();
      const touch = e.changedTouches && e.changedTouches[0];
      stopAutoScroll();
      if (touch) {
        updateDragPositionAtClientY(touch.clientY);
      }
      finishDrag(true);
    }

    function onWindowTouchCancel() {
      cancelPendingLongPress();
      if (!activeDrag) return;
      stopAutoScroll();
      finishDrag(false);
    }

    container.addEventListener('touchstart', (e) => {
      if (!e.touches || e.touches.length !== 1) return;
      const handle = e.target && e.target.closest ? e.target.closest('[data-queue-drag-handle="1"]') : null;
      if (!handle || handle.disabled) return;
      const sourceRow = handle.closest(rowSelector);
      if (!sourceRow || !container.contains(sourceRow)) return;
      if (e.cancelable) e.preventDefault();
      if (!activeDrag) {
        startActiveDragSession({
          sourceRow,
          handle,
          pointerId: null,
          clientY: e.touches[0].clientY
        });
      }
    }, { passive: false });

    container.addEventListener('contextmenu', (e) => {
      if (activeDrag || (e.target && e.target.closest && e.target.closest('[data-queue-drag-handle="1"]'))) {
        e.preventDefault();
      }
    });

    container.addEventListener('pointerdown', (e) => {
      if (e.pointerType === 'mouse' && e.button !== 0) return;
      const handle = e.target && e.target.closest ? e.target.closest('[data-queue-drag-handle="1"]') : null;
      if (handle) {
        if (handle.disabled) return;
        const sourceRow = handle.closest(rowSelector);
        if (!sourceRow || !container.contains(sourceRow)) return;
        if (e.cancelable) e.preventDefault();
        e.stopPropagation();
        if (activeDrag) {
          activeDrag.pointerId = e.pointerId;
          activeDrag.handle = handle;
        } else {
          startActiveDragSession({
            sourceRow,
            handle,
            pointerId: e.pointerId,
            clientY: e.clientY
          });
        }
        try {
          if (e.pointerType === 'mouse' && handle.setPointerCapture) {
            handle.setPointerCapture(e.pointerId);
          }
        } catch (_) {}
        return;
      }

      // Touch long-press anywhere on an upcoming row (excluding action buttons/links)
      if (e.pointerType === 'touch') {
        const interactive = e.target && e.target.closest
          ? e.target.closest('button, a, .queue-artist-link, .queue-row-controls, .tv-queue-row-actions')
          : null;
        if (interactive) return;
        const sourceRow = e.target && e.target.closest ? e.target.closest(rowSelector) : null;
        if (!sourceRow || !container.contains(sourceRow)) return;
        const rows = container.querySelectorAll(rowSelector);
        if (rows.length <= 1) return;

        cancelPendingLongPress();
        const startX = e.clientX;
        const startY = e.clientY;
        const pid = e.pointerId;
        const clearOnUp = () => {
          cancelPendingLongPress();
          window.removeEventListener('pointerup', clearOnUp);
          window.removeEventListener('pointercancel', clearOnUp);
        };
        window.addEventListener('pointerup', clearOnUp);
        window.addEventListener('pointercancel', clearOnUp);
        window.addEventListener('pointermove', onWindowPointerMove, { passive: true });
        pendingLongPress = {
          pointerId: pid,
          startX,
          startY,
          timerId: setTimeout(() => {
            window.removeEventListener('pointerup', clearOnUp);
            window.removeEventListener('pointercancel', clearOnUp);
            window.removeEventListener('pointermove', onWindowPointerMove);
            pendingLongPress = null;
            startActiveDragSession({
              sourceRow,
              handle: null,
              pointerId: pid,
              clientY: startY
            });
          }, 280)
        };
      }
    });
  }

  function renderQueueList(container, tracks, type) {
    if (!container) return;
    if (type === 'upcoming') {
      bindQueueContainerDragReorder(container, '.track-row');
    }
    if (!tracks || tracks.length === 0) {
      container.innerHTML = `<div class="empty-state">${type === 'upcoming' ? (IS_EN ? 'No upcoming tracks' : 'Нет предстоящих треков') : (IS_EN ? 'No previous tracks' : 'История пуста')}</div>`;
      lastQueueListKey[type] = '';
      return;
    }

    const currentKey = tracks.map((t, idx) => `${idx}:${t.id || t.numeric_id || t.numericId || ''}:${t.name}:${t.artist}:${t.artwork || t.artwork_url || ''}`).join('|');
    if (currentKey === lastQueueListKey[type]) {
      return;
    }
    lastQueueListKey[type] = currentKey;

    container.innerHTML = '';
    const dragTitle = translateTextToEn('Перетащите для изменения порядка в очереди');
    tracks.forEach((t, idx) => {
      const row = document.createElement('div');
      row.className = 'track-row';
      if (type === 'upcoming') {
        row.dataset.upcomingIndex = String(idx);
      }
      const artSrc = getArtworkSrc(t);
      const dur = formatTime(t.duration || 0);
      const artistStr = t.artist || (IS_EN ? 'Unknown Artist' : 'Неизвестный исполнитель');
      const canLinkArtist = Boolean(t.artist && String(t.artist).trim().toLowerCase() !== 'apple music');
      const dragHandleHtml = type === 'upcoming'
        ? `<button type="button" class="queue-drag-handle" data-queue-drag-handle="1" ${tracks.length <= 1 ? 'disabled' : ''} title="${escapeHtml(dragTitle)}" aria-label="${escapeHtml(dragTitle)}">${QUEUE_DRAG_GRIP_SVG}</button>`
        : '';

      row.innerHTML = `
        ${dragHandleHtml}
        <img class="track-thumb" src="${escapeHtml(artSrc)}" alt="" loading="lazy" data-fallback-icon="apple-touch-icon.svg">
        <div class="track-details">
          <span class="track-row-title">${escapeHtml(t.name || (IS_EN ? 'Untitled' : 'Без названия'))}</span>
          <span class="track-row-artist ${canLinkArtist ? 'queue-artist-link' : ''}">${escapeHtml(artistStr)}</span>
        </div>
        <span class="track-row-dur">${dur}</span>
      `;

      const dragHandleBtn = row.querySelector('[data-queue-drag-handle="1"]');
      if (dragHandleBtn) {
        dragHandleBtn.addEventListener('click', (e) => {
          e.preventDefault();
          e.stopPropagation();
        });
      }

      if (canLinkArtist) {
        const artLinkEl = row.querySelector('.queue-artist-link');
        if (artLinkEl) {
          artLinkEl.title = translateTextToEn(`Перейти к исполнителю «${t.artist}»`);
          artLinkEl.addEventListener('click', (e) => {
            e.preventDefault();
            e.stopPropagation();
            openArtistForTarget(t, 'queue', { source: 'catalog' });
          });
        }
      }

      const resolveLiveUpcomingIdx = () => {
        const parsed = Number(row.dataset.upcomingIndex);
        return Number.isInteger(parsed) && parsed >= 0 ? parsed : idx;
      };

      if (type === 'upcoming') {
        const ctrls = document.createElement('div');
        ctrls.className = 'queue-row-controls';

        const upBtn = document.createElement('button');
        upBtn.type = 'button';
        upBtn.className = 'queue-row-btn queue-btn-up';
        upBtn.disabled = idx === 0;
        const upTitle = translateTextToEn('Поднять выше в очереди (Shift+клик — играть следующим)');
        upBtn.title = upTitle;
        upBtn.setAttribute('aria-label', upTitle);
        upBtn.innerHTML = `
          <svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round">
            <line x1="12" y1="19" x2="12" y2="5"/>
            <polyline points="6 11 12 5 18 11"/>
          </svg>
        `;
        upBtn.addEventListener('click', (e) => {
          e.preventDefault();
          e.stopPropagation();
          const liveIdx = resolveLiveUpcomingIdx();
          if (liveIdx <= 0) return;
          const targetIdx = e.shiftKey ? 0 : (liveIdx - 1);
          moveQueueTrackOptimistic(liveIdx, targetIdx);
        });
        ctrls.appendChild(upBtn);

        const rmBtn = document.createElement('button');
        rmBtn.type = 'button';
        rmBtn.className = 'queue-row-btn queue-btn-remove';
        const rmTitle = translateTextToEn('Удалить из очереди');
        rmBtn.title = rmTitle;
        rmBtn.setAttribute('aria-label', rmTitle);
        rmBtn.innerHTML = `
          <svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round">
            <line x1="18" y1="6" x2="6" y2="18"/>
            <line x1="6" y1="6" x2="18" y2="18"/>
          </svg>
        `;
        rmBtn.addEventListener('click', (e) => {
          e.preventDefault();
          e.stopPropagation();
          removeQueueTrackOptimistic(resolveLiveUpcomingIdx());
        });
        ctrls.appendChild(rmBtn);

        const moreBtn = document.createElement('button');
        moreBtn.type = 'button';
        moreBtn.className = 'queue-row-btn queue-btn-more';
        const moreTitle = translateTextToEn('Действия с треком');
        moreBtn.title = moreTitle;
        moreBtn.setAttribute('aria-label', moreTitle);
        moreBtn.innerHTML = `
          <svg viewBox="0 0 24 24" width="15" height="15" fill="currentColor">
            <circle cx="5" cy="12" r="1.7"/>
            <circle cx="12" cy="12" r="1.7"/>
            <circle cx="19" cy="12" r="1.7"/>
          </svg>
        `;
        moreBtn.addEventListener('click', (e) => {
          e.preventDefault();
          e.stopPropagation();
          openTrackActionsModal({ ...t, _queueUpcomingIndex: resolveLiveUpcomingIdx() });
        });
        ctrls.appendChild(moreBtn);

        row.appendChild(ctrls);
      }

      row.addEventListener('click', () => {
        if (state.suppressQueueRowClickUntil && Date.now() < state.suppressQueueRowClickUntil) {
          return;
        }
        optimisticPlay();
        markWaitingForPlayback({ targetName: t.name || '', expectedTrackName: t.name || '' });
        setUIBusy(true, IS_EN ? 'Switching track...' : 'Переход к треку...');
        if (type === 'upcoming') {
          send({ action: 'queue_play_index', params: { index: resolveLiveUpcomingIdx() } });
        } else {
          send({ action: 'play_history_index', index: idx, params: { index: idx } });
        }
      });

      if (type === 'upcoming' && typeof attachQueueUpcomingRowEnhancements === 'function') {
        attachQueueUpcomingRowEnhancements(row, t, idx);
      }

      container.appendChild(row);
    });
  }

  dom.btnClearQueue.addEventListener('click', () => {
    clearQueueOptimistic();
  });

  if (dom.btnSaveQueuePlaylist) {
    dom.btnSaveQueuePlaylist.addEventListener('click', () => {
      const prevChrono = Array.isArray(state.queue.history) ? [...state.queue.history].reverse() : [];
      const cur = (state.track && state.track.name) ? [state.track] : [];
      const upcoming = Array.isArray(state.queue.upcoming) ? state.queue.upcoming : [];
      const allQueueTracks = [...prevChrono, ...cur, ...upcoming];
      if (allQueueTracks.length === 0) {
        showToast(IS_EN ? 'Queue is empty' : 'Очередь пуста');
        return;
      }
      triggerHaptic('medium');
      const GENERIC_QUEUE_NAMES = new Set([
        'очередь amr',
        'очередь',
        'amr queue',
        'результаты поиска',
        'search results'
      ]);
      const rawQueueName = String((state.queue && state.queue.playlist) || '').trim();
      const isGenericQueue = !rawQueueName || GENERIC_QUEUE_NAMES.has(rawQueueName.toLowerCase());
      let plName = '';
      if (!isGenericQueue) {
        plName = rawQueueName;
      } else if (state.activeAiCuratedTitle) {
        plName = state.activeAiCuratedTitle;
      } else if (state.searchQuery && String(state.searchQuery).trim()) {
        const cleanQ = String(state.searchQuery).trim();
        plName = IS_EN ? `Search: ${cleanQ}` : `Поиск: ${cleanQ}`;
      }
      if (typeof closeQueueOptionsPopover === 'function') {
        closeQueueOptionsPopover();
      }
      if (typeof openNewPlaylistModal === 'function') {
        openNewPlaylistModal({
          defaultName: plName,
          tracks: allQueueTracks,
          isQueueSave: true
        });
        return;
      }
      dom.btnSaveQueuePlaylist.disabled = true;
      if (dom.btnSaveQueueText) {
        dom.btnSaveQueueText.textContent = translateTextToEn('Добавление...');
      }
      send({
        action: 'save_queue_to_playlist',
        params: {
          name: plName,
          tracks: allQueueTracks
        }
      });
    });
  }

  // --- StandBy / TV Mode Fullscreen Queue Overlay (Previous, Current, Up Next) ---
  const lastTvQueueRenderKeys = { history: '', current: '', upcoming: '' };

  function isMobileLandscapeStandbyViewport() {
    if (document.body.classList.contains('standby-landscape-open')) return true;
    if (typeof window !== 'undefined' && typeof window.matchMedia === 'function') {
      return window.matchMedia('(max-height: 540px) and (min-width: 568px) and (orientation: landscape) and (hover: none) and (pointer: coarse)').matches;
    }
    return false;
  }

  function isStandbyQueueModalOpen() {
    const modal = document.getElementById('standby-queue-modal');
    return Boolean(modal && !modal.classList.contains('hidden'));
  }

  function syncStandbyQueueBadge() {
    const badge = document.getElementById('standby-queue-count-badge');
    if (!badge) return;
    const upcomingCount = Array.isArray(state.queue && state.queue.upcoming) ? state.queue.upcoming.length : 0;
    if (upcomingCount > 0) {
      const txt = upcomingCount > 99 ? '99+' : String(upcomingCount);
      if (badge.textContent !== txt) badge.textContent = txt;
      badge.classList.remove('hidden');
    } else {
      badge.classList.add('hidden');
    }
  }

  function formatTvQueueSubHtml(t) {
    const artist = t.artist || (IS_EN ? 'Unknown Artist' : 'Неизвестный исполнитель');
    const album = String(t.album || '').trim();
    const title = String(t.name || '').trim();
    if (album && album.toLowerCase() !== title.toLowerCase()) {
      return `${escapeHtml(artist)}<span class="tv-queue-sub-album"> · ${escapeHtml(album)}</span>`;
    }
    return escapeHtml(artist);
  }

  function renderStandbyQueueModal(opts = {}) {
    const forceRebuild = Boolean(opts && opts.force);
    if (forceRebuild) {
      lastTvQueueRenderKeys.history = '';
      lastTvQueueRenderKeys.current = '';
      lastTvQueueRenderKeys.upcoming = '';
    }

    const history = Array.isArray(state.queue && state.queue.history) ? state.queue.history : [];
    const upcoming = Array.isArray(state.queue && state.queue.upcoming) ? state.queue.upcoming : [];
    const playlistName = (state.queue && state.queue.playlist) || '';
    const cur = (state.track && state.track.name) ? state.track : null;
    const isPlaying = state.playerState === 'playing';

    const subtitleEl = document.getElementById('standby-queue-subtitle');
    if (subtitleEl) {
      const isGenericPl = !playlistName || playlistName === 'Музыка' || playlistName === 'Music' || playlistName === 'Apple Music' || playlistName === 'Очередь';
      const plPrefix = (!isGenericPl && playlistName !== 'Очередь AMR')
        ? `${translateTextToEn(playlistName)} · `
        : (playlistName === 'Очередь AMR' ? (IS_EN ? 'AMR Queue · ' : 'Очередь AMR · ') : '');
      if (history.length > 0 || upcoming.length > 0) {
        if (IS_EN) {
          subtitleEl.textContent = history.length > 0
            ? `${plPrefix}${upcoming.length} up next · ${history.length} previous`
            : `${plPrefix}${upcoming.length} tracks up next`;
        } else {
          subtitleEl.textContent = history.length > 0
            ? `${plPrefix}${upcoming.length} далее · ${history.length} ранее`
            : `${plPrefix}${upcoming.length} треков далее`;
        }
      } else {
        subtitleEl.textContent = IS_EN
          ? 'Previous, now playing, and upcoming tracks'
          : 'Предыдущие, текущий трек и следующие композиции';
      }
    }

    const clearBtn = document.getElementById('btn-standby-queue-clear');
    if (clearBtn) {
      clearBtn.classList.toggle('hidden', upcoming.length === 0);
    }

    // 1. History ("Ранее") — always display ALL played tracks chronologically
    const histSection = document.getElementById('standby-queue-history-section');
    const histList = document.getElementById('standby-queue-history-list');
    const histCountEl = document.getElementById('standby-queue-history-count');
    if (histSection && histList) {
      if (history.length === 0) {
        histSection.classList.add('hidden');
        histList.innerHTML = '';
        lastTvQueueRenderKeys.history = '';
      } else {
        histSection.classList.remove('hidden');
        if (histCountEl && histCountEl.textContent !== String(history.length)) {
          histCountEl.textContent = String(history.length);
        }
        const chronological = history.map((t, idx) => ({ track: t, historyIdx: idx })).reverse();
        const histKey = chronological.map(({ track: t, historyIdx }) => `${historyIdx}:${t.id || t.numeric_id || t.numericId || ''}:${t.name}:${t.artist}:${t.album || ''}:${t.artwork || t.artwork_url || ''}`).join('|');
        if (histKey !== lastTvQueueRenderKeys.history) {
          lastTvQueueRenderKeys.history = histKey;
          histList.innerHTML = '';
          chronological.forEach(({ track: t, historyIdx }) => {
            const row = document.createElement('div');
            row.className = 'tv-queue-row is-history';
            const artSrc = getArtworkSrc(t);
            const dur = formatTime(t.duration || 0);
            row.innerHTML = `
              <div class="tv-queue-index">
                <span class="tv-queue-index-num">−${historyIdx + 1}</span>
                <span class="tv-queue-index-play" aria-hidden="true">
                  <svg viewBox="0 0 24 24" width="16" height="16" fill="currentColor"><polygon points="6 4 20 12 6 20 6 4"/></svg>
                </span>
              </div>
              <img class="tv-queue-cover" src="${escapeHtml(artSrc)}" alt="" loading="lazy" data-fallback-icon="apple-touch-icon.svg">
              <div class="tv-queue-meta">
                <span class="tv-queue-title">${escapeHtml(t.name || (IS_EN ? 'Untitled' : 'Без названия'))}</span>
                <span class="tv-queue-sub">${formatTvQueueSubHtml(t)}</span>
              </div>
              <div class="tv-queue-right">
                <span class="tv-queue-dur">${dur}</span>
              </div>
            `;
            row.addEventListener('click', () => {
              optimisticPlay();
              markWaitingForPlayback({ targetName: t.name || '', expectedTrackName: t.name || '' });
              setUIBusy(true, IS_EN ? 'Switching track...' : 'Переход к треку...');
              send({ action: 'play_history_index', index: historyIdx, params: { index: historyIdx } });
            });
            histList.appendChild(row);
          });
        }
      }
    }

    // 2. Current ("Сейчас играет")
    const curContainer = document.getElementById('standby-queue-current-track');
    if (curContainer) {
      if (!cur) {
        const emptyKey = '__empty__';
        if (lastTvQueueRenderKeys.current !== emptyKey) {
          lastTvQueueRenderKeys.current = emptyKey;
          curContainer.innerHTML = `<div class="tv-queue-empty">${IS_EN ? 'Nothing playing right now' : 'Сейчас ничего не воспроизводится'}</div>`;
        }
      } else {
        const artSrc = getArtworkSrc(cur);
        const dur = formatTime(cur.duration || state.duration || 0);
        const curKey = `${cur.id || ''}|${cur.name}|${cur.artist}|${cur.album || ''}|${artSrc}`;
        if (curKey !== lastTvQueueRenderKeys.current) {
          lastTvQueueRenderKeys.current = curKey;
          curContainer.innerHTML = '';
          const row = document.createElement('div');
          row.className = 'tv-queue-row is-current';
          row.innerHTML = `
            <div class="tv-queue-index">
              <span class="tv-queue-eq ${isPlaying ? 'is-playing' : ''}" aria-hidden="true">
                <span class="tv-queue-eq-bar"></span>
                <span class="tv-queue-eq-bar"></span>
                <span class="tv-queue-eq-bar"></span>
              </span>
            </div>
            <img class="tv-queue-cover" src="${escapeHtml(artSrc)}" alt="" loading="lazy" data-fallback-icon="apple-touch-icon.svg">
            <div class="tv-queue-meta">
              <span class="tv-queue-title">${escapeHtml(cur.name || (IS_EN ? 'Untitled' : 'Без названия'))}</span>
              <span class="tv-queue-sub">${formatTvQueueSubHtml(cur)}</span>
            </div>
            <div class="tv-queue-right">
              <span class="tv-queue-live-pill ${isPlaying ? '' : 'is-paused'}">${isPlaying ? (IS_EN ? 'PLAYING' : 'ИГРАЕТ') : (IS_EN ? 'PAUSED' : 'ПАУЗА')}</span>
              <span class="tv-queue-dur">${dur}</span>
            </div>
          `;
          row.addEventListener('click', () => {
            togglePlayPause();
          });
          curContainer.appendChild(row);
        } else {
          const eqEl = curContainer.querySelector('.tv-queue-eq');
          if (eqEl) eqEl.classList.toggle('is-playing', isPlaying);
          const pillEl = curContainer.querySelector('.tv-queue-live-pill');
          if (pillEl) {
            pillEl.classList.toggle('is-paused', !isPlaying);
            const pillTxt = isPlaying ? (IS_EN ? 'PLAYING' : 'ИГРАЕТ') : (IS_EN ? 'PAUSED' : 'ПАУЗА');
            if (pillEl.textContent !== pillTxt) pillEl.textContent = pillTxt;
          }
          const durEl = curContainer.querySelector('.tv-queue-dur');
          if (durEl && durEl.textContent !== dur) durEl.textContent = dur;
        }
      }
    }

    // 3. Upcoming ("Далее в очереди")
    const upList = document.getElementById('standby-queue-upcoming-list');
    const upCountEl = document.getElementById('standby-queue-upcoming-count');
    if (upCountEl && upCountEl.textContent !== String(upcoming.length)) {
      upCountEl.textContent = String(upcoming.length);
    }
    if (upList) {
      bindQueueContainerDragReorder(upList, '.tv-queue-row.is-upcoming');
      if (upcoming.length === 0) {
        const emptyUpKey = '__empty_upcoming__';
        if (lastTvQueueRenderKeys.upcoming !== emptyUpKey) {
          lastTvQueueRenderKeys.upcoming = emptyUpKey;
          upList.innerHTML = `<div class="tv-queue-empty">${IS_EN ? 'No upcoming tracks in queue' : 'Нет предстоящих треков в очереди'}</div>`;
        }
      } else {
        const upKey = upcoming.map((t, idx) => `${idx}:${t.id || t.numeric_id || t.numericId || ''}:${t.name}:${t.artist}:${t.album || ''}:${t.artwork || t.artwork_url || ''}`).join('|');
        if (upKey !== lastTvQueueRenderKeys.upcoming) {
          lastTvQueueRenderKeys.upcoming = upKey;
          upList.innerHTML = '';
          const tvDragTitle = translateTextToEn('Перетащите для изменения порядка в очереди');
          upcoming.forEach((t, idx) => {
            const row = document.createElement('div');
            row.className = 'tv-queue-row is-upcoming';
            row.dataset.upcomingIndex = String(idx);
            const artSrc = getArtworkSrc(t);
            const dur = formatTime(t.duration || 0);
            row.innerHTML = `
              <div class="tv-queue-index">
                <span class="tv-queue-index-num">${idx + 1}</span>
                <span class="tv-queue-index-play" aria-hidden="true">
                  <svg viewBox="0 0 24 24" width="16" height="16" fill="currentColor"><polygon points="6 4 20 12 6 20 6 4"/></svg>
                </span>
              </div>
              <img class="tv-queue-cover" src="${escapeHtml(artSrc)}" alt="" loading="lazy" data-fallback-icon="apple-touch-icon.svg">
              <div class="tv-queue-meta">
                <span class="tv-queue-title">${escapeHtml(t.name || (IS_EN ? 'Untitled' : 'Без названия'))}</span>
                <span class="tv-queue-sub">${formatTvQueueSubHtml(t)}</span>
              </div>
              <div class="tv-queue-right">
                <span class="tv-queue-dur">${dur}</span>
                <div class="tv-queue-row-actions">
                  <button type="button" class="tv-queue-action-btn is-drag-handle" data-queue-drag-handle="1" ${upcoming.length <= 1 ? 'disabled' : ''} title="${escapeHtml(tvDragTitle)}" aria-label="${escapeHtml(tvDragTitle)}">
                    ${QUEUE_DRAG_GRIP_SVG}
                  </button>
                  <button type="button" class="tv-queue-action-btn is-up" ${idx === 0 ? 'disabled' : ''} title="${escapeHtml(translateTextToEn('Поднять выше в очереди (Shift+клик — играть следующим)'))}">
                    <svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><line x1="12" y1="19" x2="12" y2="5"/><polyline points="6 11 12 5 18 11"/></svg>
                  </button>
                  <button type="button" class="tv-queue-action-btn is-remove" title="${escapeHtml(translateTextToEn('Удалить из очереди'))}">
                    <svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>
                  </button>
                </div>
              </div>
            `;
            const dragBtn = row.querySelector('[data-queue-drag-handle="1"]');
            if (dragBtn) {
              dragBtn.addEventListener('click', (e) => {
                e.preventDefault();
                e.stopPropagation();
              });
            }
            const upBtn = row.querySelector('.tv-queue-action-btn.is-up');
            if (upBtn) {
              upBtn.addEventListener('click', (e) => {
                e.preventDefault();
                e.stopPropagation();
                if (idx <= 0) return;
                moveQueueTrackOptimistic(idx, e.shiftKey ? 0 : (idx - 1));
              });
            }
            const rmBtn = row.querySelector('.tv-queue-action-btn.is-remove');
            if (rmBtn) {
              rmBtn.addEventListener('click', (e) => {
                e.preventDefault();
                e.stopPropagation();
                removeQueueTrackOptimistic(idx);
              });
            }
            row.addEventListener('click', () => {
              if (state.suppressQueueRowClickUntil && Date.now() < state.suppressQueueRowClickUntil) {
                return;
              }
              optimisticPlay();
              markWaitingForPlayback({ targetName: t.name || '', expectedTrackName: t.name || '' });
              setUIBusy(true, IS_EN ? 'Switching track...' : 'Переход к треку...');
              send({ action: 'queue_play_index', params: { index: idx } });
            });
            upList.appendChild(row);
          });
        }
      }
    }
  }

  function openStandbyQueueModal() {
    if (isMobileLandscapeStandbyViewport()) return;
    const modal = document.getElementById('standby-queue-modal');
    if (!modal) return;
    if (typeof closeStandbyLibraryModal === 'function') closeStandbyLibraryModal();
    if (typeof closeStandbyAiModal === 'function') closeStandbyAiModal();
    const p = document.getElementById('top-settings-popover');
    if (p) {
      blurFocusedInContainer(p);
      p.classList.add('hidden');
      p.setAttribute('aria-hidden', 'true');
    }

    state.tvQueueHistoryExpanded = false;
    renderStandbyQueueModal({ force: true });
    send({ action: 'get_queue' });

    modal.classList.remove('hidden');
    modal.setAttribute('aria-hidden', 'false');

    const scrollEl = document.getElementById('standby-queue-scroll');
    if (scrollEl) {
      scrollEl.scrollTop = 0;
    }
  }

  function closeStandbyQueueModal() {
    const modal = document.getElementById('standby-queue-modal');
    if (!modal) return;
    blurFocusedInContainer(modal);
    modal.classList.add('hidden');
    modal.setAttribute('aria-hidden', 'true');
  }

  const btnStandbyQueueClear = document.getElementById('btn-standby-queue-clear');
  if (btnStandbyQueueClear) {
    btnStandbyQueueClear.addEventListener('click', () => {
      clearQueueOptimistic();
    });
  }
