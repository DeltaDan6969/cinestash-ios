/* Cinestash TV: shared helpers. Plain scripts on one global (webOS loads apps from file://,
   where ES modules can't be imported). Written for webOS 5 and newer (Chromium 68+). */
var CS = window.CS || {};
window.CS = CS;

CS.$ = function (sel, root) { return (root || document).querySelector(sel); };
CS.$$ = function (sel, root) { return Array.prototype.slice.call((root || document).querySelectorAll(sel)); };

/// Makes an element: CS.h('div', { class: 'x', onclick: fn }, [children or text]).
CS.h = function (tag, attrs, children) {
  var el = document.createElement(tag);
  attrs = attrs || {};
  Object.keys(attrs).forEach(function (k) {
    var v = attrs[k];
    if (v === null || v === undefined || v === false) return;
    if (k === 'class') el.className = v;
    else if (k === 'style' && typeof v === 'object') Object.keys(v).forEach(function (s) { el.style[s] = v[s]; });
    else if (k.indexOf('on') === 0 && typeof v === 'function') el.addEventListener(k.slice(2), v);
    else if (k === 'text') el.textContent = v;
    else if (k === 'html') el.innerHTML = v;
    else el.setAttribute(k, v === true ? '' : v);
  });
  [].concat(children || []).forEach(function (c) {
    if (c === null || c === undefined || c === false) return;
    el.appendChild(typeof c === 'string' || typeof c === 'number' ? document.createTextNode(String(c)) : c);
  });
  return el;
};

/// A picture that loads only when it's about to be seen, so a big library doesn't load at once.
(function () {
  function load(img) {
    var src = img && img.getAttribute('data-src');
    if (!src) return;
    img.removeAttribute('data-src');
    img.src = src;
  }
  /// Loads this card's picture and the next few in its row.
  CS.loadArt = function (card, count) {
    for (var n = 0; card && n <= count; n++, card = card.nextElementSibling) load(card.querySelector('img[data-src]'));
  };
  CS.art = function (src) {
    if (!window.IntersectionObserver) return CS.h('img', { src: src, alt: '', decoding: 'async' });
    var img = CS.h('img', { 'data-src': src, alt: '', decoding: 'async' });
    var tries = 0;
    setTimeout(function watch() {
      var root = img.closest('.screen');
      if (!root) return ++tries < 20 ? setTimeout(watch, 150) : load(img);   // its row isn't on the page yet
      if (!root._art) root._art = new IntersectionObserver(function (list) {
        list.forEach(function (e) {
          if (!e.isIntersecting) return;
          root._art.unobserve(e.target);
          CS.loadArt(e.target.closest('.card'), 3);
          load(e.target);
        });
      }, { root: root, rootMargin: '700px 0px' });
      root._art.observe(img);
    }, 0);
    return img;
  };
})();

CS.store = {
  get: function (key, fallback) {
    try { var v = localStorage.getItem('cs.' + key); return v === null ? fallback : JSON.parse(v); }
    catch (e) { return fallback; }
  },
  set: function (key, value) {
    try { localStorage.setItem('cs.' + key, JSON.stringify(value)); return true; }
    catch (e) { CS.toast('The TV is out of space for the library.'); return false; }
  }
};

CS.uid = function () { return Date.now().toString(36) + Math.random().toString(36).slice(2, 8); };

CS.formatTime = function (seconds) {
  seconds = Math.max(0, Math.floor(seconds || 0));
  var h = Math.floor(seconds / 3600), m = Math.floor((seconds % 3600) / 60), s = seconds % 60;
  var mm = (h && m < 10 ? '0' : '') + m, ss = (s < 10 ? '0' : '') + s;
  return h ? h + ':' + mm + ':' + ss : mm + ':' + ss;
};

CS.formatLeft = function (seconds) {
  var m = Math.round(seconds / 60);
  if (m < 60) return m + ' min left';
  return Math.floor(m / 60) + ' h ' + (m % 60) + ' min left';
};

CS.formatRuntime = function (minutes) {
  if (!minutes) return '';
  return minutes >= 60 ? Math.floor(minutes / 60) + ' h ' + (minutes % 60) + ' min' : minutes + ' min';
};

CS.videoExtensions = ['mkv', 'mp4', 'm4v', 'mov', 'avi', 'ts', 'm2ts', 'mts', 'webm', 'wmv', 'mpg', 'mpeg', 'flv'];
CS.subtitleExtensions = ['srt', 'vtt', 'ass', 'ssa'];

CS.ext = function (name) {
  var i = String(name).lastIndexOf('.');
  return i < 0 ? '' : String(name).slice(i + 1).toLowerCase();
};
CS.baseName = function (name) {
  var i = String(name).lastIndexOf('.');
  return i < 0 ? String(name) : String(name).slice(0, i);
};

var toastTimer = null;
CS.toast = function (text) {
  var t = CS.$('#toast');
  if (!t) return;
  t.textContent = text;
  t.classList.add('show');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(function () { t.classList.remove('show'); }, 4000);
};

/// Turns names like "The.Expanse.S02E05.1080p.WEB-DL.mkv" or "Blade Runner 2049 (2017) [2160p].mkv"
/// into { kind, title, year, season, episode }. Same rules as the iPhone app's FileNameParser.
CS.parseName = (function () {
  var episodePatterns = [
    /[Ss](\d{1,2})[ ._-]?[Ee](\d{1,3})/,
    /\b(\d{1,2})x(\d{2,3})\b/,
    /[Ss]eason[ ._-]?(\d{1,2})[ ._-]*[Ee]pisode[ ._-]?(\d{1,3})/
  ];
  var junk = ['2160p', '1080p', '1080i', '720p', '576p', '480p', '4k', 'uhd', 'hdr', 'hdr10', 'dv', 'dovi',
    'bluray', 'blu-ray', 'bdrip', 'brrip', 'webrip', 'web-dl', 'webdl', 'web', 'hdtv', 'dvdrip', 'remux',
    'x264', 'x265', 'h264', 'h265', 'hevc', 'avc', 'av1', 'xvid', 'aac', 'ac3', 'dts', 'truehd', 'atmos',
    'ddp5', 'dd5', 'proper', 'repack', 'extended', 'unrated', 'remastered', 'imax', 'multi', '10bit'];

  function clean(raw) {
    var s = String(raw).replace(/\[[^\]]*\]/g, ' ').replace(/[._]/g, ' ').replace(/[()]/g, ' ');
    var words = [];
    var parts = s.split(' ').filter(Boolean);
    for (var i = 0; i < parts.length; i++) {
      if (junk.indexOf(parts[i].toLowerCase()) >= 0) break;
      words.push(parts[i]);
    }
    return words.join(' ').replace(/^[ \-–:]+|[ \-–:]+$/g, '');
  }

  function trailingYear(title) {
    var parts = title.split(' ');
    var last = parts[parts.length - 1];
    if (parts.length > 1 && /^\d{4}$/.test(last) && +last >= 1900 && +last <= 2099) {
      return { year: +last, title: parts.slice(0, -1).join(' ') };
    }
    return null;
  }

  return function (fileName) {
    var base = CS.baseName(fileName);
    for (var i = 0; i < episodePatterns.length; i++) {
      var m = episodePatterns[i].exec(base);
      if (m) {
        var title = clean(base.slice(0, m.index));
        var year = null;
        var ty = trailingYear(title);
        if (ty) { year = ty.year; title = ty.title; }
        return { kind: 'episode', title: title || clean(base), year: year, season: +m[1], episode: +m[2] };
      }
    }
    var yearRe = /(?:^|[ ._(\[-])((?:19|20)\d{2})(?=$|[ ._)\]-])/g;
    var match, lastMatch = null;
    while ((match = yearRe.exec(base))) {
      var at = match.index + match[0].length - 4;
      if (at > 0) lastMatch = { year: +match[1], at: at };
      yearRe.lastIndex = match.index + 1;
    }
    if (lastMatch) {
      var t = clean(base.slice(0, lastMatch.at));
      if (t) return { kind: 'movie', title: t, year: lastMatch.year };
    }
    return { kind: 'movie', title: clean(base), year: null };
  };
})();

// Icons drawn as SVG, because TV fonts often lack symbols like ▶ ✓ ★ ↺ (they show as boxes).
CS.icons = {
  play: '<path d="M8 5.5v13a1 1 0 0 0 1.5.86l10.6-6.5a1 1 0 0 0 0-1.72L9.5 4.64A1 1 0 0 0 8 5.5z" fill="currentColor" stroke="none"/>',
  pause: '<rect x="6.5" y="5" width="4" height="14" rx="1.2" fill="currentColor" stroke="none"/><rect x="13.5" y="5" width="4" height="14" rx="1.2" fill="currentColor" stroke="none"/>',
  back: '<path d="M4 12a8 8 0 1 0 2.6-5.9"/><path d="M4 3.5v4.4h4.4"/><text x="12.3" y="15.2" font-size="7.2" font-weight="700" text-anchor="middle" fill="currentColor" stroke="none" font-family="Arial, sans-serif">10</text>',
  forward: '<path d="M20 12a8 8 0 1 1-2.6-5.9"/><path d="M20 3.5v4.4h-4.4"/><text x="11.7" y="15.2" font-size="7.2" font-weight="700" text-anchor="middle" fill="currentColor" stroke="none" font-family="Arial, sans-serif">30</text>',
  next: '<path d="M5 5.5v13l9-6.5z" fill="currentColor" stroke="none"/><rect x="16" y="5.5" width="3" height="13" rx="1" fill="currentColor" stroke="none"/>',
  audio: '<path d="M4 9.5h3.5L12 5.5v13l-4.5-4H4z" fill="currentColor" stroke="none"/><path d="M15.5 9a4.2 4.2 0 0 1 0 6"/><path d="M18 6.5a8 8 0 0 1 0 11"/>',
  subtitles: '<rect x="3" y="5" width="18" height="14" rx="3"/><path d="M7 12.5h5M14 12.5h3M7 15.5h3M12 15.5h5"/>',
  check: '<path d="M5 12.5l4.5 4.5L19 7.5"/>',
  star: '<path d="M12 3.6l2.5 5.2 5.7.8-4.1 4 1 5.7-5.1-2.7-5.1 2.7 1-5.7-4.1-4 5.7-.8z" fill="currentColor" stroke="none"/>'
};
CS.icon = function (name, cls) {
  return '<svg class="ico' + (cls ? ' ' + cls : '') + '" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"' +
    ' stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' + CS.icons[name] + '</svg>';
};
CS.icons.restart = '<path d="M4 12a8 8 0 1 0 2.6-5.9"/><path d="M4 3.5v4.4h4.4"/>';
CS.icons.info = '<circle cx="12" cy="12" r="9"/><path d="M12 11v6"/><circle cx="12" cy="7.6" r="1.2" fill="currentColor" stroke="none"/>';
CS.icons.eye = '<path d="M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12z"/><circle cx="12" cy="12" r="3"/>';
CS.icons.plus = '<path d="M12 5v14M5 12h14"/>';
CS.icons.more = '<circle cx="5.5" cy="12" r="1.8" fill="currentColor" stroke="none"/><circle cx="12" cy="12" r="1.8" fill="currentColor" stroke="none"/><circle cx="18.5" cy="12" r="1.8" fill="currentColor" stroke="none"/>';
CS.icons.film = '<rect x="3" y="5" width="18" height="14" rx="3"/><path d="M10 9.2v5.6l4.8-2.8z" fill="currentColor"/>';
CS.icons.stack = '<rect x="7" y="7" width="13" height="13" rx="2.5"/><path d="M4 15V6.5A2.5 2.5 0 0 1 6.5 4H15"/>';

/// "eng" or "en-GB" as "English". Unknown codes are shown in capitals.
CS.languageName = function (code) {
  if (!code || code === 'und') return '';
  var c = String(code).toLowerCase().split(/[-_]/)[0];
  var names = { en: 'English', eng: 'English', fr: 'French', fre: 'French', fra: 'French', de: 'German', ger: 'German', deu: 'German',
    es: 'Spanish', spa: 'Spanish', it: 'Italian', ita: 'Italian', pt: 'Portuguese', por: 'Portuguese', nl: 'Dutch', dut: 'Dutch', nld: 'Dutch',
    sv: 'Swedish', swe: 'Swedish', no: 'Norwegian', nor: 'Norwegian', nob: 'Norwegian', da: 'Danish', dan: 'Danish', fi: 'Finnish', fin: 'Finnish',
    pl: 'Polish', pol: 'Polish', cs: 'Czech', cze: 'Czech', ces: 'Czech', hu: 'Hungarian', hun: 'Hungarian', ro: 'Romanian', rum: 'Romanian', ron: 'Romanian',
    el: 'Greek', gre: 'Greek', ell: 'Greek', tr: 'Turkish', tur: 'Turkish', ru: 'Russian', rus: 'Russian', uk: 'Ukrainian', ukr: 'Ukrainian',
    ar: 'Arabic', ara: 'Arabic', he: 'Hebrew', heb: 'Hebrew', hi: 'Hindi', hin: 'Hindi', ja: 'Japanese', jpn: 'Japanese', ko: 'Korean', kor: 'Korean',
    zh: 'Chinese', chi: 'Chinese', zho: 'Chinese', th: 'Thai', tha: 'Thai', vi: 'Vietnamese', vie: 'Vietnamese', id: 'Indonesian', ind: 'Indonesian',
    ms: 'Malay', may: 'Malay', msa: 'Malay', bg: 'Bulgarian', bul: 'Bulgarian', hr: 'Croatian', hrv: 'Croatian', sr: 'Serbian', srp: 'Serbian',
    sk: 'Slovak', slo: 'Slovak', slk: 'Slovak', sl: 'Slovenian', slv: 'Slovenian', cy: 'Welsh', wel: 'Welsh', cym: 'Welsh', ga: 'Irish', gle: 'Irish' };
  return names[c] || String(code).toUpperCase();
};
