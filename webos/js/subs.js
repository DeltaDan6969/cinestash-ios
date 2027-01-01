/* Subtitles, drawn by the app itself (not the TV), so their size, background, colour, position
   and timing can be changed. Three kinds of track:
     file - an .srt, .vtt or .ass file next to the video
     mkv  - a text track inside an MKV, read a few minutes at a time by the service
     tv   - a track the TV's player found itself */
(function () {
  var h = CS.h;

  // MARK: - Reading subtitle files

  function ms(hh, mm, ss, frac) {
    return ((+hh || 0) * 3600 + (+mm) * 60 + (+ss)) * 1000 + Math.round(+('0.' + (frac || '0')) * 1000);
  }

  function parseSrtVtt(text) {
    var out = [];
    String(text).replace(/\r/g, '').split(/\n{2,}/).forEach(function (block) {
      var lines = block.split('\n');
      for (var i = 0; i < lines.length; i++) {
        var m = /(?:(\d+):)?(\d{1,2}):(\d{2})[,.](\d{1,3})\s*-->\s*(?:(\d+):)?(\d{1,2}):(\d{2})[,.](\d{1,3})/.exec(lines[i]);
        if (!m) continue;
        var body = lines.slice(i + 1).join('\n').trim();
        if (body) out.push({ s: ms(m[1], m[2], m[3], m[4]), e: ms(m[5], m[6], m[7], m[8]), text: body });
        break;
      }
    });
    return out;
  }

  function parseAss(text) {
    var out = [], format = null;
    String(text).replace(/\r/g, '').split('\n').forEach(function (line) {
      if (/^Format:/i.test(line) && !format) format = null;
      var f = /^Format:\s*(.*)$/i.exec(line);
      if (f && /text/i.test(f[1])) { format = f[1].split(',').map(function (x) { return x.trim().toLowerCase(); }); return; }
      var d = /^Dialogue:\s*(.*)$/i.exec(line);
      if (!d) return;
      var fields = format || ['layer', 'start', 'end', 'style', 'name', 'marginl', 'marginr', 'marginv', 'effect', 'text'];
      var parts = d[1].split(',');
      var textAt = fields.indexOf('text');
      var get = function (k) { return parts[fields.indexOf(k)] || ''; };
      var t = function (v) { var m = /(\d+):(\d+):(\d+)[.:](\d+)/.exec(v); return m ? ms(m[1], m[2], m[3], m[4]) : 0; };
      var body = parts.slice(textAt).join(',')
        .replace(/\{\\i1\}/g, '<i>').replace(/\{\\i0\}/g, '</i>').replace(/\{\\b1\}/g, '<b>').replace(/\{\\b0\}/g, '</b>')
        .replace(/\{[^}]*\}/g, '').replace(/\\N/gi, '\n').replace(/\\h/g, ' ').trim();
      if (body) out.push({ s: t(get('start')), e: t(get('end')), text: body });
    });
    return out;
  }

  function parse(name, text) {
    var list = /\.(ass|ssa)$/i.test(name) ? parseAss(text) : parseSrtVtt(text);
    return list.sort(function (a, b) { return a.s - b.s; });
  }

  /// Keeps only <i>, <b> and <u> from a line; everything else is shown as text.
  function safeHTML(text) {
    return String(text).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/&lt;(\/?)([ibu])&gt;/gi, '<$1$2>').replace(/\n/g, '<br>');
  }

  // MARK: - Settings

  var STYLE_OPTIONS = {
    size: [['s', 'Small'], ['m', 'Medium'], ['l', 'Large'], ['xl', 'Extra large']],
    bg: [['shadow', 'Shadow'], ['box', 'See-through box'], ['solid', 'Black box'], ['none', 'None']],
    color: [['white', 'White'], ['yellow', 'Yellow']],
    pos: [['low', 'Bottom'], ['high', 'Higher up']]
  };
  function style() { return Object.assign({ size: 'm', bg: 'shadow', color: 'white', pos: 'low' }, CS.store.get('subStyle', {})); }

  // MARK: - The renderer

  CS.Subs = function (video, overlay) {
    this.video = video;
    this.overlay = overlay;
    this.tracks = [];
    this.current = null;
    this.item = null;
    this.delay = 0;
    this.lastHTML = '';
    var self = this;
    this.timer = setInterval(function () { self.tick(); }, 150);
    video.addEventListener('seeked', function () { self.fetchAround(true); self.tick(); });
    this.applyStyle();
  };

  CS.Subs.prototype.applyStyle = function () {
    var st = style();
    this.overlay.className = 'subs size-' + st.size + ' bg-' + st.bg + ' color-' + st.color + ' pos-' + st.pos;
  };

  /// Collects the tracks for a video. onReady is called whenever the list grows.
  CS.Subs.prototype.load = function (item, onReady) {
    var self = this;
    this.stop();
    this.item = item;
    this.delay = CS.store.get('subDelay.' + item.key, 0);
    this.tracks = [];
    this.current = null;
    var gen = this.gen = (this.gen || 0) + 1;
    (item.subs || []).forEach(function (s) {
      CS.api.text(item.sourceID, s.path).then(function (text) {
        if (gen !== self.gen) return;
        var label = s.name.slice(CS.baseName(item.name).length).replace(/^[ ._-]+/, '').replace(/\.(srt|vtt|ass|ssa)$/i, '') || 'Subtitles';
        self.add({ id: 'file:' + s.path, kind: 'file', label: label, lang: (/^[a-z]{2,3}\b/i.exec(label) || [''])[0].toLowerCase(), cues: parse(s.name, text) });
        if (onReady) onReady();
      }, function () {});
    });
    (item.online || []).forEach(function (s) { self.addOnline(s, function (e) { if (!e && onReady) onReady(); }, true); });
    if (/\.mkv$/i.test(item.path)) {
      CS.api.subTracks(item.sourceID, item.path).then(function (b) {
        if (gen !== self.gen) return;
        (b.tracks || []).forEach(function (t) {
          var label = [CS.languageName(t.lang), t.name, t.forced ? 'Forced' : ''].filter(Boolean).join(' · ') || 'Track ' + t.number;
          if (!t.supported) return;
          self.add({ id: 'mkv:' + t.number, kind: 'mkv', number: t.number, label: label, lang: t.lang, forced: t.forced,
                     isDefault: t.isDefault, cues: [], fetched: [] });
        });
        if (onReady) onReady();
      }, function () {});
    }
  };

  /// Downloads subtitles found online: { id, language, label or release }. Switched on unless quiet.
  CS.Subs.prototype.addOnline = function (r, done, quiet) {
    var self = this, gen = this.gen, id = 'online:' + r.id;
    fetch(CS.api.osubsFileURL(r.id)).then(function (res) {
      return res.ok ? res.text() : res.json().then(function (b) { throw new Error(b.error || 'The subtitles didn\'t download.'); });
    }).then(function (text) {
      if (gen !== self.gen) return;
      var cues = parse('online.srt', text);
      if (!cues.length) throw new Error('Those subtitles are empty. Try another one.');
      if (!self.tracks.some(function (t) { return t.id === id; }))
        self.add({ id: id, kind: 'file', label: r.label || CS.osubs.label(r), lang: String(r.language || '').split('-')[0], cues: cues });
      if (!quiet) self.select(id, true);
      done(null);
    }).catch(done);
  };

  CS.Subs.prototype.add = function (track) {
    this.tracks.push(track);
    // Choose it straight away if it's the language picked last time for this show (or films).
    var want = CS.store.get(this.prefKey(), null);
    if (!this.current && want && (want === track.label || want === 'lang:' + track.lang)) this.select(track.id);
  };

  CS.Subs.prototype.prefKey = function () { return 'pref.sub.' + ((this.item && this.item.show) || 'movies'); };

  /// The TV player's own tracks (rare), listed after ours.
  CS.Subs.prototype.tvTracks = function () {
    var out = [], tt = this.video.textTracks;
    for (var i = 0; tt && i < tt.length; i++) {
      var t = tt[i];
      if (t.kind === 'subtitles' || t.kind === 'captions' || !t.kind) {
        out.push({ id: 'tv:' + i, kind: 'tv', native: t, label: t.label || (t.language ? CS.languageName(t.language) : 'TV track ' + (i + 1)) });
      }
    }
    return out;
  };

  CS.Subs.prototype.all = function () { return this.tracks.concat(this.tvTracks()); };

  CS.Subs.prototype.select = function (id, remember) {
    var t = this.all().filter(function (x) { return x.id === id; })[0] || null;
    var tt = this.video.textTracks;
    for (var i = 0; tt && i < tt.length; i++) tt[i].mode = t && t.native === tt[i] ? 'hidden' : 'disabled';
    this.current = t;
    if (remember) CS.store.set(this.prefKey(), t ? (t.lang ? 'lang:' + t.lang : t.label) : null);
    this.fetchAround(true);
    this.tick();
  };

  CS.Subs.prototype.setDelay = function (msDelay) {
    this.delay = Math.round(msDelay / 50) * 50;
    if (this.item) CS.store.set('subDelay.' + this.item.key, this.delay);
    this.tick();
  };

  /// For MKV tracks: asks the service for the lines from a little before now to two minutes on.
  CS.Subs.prototype.fetchAround = function (force) {
    var t = this.current, self = this;
    if (!t || t.kind !== 'mkv' || !this.item) return;
    var now = this.video.currentTime * 1000 - this.delay;
    var covered = t.fetched.some(function (r) { return r[0] <= now - 5000 && r[1] >= now + 60000; });
    if (covered && !force) return;
    if (t.busy && !force) return;
    var from = Math.max(0, now - 10000), to = now + 180000;
    t.busy = true;
    var item = this.item;
    CS.api.subLines(item.sourceID, item.path, t.number, from, to).then(function (b) {
      t.busy = false;
      if (self.item !== item) return;
      var seen = {};
      t.cues.forEach(function (c) { seen[c.s + '|' + c.text] = true; });
      (b.lines || []).forEach(function (l) { if (!seen[l.s + '|' + l.text]) t.cues.push(l); });
      t.cues.sort(function (a, c) { return a.s - c.s; });
      // With an index the whole window is now known; without one, lines arrive as the video loads.
      if (b.index) t.fetched.push([from, to]);
      self.tick();
    }, function () { t.busy = false; });
  };

  CS.Subs.prototype.tick = function () {
    var html = '';
    var t = this.current;
    if (t && this.item && !this.video.paused || t && this.video.readyState > 0) {
      var now = this.video.currentTime * 1000 - this.delay;
      if (t.kind === 'tv') {
        var cues = t.native.activeCues || [];
        for (var i = 0; i < cues.length; i++) html += (html ? '<br>' : '') + safeHTML(cues[i].text);
      } else {
        // The cues are sorted by start: find the last one starting before now, then look back a little.
        var list = t.cues, lo = 0, hi = list.length - 1, at = -1;
        while (lo <= hi) { var mid = (lo + hi) >> 1; if (list[mid].s <= now) { at = mid; lo = mid + 1; } else hi = mid - 1; }
        var shown = [];
        for (var j = at; j >= 0 && j > at - 8; j--) if (list[j].e > now) shown.unshift(list[j]);
        html = shown.map(function (c) { return safeHTML(c.text); }).join('<br>');
      }
      if (t.kind === 'mkv' && !this.fetchTick) {
        var self = this;
        this.fetchTick = setTimeout(function () { self.fetchTick = null; self.fetchAround(false); }, 2000);
      }
    }
    if (html !== this.lastHTML) {
      this.lastHTML = html;
      this.overlay.innerHTML = html ? '<span>' + html + '</span>' : '';
    }
  };

  CS.Subs.prototype.stop = function () {
    this.gen = (this.gen || 0) + 1;
    this.tracks = [];
    this.current = null;
    this.item = null;
    this.lastHTML = '';
    this.overlay.innerHTML = '';
  };

  // MARK: - The settings dialogs

  /// Size, background, colour and position: each row changes when pressed.
  CS.Subs.styleDialog = function (onChange) {
    var rows = [['size', 'Size'], ['bg', 'Background'], ['color', 'Colour'], ['pos', 'Position']];
    var box = h('div', { class: 'dialog menu' });
    function build() {
      var st = style();
      box.innerHTML = '';
      box.appendChild(h('div', { class: 'dialog-box' }, [
        h('h2', { text: 'Subtitle style' }),
        h('div', { class: 'menu-list' }, rows.map(function (r, i) {
          var opts = STYLE_OPTIONS[r[0]];
          var cur = opts.filter(function (o) { return o[0] === st[r[0]]; })[0] || opts[0];
          return h('button', { class: 'btn f menu-item setting' + (i === 0 ? ' autofocus' : ''), 'data-row': r[0], onclick: function () {
            var idx = opts.indexOf(cur);
            st[r[0]] = opts[(idx + 1) % opts.length][0];
            CS.store.set('subStyle', st);
            build();
            onChange();
            CS.nav.focus(CS.$('[data-row="' + r[0] + '"]', box));
          } }, [h('span', { text: r[1] }), h('b', { text: cur[1] })]);
        })),
        h('p', { class: 'hint', text: 'Press OK to change a setting. Back closes this.' })
      ]));
    }
    build();
    document.body.appendChild(box);
    CS.nav.focusFirst(box);
    return box;
  };

  /// Earlier or later in steps of a quarter of a second.
  CS.Subs.timingDialog = function (subs, onChange) {
    var box = h('div', { class: 'dialog menu' });
    var value = h('div', { class: 'timing-value' });
    function show() {
      var d = subs.delay / 1000;
      value.textContent = d === 0 ? 'In time with the video' : (d > 0 ? 'Shown ' + d.toFixed(2).replace(/0$/, '') + ' s later'
                                                                  : 'Shown ' + (-d).toFixed(2).replace(/0$/, '') + ' s earlier');
    }
    var step = function (n) { return function () { subs.setDelay(subs.delay + n); show(); onChange(); }; };
    box.appendChild(h('div', { class: 'dialog-box' }, [
      h('h2', { text: 'Subtitle timing' }),
      value,
      h('div', { class: 'dialog-buttons' }, [
        h('button', { class: 'btn f', text: 'Earlier', onclick: step(-250) }),
        h('button', { class: 'btn f autofocus', text: 'Later', onclick: step(250) }),
        h('button', { class: 'btn f', text: 'Reset', onclick: function () { subs.setDelay(0); show(); onChange(); } })
      ]),
      h('p', { class: 'hint', text: 'If the words come before people speak, choose Later. Saved for this video.' })
    ]));
    show();
    document.body.appendChild(box);
    CS.nav.focusFirst(box);
    return box;
  };

  CS.Subs.parse = parse;
})();
