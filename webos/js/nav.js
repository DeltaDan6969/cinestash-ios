/* Remote control: moves the focus with the arrow keys to the nearest item in that direction,
   OK presses it, Back goes back. The Magic Remote's pointer focuses what it's over.
   Anything with class "f" can be focused. A ".remember" container (a row of posters) returns
   the focus to the item last used in it. */
(function () {
  var KEY = { LEFT: 37, UP: 38, RIGHT: 39, DOWN: 40, OK: 13, BACK: 461, ESC: 27, BACKSPACE: 8,
              PLAY: 415, PAUSE: 19, STOP: 413, FF: 417, RW: 412, PLAYPAUSE: 179,
              RED: 403, GREEN: 404, YELLOW: 405, BLUE: 406 };
  CS.KEY = KEY;
  var current = null;
  var handlers = [];     // overriding key handlers (dialogs, player), last one first

  function visible(el) {
    if (!el.offsetParent && getComputedStyle(el).position !== 'fixed') return false;
    var r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  }

  /// The layer the focus may move in: the top dialog, or the page.
  function layer() {
    var dialogs = CS.$$('.dialog');
    if (dialogs.length) return dialogs[dialogs.length - 1];
    return document.body.classList.contains('playing') ? CS.$('#player') : CS.$('#app');
  }

  function focusables() {
    return CS.$$('.f', layer()).filter(function (el) { return !el.disabled && visible(el); });
  }

  function center(r) { return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; }

  /// Left and right along a row, and any way inside a grid, straight to the neighbour: no measuring
  /// of every poster on the page, which is slow on a TV. Null when it's at the edge.
  function neighbour(from, dir) {
    var box = from.parentElement;
    if (!box || !from.classList.contains('card')) return null;
    var step = dir === 'left' ? 'previousElementSibling' : dir === 'right' ? 'nextElementSibling' : null;
    if (box.classList.contains('strip')) return step ? from[step] : null;
    if (!box.classList.contains('grid')) return null;
    var top = from.offsetTop, el;
    if (step) { el = from[step]; return el && el.offsetTop === top ? el : null; }
    var go = dir === 'down' ? 'nextElementSibling' : 'previousElementSibling';
    var x = from.offsetLeft, line = null, found = null;
    for (el = from[go]; el; el = el[go]) {
      if (el.offsetTop === top) continue;
      if (line === null) line = el.offsetTop;
      if (el.offsetTop !== line) break;
      if (!found || Math.abs(el.offsetLeft - x) < Math.abs(found.offsetLeft - x)) found = el;
    }
    return found;
  }

  /// What the focus could move to from `from`: everything but the posters in far-away rows.
  function candidates(from, dir) {
    var a = from.getBoundingClientRect(), own = from.closest('.strip, .grid'), near = null, gap = Infinity;
    var boxes = CS.$$('.strip, .grid', layer());
    if (dir === 'up' || dir === 'down') boxes.forEach(function (s) {
      if (s === own || !s.offsetParent || !s.querySelector('.f')) return;
      var b = s.getBoundingClientRect(), d = dir === 'down' ? b.bottom - a.bottom : a.top - b.top;
      if (d > 0 && d < gap) { gap = d; near = s; }
    });
    var list = CS.$$('.f', layer()).filter(function (el) {
      var box = el.parentElement;
      if (!box.classList.contains('strip') && !box.classList.contains('grid')) return true;
      return box === near;
    });
    if (near && near.classList.contains('grid')) {
      // Only the line of the grid that's nearest.
      var cards = list.filter(function (el) { return el.parentElement === near; });
      var edge = cards.length && (dir === 'down' ? cards[0] : cards[cards.length - 1]).offsetTop;
      list = list.filter(function (el) { return el.parentElement !== near || el.offsetTop === edge; });
    }
    return list.filter(function (el) { return !el.disabled && visible(el); });
  }

  function best(from, dir) {
    var beside = neighbour(from, dir);
    if (beside) return beside;
    var a = from.getBoundingClientRect(), ca = center(a);
    var winner = null, score = Infinity;
    candidates(from, dir).forEach(function (el) {
      if (el === from || el.contains(from)) return;
      var b = el.getBoundingClientRect(), cb = center(b);
      var main, cross, overlap;
      if (dir === 'left' || dir === 'right') {
        main = dir === 'right' ? b.left - a.right : a.left - b.right;
        if (dir === 'right' ? cb.x <= ca.x + 1 : cb.x >= ca.x - 1) return;
        overlap = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);
        cross = overlap > 0 ? 0 : Math.abs(cb.y - ca.y);
      } else {
        main = dir === 'down' ? b.top - a.bottom : a.top - b.bottom;
        if (dir === 'down' ? cb.y <= ca.y + 1 : cb.y >= ca.y - 1) return;
        overlap = Math.min(a.right, b.right) - Math.max(a.left, b.left);
        cross = overlap > 0 ? Math.abs(cb.x - ca.x) * 0.2 : Math.abs(cb.x - ca.x);
      }
      var s = Math.max(main, -20) + cross * 3;
      if (s < score) { score = s; winner = el; }
    });
    if (!winner) return null;
    // Entering a row from outside it: back to the item last used there.
    var row = winner.closest('.remember');
    if (row && !row.contains(from) && row._last && row.contains(row._last) && visible(row._last)) return row._last;
    return winner;
  }

  function scrollIntoView(el) {
    var margin = 80, below = el.classList.contains('poster') ? 130 : margin;   // room for its name
    var node = el.parentElement;
    while (node && node !== document.body) {
      var style = getComputedStyle(node);
      var r = el.getBoundingClientRect(), p = node.getBoundingClientRect();
      if (/(auto|scroll)/.test(style.overflowY) && node.scrollHeight > node.clientHeight) {
        if (r.top < p.top + margin) node.scrollTop -= (p.top + margin - r.top);
        else if (r.bottom > p.bottom - below) node.scrollTop += (r.bottom - (p.bottom - below));
      }
      if (/(auto|scroll|hidden)/.test(style.overflowX) && node.scrollWidth > node.clientWidth) {
        if (r.left < p.left + margin) node.scrollLeft -= (p.left + margin - r.left);
        else if (r.right > p.right - margin) node.scrollLeft += (r.right - (p.right - margin));
      }
      node = node.parentElement;
    }
  }

  function focus(el, quiet) {
    if (!el) return;
    if (current && current !== el) current.classList.remove('focused');
    current = el;
    el.classList.add('focused');
    document.body.classList.toggle('side-open', !!el.closest('#side'));
    var row = el.closest('.remember');
    if (row) row._last = el;
    if (el.tagName === 'INPUT' || el.tagName === 'SELECT' || el.tagName === 'TEXTAREA') el.focus();
    else if (document.activeElement && document.activeElement !== document.body && document.activeElement !== el) document.activeElement.blur();
    if (!quiet) scrollIntoView(el);
    if (el._onFocus) el._onFocus();
    if (row && CS.loadArt) CS.loadArt(el, 8);
  }

  var moved = false;
  function move(dir, repeat) {
    // A held button: one step for each picture the TV draws, so it never falls behind the remote.
    if (repeat && moved) return;
    moved = true;
    requestAnimationFrame(function () { moved = false; });
    if (!current || !document.body.contains(current) || !visible(current) || !layer().contains(current)) {
      return CS.nav.focusFirst();
    }
    var next = best(current, dir);
    if (next) focus(next);
  }

  document.addEventListener('keydown', function (e) {
    for (var i = handlers.length - 1; i >= 0; i--) {
      if (handlers[i](e) === true) { e.preventDefault(); return; }
    }
    var typing = document.activeElement && document.activeElement.tagName === 'INPUT';
    switch (e.keyCode) {
      case KEY.LEFT: if (typing && document.activeElement.value) return; move('left', e.repeat); break;
      case KEY.RIGHT: if (typing && document.activeElement.value) return; move('right', e.repeat); break;
      case KEY.UP: move('up', e.repeat); break;
      case KEY.DOWN: move('down', e.repeat); break;
      case KEY.OK:
        if (typing) { document.activeElement.blur(); return; }
        if (current && document.body.contains(current)) current.click();
        break;
      case KEY.BACK: case KEY.ESC:
        CS.ui.back();
        break;
      case KEY.BACKSPACE:
        if (typing) return;
        CS.ui.back();
        break;
      default: return;
    }
    e.preventDefault();
  });

  // Magic Remote pointer: focus follows it, the scroll wheel moves up and down, and clicking
  // works as OK. webOS says when the pointer appears or hides (cursorStateChange).
  document.addEventListener('mouseover', function (e) {
    var el = e.target.closest && e.target.closest('.f');
    if (el && layer().contains(el)) focus(el, true);
  });
  document.addEventListener('cursorStateChange', function (e) {
    var shown = e.detail && e.detail.visibility;
    document.body.classList.toggle('pointer', !!shown);
  });
  document.addEventListener('mousemove', function () { document.body.classList.add('pointer'); });
  document.addEventListener('keydown', function (e) {
    if (e.keyCode >= 37 && e.keyCode <= 40) document.body.classList.remove('pointer');
  }, true);
  var wheelAt = 0;
  document.addEventListener('wheel', function (e) {
    if (CS.nativeScroll) return;   // Meta Quest: the thumbstick scrolls the page itself
    e.preventDefault();
    var now = Date.now();
    if (now - wheelAt < 120 || !e.deltaY) return;
    wheelAt = now;
    for (var i = handlers.length - 1; i >= 0; i--) {
      var fake = { keyCode: e.deltaY > 0 ? KEY.DOWN : KEY.UP, preventDefault: function () {} };
      if (handlers[i](fake) === true) return;
    }
    move(e.deltaY > 0 ? 'down' : 'up');
  }, { passive: false });

  CS.nav = {
    focus: focus,
    current: function () { return current; },
    focusFirst: function (root) {
      var list = root ? CS.$$('.f', root).filter(visible) : focusables();
      var preferred = list.filter(function (el) { return el.classList.contains('autofocus'); })[0];
      focus(preferred || list[0]);
    },
    /// A handler that sees keys first; return true from it to keep a key. Returns a remover.
    pushHandler: function (fn) {
      handlers.push(fn);
      return function () { handlers = handlers.filter(function (h) { return h !== fn; }); };
    }
  };
})();
