/* The player: the TV's own video pipeline (<video>), which plays MKV, MP4, HEVC, HDR and Dolby
   Vision in hardware. Remote: OK shows the controls or pauses, Left/Right skip (hold to skip
   further), Up/Down open the controls, Back leaves. Progress is saved as it plays. */
(function () {
  var h = CS.h, L = CS.library;
  var el, video, osd, bar, fill, buffered, knob, endsAt, timeNow, timeLeft, title, subtitle, spinner, message, upNextBox;
  var item = null, hideTimer = null, saveTimer = null, removeKeys = null;
  var seekTarget = null, seekTimer = null, seekRepeat = 0, lastSeekKey = 0;
  var seekingUntil = 0;   // after Left/Right with the controls hidden, more presses keep skipping
  var subs = null, subsBox = null, skipBadge = null, skipTotal = 0, skipHide = null;
  var upNextTimer = null;

  function build() {
    video = h('video', { preload: 'auto' });
    fill = h('i', { class: 'fill' });
    buffered = h('i', { class: 'buffered' });
    bar = h('div', { class: 'progress f' }, [buffered, fill]);
    timeNow = h('span', { class: 'time' });
    timeLeft = h('span', { class: 'time right' });
    title = h('h1');
    subtitle = h('p');
    spinner = h('div', { class: 'spinner' });
    message = h('div', { class: 'player-message' });
    upNextBox = h('div', { class: 'upnext' });
    knob = h('i', { class: 'knob' });
    bar.appendChild(knob);
    endsAt = h('span', { class: 'ends' });
    var playBtn = h('button', { class: 'pbtn round big f autofocus', 'data-action': 'play', html: CS.icon('pause'), onclick: togglePlay });
    var pill = function (icon, label, fn, extra) {
      return h('button', { class: 'pbtn pill f' + (extra ? ' ' + extra : ''), onclick: fn, html: CS.icon(icon) + '<span>' + label + '</span>' });
    };
    osd = h('div', { class: 'osd' }, [
      h('div', { class: 'osd-shade' }),
      h('div', { class: 'osd-bottom' }, [
        h('div', { class: 'osd-info' }, [subtitle, title]),
        bar,
        h('div', { class: 'time-row' }, [timeNow, h('span', { class: 'time-right' }, [timeLeft, endsAt])]),
        h('div', { class: 'osd-buttons' }, [
          h('div', { class: 'osd-group' }, [
            h('button', { class: 'pbtn round f', html: CS.icon('back'), onclick: function () { seekBy(-10); } }),
            playBtn,
            h('button', { class: 'pbtn round f', html: CS.icon('forward'), onclick: function () { seekBy(30); } })
          ]),
          h('div', { class: 'osd-group right' }, [
            pill('audio', 'Audio', audioMenu),
            pill('subtitles', 'Subtitles', subtitleMenu),
            pill('next', 'Next episode', function () { playNext(); }, 'next-btn')
          ])
        ])
      ])
    ]);
    subsBox = h('div', { class: 'subs' });
    skipBadge = h('div', { class: 'skip-badge' });
    el = h('div', { id: 'player', class: 'hidden' }, [video, subsBox, skipBadge, spinner, message, upNextBox, osd]);
    subs = new CS.Subs(video, subsBox);
    // Pointer: moving it shows the controls, clicking the bar jumps there, clicking the picture pauses.
    el.addEventListener('mousemove', function () { if (item) showOSD(); });
    bar.addEventListener('click', function (e) {
      var r = bar.getBoundingClientRect();
      if (!video.duration || !isFinite(video.duration)) return;
      seekTarget = null;
      video.currentTime = Math.max(0, Math.min(1, (e.clientX - r.left) / r.width)) * video.duration;
      showOSD();
    });
    video.addEventListener('click', function () { if (item) togglePlay(); });
    // Lifts the subtitles above the controls while they show.
    setInterval(function () { el.classList.toggle('osd-on', osd.classList.contains('show')); }, 150);
    document.body.appendChild(el);

    video.addEventListener('waiting', function () { spinner.classList.add('show'); });
    video.addEventListener('playing', function () { spinner.classList.remove('show'); message.classList.remove('show'); updatePlayButton(); });
    video.addEventListener('canplay', function () { spinner.classList.remove('show'); });
    video.addEventListener('pause', function () { updatePlayButton(); showOSD(true); save(); });
    video.addEventListener('play', updatePlayButton);
    video.addEventListener('timeupdate', updateTime);
    video.addEventListener('progress', updateTime);
    video.addEventListener('ended', ended);
    video.addEventListener('error', function () {
      spinner.classList.remove('show');
      var code = video.error ? video.error.code : 0;
      var why = { 1: 'Playback was stopped.', 2: 'The connection to your storage dropped.',
                  3: 'The TV couldn\'t decode this video. Its picture or sound format may not be supported by this TV (for example DTS sound on some LG models).',
                  4: 'The TV can\'t play this file\'s format, or the file couldn\'t be reached.' }[code] || 'This video couldn\'t be played.';
      showMessage(why + (code ? ' (error ' + code + ')' : ''));
    });
    video.addEventListener('loadedmetadata', function () {
      updateTime();
      applyRememberedTracks();
    });
  }

  function showMessage(text) {
    message.textContent = text;
    message.classList.add('show');
    showOSD(true);
  }

  function updatePlayButton() {
    var b = CS.$('[data-action="play"]', osd);
    if (b) b.innerHTML = CS.icon(video.paused ? 'play' : 'pause');
  }

  function updateTime() {
    var d = video.duration;
    var t = seekTarget !== null ? seekTarget : video.currentTime;
    if (!d || !isFinite(d)) { timeNow.textContent = CS.formatTime(t); timeLeft.textContent = ''; endsAt.textContent = ''; return; }
    var pct = Math.max(0, Math.min(100, t / d * 100));
    fill.style.width = pct + '%';
    knob.style.left = pct + '%';
    var end = new Date(Date.now() + (d - t) * 1000 / (video.playbackRate || 1));
    endsAt.textContent = 'Ends at ' + ('0' + end.getHours()).slice(-2) + ':' + ('0' + end.getMinutes()).slice(-2);
    if (video.buffered.length) buffered.style.width = (video.buffered.end(video.buffered.length - 1) / d * 100) + '%';
    timeNow.textContent = CS.formatTime(t);
    timeLeft.textContent = '-' + CS.formatTime(d - t);
  }

  function showOSD(stay) {
    osd.classList.add('show');
    clearTimeout(hideTimer);
    if (!stay && !video.paused) hideTimer = setTimeout(hideOSD, 4500);
  }
  function hideOSD() {
    if (video.paused || CS.$$('.dialog').length) return;
    osd.classList.remove('show');
  }
  function osdVisible() { return osd.classList.contains('show'); }

  function togglePlay() {
    if (video.paused) video.play(); else video.pause();
    showOSD();
  }

  /// Skipping with Left/Right: presses add up and the video jumps once they stop.
  function seekBy(seconds) {
    var d = video.duration || 0;
    var from = seekTarget !== null ? seekTarget : video.currentTime;
    seekTarget = Math.max(0, d ? Math.min(d - 1, from + seconds) : from + seconds);
    updateTime();
    // A badge in the middle with the total skip ("+1:30"), while the controls are hidden.
    skipTotal += seconds;
    skipBadge.textContent = (skipTotal < 0 ? '−' : '+') + CS.formatTime(Math.abs(skipTotal));
    skipBadge.classList.add('show');
    clearTimeout(skipHide);
    skipHide = setTimeout(function () { skipBadge.classList.remove('show'); skipTotal = 0; }, 1100);
    showOSD();
    clearTimeout(seekTimer);
    seekTimer = setTimeout(function () {
      video.currentTime = seekTarget;
      seekTarget = null;
      seekRepeat = 0;
    }, 650);
  }

  function seekStep(dir) {
    var now = Date.now();
    seekRepeat = now - lastSeekKey < 400 ? seekRepeat + 1 : 0;
    lastSeekKey = now;
    // Holding the button skips further each step: 10 s, then 30 s, then 60 s.
    var step = seekRepeat > 12 ? 60 : seekRepeat > 4 ? 30 : 10;
    seekBy(dir * step);
  }

  // MARK: Tracks

  function audioTracks() {
    var out = [];
    if (!video.audioTracks) return out;
    for (var i = 0; i < video.audioTracks.length; i++) out.push(video.audioTracks[i]);
    return out;
  }
  function trackName(t, i) {
    return t.label || (t.language && t.language !== 'und' ? CS.languageName(t.language) : 'Track ' + (i + 1));
  }

  function prefKey(kind) { return 'pref.' + kind + '.' + (item.show || 'movies'); }

  function applyRememberedTracks() {
    if (!item) return;
    var audio = CS.store.get(prefKey('audio'), null);
    var list = audioTracks();
    if (audio && list.length > 1) {
      var match = list.filter(function (t, i) { return trackName(t, i) === audio; })[0];
      if (match) list.forEach(function (t) { t.enabled = t === match; });
    }
  }

  function menu(titleText, options, note) {
    var box = h('div', { class: 'dialog menu' }, [h('div', { class: 'dialog-box' }, [
      h('h2', { text: titleText }),
      h('div', { class: 'menu-list scroll' }, options.map(function (o, i) {
        return h('button', { class: 'btn f menu-item' + (o.on ? ' on autofocus' : '') + (o.extra ? ' extra' : ''), onclick: function () {
          box.remove(); o.action(); if (!CS.$$('.dialog').length) { CS.nav.focusFirst(osd); showOSD(); } } },
          [h('span', { class: 'menu-check', html: o.on ? CS.icon('check') : '' }), h('span', { text: o.label })]);
      })),
      note ? h('p', { class: 'hint', text: note }) : null
    ])]);
    document.body.appendChild(box);
    CS.nav.focusFirst(box);
  }

  function audioMenu() {
    var list = audioTracks();
    var note = 'Sound out of step with the picture? Use your TV\'s own setting: Settings, Sound, AV Sync Adjustment.';
    if (list.length < 2) return menu('Audio', [{ label: list.length ? trackName(list[0], 0) : 'The TV\'s choice', on: true, action: function () {} }],
      (list.length ? 'This video has one sound track. ' : 'This TV doesn\'t list the sound tracks for this video. ') + note);
    menu('Audio', list.map(function (t, i) {
      return { label: trackName(t, i), on: t.enabled, action: function () {
        list.forEach(function (x) { x.enabled = x === t; });
        CS.store.set(prefKey('audio'), trackName(t, i));
      } };
    }), note);
  }

  /// Subtitles from opensubtitles.com for what's playing.
  function searchSubs() {
    var it = item;
    if (!CS.osubs.ready()) return CS.toast('Add your free OpenSubtitles key in Settings first.');
    CS.toast('Searching for subtitles…');
    CS.osubs.search(it).then(function (list) {
      if (item !== it) return;
      if (!list.length) return CS.toast('No ' + CS.osubs.languageName(CS.osubs.config().language) + ' subtitles found.');
      menu('Subtitles online', list.map(function (r) {
        return { label: CS.osubs.label(r), action: function () {
          CS.toast('Downloading…');
          subs.addOnline(r, function (e) { CS.toast(e ? e.message : 'Subtitles on.'); if (!e) CS.osubs.remember(it, r); });
        } };
      }));
    }, function (e) { CS.toast(e.message); });
  }

  function subtitleMenu() {
    var list = subs.all();
    var cur = subs.current;
    var options = [{ label: 'Off', on: !cur, action: function () { subs.select(null, true); } }].concat(list.map(function (t) {
      return { label: t.label, on: cur && cur.id === t.id, action: function () { subs.select(t.id, true); } };
    }));
    options.push({ label: 'Search online…', extra: true, action: searchSubs });
    options.push({ label: 'Style…', extra: true, action: function () { CS.Subs.styleDialog(function () { subs.applyStyle(); }); } });
    options.push({ label: 'Timing…', extra: true, action: function () { CS.Subs.timingDialog(subs, function () {}); } });
    menu('Subtitles', options, list.length ? null : 'No subtitles found for this video. An .srt file with the same name next to the video works, and so do text subtitles inside MKV files.');
  }

  // MARK: Progress, end, next

  function save() {
    if (item && video.duration && isFinite(video.duration) && video.currentTime > 5) {
      L.setProgress(item.key, video.currentTime, video.duration);
    }
  }

  function ended() {
    save();
    L.setProgress(item.key, video.duration, video.duration);
    var next = L.nextEpisode(item);
    if (!next) return close();
    var count = 10;
    upNextBox.innerHTML = '';
    var label = h('b');
    var playNow = h('button', { class: 'btn primary f autofocus', text: 'Play now', onclick: function () { playNext(); } });
    upNextBox.appendChild(h('div', {}, [h('span', { text: 'Up next' }), h('h2', { text: 'E' + next.episode + '  ' + next.title }), label,
      h('div', { class: 'buttons' }, [playNow, h('button', { class: 'btn f', text: 'Back to show', onclick: close })])]));
    upNextBox.classList.add('show');
    CS.nav.focusFirst(upNextBox);
    function tick() {
      label.textContent = 'Starts in ' + count + ' s';
      if (count-- <= 0) return playNext();
      upNextTimer = setTimeout(tick, 1000);
    }
    tick();
  }

  function playNext() {
    var next = item && L.nextEpisode(item);
    clearTimeout(upNextTimer);
    upNextBox.classList.remove('show');
    if (!next) return close();
    save();
    start(next, 0);
  }

  // MARK: Open / close

  function start(it, at) {
    item = it;
    var showInfo = it.show ? L.show(it.show) : null;
    // A small line above (the show, or the film's year) and the big name below.
    subtitle.textContent = showInfo ? showInfo.title : (it.year ? String(it.year) : '');
    title.textContent = showInfo ? 'S' + it.season + ' E' + it.episode + (it.title ? '  ·  ' + it.title : '') : it.title;
    CS.$('.next-btn', osd).style.display = L.nextEpisode(it) ? '' : 'none';
    message.classList.remove('show');
    spinner.classList.add('show');
    fill.style.width = '0'; buffered.style.width = '0';
    var resume = at === undefined ? L.resumeAt(it.key) : at;
    CS.api.ensureRegistered().then(function () {
      video.src = CS.api.streamURL(it.sourceID, it.path);
      if (resume) {
        video.addEventListener('loadedmetadata', function once() {
          video.removeEventListener('loadedmetadata', once);
          video.currentTime = resume;
        });
      }
      subs.load(it);
      var p = video.play();
      if (p && p.catch) p.catch(function () {});
    }, function (e) { showMessage('Couldn\'t reach the Cinestash service: ' + e.message); });
    showOSD();
  }

  function keys(e) {
    if (!item || el.classList.contains('hidden')) return false;
    var K = CS.KEY;
    var inMenu = CS.$$('.dialog').length > 0;
    if (inMenu) {
      if (e.keyCode === K.BACK || e.keyCode === K.ESC || e.keyCode === K.BACKSPACE) { CS.$$('.dialog').pop().remove(); CS.nav.focusFirst(osd); return true; }
      return false;
    }
    if (upNextBox.classList.contains('show')) {
      if (e.keyCode === K.BACK || e.keyCode === K.ESC) { close(); return true; }
      return false;
    }
    switch (e.keyCode) {
      case K.PLAY: video.play(); showOSD(); return true;
      case K.PAUSE: video.pause(); return true;
      case K.PLAYPAUSE: togglePlay(); return true;
      case K.STOP: close(); return true;
      case K.FF: seekStep(1); return true;
      case K.RW: seekStep(-1); return true;
      case K.RED: subtitleMenu(); return true;
      case K.GREEN: audioMenu(); return true;
      case K.YELLOW: CS.Subs.timingDialog(subs, function () {}); return true;
      case K.BLUE: if (L.nextEpisode(item)) playNext(); return true;
      case K.BACK: case K.ESC: case K.BACKSPACE:
        if (osdVisible() && !video.paused) { osd.classList.remove('show'); return true; }
        close(); return true;
    }
    // Number keys jump through the video: 1 is 10 %, 5 is half way, 0 the start.
    if (e.keyCode >= 48 && e.keyCode <= 57 && video.duration && isFinite(video.duration)) {
      seekTarget = null;
      video.currentTime = video.duration * (e.keyCode - 48) / 10;
      showOSD();
      return true;
    }
    if ((e.keyCode === K.LEFT || e.keyCode === K.RIGHT) && Date.now() < seekingUntil) {
      seekingUntil = Date.now() + 1500;
      seekStep(e.keyCode === K.LEFT ? -1 : 1);
      return true;
    }
    if (!osdVisible()) {
      switch (e.keyCode) {
        case K.LEFT: seekingUntil = Date.now() + 1500; seekStep(-1); return true;
        case K.RIGHT: seekingUntil = Date.now() + 1500; seekStep(1); return true;
        case K.OK: togglePlay(); return true;
        case K.UP: case K.DOWN: showOSD(); CS.nav.focusFirst(osd); return true;
      }
      return false;
    }
    // On the progress bar: Left/Right skips (further each time while held), OK plays or pauses.
    if (CS.nav.current() === bar) {
      if (e.keyCode === K.LEFT || e.keyCode === K.RIGHT) { showOSD(); seekStep(e.keyCode === K.LEFT ? -1 : 1); return true; }
      if (e.keyCode === K.OK) { showOSD(); togglePlay(); return true; }
      if (e.keyCode === K.DOWN) { showOSD(); CS.nav.focus(CS.$('[data-action="play"]', osd)); return true; }
    }
    showOSD();   // any key while the controls show keeps them up
    var onBar = CS.nav.current() && osd.contains(CS.nav.current());
    if (!onBar) CS.nav.focusFirst(osd);
    return false;
  }

  function close() {
    save();
    clearTimeout(upNextTimer);
    clearTimeout(saveTimer);
    upNextBox.classList.remove('show');
    video.pause();
    video.removeAttribute('src');
    video.load();
    subs.stop();
    el.classList.add('hidden');
    document.body.classList.remove('playing');
    if (removeKeys) { removeKeys(); removeKeys = null; }
    item = null;
    CS.ui.refresh();
    CS.nav.focusFirst(CS.$('#main .screen:not(.hidden)'));
  }

  // MARK: Meta Quest: videos play in the app's own player, which handles MKV, Dolby and DTS sound.
  // It reports back through CS.player.native(event).

  var nativeItem = null;

  function subLabel(it, s) {
    return s.name.slice(CS.baseName(it.name).length).replace(/^[ ._-]+/, '').replace(/\.(srt|vtt|ass|ssa)$/i, '') || 'Subtitles';
  }

  function playNative(it, at) {
    nativeItem = it;
    var showInfo = it.show ? L.show(it.show) : null;
    var resume = at === undefined ? L.resumeAt(it.key) : at;
    CS.api.ensureRegistered().then(function () {
      window.CSNative.play(JSON.stringify({
        key: it.key,
        url: CS.api.streamURL(it.sourceID, it.path),
        title: showInfo ? 'S' + it.season + ' E' + it.episode + (it.title ? '  ·  ' + it.title : '') : it.title,
        subtitle: showInfo ? showInfo.title : (it.year ? String(it.year) : ''),
        resume: resume || 0,
        hasNext: !!L.nextEpisode(it),
        show: showInfo ? showInfo.title : '',
        nextTitle: (function (n) { return n ? 'E' + n.episode + (n.title ? '  ' + n.title : '') : ''; })(L.nextEpisode(it)),
        subs: (it.subs || []).map(function (s) {
          return { url: CS.api.streamURL(it.sourceID, s.path), name: subLabel(it, s), ext: (/\.(\w+)$/.exec(s.name) || ['', 'srt'])[1].toLowerCase() };
        }).concat((it.online || []).map(function (s) {
          return { url: CS.api.osubsFileURL(s.id), name: s.label, ext: 'srt', lang: s.language };
        })),
        onlineSearch: CS.osubs.ready() ? CS.api.osubsSearchURL(CS.osubs.query(it)) : '',
        onlineFile: CS.api.osubsFileURL('')
      }));
    }, function (e) { CS.toast('Couldn\'t reach the Cinestash service: ' + e.message); });
  }

  function nativeEvent(ev) {
    var it = nativeItem;
    if (!it || !ev || ev.key !== it.key) return;
    if (ev.type === 'subtitles') return CS.osubs.remember(it, ev.sub);
    if (ev.d > 0 && ev.t > 5) L.setProgress(it.key, ev.type === 'ended' ? ev.d : ev.t, ev.d);
    if (ev.type === 'ended' || ev.type === 'next') {
      var next = L.nextEpisode(it);
      if (next) return playNative(next, 0);
    }
    if (ev.type === 'closed') {
      nativeItem = null;
      CS.ui.refresh();
    }
  }

  CS.player = {
    native: nativeEvent,
    play: function (it, at) {
      if (window.CSNative) return playNative(it, at);
      if (!el) build();
      el.classList.remove('hidden');
      document.body.classList.add('playing');
      if (!removeKeys) removeKeys = CS.nav.pushHandler(keys);
      clearInterval(saveTimer);
      saveTimer = setInterval(save, 10000);
      start(it, at);
      CS.nav.focusFirst(osd);
    },
    isPlaying: function () { return !!item || !!nativeItem; }
  };
  document.addEventListener('visibilitychange', function () { if (document.hidden && item) { save(); video.pause(); } });
})();
