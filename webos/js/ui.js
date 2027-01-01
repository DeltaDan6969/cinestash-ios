/* Cinestash TV screens: Home, Movies, TV Shows, Search, Settings, detail pages, and the source
   and folder pickers. Screens sit on a stack in #main; Back goes down it. */
(function () {
  var h = CS.h, L = CS.library;
  var stack = [];          // [{ el, name, refresh }]
  var tab = 'home';

  // MARK: - Stack

  function show(screen, replace) {
    var main = CS.$('#main');
    remember();   // where Back returns to
    if (replace) { stack.forEach(function (s) { s.el.remove(); }); stack = []; }
    stack.forEach(function (s) { s.el.classList.add('hidden'); });
    stack.push(screen);
    main.appendChild(screen.el);
    if (screen.library) { screen.version = L.version(); screen.stamp = L.stamp(); }
    CS.$('#app').classList.toggle('detail', !!screen.detail);
    setTimeout(function () { CS.nav.focusFirst(screen.el); }, 0);
  }

  /// Draws a screen again. Home and the lists only when the library has changed, keeping your place.
  function renew(s) {
    if (!s || !s.refresh) return;
    if (!s.library) return s.refresh();
    if (s.version === L.version()) return;
    s.version = L.version();
    var now = L.stamp();
    if (s.stamp === now) return;
    s.stamp = now;
    var focus = CS.nav.current(), mine = focus && s.el.contains(focus);
    var at = mine ? focus : s.el._lastFocus, top = CS.nav.heading(s.el, 'y'), name, line = 0, index = -1, left = 0;
    if (at && s.el.contains(at)) {
      var box = at.closest('.strip, .grid, .hero');
      if (box) { name = box.className + rowName(box); line = CS.$$('.strip, .grid, .hero', s.el).indexOf(box); index = CS.$$('.f', box).indexOf(at); left = CS.nav.heading(box, 'x'); }
    }
    s.refresh();
    s.el.scrollTop = top;
    if (index < 0) { if (mine && !s.el.contains(focus)) CS.nav.focusFirst(s.el); return; }
    var boxes = CS.$$('.strip, .grid, .hero', s.el);
    var same = boxes.filter(function (b) { return b.className + rowName(b) === name; })[0] || boxes[Math.min(line, boxes.length - 1)];
    var items = same ? CS.$$('.f', same) : [], next = items[Math.min(index, items.length - 1)];
    if (same) same.scrollLeft = left;
    s.el._lastFocus = next || null;
    if (mine) { if (next) CS.nav.focus(next); else CS.nav.focusFirst(s.el); }
  }
  function rowName(box) { var t = box.parentElement && box.parentElement.querySelector('h3'); return '/' + (t ? t.textContent : ''); }

  function back() {
    if (CS.$$('.dialog').length) return closeDialog();
    if (stack.length > 1) {
      stack.pop().el.remove();
      var top = stack[stack.length - 1];
      top.el.classList.remove('hidden');
      CS.$('#app').classList.toggle('detail', !!top.detail);
      renew(top);
      var last = top.el._lastFocus;
      if (last && top.el.contains(last)) CS.nav.focus(last); else CS.nav.focusFirst(top.el);
      return;
    }
    if (tab !== 'home') return openTab('home');
    confirm('Close Cinestash?', 'Close', function () { window.close(); });
  }

  document.addEventListener('focusin', remember, true);
  function remember() {
    var c = CS.nav.current();
    var top = stack[stack.length - 1];
    if (c && top && top.el.contains(c)) top.el._lastFocus = c;
  }
  setInterval(remember, 500);

  function openTab(name) {
    if (name === 'settings' && L.profile().kids) name = 'home';
    tab = name;
    CS.$$('#side .navitem').forEach(function (b) { b.classList.toggle('active', b.getAttribute('data-tab') === name); });
    var make = { home: homeScreen, movies: moviesScreen, shows: showsScreen, search: searchScreen, settings: settingsScreen }[name];
    show(make(), true);
  }

  // MARK: - Dialogs

  function dialog(title, body, buttons) {
    var box = h('div', { class: 'dialog' }, [
      h('div', { class: 'dialog-box' }, [
        h('h2', { text: title }),
        body ? (typeof body === 'string' ? h('p', { text: body }) : body) : null,
        h('div', { class: 'dialog-buttons' }, buttons.map(function (b, i) {
          return h('button', { class: 'btn f' + (i === 0 ? ' autofocus primary' : ''), text: b.label,
                               onclick: function () { closeDialog(); if (b.action) b.action(); } });
        }))
      ])
    ]);
    box._returnTo = CS.nav.current();
    document.body.appendChild(box);
    CS.nav.focusFirst(box);
  }
  function closeDialog() {
    var d = CS.$$('.dialog').pop();
    if (!d) return;
    var back = d._returnTo;
    d.remove();
    if (back && document.body.contains(back)) CS.nav.focus(back); else CS.nav.focusFirst();
  }
  /// A list to choose one from; options are { label, on, value }.
  function menuPick(title, options, pick) {
    var box = h('div', { class: 'dialog menu' }, [h('div', { class: 'dialog-box' }, [
      h('h2', { text: title }),
      h('div', { class: 'menu-list scroll' }, options.map(function (o) {
        return h('button', { class: 'btn f menu-item' + (o.on ? ' on autofocus' : ''), onclick: function () { closeDialog(); pick(o.value); } },
          [h('span', { class: 'menu-check', html: o.on ? CS.icon('check') : '' }), h('span', { text: o.label })]);
      }))
    ])]);
    box._returnTo = CS.nav.current();
    document.body.appendChild(box);
    CS.nav.focusFirst(box);
  }
  function confirm(title, label, action) {
    dialog(title, null, [{ label: label, action: action }, { label: 'Cancel' }]);
  }

  // MARK: - Pieces

  function posterCard(entry, onClick) {
    var poster = CS.tmdb.image(entry.poster, 'w342');
    var p = entry.key && L.progress(entry.key);
    return h('div', { class: 'card poster f', onclick: onClick }, [
      poster ? CS.art(poster) : h('div', { class: 'noart' }, [h('span', { text: entry.title })]),
      L.isWatched(entry.key) ? h('div', { class: 'tick', html: CS.icon('check') }) : null,
      p && !p.watched && p.pos > 60 && p.dur ? h('div', { class: 'bar' }, [h('i', { style: { width: (p.pos / p.dur * 100) + '%' } })]) : null,
      entry.unwatched ? h('div', { class: 'count', text: String(entry.unwatched) }) : null,
      h('div', { class: 'caption' }, [h('b', { text: entry.title }), entry.year ? h('span', { text: String(entry.year) }) : null])
    ]);
  }

  /// A landscape card for Continue Watching: backdrop or episode picture with a progress bar.
  function wideCard(item) {
    var showInfo = item.show ? L.show(item.show) : null;
    var art = CS.tmdb.image(item.still, 'w780') || CS.tmdb.image(item.backdrop || (showInfo && showInfo.backdrop), 'w780');
    var p = L.progress(item.key);
    var title = showInfo ? showInfo.title : item.title;
    var sub = showInfo ? 'S' + item.season + ' · E' + item.episode + '  ' + item.title : (item.year || '');
    return h('div', { class: 'card wide f', onclick: function () { CS.player.play(item); } }, [
      art ? CS.art(art) : h('div', { class: 'noart' }),
      h('div', { class: 'shade' }),
      h('div', { class: 'caption' }, [h('b', { text: title }), h('span', { text: String(sub) }),
        p && p.dur && !p.watched ? h('em', { text: CS.formatLeft(p.dur - p.pos) }) : h('em', { text: 'Up next' })]),
      p && p.dur && !p.watched ? h('div', { class: 'bar' }, [h('i', { style: { width: (p.pos / p.dur * 100) + '%' } })]) : null
    ]);
  }

  function row(title, cards) {
    if (!cards.length) return null;
    return h('section', { class: 'row' }, [h('h3', { text: title }), h('div', { class: 'strip remember' + (cards[0].classList.contains('wide') ? ' wide-strip' : '') }, cards)]);
  }

  function screen(cls, children, extra) {
    var el = h('div', { class: 'screen ' + cls }, children);
    return Object.assign({ el: el }, extra || {});
  }

  function showEntry(s) {
    var eps = L.episodes(s.key);
    var unwatched = eps.filter(function (e) { return !L.isWatched(e.key); }).length;
    return Object.assign({}, s, { unwatched: unwatched, showKey: s.key, key: null });
  }

  // MARK: - Home

  function homeScreen() {
    var sc = screen('home', [], { library: true });
    var drawing = 0;
    /// The first time, the lower rows follow a moment later, so the page appears at once.
    function build(first) {
      var mine = ++drawing, all = L.movies();
      sc.el.innerHTML = '';
      if (L.isEmpty()) {
        sc.el.appendChild(h('div', { class: 'welcome' }, [
          h('img', { src: 'largeIcon.png', class: 'logo', alt: '' }),
          h('h1', { text: 'Welcome to Cinestash' }),
          h('p', { text: L.sources().length
            ? 'Add a folder with your movies or TV shows, then Cinestash finds everything in it.'
            : 'Connect your storage (Google Drive, OneDrive, Dropbox, Box or MEGA from your iPhone, a WebDAV server or an S3 bucket) and add the folders with your movies and shows.' }),
          h('button', { class: 'btn primary f autofocus', text: L.sources().length ? 'Add a folder' : 'Add a source',
                        onclick: function () { L.sources().length ? openTab('settings') : show(sourceTypeScreen()); } })
        ]));
        return;
      }
      var cont = L.continueWatching();
      var movies = all.slice().sort(function (a, b) { return b.added - a.added; }).slice(0, 30);
      var shows = L.shows().sort(function (a, b) { return b.added - a.added; }).slice(0, 30);
      // The banner changes every 10 seconds between what you're watching and well-rated films with art,
      // but not while you're on its buttons.
      var heroItems = cont.slice(0, 2).concat(all.filter(function (m) { return m.backdrop && !L.isWatched(m.key); })
        .sort(function (a, b) { return (b.rating || 0) - (a.rating || 0); }).slice(0, 6))
        .filter(function (x, i, all) { return all.indexOf(x) === i; });
      if (!heroItems.length && movies[0]) heroItems = [movies[0]];
      if (heroItems.length) {
        var heroAt = 0;
        var heroEl = hero(heroItems[0], heroItems.length, 0);
        sc.el.appendChild(heroEl);
        clearInterval(sc.heroTimer);
        if (heroItems.length > 1) sc.heroTimer = setInterval(function () {
          if (!document.body.contains(heroEl)) return clearInterval(sc.heroTimer);
          if (sc.el.scrollTop > 0 || heroEl.contains(document.activeElement) || heroEl.querySelector('.focused') || CS.player.isPlaying()) return;
          heroAt = (heroAt + 1) % heroItems.length;
          var next = hero(heroItems[heroAt], heroItems.length, heroAt);
          next.classList.add('fade-in');
          heroEl.replaceWith(next);
          heroEl = next;
        }, 10000);
      }
      function best(a, b) { return (b.rating || 0) - (a.rating || 0); }
      function some(list, least) { return list.length >= least ? list.slice(0, 20).map(movieCard) : []; }
      var fresh = all.filter(function (m) { return !L.isWatched(m.key); }).sort(best);
      var unstarted = fresh.filter(function (m) { return !L.resumeAt(m.key); });
      var make = {
        favourites: function () { return row('Favourites', CS.lists.favourites().map(libraryCard)); },
        'continue': function () { return row('Continue Watching', cont.map(wideCard)); },
        recent: function () { return row('Recently Watched', L.recentlyWatched().map(libraryCard)); },
        watchlist: function () { return row('Watchlist', CS.lists.watchlist().map(libraryCard)); },
        because: function () {
          var b = L.becauseYouWatched();
          return b ? row('Because you watched ' + b.title, b.movies.map(movieCard)) : null;
        },
        newMovies: function () { return row('Recently Added Movies', movies.map(movieCard)); },
        newShows: function () { return row('TV Shows', shows.map(showCard)); },
        premium: function () { return row('Unwatched in 4K & HDR', some(unstarted.filter(isPremium), 3)); },
        short: function () { return row('Short on Time', some(unstarted.filter(function (m) { return m.runtime && m.runtime <= 100; }), 3)); },
        topRated: function () { return row('Top Rated in Your Library', some(all.filter(function (m) { return m.rating >= 7; }).sort(best), 4)); },
        unwatched: function () { return row('Unwatched Movies', fresh.slice(0, 30).map(movieCard)); },
        // Film series, then the biggest genres.
        collections: function () { return L.collections().slice(0, 6).map(function (c) { return row(c.name, c.movies.map(movieCard)); }); },
        genres: function () {
          return L.genres(all).filter(function (g) { return g.count >= 4; }).slice(0, 6).map(function (g) {
            return row(g.name, all.filter(function (m) { return (m.genres || []).indexOf(g.name) >= 0; }).sort(best).slice(0, 30).map(movieCard));
          });
        }
      };
      CS.lists.homeRows().filter(function (r) { return !r.hidden; }).reduce(function (list, r) {
        return list.concat(make[r.id]());
      }, []).filter(Boolean).forEach(function (r, i) {
        if (!first || i < 3) sc.el.appendChild(r);
        else setTimeout(function () { if (drawing === mine) sc.el.appendChild(r); }, i * 40);
      });
    }
    build(true);
    sc.refresh = function () { build(false); };
    return sc;
  }

  function movieCard(m) { return posterCard(m, function () { show(movieScreen(m)); }); }
  function showCard(s) { return posterCard(showEntry(s), function () { show(showScreen(s.key)); }); }
  /// A card from Favourites, the Watchlist or Recently Watched: { kind, item in the library or null, entry }.
  function libraryCard(x) {
    if (!x.item) return posterCard(x.entry, function () { show(titleScreen(x.entry)); });
    return x.kind === 'show' ? showCard(x.item) : movieCard(x.item);
  }
  /// 4K, HDR or Dolby Vision, from the file's name. Same words as the iPhone app.
  function isPremium(m) {
    return /(^|[^a-z0-9])(2160p|4k|uhd|dv|dovi|hdr|hdr10|dolby[ .]vision)([^a-z0-9]|$)/i.test(m.name || '');
  }

  function iconButton(icon, label, fn) {
    return h('button', { class: 'btn f', onclick: fn }, [h('span', { class: 'icon', html: CS.icon(icon) }), label]);
  }
  /// Shows itself once TMDB says there is a trailer.
  function trailerButton(kind, id) {
    if (!id || !CS.trailer.available()) return null;
    var video = null;
    var b = iconButton('film', 'Trailer', function () { if (video) CS.trailer.open(video); });
    b.style.display = 'none';
    CS.tmdb.trailer(kind, id).then(function (v) { video = v; if (v) b.style.display = ''; }, function () {});
    return b;
  }
  /// redraw() draws the page again; the button keeps the focus.
  function watchlistButton(kind, x, redraw) {
    var on = CS.lists.onWatchlist(kind, x);
    var b = iconButton(on ? 'check' : 'plus', on ? 'On Watchlist' : 'Watchlist', function () {
      CS.toast(CS.lists.toggleWatchlist(kind, x) ? 'Added to your Watchlist.' : 'Removed from your Watchlist.');
      redraw('.watchlist');
    });
    b.classList.add('watchlist');
    return b;
  }
  function favouriteOption(kind, x) {
    var on = CS.lists.isFavourite(kind, x);
    return { label: on ? 'Remove from Favourites' : 'Add to Favourites', value: function () {
      CS.toast(CS.lists.toggleFavourite(kind, x) ? 'Added to Favourites on Home.' : 'Removed from Favourites.'); } };
  }
  function moreButton(title, options) {
    return iconButton('more', 'More', function () { menuPick(title, options().filter(Boolean), function (fn) { fn(); }); });
  }

  function hero(item, count, at) {
    var showInfo = item.show ? L.show(item.show) : null;
    var info = showInfo || item;
    var art = CS.tmdb.image(info.backdrop, 'w1280');
    var resume = L.resumeAt(item.key);
    return h('div', { class: 'hero' }, [
      art ? h('img', { class: 'backdrop', src: art, alt: '' }) : null,
      h('div', { class: 'hero-shade' }),
      h('div', { class: 'hero-text' }, [
        h('h1', { text: info.title }),
        h('div', { class: 'meta' }, metaLine(info, item)),
        h('p', { class: 'overview', text: (showInfo ? item.overview || info.overview : info.overview) || '' }),
        h('div', { class: 'buttons' }, [
          h('button', { class: 'btn primary f', onclick: function () { CS.player.play(item); } },
            [h('span', { class: 'icon', html: CS.icon('play') }), resume ? 'Resume · ' + CS.formatLeft((L.progress(item.key).dur || 0) - resume) :
              (showInfo ? 'Play S' + item.season + ' E' + item.episode : 'Play')]),
          h('button', { class: 'btn f', text: 'Details', onclick: function () {
            show(showInfo ? showScreen(item.show) : movieScreen(item)); } })
        ])
      ]),
      count > 1 ? h('div', { class: 'hero-dots' }, Array.apply(null, Array(count)).map(function (_, i) { return h('i', { class: i === at ? 'on' : '' }); })) : null
    ]);
  }

  function metaLine(info, item) {
    var parts = [];
    if (info.year) parts.push(String(info.year));
    if (info.rating) parts.push({ html: CS.icon('star', 'star') + ' ' + info.rating });
    if (item && item.runtime) parts.push(CS.formatRuntime(item.runtime));
    if (info.genres && info.genres.length) parts.push(info.genres.slice(0, 3).join(', '));
    return parts.map(function (p) { return typeof p === 'string' ? h('span', { text: p }) : h('span', { html: p.html }); });
  }

  // MARK: - Movies & shows

  var sorts = [
    { name: 'Recently added', fn: function (a, b) { return b.added - a.added; } },
    { name: 'Title', fn: function (a, b) { return String(a.title).localeCompare(String(b.title)); } },
    { name: 'Release year', fn: function (a, b) { return (b.year || 0) - (a.year || 0); } },
    { name: 'Rating', fn: function (a, b) { return (b.rating || 0) - (a.rating || 0); } }
  ];

  function gridScreen(cls, title, getList, open) {
    var sortIndex = CS.store.get('sort.' + cls, 0);
    var unwatchedOnly = false, genre = null, decade = null;
    var grid = h('div', { class: 'grid' });
    var genreBtn = h('button', { class: 'btn small f', onclick: function () {
      var gs = L.genres(getList());
      menuPick('Genre', [{ label: 'All genres', on: !genre, value: null }].concat(gs.map(function (g) {
        return { label: g.name + ' (' + g.count + ')', on: genre === g.name, value: g.name }; })), function (v) { genre = v; fill(); });
    } });
    var yearBtn = h('button', { class: 'btn small f', onclick: function () {
      var ds = {};
      getList().forEach(function (x) { if (x.year) ds[Math.floor(x.year / 10) * 10] = (ds[Math.floor(x.year / 10) * 10] || 0) + 1; });
      menuPick('Years', [{ label: 'All years', on: !decade, value: null }].concat(Object.keys(ds).sort().reverse().map(function (d) {
        return { label: d + 's (' + ds[d] + ')', on: decade === +d, value: +d }; })), function (v) { decade = v; fill(); });
    } });
    var sortBtn = h('button', { class: 'btn small f', onclick: function () {
      sortIndex = (sortIndex + 1) % sorts.length; CS.store.set('sort.' + cls, sortIndex); fill(); } });
    var filterBtn = h('button', { class: 'btn small f', onclick: function () { unwatchedOnly = !unwatchedOnly; fill(); } });
    var count = h('span', { class: 'count-label' });
    function fill() {
      sortBtn.textContent = 'Sort: ' + sorts[sortIndex].name;
      filterBtn.textContent = unwatchedOnly ? 'Showing: Unwatched' : 'Showing: All';
      genreBtn.textContent = genre || 'Genre: All';
      yearBtn.textContent = decade ? decade + 's' : 'Years: All';
      genreBtn.classList.toggle('active', !!genre);
      yearBtn.classList.toggle('active', !!decade);
      var list = getList().filter(function (x) { return !unwatchedOnly || (x.unwatched !== undefined ? x.unwatched > 0 : !L.isWatched(x.key)); })
        .filter(function (x) { return !genre || (x.genres || []).indexOf(genre) >= 0; })
        .filter(function (x) { return !decade || (x.year >= decade && x.year < decade + 10); })
        .sort(sorts[sortIndex].fn);
      count.textContent = list.length + (list.length === 1 ? ' title' : ' titles');
      grid.innerHTML = '';
      list.forEach(function (x, i) {
        var card = posterCard(x, function () { open(x); });
        if (i === 0) card.classList.add('autofocus');
        grid.appendChild(card);
      });
      if (!list.length) grid.appendChild(h('p', { class: 'empty', text: genre || decade || unwatchedOnly ? 'Nothing matches these filters.' : 'Nothing here yet. Add folders in Settings.' }));
    }
    fill();
    return screen(cls, [h('header', { class: 'bar-top' }, [h('h1', { text: title }), count, sortBtn, genreBtn, yearBtn, filterBtn]), grid],
                  { refresh: fill, library: true });
  }

  function moviesScreen() {
    return gridScreen('movies', 'Movies', L.movies, function (m) { show(movieScreen(m)); });
  }
  function showsScreen() {
    return gridScreen('shows', 'TV Shows', function () { return L.shows().map(showEntry); },
                      function (s) { show(showScreen(s.showKey)); });
  }

  /// A film or show on the Watchlist (or found in Search) that isn't in the library.
  function titleScreen(x) {
    var sc = screen('detail', [], { detail: true });
    function build(focus) {
      sc.el.innerHTML = '';
      detailBackdrop(x.backdrop).forEach(function (n) { if (n) sc.el.appendChild(n); });
      var poster = CS.tmdb.image(x.poster, 'w500'), list = watchlistButton(x.kind, x, build);
      list.classList.add('primary', 'autofocus');
      sc.el.appendChild(h('div', { class: 'movie-body' }, [
        h('div', { class: 'movie-main' }, [
          h('h1', { text: x.title }),
          h('div', { class: 'movie-meta' }, [x.year ? h('span', { text: String(x.year) }) : null, h('span', { text: x.kind === 'show' ? 'TV show' : 'Film' }),
            h('span', { class: 'badge', text: 'Not in your library' })]),
          h('div', { class: 'buttons' }, [list, trailerButton(x.kind, x.tmdbID)]),
          x.overview ? h('p', { class: 'overview', text: x.overview }) : null
        ]),
        poster ? h('img', { class: 'movie-poster', src: poster, alt: '' }) : null
      ]));
      if (typeof focus === 'string') CS.nav.focus(CS.$(focus, sc.el));
    }
    build();
    return sc;
  }

  function detailBackdrop(path) {
    var art = CS.tmdb.image(path, 'w1280');
    return [art ? h('img', { class: 'backdrop', src: art, alt: '' }) : null, h('div', { class: 'detail-shade' })];
  }

  function movieScreen(item) {
    var sc = screen('detail', [], { detail: true });
    function build(focus) {
      sc.el.innerHTML = '';
      var resume = L.resumeAt(item.key);
      var watched = L.isWatched(item.key);
      var prog = L.progress(item.key);
      var buttons = [
        h('button', { class: 'btn primary f autofocus', onclick: function () { CS.player.play(item); } },
          [h('span', { class: 'icon', html: CS.icon('play') }), resume ? 'Resume' : 'Play']),
        resume ? iconButton('restart', 'From the start', function () { CS.player.play(item, 0); }) : null,
        trailerButton('movie', item.tmdbID),
        watchlistButton('movie', item, build),
        iconButton(watched ? 'check' : 'eye', watched ? 'Watched' : 'Mark watched',
                function () { L.setWatched(item.key, !watched); build(); CS.nav.focusFirst(sc.el); }),
        moreButton(item.title, function () { return [favouriteOption('movie', item), L.versions(item).length > 1 ? { label: L.versions(item).length + ' versions…', value: function () {
          menuPick('Play which copy?', L.versions(item).map(function (v) {
            return { label: L.versionLabel(v), on: v.key === item.key, value: v };
          }), function (v) { if (!v || v.key === item.key) return; L.preferVersion(v); item = v; build(); CS.nav.focusFirst(sc.el); });
        } } : null,
          { label: 'File info', value: function () { fileInfo(item); } },
          CS.tmdb.hasKey() ? { label: 'Fix match', value: function () { fixMatch('movie', item.key, item.title, item.year); } } : null]; })
      ];
      var backdrop = CS.tmdb.image(item.backdrop, 'w1280');
      var poster = CS.tmdb.image(item.poster, 'w500');
      // Full-screen art: the backdrop, or the poster blurred when there is no backdrop.
      if (backdrop) sc.el.appendChild(h('img', { class: 'backdrop', src: backdrop, alt: '' }));
      else if (poster) sc.el.appendChild(h('img', { class: 'backdrop blurred', src: poster, alt: '' }));
      sc.el.appendChild(h('div', { class: 'detail-shade' }));
      var src = L.source(item.sourceID);
      var facts = [
        item.genres && item.genres.length ? ['Genres', item.genres.slice(0, 3).join(', ')] : null,
        item.cast && item.cast.length ? ['Starring', item.cast.slice(0, 4).join(', ')] : null,
        ['From', (src ? src.name : 'Unknown source') + (item.size ? ' · ' + (item.size / 1073741824).toFixed(1) + ' GB' : '') +
                 (item.subs && item.subs.length ? ' · Subtitles' : '')]
      ].filter(Boolean);
      var metaBits = [];
      if (item.year) metaBits.push(h('span', { text: String(item.year) }));
      if (item.runtime) metaBits.push(h('span', { text: CS.formatRuntime(item.runtime) }));
      if (item.rating) metaBits.push(h('span', { class: 'rating', html: CS.icon('star', 'star') + ' ' + item.rating }));
      if (watched) metaBits.push(h('span', { class: 'badge', text: 'Watched' }));
      sc.el.appendChild(h('div', { class: 'movie-body' }, [
        h('div', { class: 'movie-main' }, [
          h('h1', { text: item.title }),
          h('div', { class: 'movie-meta' }, metaBits),
          resume && prog.dur ? h('div', { class: 'resume-line' }, [
            h('div', { class: 'bar' }, [h('i', { style: 'width:' + Math.min(100, resume / prog.dur * 100) + '%' })]),
            h('span', { text: CS.formatLeft(prog.dur - resume) })
          ]) : null,
          h('div', { class: 'buttons' }, buttons),
          item.overview ? h('p', { class: 'overview', text: item.overview }) : null
        ]),
        poster && backdrop ? h('img', { class: 'movie-poster', src: poster, alt: '' }) : null,
        h('div', { class: 'facts' }, facts.map(function (f) {
          return h('div', { class: 'fact' }, [h('span', { text: f[0] }), h('b', { text: f[1] })]);
        }))
      ]));
      if (typeof focus === 'string') CS.nav.focus(CS.$(focus, sc.el));
    }
    build();
    sc.refresh = build;
    return sc;
  }

  function fileInfo(item) {
    var src = L.source(item.sourceID);
    var size = item.size ? (item.size / 1073741824).toFixed(2) + ' GB' : 'unknown size';
    dialog('File', h('div', { class: 'fileinfo' }, [
      h('p', { text: item.name }),
      h('p', { text: (src ? src.name : 'Unknown source') + ' · ' + item.path }),
      h('p', { text: size + (item.subs && item.subs.length ? ' · ' + item.subs.length + ' subtitle file(s)' : '') })
    ]), [{ label: 'OK' }]);
  }

  function showScreen(key) {
    var s = L.show(key);
    var sc = screen('detail show-detail', [], { detail: true });
    var season = null;
    function build(focus) {
      sc.el.innerHTML = '';
      var eps = L.episodes(key);
      var seasons = [];
      eps.forEach(function (e) { if (seasons.indexOf(e.season) < 0) seasons.push(e.season); });
      if (season === null || seasons.indexOf(season) < 0) {
        var next = eps.filter(function (e) { return !L.isWatched(e.key); })[0];
        season = next ? next.season : seasons[0];
      }
      var upNext = eps.filter(function (e) { return L.resumeAt(e.key); })[0] || eps.filter(function (e) { return !L.isWatched(e.key); })[0] || eps[0];
      detailBackdrop(s.backdrop).forEach(function (n) { if (n) sc.el.appendChild(n); });
      var list = h('div', { class: 'episodes' });
      eps.filter(function (e) { return e.season === season; }).forEach(function (e) {
        var p = L.progress(e.key);
        var still = CS.tmdb.image(e.still, 'w300');
        list.appendChild(h('div', { class: 'episode f', onclick: function () { CS.player.play(e); } }, [
          h('div', { class: 'still' }, [still ? h('img', { src: still, alt: '' }) : h('span', { text: 'E' + e.episode }),
            p && p.dur && !p.watched && p.pos > 60 ? h('div', { class: 'bar' }, [h('i', { style: { width: (p.pos / p.dur * 100) + '%' } })]) : null]),
          h('div', { class: 'ep-text' }, [
            h('b', { text: e.episode + '. ' + e.title }),
            h('span', { class: 'ep-meta', text: [e.runtime ? CS.formatRuntime(e.runtime) : '', e.airDate || ''].filter(Boolean).join(' · ') }),
            h('p', { text: e.overview || '' })
          ]),
          L.isWatched(e.key) ? h('div', { class: 'tick', html: CS.icon('check') }) : null
        ]));
      });
      var resume = upNext && L.resumeAt(upNext.key);
      sc.el.appendChild(h('div', { class: 'detail-body' }, [
        h('div', { class: 'detail-text' }, [
          h('h1', { text: s.title }),
          h('div', { class: 'meta' }, metaLine(s, null).concat([h('span', { text: seasons.length + (seasons.length === 1 ? ' season' : ' seasons') })])),
          h('p', { class: 'overview short', text: s.overview || '' }),
          h('div', { class: 'buttons' }, [
            upNext ? h('button', { class: 'btn primary f autofocus', onclick: function () { CS.player.play(upNext); } },
              [h('span', { class: 'icon', html: CS.icon('play') }), (resume ? 'Resume ' : 'Play ') + 'S' + upNext.season + ' E' + upNext.episode]) : null,
            trailerButton('show', s.tmdbID),
            watchlistButton('show', s, build),
            h('button', { class: 'btn f', text: 'Mark season watched', onclick: function () {
              eps.filter(function (e) { return e.season === season; }).forEach(function (e) { L.setWatched(e.key, true); });
              build(); } }),
            moreButton(s.title, function () { return [favouriteOption('show', s),
              CS.tmdb.hasKey() ? { label: 'Fix match', value: function () { fixMatch('show', key, s.title, s.year); } } : null]; })
          ]),
          h('div', { class: 'seasons remember' }, seasons.map(function (n) {
            var b = h('button', { class: 'chip f' + (n === season ? ' active' : ''), text: 'Season ' + n,
                                  onclick: function () { season = n; build(); CS.nav.focus(CS.$('.chip.active', sc.el)); } });
            return b;
          })),
          list
        ])
      ]));
      if (typeof focus === 'string') CS.nav.focus(CS.$(focus, sc.el));
    }
    build();
    sc.refresh = build;
    return sc;
  }

  // MARK: - Fix match

  /// Search TMDB and choose the right film or show when the wrong one was picked.
  function fixMatch(kind, key, title, year) {
    var input = textInput(title, 'text', kind === 'show' ? 'Show name' : 'Film title');
    input.classList.add('autofocus');
    var results = h('div', { class: 'match-list' });
    var status = h('p', { class: 'hint' });
    function run() {
      var q = input.value.trim();
      if (!q) return;
      status.textContent = 'Searching…';
      results.innerHTML = '';
      var y = /\b(19|20)\d{2}$/.exec(q);
      CS.tmdb.search(kind, y ? q.slice(0, -4).trim() : q, y ? +y[0] : undefined).then(function (list) {
        status.textContent = list.length ? 'Choose the right one:' : 'Nothing found. Try fewer words, or add the year at the end.';
        list.forEach(function (r) {
          var img = CS.tmdb.image(r.poster, 'w154');
          results.appendChild(h('button', { class: 'btn f match', onclick: function () {
            closeDialog();
            CS.toast('Updating…');
            L.applyMatch(kind, key, r.id).then(function () { CS.toast('Updated to ' + r.title + (r.year ? ' (' + r.year + ')' : '') + '.');
              var top = stack[stack.length - 1]; if (top && top.refresh) top.refresh(); },
                                              function (e) { CS.toast(e.message); });
          } }, [img ? h('img', { src: img, alt: '' }) : h('div', { class: 'noart' }),
                h('span', {}, [h('b', { text: r.title }), h('em', { text: r.year ? String(r.year) : '' }),
                               h('small', { text: (r.overview || '').slice(0, 140) + ((r.overview || '').length > 140 ? '…' : '') })])]));
        });
      }, function (e) { status.textContent = e.message; });
    }
    input.addEventListener('keydown', function (e) { if (e.keyCode === 13) run(); });
    dialog('Fix match', h('div', { class: 'fix-match' }, [
      h('div', { class: 'search-row' }, [input, h('button', { class: 'btn f', text: 'Search', onclick: run })]),
      status, results
    ]), [{ label: 'Cancel' }]);
    CS.nav.focus(input);
    run();
  }

  // MARK: - Search

  function searchScreen() {
    var input = h('input', { class: 'f search-input autofocus', type: 'text', placeholder: 'Search movies, shows and episodes' });
    var results = h('div', { class: 'grid' });
    var others = h('div', { class: 'others' });
    var timer = null, asked = 0;
    /// Films and shows that aren't in the library, to put on the Watchlist (not for a kids' profile).
    function more(q) {
      clearTimeout(timer);
      var mine = ++asked;
      others.innerHTML = '';
      if (q.length < 2 || !CS.tmdb.hasKey() || L.profile().kids) return;
      timer = setTimeout(function () {
        CS.tmdb.searchAll(q).then(function (list) {
          if (mine !== asked) return;
          var have = {};
          L.movies().forEach(function (m) { if (m.tmdbID) have['movie' + m.tmdbID] = true; });
          L.shows().forEach(function (s) { if (s.tmdbID) have['show' + s.tmdbID] = true; });
          list = list.filter(function (x) { return x.poster && !have[x.kind + x.tmdbID]; }).slice(0, 12);
          if (!list.length) return;
          others.appendChild(h('h3', { text: 'Not in your library' }));
          others.appendChild(h('div', { class: 'grid' }, list.map(function (x) { return posterCard(x, function () { show(titleScreen(x)); }); })));
        }, function () {});
      }, 500);
    }
    function run() {
      var q = input.value.trim().toLowerCase();
      results.innerHTML = '';
      more(q);
      if (q.length < 2) return;
      var movies = L.movies().filter(function (m) { return match(m, q); });
      var shows = L.shows().filter(function (s) { return match(s, q); });
      shows.forEach(function (s) { results.appendChild(posterCard(showEntry(s), function () { show(showScreen(s.key)); })); });
      movies.forEach(function (m) { results.appendChild(posterCard(m, function () { show(movieScreen(m)); })); });
      if (!movies.length && !shows.length) results.appendChild(h('p', { class: 'empty', text: 'Nothing in your library matches "' + input.value + '".' }));
    }
    function match(x, q) {
      return String(x.title).toLowerCase().indexOf(q) >= 0 ||
        (x.genres || []).some(function (g) { return g.toLowerCase().indexOf(q) >= 0; }) ||
        (x.cast || []).some(function (c) { return c.toLowerCase().indexOf(q) >= 0; });
    }
    input.addEventListener('input', run);
    return screen('search', [h('header', { class: 'bar-top' }, [h('h1', { text: 'Search' })]), input, results, others]);
  }

  // MARK: - Settings

  function field(label, input, hint) {
    return h('label', { class: 'field' }, [h('span', { text: label }), input, hint ? h('small', { text: hint }) : null]);
  }
  function textInput(value, type, placeholder) {
    return h('input', { class: 'f', type: type || 'text', value: value || '', placeholder: placeholder || '',
                        autocomplete: 'off', autocapitalize: 'off', spellcheck: 'false' });
  }

  /// Settings, Home rows: which rows Home shows, and in what order.
  function rowsScreen() {
    var sc = screen('settings', []);
    function build(focus) {
      sc.el.innerHTML = '';
      var rows = CS.lists.homeRows();
      function button(r, i, name, text, fn) {
        return h('button', { class: 'btn small f', 'data-at': r.id + name, text: text, onclick: function () { fn(); build(r.id + name); } });
      }
      sc.el.appendChild(h('header', { class: 'bar-top' }, [h('h1', { text: 'Home rows' })]));
      sc.el.appendChild(h('section', { class: 'panel' }, [
        h('p', { class: 'hint', text: 'A row only appears when there\'s something in it. Add Favourites and Watchlist titles from a film or show\'s page.' }),
        h('div', { class: 'list' }, rows.map(function (r, i) {
          return h('div', { class: 'list-row' + (r.hidden ? ' off' : '') }, [
            h('div', { class: 'list-text' }, [h('b', { text: r.title })]),
            button(r, i, 'up', 'Up', function () { CS.lists.moveRow(r.id, -1); }),
            button(r, i, 'down', 'Down', function () { CS.lists.moveRow(r.id, 1); }),
            button(r, i, 'show', r.hidden ? 'Hidden' : 'Showing', function () { CS.lists.hideRow(r.id, !r.hidden); })
          ]);
        })),
        h('button', { class: 'btn f', text: 'Reset to default', onclick: function () { CS.lists.resetRows(); build(); CS.nav.focusFirst(sc.el); } })
      ]));
      if (typeof focus === 'string') CS.nav.focus(CS.$('[data-at="' + focus + '"]', sc.el));
    }
    build();
    return sc;
  }

  /// Settings, online subtitles: the user's own free key from opensubtitles.com.
  function subtitlesPanel() {
    var c = CS.osubs.config(), own = CS.store.get('osubs', {});
    var key = textInput(own.key, 'text', CS.defaultOpenSubtitlesKey ? 'Using the built-in key' : 'OpenSubtitles API key');
    var user = textInput(c.user, 'text', 'Optional'), password = textInput(c.password, 'password', 'Optional');
    function save(after) {
      return CS.osubs.save({ key: key.value.trim(), user: user.value.trim(), password: password.value, language: c.language }).then(after, function (e) { CS.toast(e.message); });
    }
    var language = h('button', { class: 'btn f', text: 'Language: ' + CS.osubs.languageName(c.language), onclick: function () {
      menuPick('Subtitle language', CS.osubs.LANGUAGES.map(function (l) { return { label: l[1], on: l[0] === c.language, value: l[0] }; }), function (v) {
        c.language = v; language.textContent = 'Language: ' + CS.osubs.languageName(v); save(function () {}); });
    } });
    return h('section', { class: 'panel' }, [
      h('h2', { text: 'Online subtitles' }),
      h('p', { class: 'hint', text: 'Finds subtitles on opensubtitles.com while you watch. Make a free account there, then get a free API key at opensubtitles.com/consumers. Your username and password are optional and allow more downloads a day.' }),
      field('API key', key), field('Username', user), field('Password', password),
      h('div', { class: 'buttons' }, [
        h('button', { class: 'btn f', text: 'Save subtitles key', onclick: function () {
          save(function () {
            if (!CS.osubs.ready()) return CS.toast('Key removed.');
            CS.api.call('/osubs/test').then(function () { CS.toast('That works. While a film plays, open Subtitles and choose Search online.'); },
                                            function (e) { CS.toast(e.message); });
          });
        } }), language])
    ]);
  }

  function settingsScreen() {
    var sc = screen('settings', []);
    function build() {
      sc.el.innerHTML = '';
      var srcs = L.sources(), folders = L.folders();
      var tmdbInput = textInput(CS.store.get('tmdbKey', ''), 'text', CS.defaultTmdbKey ? 'Using the built-in key. Paste your own to change it.' : 'TMDB API key or read access token');
      sc.el.appendChild(h('header', { class: 'bar-top' }, [h('h1', { text: 'Settings' })]));
      sc.el.appendChild(CS.profiles.panel(build));
      var linked = CS.link.links();
      sc.el.appendChild(h('section', { class: 'panel' }, [
        h('h2', { text: 'Linked iPhones' }),
        h('p', { class: 'hint', text: linked.length
          ? 'These can control the TV from Cinestash on the iPhone (Settings, TV remote) and share what you\'ve watched with your main profile.'
          : 'Link your iPhone to use it as a remote and keyboard, and to carry on watching on either one.' }),
        h('div', { class: 'list' }, linked.map(function (l) {
          return h('div', { class: 'list-row' }, [h('div', { class: 'list-text' }, [h('b', { text: l.name || 'iPhone' }),
            h('span', { text: 'Linked ' + new Date(l.at || Date.now()).toLocaleDateString() })]),
            h('button', { class: 'btn small f', text: 'Unlink', onclick: function () {
              confirm('Unlink ' + (l.name || 'this iPhone') + '?', 'Unlink', function () { CS.link.remove(l.id); build(); }); } })]);
        }).concat([h('button', { class: 'btn f', text: 'Link an iPhone', onclick: function () { show(phoneScreen()); } })]))
      ]));
      sc.el.appendChild(h('section', { class: 'panel' }, [
        h('h2', { text: 'Sources' }),
        srcs.length ? null : h('p', { class: 'hint', text: 'No sources yet. Add the server or bucket where your videos are.' }),
        h('div', { class: 'list' }, srcs.map(function (s) {
          return h('div', { class: 'list-row' }, [
            h('div', { class: 'list-text' }, [h('b', { text: s.name }), h('span', { text: sourceDetail(s) })]),
            h('button', { class: 'btn small primary f', text: 'Add a folder', onclick: function () { show(browserScreen(s, '/')); } }),
            (s.type === 'webdav' || s.type === 's3') ? h('button', { class: 'btn small f', text: 'Edit', onclick: function () { show(sourceForm(s.type, s)); } }) : null,
            h('button', { class: 'btn small f', text: 'Remove', onclick: function () {
              confirm('Remove ' + s.name + '?', 'Remove', function () {
                L.removeSource(s.id).catch(function () {}); build(); CS.nav.focusFirst(sc.el); }); } })
          ]);
        })),
        h('button', { class: 'btn f' + (srcs.length ? '' : ' autofocus primary'), text: '+ Add a source', onclick: function () { show(sourceTypeScreen()); } })
      ]));
      sc.el.appendChild(h('section', { class: 'panel' }, [
        h('h2', { text: 'Library folders' }),
        folders.length ? null : h('p', { class: 'hint', text: 'Add a folder from one of your sources and Cinestash finds the movies and episodes in it.' }),
        h('div', { class: 'list' }, folders.map(function (f) {
          var src = L.source(f.sourceID);
          return h('div', { class: 'list-row' }, [
            h('div', { class: 'list-text' }, [h('b', { text: f.name }), h('span', { text: (src ? src.name : '?') + ' · ' + f.path })]),
            h('button', { class: 'btn small f', text: 'Remove', onclick: function () {
              confirm('Remove ' + f.name + ' from the library?', 'Remove', function () { L.removeFolder(f.id); build(); CS.nav.focusFirst(sc.el); }); } })
          ]);
        })),
        folders.length ? h('button', { class: 'btn f', text: L.isScanning() ? 'Scanning…' : 'Scan for new videos', onclick: function () { CS.app.scan(); } }) : null
      ]));
      sc.el.appendChild(h('section', { class: 'panel' }, [
        h('h2', { text: 'Posters and details (TMDB)' }),
        h('p', { class: 'hint', text: 'Get a free key at themoviedb.org, under Settings, then API. Either the API key or the read access token works.' }),
        field('TMDB key', tmdbInput),
        h('div', { class: 'buttons' }, [
          h('button', { class: 'btn f', text: 'Save key', onclick: function () {
            CS.store.set('tmdbKey', tmdbInput.value.trim());
            if (!tmdbInput.value.trim()) return CS.toast('Key removed.');
            CS.tmdb.test().then(function () { CS.toast('Key works. Fetching posters…'); CS.app.scan(); },
                                function (e) { CS.toast(e.message); });
          } }),
          h('button', { class: 'btn f', text: 'Fetch all details again', onclick: function () { L.refetchDetails(); CS.app.scanStatus(); } })
        ])
      ]));
      sc.el.appendChild(h('section', { class: 'panel' }, [
        h('h2', { text: 'Home' }),
        h('p', { class: 'hint', text: 'Choose which rows Home shows, and their order.' }),
        h('div', { class: 'buttons' }, [h('button', { class: 'btn f', text: 'Home rows', onclick: function () { show(rowsScreen()); } })])
      ]));
      sc.el.appendChild(subtitlesPanel());
      sc.el.appendChild(h('section', { class: 'panel' }, [
        h('h2', { text: 'About' }),
        h('p', { class: 'hint', text: 'Cinestash TV ' + CS.version + '. Videos play straight from your own storage; nothing is uploaded anywhere. Passwords stay on this TV.' })
      ]));
    }
    build();
    sc.refresh = build;
    // Keep the folder list and scan button up to date while a scan runs.
    L.onChange(function () {
      if (!document.body.contains(sc.el) || sc.el.classList.contains('hidden') || sc.el.contains(document.activeElement)) return;
      var f = CS.nav.current(), label = f && f.textContent;
      build();
      var again = CS.$$('.f', sc.el).filter(function (b) { return b.textContent === label; })[0];
      if (again) CS.nav.focus(again, true); else if (sc.el.contains(f) === false && f && !document.body.contains(f)) CS.nav.focusFirst(sc.el);
    });
    return sc;
  }

  var TYPE_NAMES = { webdav: 'WebDAV', s3: 'S3 bucket', gdrive: 'Google Drive', onedrive: 'OneDrive',
    dropbox: 'Dropbox', box: 'Box', mega: 'MEGA' };

  function sourceDetail(s) {
    if (s.type === 's3') return 'S3 bucket · ' + s.bucket;
    if (s.type === 'webdav') return 'WebDAV · ' + s.url;
    var who = s.detail || s.email || (s.folderHandle ? 'Shared folder link' : '');
    return TYPE_NAMES[s.type] + (who ? ' · ' + who : '');
  }

  /// After a new source connects: close the add pages and pick a folder from it.
  function finishAdd(saved, existing) {
    CS.toast('Connected to ' + saved.name + '.');
    while (stack.length > 1 && /\bform\b|\badd-source\b/.test(stack[stack.length - 1].el.className)) stack.pop().el.remove();
    var top = stack[stack.length - 1];
    top.el.classList.remove('hidden');
    if (top.refresh) top.refresh();
    if (!existing) show(browserScreen(saved, '/')); else CS.nav.focusFirst(top.el);
  }

  function sourceTypeScreen() {
    var pick = function (type) { return function () { show(type === 'phone' ? phoneScreen() : type === 'mega' ? megaForm() : sourceForm(type, null)); }; };
    var card = function (type, title, text, first) {
      return h('div', { class: 'type-card f' + (first ? ' autofocus' : ''), onclick: pick(type) }, [h('b', { text: title }), h('p', { text: text })]);
    };
    return screen('settings add-source', [
      h('header', { class: 'bar-top' }, [h('h1', { text: 'Add a source' })]),
      h('div', { class: 'type-cards' }, [
        card('phone', 'From my iPhone', 'Google Drive, OneDrive, Dropbox, Box, MEGA and every other account in the Cinestash iPhone app. Scan a code and they appear here.', true),
        card('mega', 'MEGA', 'Sign in with your MEGA e-mail and password, or open a shared folder link.')
      ]),
      h('div', { class: 'type-cards' }, [
        card('webdav', 'WebDAV server', 'Nextcloud, Synology or QNAP, pCloud, Koofr, Hetzner Storage Box, Seafile, rclone serve webdav, and others.'),
        card('s3', 'S3-compatible bucket', 'Amazon S3, Backblaze B2, Wasabi, Cloudflare R2, DigitalOcean Spaces, MinIO, iDrive e2, and others.')
      ])
    ]);
  }

  function megaForm() {
    var mode = 'account';
    var email = textInput('', 'email', 'you@example.com');
    var password = textInput('', 'password');
    var code = textInput('', 'text', 'Only if your account asks for one');
    var link = textInput('', 'url', 'https://mega.nz/folder/…#…');
    var name = textInput('', 'text', 'e.g. Films from Sam');
    var accountRows = h('div', { class: 'form' }, [field('E-mail', email), field('Password', password),
      field('Two-factor code', code, 'The 6-digit code from your authenticator app, if you use one.')]);
    var linkRows = h('div', { class: 'form hidden' }, [field('Folder link', link, 'Include everything after the # sign.'), field('Name', name)]);
    var toggle = h('button', { class: 'btn small f', text: 'Use a shared folder link instead', onclick: function () {
      mode = mode === 'account' ? 'link' : 'account';
      accountRows.classList.toggle('hidden', mode !== 'account');
      linkRows.classList.toggle('hidden', mode === 'account');
      toggle.textContent = mode === 'account' ? 'Use a shared folder link instead' : 'Sign in to my account instead';
    } });
    var status = h('p', { class: 'hint' });
    var go = h('button', { class: 'btn primary f', text: 'Connect', onclick: function () {
      var body = mode === 'account'
        ? { email: email.value.trim(), password: password.value, mfa: code.value.trim() }
        : { link: link.value.trim() };
      if (mode === 'account' && (!body.email || !body.password)) { status.textContent = 'Type your e-mail and password.'; return; }
      if (mode === 'link' && !body.link) { status.textContent = 'Paste the folder link.'; return; }
      status.className = 'hint';
      status.textContent = mode === 'account' ? 'Signing in to MEGA… (this can take a few seconds)' : 'Opening the folder…';
      CS.api.megaLogin(body).then(function (session) {
        var src = Object.assign({ type: 'mega' }, session);
        src.name = mode === 'account' ? 'MEGA' : (name.value.trim() || 'MEGA shared folder');
        src.detail = mode === 'account' ? session.email : 'Shared folder link';
        return L.saveSource(src).then(function (saved) {
          return CS.api.list(saved.id, '/').then(function () { status.textContent = ''; finishAdd(saved, false); });
        });
      }).catch(function (e) { status.className = 'hint error'; status.textContent = e.message; });
    } });
    return screen('settings form', [
      h('header', { class: 'bar-top' }, [h('h1', { text: 'Add MEGA' })]),
      h('div', { class: 'form' }, [accountRows, linkRows, h('div', { class: 'buttons' }, [go, toggle]), status])
    ]);
  }

  /// Shows a QR code for the Cinestash iPhone app, then adds whatever accounts it sends.
  function phoneScreen() {
    var qrBox = h('div', { class: 'qr' }, [h('p', { class: 'hint', text: 'Getting ready…' })]);
    var added = h('div', { class: 'list' });
    var status = h('p', { class: 'hint' });
    var done = h('button', { class: 'btn primary f autofocus', text: 'Done', onclick: function () { CS.api.pairStop(); back(); } });
    var sc = screen('settings add-source phone', [
      h('header', { class: 'bar-top' }, [h('h1', { text: 'Add from my iPhone' })]),
      h('div', { class: 'phone-pair' }, [
        qrBox,
        h('div', { class: 'phone-steps' }, [
          h('ol', {}, [
            h('li', { text: 'Make sure the iPhone is on the same Wi-Fi as the TV.' }),
            h('li', { text: 'Open the iPhone Camera and point it at this code.' }),
            h('li', { text: 'Tap the Cinestash link, choose any accounts to send, leave "Link this iPhone" on, then tap Send to TV.' })
          ]),
          status, added, h('div', { class: 'buttons' }, [done])
        ])
      ])
    ]);
    var stopped = false;
    function poll() {
      if (stopped) return;
      if (!document.body.contains(sc.el)) { stopped = true; CS.api.pairStop(); return; }
      CS.api.pairStatus().then(function (b) {
        (b.received || []).reduce(function (chain, src) {
          return chain.then(function () {
            var same = L.sources().filter(function (o) { return o.type === src.type && o.name === src.name && (o.detail || '') === (src.detail || ''); })[0];
            if (same) src.id = same.id;
            return L.saveSource(src).then(function () {
              added.appendChild(h('div', { class: 'list-row' }, [h('div', { class: 'list-text' }, [
                h('b', { text: (same ? 'Updated ' : 'Added ') + src.name }), h('span', { text: sourceDetail(src) })])]));
              status.textContent = 'Now choose Done, then Add a folder next to the new source to put its videos in your library.';
            });
          });
        }, Promise.resolve()).then(function () { setTimeout(poll, 1500); });
      }, function () { setTimeout(poll, 3000); });
    }
    CS.api.pairStart().then(function (p) {
      var host = (p.hosts || []).filter(function (a) { return a.indexOf('169.254.') !== 0; })[0] || (p.hosts || [])[0];
      if (!host) throw new Error('The TV isn\'t connected to a network.');
      var link = 'cinestash://tv?h=' + host + ':' + p.port + '&i=' + p.id + '&k=' + p.key;
      var qr = qrcode(0, 'M');
      qr.addData(link);
      qr.make();
      qrBox.innerHTML = qr.createSvgTag({ cellSize: 8, margin: 3, scalable: true });
      poll();
    }).catch(function (e) { qrBox.innerHTML = ''; status.className = 'hint error'; status.textContent = 'Couldn\'t get ready: ' + e.message; });
    return sc;
  }

  function sourceForm(type, existing) {
    var s = existing ? Object.assign({}, existing) : { type: type, pathStyle: true, region: 'us-east-1' };
    var inputs = {};
    var rows;
    if (type === 'webdav') {
      inputs.name = textInput(s.name, 'text', 'e.g. Home NAS');
      inputs.url = textInput(s.url, 'url', 'https://nas.local:5006/video');
      inputs.username = textInput(s.username);
      inputs.password = textInput(s.password, 'password');
      rows = [field('Name', inputs.name), field('Server address', inputs.url, 'The WebDAV address, including the port and folder if needed.'),
              field('User name', inputs.username), field('Password', inputs.password, 'Use an app password where your provider offers one.')];
    } else {
      inputs.name = textInput(s.name, 'text', 'e.g. Backblaze');
      inputs.endpoint = textInput(s.endpoint, 'url', 's3.eu-central-003.backblazeb2.com');
      inputs.region = textInput(s.region, 'text', 'us-east-1');
      inputs.bucket = textInput(s.bucket);
      inputs.prefix = textInput(s.prefix, 'text', 'optional, e.g. Movies');
      inputs.accessKey = textInput(s.accessKey);
      inputs.secretKey = textInput(s.secretKey, 'password');
      var pathBtn = h('button', { class: 'btn small f', type: 'button', onclick: function (e) {
        e.preventDefault(); s.pathStyle = !s.pathStyle; pathBtn.textContent = s.pathStyle ? 'Path-style addresses: On' : 'Path-style addresses: Off'; } });
      pathBtn.textContent = s.pathStyle !== false ? 'Path-style addresses: On' : 'Path-style addresses: Off';
      rows = [field('Name', inputs.name), field('Endpoint', inputs.endpoint), field('Region', inputs.region),
              field('Bucket', inputs.bucket), field('Folder in the bucket', inputs.prefix),
              field('Access key ID', inputs.accessKey), field('Secret access key', inputs.secretKey), pathBtn];
    }
    var status = h('p', { class: 'hint' });
    var saveBtn = h('button', { class: 'btn primary f', text: existing ? 'Save' : 'Connect', onclick: function () {
      Object.keys(inputs).forEach(function (k) { s[k] = inputs[k].value.trim(); });
      if (type === 'webdav' && !/^https?:\/\//i.test(s.url)) s.url = 'https://' + s.url;
      if (!s.name) s.name = type === 'webdav' ? (s.url.replace(/^https?:\/\//, '').split('/')[0]) : s.bucket;
      status.textContent = 'Connecting…';
      L.saveSource(s).then(function (saved) {
        return CS.api.list(saved.id, '/').then(function () {
          status.textContent = '';
          finishAdd(saved, existing);
        });
      }).catch(function (e) { status.textContent = 'Couldn\'t connect: ' + e.message; });
    } });
    return screen('settings form', [
      h('header', { class: 'bar-top' }, [h('h1', { text: (existing ? 'Edit ' : 'Add ') + (type === 'webdav' ? 'WebDAV server' : 'S3 bucket') })]),
      h('div', { class: 'form' }, rows.concat([h('div', { class: 'buttons' }, [saveBtn]), status]))
    ]);
  }

  function browserScreen(src, path) {
    var list = h('div', { class: 'list' }, [h('p', { class: 'hint', text: 'Loading…' })]);
    var sc = screen('settings browser', [
      h('header', { class: 'bar-top' }, [h('h1', { text: path === '/' ? src.name : path.split('/').pop() }), h('span', { class: 'count-label', text: path })]),
      h('div', { class: 'buttons' }, [
        h('button', { class: 'btn primary f autofocus', text: 'Add this folder to the library', onclick: function () {
          var f = L.addFolder(src.id, path);
          if (!f) return CS.toast('That folder is already in the library.');
          CS.toast('Added ' + f.name + '. Scanning…');
          openTab('settings');
          CS.app.scan();
        } })
      ]),
      list
    ]);
    CS.api.list(src.id, path).then(function (entries) {
      list.innerHTML = '';
      var dirs = entries.filter(function (e) { return e.folder && e.name.charAt(0) !== '.'; })
        .sort(function (a, b) { return a.name.localeCompare(b.name); });
      var videos = entries.filter(function (e) { return !e.folder && CS.videoExtensions.indexOf(CS.ext(e.name)) >= 0; });
      dirs.forEach(function (d) {
        list.appendChild(h('div', { class: 'list-row f folder', onclick: function () { show(browserScreen(src, d.path)); } },
          [h('span', { class: 'folder-icon', html: '<svg viewBox="0 0 24 24"><path d="M3 6h6l2 2h10v11H3z"/></svg>' }), h('div', { class: 'list-text' }, [h('b', { text: d.name })])]));
      });
      list.appendChild(h('p', { class: 'hint', text: videos.length ? videos.length + ' video(s) directly in this folder.' :
        (dirs.length ? '' : 'This folder is empty.') }));
    }, function (e) {
      list.innerHTML = '';
      list.appendChild(h('p', { class: 'hint error', text: 'Couldn\'t open this folder: ' + e.message }));
    });
    return sc;
  }

  CS.ui = {
    show: show, back: back, openTab: openTab, dialog: dialog, confirm: confirm,
    refresh: function () { var top = stack[stack.length - 1]; if (top && !top.el.contains(document.activeElement)) renew(top); },
    movie: function (m) { show(movieScreen(m)); },
    showPage: function (k) { show(showScreen(k)); }
  };
})();
