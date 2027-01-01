/* Favourites and the Watchlist (each profile has its own), which rows Home shows and in what order,
   trailers, and online subtitles. The same features as the iPhone app. */
(function () {
  var L = CS.library, S = CS.store;

  function key(name) { var id = L.profile().id; return name + (id === 'main' ? '' : '.' + id); }
  function get(name) { return S.get(key(name), []); }
  function put(name, list) { S.set(key(name), list); L.touch(); }

  // MARK: - Favourites: { kind, key, tmdbID }

  function sameFilm(e, m) { return e.key === m.key || !!(e.tmdbID && e.tmdbID === m.tmdbID); }
  function isFavourite(kind, x) {
    return get('favourites').some(function (e) { return e.kind === kind && (kind === 'show' ? e.key === x.key : sameFilm(e, x)); });
  }
  function toggleFavourite(kind, x) {
    var list = get('favourites'), on = isFavourite(kind, x);
    if (on) list = list.filter(function (e) { return !(e.kind === kind && (kind === 'show' ? e.key === x.key : sameFilm(e, x))); });
    else list.unshift({ kind: kind, key: x.key, tmdbID: x.tmdbID || null });
    put('favourites', list);
    return !on;
  }

  /// Finds films and shows quickly among many: resolves a saved entry to what's in the library now.
  function finder() {
    var byKey = {}, byID = {}, shows = {}, showID = {};
    L.movies().forEach(function (m) { byKey[m.key] = m; if (m.tmdbID) byID[m.tmdbID] = m; });
    L.shows().forEach(function (s) { shows[s.key] = s; if (s.tmdbID) showID[s.tmdbID] = s; });
    return function (e) {
      var x = e.kind === 'show' ? (e.tmdbID && showID[e.tmdbID]) || shows[e.key] : (e.tmdbID && byID[e.tmdbID]) || byKey[e.key];
      return x || null;
    };
  }

  function favourites() {
    var find = finder();
    return get('favourites').map(function (e) { return { kind: e.kind, item: find(e) }; }).filter(function (e) { return e.item; });
  }

  // MARK: - Watchlist: films and shows to watch, in the library or not

  function sameEntry(a, b) { return a.kind === b.kind && (a.tmdbID ? a.tmdbID === b.tmdbID : !b.tmdbID && a.key === b.key); }
  function entry(kind, x) {
    return { kind: kind, key: x.key || null, tmdbID: x.tmdbID || null, title: x.title, year: x.year || null, poster: x.poster || null,
             backdrop: x.backdrop || null, overview: x.overview || '' };
  }
  function onWatchlist(kind, x) {
    var e = entry(kind, x);
    return get('watchlist').some(function (w) { return sameEntry(w, e); });
  }
  function toggleWatchlist(kind, x) {
    var e = entry(kind, x), on = onWatchlist(kind, x);
    put('watchlist', on ? get('watchlist').filter(function (w) { return !sameEntry(w, e); }) : [e].concat(get('watchlist')));
    return !on;
  }
  /// [{ kind, item (in the library) or null, entry }]. A kids' profile sees only what its library has.
  function watchlist() {
    var find = finder(), kids = L.profile().kids;
    return get('watchlist').map(function (e) { return { kind: e.kind, item: find(e), entry: e }; })
      .filter(function (e) { return e.item || !kids; });
  }

  // MARK: - Home's rows

  var ROWS = [
    ['favourites', 'Favourites'], ['continue', 'Continue Watching'], ['recent', 'Recently Watched'], ['watchlist', 'Watchlist'],
    ['because', 'Because You Watched…'], ['newMovies', 'Recently Added Movies'], ['newShows', 'TV Shows'],
    ['premium', 'Unwatched in 4K & HDR'], ['short', 'Short on Time'], ['topRated', 'Top Rated in Your Library'],
    ['unwatched', 'Unwatched Movies'], ['collections', 'Film Series'], ['genres', 'Genres']
  ];
  function homeRows() {
    var saved = S.get('homeRows', []).filter(function (r) { return ROWS.some(function (b) { return b[0] === r.id; }); });
    // A row added in a later version goes in its usual place.
    ROWS.forEach(function (b, i) {
      if (!saved.some(function (r) { return r.id === b[0]; })) saved.splice(Math.min(i, saved.length), 0, { id: b[0], hidden: false });
    });
    return saved.map(function (r) {
      return { id: r.id, hidden: !!r.hidden, title: ROWS.filter(function (b) { return b[0] === r.id; })[0][1] };
    });
  }
  function saveRows(rows) { S.set('homeRows', rows.map(function (r) { return { id: r.id, hidden: r.hidden }; })); L.touch(); }

  CS.lists = {
    stamp: function () { return [get('favourites'), get('watchlist'), S.get('homeRows', [])]; },
    isFavourite: isFavourite, toggleFavourite: toggleFavourite, favourites: favourites,
    onWatchlist: onWatchlist, toggleWatchlist: toggleWatchlist, watchlist: watchlist,
    homeRows: homeRows,
    moveRow: function (id, by) {
      var rows = homeRows(), i = rows.map(function (r) { return r.id; }).indexOf(id), to = i + by;
      if (i < 0 || to < 0 || to >= rows.length) return;
      rows.splice(to, 0, rows.splice(i, 1)[0]);
      saveRows(rows);
    },
    hideRow: function (id, hidden) { saveRows(homeRows().map(function (r) { if (r.id === id) r.hidden = hidden; return r; })); },
    resetRows: function () { S.set('homeRows', []); L.touch(); }
  };

  // MARK: - Trailers (in the TV's own YouTube app)

  CS.trailer = {
    /// An older app around these screens (Meta Quest) has no way to open one.
    available: function () { return CS.tmdb.hasKey() && (window.CSNative ? typeof window.CSNative.trailer === 'function' : true); },
    open: function (id) {
      function failed() { CS.toast('Couldn\'t open the trailer. Is the YouTube app on this TV?'); }
      if (window.CSNative) { if (window.CSNative.trailer(id) === false) failed(); return; }
      var page = 'https://www.youtube.com/tv?v=' + encodeURIComponent(id);
      if (!CS.onTV) { window.open(page); return; }
      var bridge = new window.PalmServiceBridge();
      bridge.onservicecallback = function (text) {
        var r = {};
        try { r = JSON.parse(text); } catch (e) { r = {}; }
        if (r.returnValue === false) failed();
      };
      bridge.call('luna://com.webos.applicationManager/launch', JSON.stringify({ id: 'youtube.leanback.v4', params: { contentTarget: page } }));
    }
  };

  // MARK: - Online subtitles (opensubtitles.com, with a free key)

  CS.osubs = {
    LANGUAGES: [['en', 'English'], ['es', 'Spanish'], ['fr', 'French'], ['de', 'German'], ['it', 'Italian'], ['pt-pt', 'Portuguese'],
      ['pt-br', 'Portuguese (Brazil)'], ['nl', 'Dutch'], ['pl', 'Polish'], ['ro', 'Romanian'], ['sv', 'Swedish'], ['no', 'Norwegian'], ['da', 'Danish'],
      ['fi', 'Finnish'], ['cs', 'Czech'], ['hu', 'Hungarian'], ['el', 'Greek'], ['tr', 'Turkish'], ['ru', 'Russian'], ['uk', 'Ukrainian'],
      ['ar', 'Arabic'], ['he', 'Hebrew'], ['hi', 'Hindi'], ['ja', 'Japanese'], ['ko', 'Korean'], ['zh-cn', 'Chinese']],
    config: function () {
      var c = Object.assign({ key: '', user: '', password: '', language: 'en' }, S.get('osubs', {}));
      c.key = c.key || CS.defaultOpenSubtitlesKey || '';
      return c;
    },
    save: function (c) { S.set('osubs', c); return CS.osubs.send(); },
    /// The background service makes the requests: a web page isn't allowed to.
    send: function () { return CS.api.post('/osubs/config', CS.osubs.config()); },
    ready: function () { return !!CS.osubs.config().key; },
    languageName: function (code) {
      return (CS.osubs.LANGUAGES.filter(function (l) { return l[0] === String(code).toLowerCase(); })[0] || [0, CS.languageName(code)])[1];
    },
    query: function (it) {
      var show = it.show ? L.show(it.show) : null;
      var q = { kind: show ? 'episode' : 'movie', tmdb: (show || it).tmdbID, season: show ? it.season : null, episode: show ? it.episode : null,
                query: (show || it).title };
      return Object.keys(q).filter(function (k) { return q[k]; }).map(function (k) { return k + '=' + encodeURIComponent(q[k]); }).join('&');
    },
    search: function (it) { return CS.api.call('/osubs/search?' + CS.osubs.query(it)).then(function (b) { return b.results; }); },
    label: function (r) { return CS.osubs.languageName(r.language) + ' · ' + r.release + (r.hearing ? ' · SDH' : ''); },
    /// Kept with the film, so they're in its list next time.
    remember: function (it, r) { L.addOnlineSub(it.key, { id: r.id, language: r.language, label: CS.osubs.label(r) }); }
  };
})();
