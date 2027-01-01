/* Cinestash TV: start-up, the side menu, and library scans. */
(function () {
  var h = CS.h;
  CS.version = '1.5.2';
  var statusTimer = null;

  var tabs = [
    { id: 'home', label: 'Home', icon: '<path d="M4 11 12 4l8 7v9h-5v-6H9v6H4z"/>' },
    { id: 'movies', label: 'Movies', icon: '<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M3 9h18M7 5v4M12 5v4M17 5v4"/>' },
    { id: 'shows', label: 'TV Shows', icon: '<rect x="3" y="6" width="18" height="12" rx="2"/><path d="M8 21h8M9 3l3 3 3-3"/>' },
    { id: 'search', label: 'Search', icon: '<circle cx="11" cy="11" r="6"/><path d="m16 16 4.5 4.5"/>' },
    { id: 'settings', label: 'Settings', icon: '<circle cx="12" cy="12" r="3"/><path d="M12 2v3M12 19v3M2 12h3M19 12h3M4.9 4.9 7 7M17 17l2.1 2.1M4.9 19.1 7 17M17 7l2.1-2.1"/>' }
  ];

  function setStatus(text) {
    var s = CS.$('#status');
    s.textContent = text || '';
    s.classList.toggle('show', !!text);
    clearTimeout(statusTimer);
    if (text && !CS.library.isScanning()) statusTimer = setTimeout(function () { s.classList.remove('show'); }, 6000);
  }

  CS.app = {
    scan: function (quiet) {
      if (CS.library.isScanning()) return quiet ? null : CS.toast('Already scanning.');
      setStatus('Checking for new videos…');
      return CS.library.scan(setStatus).then(function (errors) {
        if (!errors || !errors.length) setStatus('Library up to date');
        if (errors && errors.added) CS.toast(errors.added === 1 ? 'Found 1 new video.' : 'Found ' + errors.added + ' new videos.');
        CS.ui.refresh();
        var ok = !!errors && !errors.length;
        if (ok) CS.store.set('lastScan', Date.now());
        return ok;
      }, function (e) { setStatus(''); CS.toast('Scan stopped: ' + e.message); return false; });
    },
    /// The app has been opened again after something else was on the screen.
    opened: function () {
      if (Date.now() - CS.store.get('lastScan', 0) > 60 * 1000) check();
    },
    scanStatus: function () { setStatus('Fetching details…'); }
  };

  function start() {
    var side = CS.$('#side');
    side.appendChild(h('img', { class: 'side-logo', src: 'icon.png', alt: '' }));
    tabs.forEach(function (t) {
      side.appendChild(h('button', { class: 'navitem f', 'data-tab': t.id, onclick: function () { CS.ui.openTab(t.id); } },
        [h('span', { class: 'nav-icon', html: '<svg viewBox="0 0 24 24">' + t.icon + '</svg>' }), h('span', { class: 'nav-label', text: t.label })]));
    });
    CS.profiles.updateSide();
    CS.ui.openTab('home');
    if (CS.library.profiles().length > 1) CS.profiles.picker.show(false);
    CS.library.onChange(function (what) { if (what === 'items' && !CS.player.isPlaying()) CS.ui.refresh(); });

    // Start the service, send it the sources, then look for new videos.
    CS.api.start().then(function () { CS.link.start(); return CS.library.sources().length ? CS.api.register() : null; }).then(function () {
      started = true;
      check();
    }, function (e) { CS.toast(e.message + ' Restart the app to try again.'); });

    // Left open (or in the background): look again every 3 hours.
    setInterval(function () {
      if (Date.now() - CS.store.get('lastScan', 0) > 3 * 60 * 60 * 1000) check(true);
    }, 10 * 60 * 1000);

    // Coming back to the app.
    document.addEventListener('visibilitychange', function () { if (!document.hidden) CS.app.opened(); });
  }

  /// Looks for new videos, but never during a film. If a folder can't be read (the TV may not be online
  /// yet when the app opens), tries again a little later.
  var started = false, retry = null, tries = 0;
  function check(quiet) {
    clearTimeout(retry);
    if (!started || !CS.library.folders().length || CS.library.isScanning() || CS.player.isPlaying()) return;
    CS.app.scan(quiet).then(function (ok) {
      if (ok || ++tries > 3) { tries = 0; return; }
      retry = setTimeout(function () { check(true); }, tries * 20000);
    });
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start); else start();
})();
