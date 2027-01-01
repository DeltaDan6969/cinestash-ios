/* The library: sources (WebDAV servers, S3 buckets), the folders added from them, the videos
   found in those folders, TMDB details, and watch progress. Kept in localStorage on the TV. */
(function () {
  var S = CS.store;
  var sources = S.get('sources', []);
  var folders = S.get('folders', []);
  var items = S.get('items', {});
  var shows = S.get('shows', {});
  // Profiles: each has its own watch progress. The first one ('main') keeps the original key.
  var profiles = S.get('profiles', [{ id: 'main', name: 'Me', color: 0 }]);
  var profileID = S.get('profile', 'main');
  if (!profiles.some(function (p) { return p.id === profileID; })) profileID = profiles[0].id;
  function progressKey() { return profileID === 'main' ? 'progress' : 'progress.' + profileID; }
  var progress = S.get(progressKey(), {});
  var listeners = [];
  function profile() { return profiles.filter(function (p) { return p.id === profileID; })[0] || profiles[0]; }
  var KIDS_GENRES = ['Family', 'Animation', 'Kids'];
  /// A kids' profile sees only films and shows that TMDB lists as family, animation or kids.
  function allowed(x) {
    if (!profile().kids) return true;
    var g = x.genres || (x.show && shows[x.show] && shows[x.show].genres) || [];
    return g.some(function (n) { return KIDS_GENRES.indexOf(n) >= 0; });
  }
  var scanning = false;

  function save(which) {
    if (!which || which === 'sources') S.set('sources', sources);
    if (!which || which === 'folders') S.set('folders', folders);
    if (!which || which === 'items') S.set('items', items);
    if (!which || which === 'shows') S.set('shows', shows);
    if (!which || which === 'progress') S.set(progressKey(), progress);
  }
  var version = 0, stamp = null;
  function changed(what) { version++; stamp = null; listeners.forEach(function (fn) { fn(what); }); }

  function showKey(title) { return String(title).toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim(); }

  /// The show's name for an episode: from the file name, or its folder ("Show/Season 1/01.mkv").
  function showTitleFor(parsed, path) {
    if (parsed.title && !/^\d+$/.test(parsed.title)) return parsed.title;
    var parts = path.split('/').filter(Boolean);
    parts.pop();
    var folder = parts.pop() || '';
    if (/^(season|series|staffel|saison)\s*\d+$|^s\d{1,2}$/i.test(folder)) folder = parts.pop() || folder;
    return CS.parseName(folder).title || folder || 'Unknown show';
  }

  function itemKey(sourceID, path) { return sourceID + '|' + path; }

  // MARK: - Scanning

  function walk(sourceID, root, onFile, onFolderDone) {
    var queue = [root], seen = 0;
    function next() {
      if (!queue.length || seen > 3000) return Promise.resolve();
      var path = queue.shift();
      seen++;
      return CS.api.list(sourceID, path, seen === 1).then(function (entries) {
        var subs = entries.filter(function (e) { return !e.folder && CS.subtitleExtensions.indexOf(CS.ext(e.name)) >= 0; });
        entries.forEach(function (e) {
          if (e.folder) { if (e.name.charAt(0) !== '.') queue.push(e.path); }
          else if (CS.videoExtensions.indexOf(CS.ext(e.name)) >= 0 && e.name.charAt(0) !== '.') {
            var base = CS.baseName(e.name).toLowerCase();
            e.subs = subs.filter(function (s) { return s.name.toLowerCase().indexOf(base) === 0; })
              .map(function (s) { return { path: s.path, name: s.name }; });
            onFile(e);
          }
        });
        if (onFolderDone) onFolderDone(seen, queue.length);
        return next();
      });
    }
    return next();
  }

  function scanFolder(folder, onStatus) {
    var found = {};
    return walk(folder.sourceID, folder.path, function (e) {
      var key = itemKey(folder.sourceID, e.path);
      found[key] = true;
      var existing = items[key];
      var parsed = CS.parseName(e.name);
      var item = existing || { key: key, added: e.modified || Date.now() };
      item.sourceID = folder.sourceID;
      item.folderID = folder.id;
      item.path = e.path;
      item.name = e.name;
      item.size = e.size;
      item.subs = e.subs;
      if (!existing || !item.locked) {
        item.kind = parsed.kind;
        item.season = parsed.season || null;
        item.episode = parsed.episode || null;
        item.year = parsed.year || null;
        if (parsed.kind === 'episode') {
          var title = showTitleFor(parsed, e.path);
          item.show = showKey(title);
          if (!shows[item.show]) shows[item.show] = { key: item.show, title: title, year: parsed.year || null };
          item.title = existing && existing.title && existing.tmdbTried ? existing.title : 'Episode ' + parsed.episode;
        } else {
          item.title = existing && existing.tmdbTried ? existing.title : parsed.title;
          item.show = null;
        }
      }
      items[key] = item;
    }, function (done, left) {
      if (onStatus) onStatus('Checking ' + folder.name + ' for new videos… ' + done + (done === 1 ? ' folder' : ' folders'));
    }).then(function () {
      // Only after a full listing: drop videos that are no longer there.
      Object.keys(items).forEach(function (k) {
        if (items[k].folderID === folder.id && !found[k]) delete items[k];
      });
    });
  }

  function cleanShows() {
    var used = {};
    Object.keys(items).forEach(function (k) { if (items[k].show) used[items[k].show] = true; });
    Object.keys(shows).forEach(function (k) { if (!used[k]) delete shows[k]; });
  }

  // MARK: - Copies of the same film

  function allMovies() {
    return Object.keys(items).map(function (k) { return items[k]; }).filter(function (i) { return i.kind === 'movie' && allowed(i); });
  }

  /// Copies share a group: the same TMDB film, or before TMDB has matched it the same title and year.
  function versionGroup(i) {
    if (i.tmdbID) return 'tmdb:' + i.tmdbID;
    return 'name:' + String(i.title || '').toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim() + '|' + (i.year || '');
  }

  function pickVersion(group, list, versions) {
    if (list.length === 1) return list[0];
    var chosen = versions[group];
    var byKey = list.filter(function (i) { return i.key === chosen; })[0];
    if (byKey) return byKey;
    var watched = list.filter(function (i) { return progress[i.key]; })
      .sort(function (a, b) { return (progress[b.key].at || 0) - (progress[a.key].at || 0); })[0];
    if (watched) return watched;
    return list.slice().sort(function (a, b) { return (b.size || 0) - (a.size || 0); })[0];
  }

  // MARK: - TMDB details

  function fetchDetails(onStatus) {
    if (!CS.tmdb.hasKey()) return Promise.resolve();
    var movies = Object.keys(items).map(function (k) { return items[k]; })
      .filter(function (i) { return i.kind === 'movie' && !i.tmdbTried; });
    var showList = Object.keys(shows).map(function (k) { return shows[k]; }).filter(function (s) { return !s.tmdbTried; });
    var total = movies.length + showList.length, done = 0;
    function status() { if (onStatus && total) onStatus('Fetching posters ' + (++done) + ' of ' + total + '…'); }

    var chain = Promise.resolve();
    movies.forEach(function (item) {
      chain = chain.then(function () {
        status();
        var find = item.fixedID ? CS.tmdb.movieDetails(item.fixedID, item.title, item.year) : CS.tmdb.findMovie(item.title, item.year);
        return find.then(function (m) {
          item.tmdbTried = true;
          if (m) Object.assign(item, m);
        }, function () {});
      });
    });
    showList.forEach(function (show) {
      chain = chain.then(function () {
        status();
        var find = show.fixedID ? CS.tmdb.showDetails(show.fixedID, show.title) : CS.tmdb.findShow(show.title, show.year);
        return find.then(function (s) {
          show.tmdbTried = true;
          if (s) Object.assign(show, s);
        }, function () {});
      });
    });
    // Episode names and pictures, one season at a time.
    chain = chain.then(function () {
      var seasons = {};
      Object.keys(items).forEach(function (k) {
        var i = items[k];
        if (i.kind !== 'episode' || i.tmdbTried) return;
        var show = shows[i.show];
        if (!show || !show.tmdbID) return;
        var sk = show.tmdbID + '/' + i.season;
        (seasons[sk] = seasons[sk] || { show: show, season: i.season, items: [] }).items.push(i);
      });
      var c = Promise.resolve();
      Object.keys(seasons).forEach(function (sk) {
        var group = seasons[sk];
        c = c.then(function () {
          return CS.tmdb.season(group.show.tmdbID, group.season).then(function (episodes) {
            group.items.forEach(function (i) {
              i.tmdbTried = true;
              var ep = episodes[i.episode];
              if (ep) { i.title = ep.title || i.title; i.overview = ep.overview; i.still = ep.still; i.runtime = ep.runtime; i.airDate = ep.airDate; }
            });
          }, function () { group.items.forEach(function (i) { i.tmdbTried = true; }); });
        });
      });
      return c;
    });
    return chain;
  }

  // MARK: - Public

  CS.library = {
    onChange: function (fn) { listeners.push(fn); },
    /// Something the screens show has changed (Favourites, the Watchlist, Home's rows).
    touch: function () { changed('lists'); },
    sources: function () { return sources.slice(); },
    source: function (id) { return sources.filter(function (s) { return s.id === id; })[0] || null; },
    saveSource: function (src) {
      if (!src.id) src.id = CS.uid();
      var i = sources.map(function (s) { return s.id; }).indexOf(src.id);
      if (i >= 0) sources[i] = src; else sources.push(src);
      save('sources');
      changed('sources');
      return CS.api.register().then(function () { return src; });
    },
    /// Updates saved fields (new tokens) without telling the screens or the service.
    patchSource: function (id, fields) {
      var src = CS.library.source(id);
      if (!src) return;
      Object.keys(fields).forEach(function (k) { src[k] = fields[k]; });
      save('sources');
    },
    removeSource: function (id) {
      sources = sources.filter(function (s) { return s.id !== id; });
      folders.filter(function (f) { return f.sourceID === id; }).forEach(function (f) { CS.library.removeFolder(f.id, true); });
      save();
      changed('sources');
      return CS.api.register();
    },
    folders: function () { return folders.slice(); },
    addFolder: function (sourceID, path) {
      if (folders.some(function (f) { return f.sourceID === sourceID && f.path === path; })) return null;
      var src = CS.library.source(sourceID);
      var name = path === '/' ? (src ? src.name : 'Folder') : path.split('/').filter(Boolean).pop();
      var folder = { id: CS.uid(), sourceID: sourceID, path: path, name: name };
      folders.push(folder);
      save('folders');
      changed('folders');
      return folder;
    },
    removeFolder: function (id, quiet) {
      folders = folders.filter(function (f) { return f.id !== id; });
      Object.keys(items).forEach(function (k) { if (items[k].folderID === id) delete items[k]; });
      cleanShows();
      if (!quiet) { save(); changed('items'); }
    },

    isScanning: function () { return scanning; },
    /// Lists every folder again, then fetches missing TMDB details. Calls onStatus with progress text.
    scan: function (onStatus) {
      if (scanning) return Promise.resolve();
      scanning = true;
      var errors = [];
      var before = {};
      Object.keys(items).forEach(function (k) { before[k] = true; });
      errors.added = 0;
      var chain = CS.api.ensureRegistered();
      folders.forEach(function (f) {
        chain = chain.then(function () {
          return scanFolder(f, onStatus).catch(function (e) { errors.push(f.name + ': ' + e.message); });
        });
      });
      return chain.then(function () {
        errors.added = Object.keys(items).filter(function (k) { return !before[k]; }).length;
        cleanShows();
        save('items'); save('shows');
        changed('items');
        return fetchDetails(onStatus);
      }).then(function () {
        save('items'); save('shows');
        scanning = false;
        changed('items');
        if (onStatus) onStatus(errors.length ? 'Couldn\'t read ' + errors.join('; ') : '');
        return errors;
      }, function (e) {
        scanning = false;
        if (onStatus) onStatus('Scan stopped: ' + e.message);
        throw e;
      });
    },
    refetchDetails: function () {
      Object.keys(items).forEach(function (k) { items[k].tmdbTried = false; });
      Object.keys(shows).forEach(function (k) { shows[k].tmdbTried = false; });
      return CS.library.scan();
    },

    /// "Fix match": use this TMDB entry for a film (kind 'movie', an item key) or a show (a show key).
    applyMatch: function (kind, key, tmdbID) {
      if (kind === 'movie') {
        var item = items[key];
        if (!item) return Promise.reject(new Error('This film is no longer in the library.'));
        return CS.tmdb.movieDetails(tmdbID, item.title, item.year).then(function (m) {
          ['overview', 'poster', 'backdrop', 'runtime', 'rating', 'genres', 'cast', 'collection'].forEach(function (f) { item[f] = null; });
          Object.assign(item, m);
          item.fixedID = tmdbID;
          item.tmdbTried = true;
          save('items');
          changed('items');
          return item;
        });
      }
      var show = shows[key];
      if (!show) return Promise.reject(new Error('This show is no longer in the library.'));
      return CS.tmdb.showDetails(tmdbID, show.title).then(function (d) {
        Object.assign(show, d);
        show.fixedID = tmdbID;
        show.tmdbTried = true;
        Object.keys(items).forEach(function (k) {
          var i = items[k];
          if (i.show === key) { i.tmdbTried = false; i.title = 'Episode ' + i.episode; i.still = null; i.overview = null; }
        });
        return fetchDetails();
      }).then(function () { save('items'); save('shows'); changed('items'); return show; });
    },

    /// Genres in the library, most common first: [{ name, count }].
    genres: function (list) {
      var counts = {};
      list.forEach(function (x) { (x.genres || []).forEach(function (g) { counts[g] = (counts[g] || 0) + 1; }); });
      return Object.keys(counts).map(function (g) { return { name: g, count: counts[g] }; })
        .sort(function (a, b) { return b.count - a.count || a.name.localeCompare(b.name); });
    },
    /// Film series with at least two films here: [{ name, movies }], films in release order.
    collections: function () {
      var groups = {};
      CS.library.movies().forEach(function (m) { if (m.collection) (groups[m.collection] = groups[m.collection] || []).push(m); });
      return Object.keys(groups).filter(function (n) { return groups[n].length > 1; }).map(function (n) {
        return { name: n, movies: groups[n].sort(function (a, b) { return (a.year || 0) - (b.year || 0); }) };
      }).sort(function (a, b) { return a.name.localeCompare(b.name); });
    },
    /// The film watched most recently, and unwatched films sharing its genres.
    becauseYouWatched: function () {
      var last = Object.keys(progress).filter(function (k) { return items[k] && items[k].kind === 'movie' && (items[k].genres || []).length; })
        .sort(function (a, b) { return progress[b].at - progress[a].at; })[0];
      if (!last) return null;
      var seed = items[last];
      var list = CS.library.movies().filter(function (m) { return m !== seed && !CS.library.isWatched(m.key); })
        .map(function (m) {
          var shared = (m.genres || []).filter(function (g) { return seed.genres.indexOf(g) >= 0; }).length;
          return { m: m, score: shared * 10 + (m.rating || 0) + (m.collection && m.collection === seed.collection ? 30 : 0) };
        })
        .filter(function (x) { return x.score >= 10; })
        .sort(function (a, b) { return b.score - a.score; })
        .map(function (x) { return x.m; });
      return list.length ? { title: seed.title, movies: list.slice(0, 20) } : null;
    },

    // MARK: Profiles
    profiles: function () { return profiles.slice(); },
    profile: profile,
    allowed: allowed,
    useProfile: function (id) {
      if (!profiles.some(function (p) { return p.id === id; })) return;
      profileID = id;
      S.set('profile', id);
      progress = S.get(progressKey(), {});
      changed('items');
    },
    saveProfile: function (p) {
      if (!p.id) { p.id = 'p' + Date.now().toString(36); p.color = profiles.length % 6; profiles.push(p); }
      else profiles = profiles.map(function (x) { return x.id === p.id ? Object.assign(x, p) : x; });
      S.set('profiles', profiles);
      changed('profiles');
      return p;
    },
    deleteProfile: function (id) {
      if (id === 'main' || profiles.length < 2) return;
      profiles = profiles.filter(function (p) { return p.id !== id; });
      S.set('profiles', profiles);
      ['progress.', 'favourites.', 'watchlist.'].forEach(function (k) { localStorage.removeItem('cs.' + k + id); });
      if (profileID === id) CS.library.useProfile(profiles[0].id);
      changed('profiles');
    },

    item: function (key) { return items[key] || null; },
    /// Subtitles found online for this video: [{ id, language, label }], newest first.
    addOnlineSub: function (key, sub) {
      var it = items[key];
      if (!it) return;
      it.online = [sub].concat((it.online || []).filter(function (s) { return s.id !== sub.id; })).slice(0, 5);
      save('items');
    },
    /// Films and shows watched lately and not in Continue Watching, newest first: [{ kind, item }].
    recentlyWatched: function () {
      var going = {}, seen = {}, out = [], films = {};
      CS.library.continueWatching().forEach(function (i) { going[i.show || versionGroup(i)] = true; });
      CS.library.movies().forEach(function (m) { films[versionGroup(m)] = m; });
      Object.keys(progress).filter(function (k) { return items[k] && allowed(items[k]) && (progress[k].watched || progress[k].pos > 60); })
        .sort(function (a, b) { return (progress[b].at || 0) - (progress[a].at || 0); })
        .forEach(function (k) {
          var i = items[k], group = i.show || versionGroup(i);
          if (going[group] || seen[group] || out.length >= 20) return;
          seen[group] = true;
          var x = i.show ? shows[i.show] : films[group];
          if (x) out.push({ kind: i.show ? 'show' : 'movie', item: x });
        });
      return out;
    },
    allItems: function () { return Object.keys(items).map(function (k) { return items[k]; }); },
    show: function (key) { return shows[key] || null; },
    /// Films, one per film: copies of the same film (another quality, another folder or storage)
    /// show once, like on the iPhone. The copy shown is the one chosen with Versions, else the one
    /// last watched, else the biggest file.
    movies: function () {
      var groups = {};
      allMovies().forEach(function (i) { var g = versionGroup(i); (groups[g] = groups[g] || []).push(i); });
      var versions = S.get('versions') || {};
      return Object.keys(groups).map(function (g) { return pickVersion(g, groups[g], versions); });
    },
    /// Every copy of this film, biggest file first.
    versions: function (item) {
      var g = versionGroup(item);
      return allMovies().filter(function (i) { return versionGroup(i) === g; })
        .sort(function (a, b) { return (b.size || 0) - (a.size || 0); });
    },
    /// Always play this copy of the film (from the film page's Versions button).
    preferVersion: function (item) {
      var pref = S.get('versions') || {};
      pref[versionGroup(item)] = item.key;
      S.set('versions', pref);
      changed('items');
    },
    /// "4K · HDR · Atmos", from the file name, to tell copies apart.
    versionLabel: function (item) {
      var n = ' ' + (item.name || '').toLowerCase().replace(/[^a-z0-9+]+/g, ' ') + ' ';
      function has() { for (var k = 0; k < arguments.length; k++) if (n.indexOf(' ' + arguments[k] + ' ') >= 0) return true; return false; }
      var parts = [];
      if (has('2160p', '4k', 'uhd')) parts.push('4K');
      else if (has('1080p', '1080i')) parts.push('1080p');
      else if (has('720p')) parts.push('720p');
      else if (has('480p', '576p', 'dvd')) parts.push('SD');
      if (has('dv', 'dovi', 'dolbyvision')) parts.push('Dolby Vision');
      else if (has('hdr10+', 'hdr10plus')) parts.push('HDR10+');
      else if (has('hdr', 'hdr10')) parts.push('HDR');
      if (has('atmos')) parts.push('Atmos');
      if (has('remux')) parts.push('Remux');
      var src = CS.library.source(item.sourceID);
      if (!parts.length) parts.push(item.size ? (item.size / 1073741824).toFixed(1) + ' GB' : 'Copy');
      return parts.join(' · ') + (src ? '  —  ' + src.name : '');
    },
    shows: function () {
      var latest = {};
      Object.keys(items).forEach(function (k) {
        var i = items[k];
        if (i.show) latest[i.show] = Math.max(latest[i.show] || 0, i.added || 0);
      });
      return Object.keys(shows).map(function (k) { var s = shows[k]; s.added = latest[k] || 0; return s; }).filter(allowed);
    },
    episodes: function (showKey) {
      return Object.keys(items).map(function (k) { return items[k]; })
        .filter(function (i) { return i.show === showKey; })
        .sort(function (a, b) { return (a.season - b.season) || (a.episode - b.episode); });
    },
    /// Changes whenever anything the screens show from the library does.
    stamp: function () { return stamp || (stamp = JSON.stringify([items, shows, progress, profile(), CS.lists.stamp()])); },
    version: function () { return version; },
    isEmpty: function () { return !Object.keys(items).length; },

    // MARK: Progress
    progress: function (key) { return progress[key] || null; },
    setProgress: function (key, position, duration) {
      if (!duration || !isFinite(duration)) return;
      // Watched once nearly at the end (the credits); rewatching from the start keeps the tick.
      var finished = position / duration > 0.92 || (duration > 600 && duration - position < 120);
      var before = progress[key];
      var watched = finished || !!(before && before.watched && position < 60);
      progress[key] = { pos: finished ? 0 : position, dur: duration, at: Date.now(), watched: watched };
      save('progress');
      changed('progress');
    },
    setWatched: function (key, watched) {
      var p = progress[key] || { pos: 0, dur: 0 };
      p.watched = watched; p.pos = 0; p.at = Date.now();
      progress[key] = p;
      save('progress');
      changed('progress');
    },
    isWatched: function (key) { return !!(progress[key] && progress[key].watched); },
    resumeAt: function (key) {
      var p = progress[key];
      return p && !p.watched && p.pos > 60 ? p.pos : 0;
    },
    /// In-progress videos, then the next episode of shows watched lately.
    continueWatching: function () {
      var list = [], usedShows = {};
      Object.keys(progress).map(function (k) { return { key: k, p: progress[k] }; })
        .filter(function (x) { return items[x.key] && allowed(items[x.key]); })
        .sort(function (a, b) { return b.p.at - a.p.at; })
        .forEach(function (x) {
          var item = items[x.key];
          if (item.show && usedShows[item.show]) return;
          if (!x.p.watched && x.p.pos > 60) {
            list.push(item);
            if (item.show) usedShows[item.show] = true;
          } else if (x.p.watched && item.show) {
            var eps = CS.library.episodes(item.show);
            var i = eps.indexOf(item);
            var next = eps.slice(i + 1).filter(function (e) { return !CS.library.isWatched(e.key); })[0];
            if (next) { list.push(next); usedShows[item.show] = true; }
          }
        });
      return list.slice(0, 20);
    },
    nextEpisode: function (item) {
      if (!item.show) return null;
      var eps = CS.library.episodes(item.show);
      return eps[eps.indexOf(item) + 1] || null;
    }
  };
})();
