/* Profiles ("Who's watching?"), the PIN pad, and the screensaver. */
(function () {
  var h = CS.h, L = CS.library;
  var COLORS = ['#ff7a45', '#4f8cff', '#3ecf8e', '#c86bff', '#ffc94d', '#ff5c8a'];

  function avatar(p, cls) {
    return h('span', { class: 'avatar ' + (cls || ''), style: { background: COLORS[(p.color || 0) % COLORS.length] },
                       text: (p.name || '?').trim().charAt(0).toUpperCase() });
  }

  // MARK: - PIN pad

  /// Asks for a 4-digit PIN with the number keys or on-screen buttons. done(pin) on the 4th digit.
  function pinPad(title, done, onCancel) {
    var digits = '';
    var dots = h('div', { class: 'pin-dots' });
    var note = h('p', { class: 'hint', text: 'Use the number buttons on the remote, or the ones below.' });
    var off;
    function draw() {
      dots.innerHTML = '';
      for (var i = 0; i < 4; i++) dots.appendChild(h('i', { class: i < digits.length ? 'on' : '' }));
    }
    function press(d) {
      if (d === 'del') digits = digits.slice(0, -1); else if (digits.length < 4) digits += d;
      draw();
      if (digits.length === 4) {
        var pin = digits;
        setTimeout(function () {
          var again = done(pin);
          if (again === false) { digits = ''; draw(); note.textContent = 'That PIN isn\'t right. Try again.'; box.classList.add('shake');
            setTimeout(function () { box.classList.remove('shake'); }, 400); }
          else close();
        }, 120);
      }
    }
    function close() { if (off) off(); box.remove(); }
    var keys = ['1', '2', '3', '4', '5', '6', '7', '8', '9', 'del', '0', 'ok'];
    var box = h('div', { class: 'dialog pin' }, [h('div', { class: 'dialog-box' }, [
      h('h2', { text: title }), dots, note,
      h('div', { class: 'pin-keys' }, keys.map(function (k) {
        if (k === 'ok') return h('button', { class: 'btn f', text: 'Cancel', onclick: function () { close(); if (onCancel) onCancel(); } });
        return h('button', { class: 'btn f' + (k === '1' ? ' autofocus' : ''), text: k === 'del' ? '⌫' : k, onclick: function () { press(k); } });
      }))
    ])]);
    off = CS.nav.pushHandler(function (e) {
      if (e.keyCode >= 48 && e.keyCode <= 57) { press(String(e.keyCode - 48)); return true; }
      if (e.keyCode >= 96 && e.keyCode <= 105) { press(String(e.keyCode - 96)); return true; }
      if (e.keyCode === CS.KEY.BACK || e.keyCode === 27 || e.keyCode === 8) {
        if (digits && e.keyCode === 8) { press('del'); return true; }
        close(); if (onCancel) onCancel(); return true;
      }
      return false;
    });
    draw();
    document.body.appendChild(box);
    CS.nav.focusFirst(box);
  }

  // MARK: - Who's watching?

  function open(p, after) {
    function go() {
      L.useProfile(p.id);
      CS.profiles.updateSide();
      picker.close();
      CS.ui.openTab('home');
      if (after) after();
    }
    if (p.pin && p.id !== L.profile().id) {
      pinPad('PIN for ' + p.name, function (pin) { if (pin !== p.pin) return false; go(); });
    } else go();
  }

  var picker = {
    el: null,
    show: function (allowCancel) {
      picker.close();
      var list = L.profiles();
      var el = picker.el = h('div', { class: 'profiles-screen' }, [
        h('h1', { text: 'Who\'s watching?' }),
        h('div', { class: 'profile-list' }, list.map(function (p) {
          return h('button', { class: 'profile f' + (p.id === L.profile().id ? ' autofocus' : ''), onclick: function () { open(p); } }, [
            avatar(p, 'big'), h('b', { text: p.name }),
            h('small', { text: [p.kids ? 'Kids' : '', p.pin ? 'PIN' : ''].filter(Boolean).join(' · ') })
          ]);
        })),
        allowCancel ? h('button', { class: 'btn f', text: 'Back', onclick: function () { picker.close(); CS.nav.focusFirst(); } }) : null
      ]);
      el._off = CS.nav.pushHandler(function (e) {
        if (!document.body.contains(el) || CS.$$('.dialog').length) return false;
        if (e.keyCode === CS.KEY.BACK || e.keyCode === 27) { if (allowCancel) { picker.close(); CS.nav.focusFirst(); } return true; }
        return false;
      });
      document.body.appendChild(el);
      CS.nav.focusFirst(el);
    },
    close: function () {
      if (picker.el) { if (picker.el._off) picker.el._off(); picker.el.remove(); picker.el = null; }
    }
  };

  // MARK: - Managing profiles (Settings)

  function editProfile(p, onDone) {
    p = Object.assign({ name: '', kids: false, pin: '' }, p || {});
    var isNew = !p.id;
    var name = h('input', { class: 'f autofocus', type: 'text', value: p.name, placeholder: 'Name', autocomplete: 'off', spellcheck: 'false' });
    var kidsBtn = h('button', { class: 'btn f menu-item setting', onclick: function () { p.kids = !p.kids; draw(); } });
    var pinBtn = h('button', { class: 'btn f menu-item setting', onclick: function () {
      if (p.pin) { p.pin = ''; draw(); return; }
      pinPad('Choose a 4-digit PIN', function (a) {
        setTimeout(function () {
          pinPad('Enter it again', function (b) { if (a !== b) { CS.toast('The two PINs didn\'t match.'); return; } p.pin = a; draw(); });
        }, 50);
      });
    } });
    function draw() {
      kidsBtn.innerHTML = ''; pinBtn.innerHTML = '';
      kidsBtn.appendChild(h('span', { text: 'Kids profile' }));
      kidsBtn.appendChild(h('b', { text: p.kids ? 'On: family and animation only' : 'Off' }));
      pinBtn.appendChild(h('span', { text: 'PIN to open it' }));
      pinBtn.appendChild(h('b', { text: p.pin ? 'On (press to remove)' : 'Off' }));
    }
    draw();
    var body = h('div', { class: 'profile-edit' }, [h('div', { class: 'field' }, [name]), h('div', { class: 'menu-list' }, [kidsBtn, pinBtn]),
      h('p', { class: 'hint', text: 'Each profile keeps its own Continue Watching and watched ticks. A kids profile can\'t open Settings. Give your own profile a PIN so it can\'t be opened from the kids one.' })]);
    var buttons = [{ label: isNew ? 'Add profile' : 'Save', action: function () {
      p.name = name.value.trim() || 'Profile';
      L.saveProfile(p);
      CS.profiles.updateSide();
      if (onDone) onDone();
    } }];
    if (!isNew && p.id !== 'main') buttons.push({ label: 'Delete', action: function () {
      CS.ui.confirm('Delete ' + p.name + '?', 'Delete', function () { L.deleteProfile(p.id); CS.profiles.updateSide(); if (onDone) onDone(); });
    } });
    buttons.push({ label: 'Cancel' });
    CS.ui.dialog(isNew ? 'New profile' : 'Edit profile', body, buttons);
    CS.nav.focus(name);
  }

  /// The Settings panel listing profiles.
  function panel(refresh) {
    return h('section', { class: 'panel' }, [
      h('h2', { text: 'Profiles' }),
      h('div', { class: 'list' }, L.profiles().map(function (p) {
        return h('button', { class: 'btn f row-btn profile-row', onclick: function () { editProfile(p, refresh); } }, [
          avatar(p), h('span', { text: p.name + (p.id === L.profile().id ? ' (watching now)' : '') }),
          h('small', { text: [p.kids ? 'Kids' : '', p.pin ? 'PIN' : ''].filter(Boolean).join(' · ') })
        ]);
      }).concat([h('button', { class: 'btn f', text: 'Add a profile', onclick: function () { editProfile(null, refresh); } })]))
    ]);
  }

  // MARK: - Side menu

  function updateSide() {
    var side = CS.$('#side');
    if (!side) return;
    var old = CS.$('.navitem.profile-item', side);
    if (old) old.remove();
    var p = L.profile();
    var multi = L.profiles().length > 1;
    if (multi) {
      side.appendChild(h('button', { class: 'navitem f profile-item', onclick: function () { picker.show(true); } },
        [h('span', { class: 'nav-icon' }, [avatar(p, 'small')]), h('span', { class: 'nav-label', text: p.name })]));
    }
    // A kids profile can't open Settings.
    var settings = CS.$('.navitem[data-tab="settings"]', side);
    if (settings) settings.style.display = p.kids ? 'none' : '';
  }

  // MARK: - Screensaver

  var IDLE = 5 * 60 * 1000;
  var lastInput = Date.now(), saver = null, saverTimer = null;
  function wake() {
    lastInput = Date.now();
    if (!saver) return false;
    clearInterval(saverTimer);
    saver.remove();
    saver = null;
    return true;
  }
  ['keydown', 'mousemove', 'wheel', 'click'].forEach(function (ev) {
    document.addEventListener(ev, function (e) {
      if (wake() && ev === 'keydown') { e.preventDefault(); e.stopImmediatePropagation(); }
    }, true);
  });
  function startSaver() {
    var art = L.movies().concat(L.shows()).filter(function (x) { return x.backdrop; });
    if (!art.length) return;
    art.sort(function () { return Math.random() - 0.5; });
    var i = 0;
    var clock = h('div', { class: 'saver-clock' });
    var caption = h('div', { class: 'saver-caption' });
    saver = h('div', { class: 'saver' }, [clock, caption]);
    document.body.appendChild(saver);
    function next() {
      var x = art[i++ % art.length];
      var img = h('img', { class: 'saver-img drift' + (i % 2), src: CS.tmdb.image(x.backdrop, 'w1280'), alt: '' });
      img.onload = function () {
        saver.insertBefore(img, clock);
        requestAnimationFrame(function () { img.classList.add('in'); });
        var olds = CS.$$('.saver-img', saver).filter(function (o) { return o !== img; });
        setTimeout(function () { olds.forEach(function (o) { o.remove(); }); }, 2500);
        caption.textContent = x.title + (x.year ? ' (' + x.year + ')' : '');
      };
    }
    function tick() {
      var d = new Date();
      clock.textContent = ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2);
    }
    tick(); next();
    var n = 0;
    saverTimer = setInterval(function () { tick(); if (++n % 3 === 0) next(); }, 4000);
  }
  setInterval(function () {
    if (saver || document.hidden || CS.player.isPlaying() || Date.now() - lastInput < IDLE) return;
    if (CS.$('.profiles-screen') || CS.$$('.dialog').length) return;
    startSaver();
  }, 15000);

  CS.profiles = { picker: picker, panel: panel, updateSide: updateSide, pinPad: pinPad, avatar: avatar,
                  _startSaver: startSaver, _wake: wake };
})();
