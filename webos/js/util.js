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
CS.subtitleExtensions = ['srt', 'vtt'];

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
