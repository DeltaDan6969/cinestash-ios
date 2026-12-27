/* Linked iPhones: the remote and keyboard, and watch progress shared both ways.
   The service passes on what an iPhone sends (encrypted with the key made when it was linked);
   this file acts on it and keeps the service's copy of the TV's progress up to date. */
(function () {
  var L = CS.library, S = CS.store;
  var K = CS.KEY;
  var KEYS = { up: K.UP, down: K.DOWN, left: K.LEFT, right: K.RIGHT, ok: K.OK, back: K.BACK,
               playpause: K.PLAYPAUSE, ff: K.FF, rw: K.RW, stop: K.STOP, red: K.RED, green: K.GREEN, yellow: K.YELLOW, blue: K.BLUE };
  var lastSent = '';
  var running = false;

  function links() { return S.get('links', []); }

  /// The same ID the iPhone uses: the TMDB number for films and episodes, otherwise the file name.
  function syncID(item) {
    if (item.kind === 'movie' && item.tmdbID) return 'm:' + item.tmdbID;
    var show = item.show && L.show(item.show);
    if (item.show && show && show.tmdbID && item.season != null && item.episode != null) return 'e:' + show.tmdbID + ':' + item.season + ':' + item.episode;
    return 'f:' + String(item.name || '').toLowerCase();
  }

  /// The main profile's progress, by sync ID: { p, d, w, u (ms) }.
  function snapshot() {
    var progress = S.get('progress', {});
    var out = {};
    Object.keys(progress).forEach(function (k) {
      var item = L.item(k), p = progress[k];
      if (!item || !p) return;
      out[syncID(item)] = { p: p.pos || 0, d: p.dur || 0, w: !!p.watched, u: p.at || 0 };
    });
    return out;
  }

  function pushSnapshot() {
    var items = snapshot();
    var text = JSON.stringify(items);
    if (text === lastSent) return;
    lastSent = text;
    CS.api.post('/progress', { items: items }).catch(function () { lastSent = ''; });
  }

  /// Newer changes from the iPhone win. Only the TV's main profile is shared.
  function merge(remote) {
    var key = 'progress';
    var progress = S.get(key, {});
    var byID = {};
    L.allItems().forEach(function (i) { byID[syncID(i)] = i; });
    var changed = 0;
    Object.keys(remote || {}).forEach(function (id) {
      var r = remote[id], item = byID[id];
      if (!item || !r || typeof r.u !== 'number') return;
      var mine = progress[item.key];
      if (mine && (mine.at || 0) >= r.u - 1000) return;
      progress[item.key] = { pos: r.w ? 0 : r.p, dur: r.d || (mine && mine.dur) || 0, at: r.u, watched: !!r.w };
      changed++;
    });
    if (!changed) return;
    S.set(key, progress);
    if (L.profile().id === 'main') L.useProfile('main');   // reloads progress and refreshes screens
  }

  function typeText(text) {
    var el = document.activeElement;
    if (!el || el.tagName !== 'INPUT') {
      el = CS.$('input.focused') || CS.$('.dialog input') || null;
      if (!el && !CS.player.isPlaying()) { CS.ui.openTab('search'); el = CS.$('.search-input'); }
    }
    if (!el) return;
    el.value = text;
    el.dispatchEvent(new Event('input', { bubbles: true }));
    if (CS.nav.current() !== el) CS.nav.focus(el);
  }

  function handle(e) {
    if (e.type === 'key') {
      var code = KEYS[e.key];
      if (e.key === 'home') { if (CS.player.isPlaying()) code = K.BACK; else { CS.ui.openTab('home'); return; } }
      if (!code) return;
      var target = document.activeElement && document.activeElement !== document.body ? document.activeElement : document;
      target.dispatchEvent(new KeyboardEvent('keydown', { keyCode: code, which: code, bubbles: true, cancelable: true }));
    } else if (e.type === 'text') {
      typeText(e.text);
    } else if (e.type === 'progress') {
      merge(e.items);
      lastSent = '';
      pushSnapshot();
    } else if (e.type === 'link') {
      var list = links().filter(function (l) { return l.id !== e.link.id; });
      list.push(e.link);
      S.set('links', list);
      CS.toast('iPhone linked. It can now be a remote and share what you watch.');
    }
  }

  function loop() {
    CS.api.call('/events').then(function (b) {
      (b.events || []).forEach(function (e) { try { handle(e); } catch (err) {} });
      setTimeout(loop, 50);
    }, function () { setTimeout(loop, 5000); });
  }

  CS.link = {
    start: function () {
      if (running) return;
      running = true;
      CS.api.post('/links', { links: links() }).catch(function () {});
      pushSnapshot();
      setInterval(pushSnapshot, 20000);
      var soon = null;
      L.onChange(function (what) {
        if (what !== 'progress' || L.profile().id !== 'main') return;
        clearTimeout(soon);
        soon = setTimeout(pushSnapshot, 300);
      });
      loop();
    },
    links: links,
    remove: function (id) {
      S.set('links', links().filter(function (l) { return l.id !== id; }));
      CS.api.post('/links', { links: links() }).catch(function () {});
    },
    syncID: syncID,
    _merge: merge, _snapshot: snapshot
  };
})();
