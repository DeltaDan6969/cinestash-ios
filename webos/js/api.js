/* Talks to the Cinestash background service (services/com.cinestash.tv.service).
   On the TV the service is started with a Luna call, which returns its port and a token that
   every request must carry. In a desktop browser (for testing) it's reached on the same port
   with the token from the page's ?token= parameter. */
(function () {
  var SERVICE = 'luna://com.cinestash.tv.service/';
  var base = null, token = null, starting = null, keepAliveBridge = null;
  var registered = false;

  function luna(method, params, onResult) {
    var bridge = new window.PalmServiceBridge();
    bridge.onservicecallback = function (text) {
      var result;
      try { result = JSON.parse(text); } catch (e) { result = { returnValue: false, errorText: text }; }
      onResult(result);
    };
    bridge.call(SERVICE + method, JSON.stringify(params || {}));
    return bridge;
  }

  CS.onTV = typeof window.PalmServiceBridge === 'function';

  function start() {
    if (starting) return starting;
    starting = new Promise(function (resolve, reject) {
      if (!CS.onTV) {
        var q = /[?&]token=([^&]+)/.exec(location.search);
        token = q ? decodeURIComponent(q[1]) : 'dev';
        base = 'http://127.0.0.1:9310';
        return resolve();
      }
      var done = false;
      luna('start', {}, function (r) {
        if (done) return;
        done = true;
        if (!r.returnValue) return reject(new Error(r.errorText || 'The Cinestash service didn\'t start.'));
        base = 'http://127.0.0.1:' + r.port;
        token = r.token;
        // Held open while the app runs, so webOS keeps the service going during playback.
        keepAliveBridge = luna('keepAlive', { subscribe: true }, function () {});
        resolve();
      });
      setTimeout(function () {
        if (!done) { done = true; reject(new Error('The Cinestash service didn\'t answer.')); }
      }, 15000);
    });
    starting.catch(function () { starting = null; });
    return starting;
  }

  function call(path, options) {
    return start().then(function () {
      options = options || {};
      options.headers = Object.assign({ 'X-Token': token }, options.headers || {});
      return fetch(base + path, options);
    }).then(function (res) {
      return res.json().then(function (body) {
        if (!res.ok) throw new Error(body.error || ('Error ' + res.status));
        return body;
      });
    });
  }

  /// Sends the sources (with their passwords) to the service. It keeps them in memory only.
  function register() {
    var sources = CS.library.sources().map(function (s) { return s; });
    return call('/sources', { method: 'POST', headers: { 'Content-Type': 'application/json' },
                              body: JSON.stringify({ sources: sources }) })
      .then(function () { registered = true; return CS.osubs.send().catch(function () {}); });
  }

  function post(path, body) {
    return call(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body || {}) });
  }

  /// Saves tokens the service refreshed (and MEGA sessions it renewed), so they survive a restart.
  function pullUpdates() {
    if (!registered) return Promise.resolve();
    return call('/updates').then(function (b) {
      Object.keys(b.updates || {}).forEach(function (id) { CS.library.patchSource(id, b.updates[id]); });
    }, function () {});
  }
  setInterval(pullUpdates, 60000);

  CS.api = {
    start: start,
    register: register,
    pullUpdates: pullUpdates,
    /// Signs in to MEGA: { email, password, mfa } or { link }. Resolves to the session fields.
    megaLogin: function (body) { return post('/mega/login', body).then(function (b) { return b.session; }); },
    /// Opens the receiver for accounts sent from the iPhone: { id, key, hosts, port }.
    pairStart: function () { return call('/pair/start'); },
    pairStatus: function () { return call('/pair/status'); },
    pairStop: function () { return call('/pair/stop').catch(function () {}); },
    /// [{ name, path, folder, size, modified }] for one folder.
    /// fresh: past any list the service keeps, for finding new videos.
    list: function (sourceID, path, fresh) {
      var go = function () {
        return call('/list?source=' + encodeURIComponent(sourceID) + '&path=' + encodeURIComponent(path || '/') + (fresh ? '&fresh=1' : ''));
      };
      return (registered ? go() : register().then(go)).then(function (b) { pullUpdates(); return b.items; }, function (e) {
        // The service may have restarted and forgotten the sources: send them once more.
        if (/Unknown source/.test(e.message)) return register().then(go).then(function (b) { return b.items; });
        throw e;
      });
    },
    /// The address the TV's player plays from.
    streamURL: function (sourceID, path) {
      return base + '/stream?source=' + encodeURIComponent(sourceID) + '&path=' + encodeURIComponent(path) +
        '&t=' + encodeURIComponent(token);
    },
    /// Subtitles from opensubtitles.com: the search for the app's own player, and one file (its number goes on the end).
    osubsSearchURL: function (query) { return base + '/osubs/search?' + query + '&t=' + encodeURIComponent(token); },
    osubsFileURL: function (id) { return base + '/osubs/file?t=' + encodeURIComponent(token) + '&id=' + (id || ''); },
    text: function (sourceID, path) {
      return start().then(function () { return fetch(CS.api.streamURL(sourceID, path)); })
        .then(function (r) { if (!r.ok) throw new Error('Error ' + r.status); return r.text(); });
    },
    ensureRegistered: function () { return registered ? Promise.resolve() : register(); },
    call: call,
    post: post,
    /// Subtitle tracks inside an MKV, and their lines between two times (milliseconds).
    subTracks: function (sourceID, path) {
      return call('/subs/tracks?source=' + encodeURIComponent(sourceID) + '&path=' + encodeURIComponent(path));
    },
    subLines: function (sourceID, path, track, from, to) {
      return call('/subs/lines?source=' + encodeURIComponent(sourceID) + '&path=' + encodeURIComponent(path) +
                  '&track=' + track + '&from=' + Math.floor(from) + '&to=' + Math.floor(to));
    }
  };
})();
