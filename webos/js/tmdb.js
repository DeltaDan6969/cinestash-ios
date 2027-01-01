/* Posters and details from TMDB, with the user's own free key (Settings). Accepts either the
   short "API key" or the long "API read access token" from themoviedb.org. */
(function () {
  var API = 'https://api.themoviedb.org/3';
  var IMG = 'https://image.tmdb.org/t/p/';

  function key() { return (CS.store.get('tmdbKey', '') || CS.defaultTmdbKey || '').trim(); }

  function get(path, params) {
    var k = key();
    var q = Object.keys(params || {}).filter(function (p) { return params[p] !== null && params[p] !== undefined && params[p] !== ''; })
      .map(function (p) { return encodeURIComponent(p) + '=' + encodeURIComponent(params[p]); });
    var headers = {};
    if (k.length > 40) headers.Authorization = 'Bearer ' + k; else q.push('api_key=' + encodeURIComponent(k));
    q.push('language=' + encodeURIComponent(CS.store.get('language', 'en-GB')));
    return fetch(API + path + '?' + q.join('&'), { headers: headers }).then(function (r) {
      if (r.status === 401) throw new Error('TMDB refused the key. Check it in Settings.');
      if (!r.ok) throw new Error('TMDB answered ' + r.status);
      return r.json();
    });
  }

  var trailers = {};
  function year(date) { return date && date.length >= 4 ? +date.slice(0, 4) : null; }

  CS.tmdb = {
    hasKey: function () { return !!key(); },
    image: function (path, size) { return path ? IMG + (size || 'w342') + path : null; },
    test: function () { return get('/configuration'); },

    /// The best match's details, ready to merge into a library item, or null.
    findMovie: function (title, y) {
      return get('/search/movie', { query: title, year: y }).then(function (r) {
        var m = (r.results || [])[0];
        if (!m && y) return get('/search/movie', { query: title }).then(function (r2) { return (r2.results || [])[0]; });
        return m;
      }).then(function (m) {
        if (!m) return null;
        return CS.tmdb.movieDetails(m.id, title, y);
      });
    },

    movieDetails: function (id, title, y) {
        return get('/movie/' + id, { append_to_response: 'credits,release_dates' }).then(function (d) {
          return {
            tmdbID: d.id, title: d.title || title, year: year(d.release_date) || y, overview: d.overview,
            poster: d.poster_path, backdrop: d.backdrop_path, runtime: d.runtime || null,
            rating: d.vote_average ? Math.round(d.vote_average * 10) / 10 : null,
            genres: (d.genres || []).map(function (g) { return g.name; }),
            cast: ((d.credits && d.credits.cast) || []).slice(0, 8).map(function (c) { return c.name; }),
            collection: d.belongs_to_collection ? d.belongs_to_collection.name : null
          };
        });
    },

    findShow: function (title, y) {
      return get('/search/tv', { query: title, first_air_date_year: y }).then(function (r) {
        var s = (r.results || [])[0];
        if (!s && y) return get('/search/tv', { query: title }).then(function (r2) { return (r2.results || [])[0]; });
        return s;
      }).then(function (s) {
        if (!s) return null;
        return CS.tmdb.showDetails(s.id, title);
      });
    },

    showDetails: function (id, title) {
        return get('/tv/' + id, { append_to_response: 'credits' }).then(function (d) {
          return {
            tmdbID: d.id, title: d.name || title, year: year(d.first_air_date), overview: d.overview,
            poster: d.poster_path, backdrop: d.backdrop_path,
            rating: d.vote_average ? Math.round(d.vote_average * 10) / 10 : null,
            genres: (d.genres || []).map(function (g) { return g.name; }),
            cast: ((d.credits && d.credits.cast) || []).slice(0, 8).map(function (c) { return c.name; })
          };
        });
    },

    /// Search results for "Fix match": [{ id, title, year, poster, overview }].
    search: function (kind, query, y) {
      return get(kind === 'show' ? '/search/tv' : '/search/movie', kind === 'show' ? { query: query, first_air_date_year: y } : { query: query, year: y })
        .then(function (r) {
          return (r.results || []).slice(0, 18).map(function (x) {
            return { id: x.id, title: x.title || x.name, year: year(x.release_date || x.first_air_date), poster: x.poster_path, overview: x.overview };
          });
        });
    },

    /// Films and shows by name, in the library or not: [{ kind, tmdbID, title, year, poster, backdrop, overview }].
    searchAll: function (query) {
      return get('/search/multi', { query: query }).then(function (r) {
        return (r.results || []).filter(function (x) { return x.media_type === 'movie' || x.media_type === 'tv'; }).map(function (x) {
          return { kind: x.media_type === 'tv' ? 'show' : 'movie', tmdbID: x.id, title: x.title || x.name,
                   year: year(x.release_date || x.first_air_date), poster: x.poster_path, backdrop: x.backdrop_path, overview: x.overview };
        });
      });
    },

    /// The best YouTube trailer's ID, or null. Same choice as the iPhone app.
    trailer: function (kind, id) {
      var k = kind + id;
      if (!trailers[k]) {
        trailers[k] = get((kind === 'show' ? '/tv/' : '/movie/') + id + '/videos', { include_video_language: 'en,null' }).then(function (r) {
          function score(v) { return (v.type === 'Trailer' ? 4 : 2) + (v.official ? 2 : 0) + (v.iso_639_1 === 'en' ? 1 : 0); }
          var best = (r.results || []).filter(function (v) { return v.site === 'YouTube' && (v.type === 'Trailer' || v.type === 'Teaser'); })
            .sort(function (a, b) { return score(b) - score(a); })[0];
          return best ? best.key : null;
        });
        trailers[k].catch(function () { delete trailers[k]; });
      }
      return trailers[k];
    },

    /// { episodeNumber: { title, overview, still, runtime, airDate } } for one season.
    season: function (showID, number) {
      return get('/tv/' + showID + '/season/' + number).then(function (d) {
        var out = {};
        (d.episodes || []).forEach(function (e) {
          out[e.episode_number] = { title: e.name, overview: e.overview, still: e.still_path, runtime: e.runtime || null, airDate: e.air_date };
        });
        return out;
      });
    }
  };
})();
