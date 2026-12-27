// Subtitles inside MKV files.
//
// The TV's player doesn't show text subtitles stored inside an MKV, so this reads them itself.
// It never downloads the whole film:
//   1. It reads the file's start (the track list and an index called Cues, which mkvmerge writes
//      for every subtitle line) and lists the text subtitle tracks.
//   2. For the minutes around what's playing, it fetches just the few hundred bytes of each line.
// Files without that index still get subtitles while they stream through this service: the
// video passing through is watched for subtitle lines ("tap").
//
// ES5 and Node built-ins only (older TVs run old Node versions).
'use strict';

var zlib = require('zlib');

var ID = {
  EBML: 0x1A45DFA3, Segment: 0x18538067, SeekHead: 0x114D9B74, Seek: 0x4DBB, SeekID: 0x53AB, SeekPosition: 0x53AC,
  Info: 0x1549A966, TimestampScale: 0x2AD7B1, Tracks: 0x1654AE6B, TrackEntry: 0xAE, TrackNumber: 0xD7, TrackType: 0x83,
  CodecID: 0x86, CodecPrivate: 0x63A2, Language: 0x22B59C, LanguageBCP47: 0x22B59D, Name: 0x536E,
  FlagDefault: 0x88, FlagForced: 0x55AA, ContentEncodings: 0x6D80, ContentEncoding: 0x6240, ContentCompression: 0x5034,
  ContentCompAlgo: 0x4254, ContentCompSettings: 0x4255,
  Cluster: 0x1F43B675, Timestamp: 0xE7, SimpleBlock: 0xA3, BlockGroup: 0xA0, Block: 0xA1, BlockDuration: 0x9B,
  Cues: 0x1C53BB6B, CuePoint: 0xBB, CueTime: 0xB3, CueTrackPositions: 0xB7, CueTrack: 0xF7,
  CueClusterPosition: 0xF1, CueRelativePosition: 0xF0, CueDuration: 0xB2
};
var TEXT_CODECS = { 'S_TEXT/UTF8': 1, 'S_TEXT/ASCII': 1, 'S_TEXT/ASS': 1, 'S_TEXT/SSA': 1, 'S_ASS': 1, 'S_SSA': 1, 'S_TEXT/WEBVTT': 1 };

// MARK: - EBML basics

/// An element ID (marker bits kept) at pos: { value, length } or null if the bytes run out.
function readID(buf, pos) {
  if (pos >= buf.length) return null;
  var b = buf[pos], len = b & 0x80 ? 1 : b & 0x40 ? 2 : b & 0x20 ? 3 : b & 0x10 ? 4 : 0;
  if (!len || pos + len > buf.length) return null;
  var v = 0;
  for (var i = 0; i < len; i++) v = v * 256 + buf[pos + i];
  return { value: v, length: len };
}

/// A size at pos: { value, length, unknown } or null. All ones means "unknown size".
function readSize(buf, pos) {
  if (pos >= buf.length) return null;
  var b = buf[pos], len = 1, mask = 0x80;
  while (len <= 8 && !(b & mask)) { len++; mask >>= 1; }
  if (len > 8 || pos + len > buf.length) return null;
  var v = b & (mask - 1), allOnes = v === mask - 1;
  for (var i = 1; i < len; i++) { v = v * 256 + buf[pos + i]; if (buf[pos + i] !== 0xFF) allOnes = false; }
  return { value: v, length: len, unknown: allOnes };
}

/// An element header at pos: { id, size, unknown, header (bytes), data (offset) } or null.
function header(buf, pos) {
  var id = readID(buf, pos);
  if (!id) return null;
  var size = readSize(buf, pos + id.length);
  if (!size) return null;
  return { id: id.value, size: size.value, unknown: size.unknown, header: id.length + size.length, data: pos + id.length + size.length };
}

function uint(buf, start, end) { var v = 0; for (var i = start; i < end; i++) v = v * 256 + buf[i]; return v; }

/// Calls fn(el) for each child element inside buf[start, end).
function children(buf, start, end, fn) {
  var pos = start;
  while (pos < end) {
    var el = header(buf, pos);
    if (!el) return;
    var stop = el.unknown ? end : Math.min(end, el.data + el.size);
    if (fn(el, stop) === false) return;
    if (el.unknown) return;
    pos = el.data + el.size;
  }
}

// MARK: - Reading the start of the file

function parseTracks(buf, start, end) {
  var tracks = [];
  children(buf, start, end, function (te, stop) {
    if (te.id !== ID.TrackEntry) return;
    var t = { number: 0, type: 0, codec: '', lang: 'eng', name: '', isDefault: true, forced: false, comp: null, priv: '' };
    children(buf, te.data, stop, function (el, s) {
      if (el.id === ID.TrackNumber) t.number = uint(buf, el.data, s);
      else if (el.id === ID.TrackType) t.type = uint(buf, el.data, s);
      else if (el.id === ID.CodecID) t.codec = buf.toString('latin1', el.data, s).replace(/\0+$/, '');
      else if (el.id === ID.Language) t.lang = buf.toString('latin1', el.data, s).replace(/\0+$/, '');
      else if (el.id === ID.LanguageBCP47) t.lang = buf.toString('latin1', el.data, s).replace(/\0+$/, '');
      else if (el.id === ID.Name) t.name = buf.toString('utf8', el.data, s).replace(/\0+$/, '');
      else if (el.id === ID.FlagDefault) t.isDefault = !!uint(buf, el.data, s);
      else if (el.id === ID.FlagForced) t.forced = !!uint(buf, el.data, s);
      else if (el.id === ID.CodecPrivate) t.priv = buf.toString('utf8', el.data, Math.min(s, el.data + 20000));
      else if (el.id === ID.ContentEncodings) {
        children(buf, el.data, s, function (enc, s2) {
          if (enc.id !== ID.ContentEncoding) return;
          children(buf, enc.data, s2, function (c, s3) {
            if (c.id !== ID.ContentCompression) return;
            var comp = { algo: 0, settings: null };
            children(buf, c.data, s3, function (x, s4) {
              if (x.id === ID.ContentCompAlgo) comp.algo = uint(buf, x.data, s4);
              else if (x.id === ID.ContentCompSettings) comp.settings = buf.slice(x.data, s4);
            });
            t.comp = comp;
          });
        });
      }
    });
    if (t.type === 0x11) tracks.push(t);
  });
  return tracks;
}

/// Reads the track list and the subtitle part of the Cues index.
/// read(start, length, cb(err, buffer)) fetches bytes of the file.
function open(read, cb) {
  read(0, 262144, function (err, buf) {
    if (err) return cb(err);
    var ebml = header(buf, 0);
    if (!ebml || ebml.id !== ID.EBML) return cb('Not an MKV file');
    var seg = header(buf, ebml.data + ebml.size);
    if (!seg || seg.id !== ID.Segment) return cb('Not an MKV file');
    var info = { segStart: seg.data, scale: 1000000, tracks: [], cues: {}, hasIndex: false };
    var where = {};   // element id -> absolute position
    children(buf, seg.data, buf.length, function (el, stop) {
      if (el.id === ID.Cluster) return false;
      if (stop > buf.length || el.data + el.size > buf.length) {
        if (!where[el.id]) where[el.id] = el.data - el.header;
        return el.id !== ID.Cluster;
      }
      if (el.id === ID.SeekHead) {
        children(buf, el.data, stop, function (sk, s) {
          if (sk.id !== ID.Seek) return;
          var id = 0, p = -1;
          children(buf, sk.data, s, function (x, s2) {
            if (x.id === ID.SeekID) id = uint(buf, x.data, s2);
            else if (x.id === ID.SeekPosition) p = uint(buf, x.data, s2);
          });
          if (id && p >= 0 && !where[id]) where[id] = seg.data + p;
        });
      } else if (el.id === ID.Info) {
        children(buf, el.data, stop, function (x, s) { if (x.id === ID.TimestampScale) info.scale = uint(buf, x.data, s) || 1000000; });
        where[ID.Info] = -1;
      } else if (el.id === ID.Tracks) {
        info.tracks = parseTracks(buf, el.data, stop);
        where[ID.Tracks] = -1;
      } else if (el.id === ID.Cues) {
        where[ID.Cues] = el.data - el.header;
      }
    });

    function element(id, maxSize, done) {
      var at = where[id];
      if (at === undefined || at < 0) return done(null);
      read(at, 16, function (e, hb) {
        if (e || !hb) return done(null);
        var el = header(hb, 0);
        if (!el || el.id !== id || el.unknown || el.size > maxSize) return done(null);
        read(at + el.header, el.size, function (e2, body) { done(e2 ? null : body); });
      });
    }

    var steps = [];
    if (where[ID.Info] >= 0) steps.push(function (next) {
      element(ID.Info, 65536, function (b) {
        if (b) children(b, 0, b.length, function (x, s) { if (x.id === ID.TimestampScale) info.scale = uint(b, x.data, s) || 1000000; });
        next();
      });
    });
    if (where[ID.Tracks] >= 0) steps.push(function (next) {
      element(ID.Tracks, 4 * 1048576, function (b) { if (b) info.tracks = parseTracks(b, 0, b.length); next(); });
    });
    steps.push(function (next) {
      var text = {};
      info.tracks.forEach(function (t) { if (TEXT_CODECS[t.codec]) text[t.number] = true; });
      if (!Object.keys(text).length) return next();
      element(ID.Cues, 16 * 1048576, function (b) {
        if (!b) return next();
        children(b, 0, b.length, function (cp, stop) {
          if (cp.id !== ID.CuePoint) return;
          var time = 0, positions = [];
          children(b, cp.data, stop, function (x, s) {
            if (x.id === ID.CueTime) time = uint(b, x.data, s);
            else if (x.id === ID.CueTrackPositions) {
              var p = { track: 0, cluster: -1, rel: -1, dur: 0 };
              children(b, x.data, s, function (y, s2) {
                if (y.id === ID.CueTrack) p.track = uint(b, y.data, s2);
                else if (y.id === ID.CueClusterPosition) p.cluster = uint(b, y.data, s2);
                else if (y.id === ID.CueRelativePosition) p.rel = uint(b, y.data, s2);
                else if (y.id === ID.CueDuration) p.dur = uint(b, y.data, s2);
              });
              positions.push(p);
            }
          });
          positions.forEach(function (p) {
            if (!text[p.track] || p.cluster < 0 || p.rel < 0) return;
            (info.cues[p.track] = info.cues[p.track] || []).push({ t: time, cluster: info.segStart + p.cluster, rel: p.rel, dur: p.dur });
          });
        });
        Object.keys(info.cues).forEach(function (k) {
          info.cues[k].sort(function (a, c) { return a.t - c.t; });
          if (info.cues[k].length) info.hasIndex = true;
        });
        next();
      });
    });
    (function run(i) {
      if (i >= steps.length) return cb(null, info);
      steps[i](function () { run(i + 1); });
    })(0);
  });
}

// MARK: - Turning a block into text

function decompress(track, data) {
  if (!track.comp) return data;
  if (track.comp.algo === 3) return track.comp.settings ? Buffer.concat([track.comp.settings, data]) : data;
  if (track.comp.algo === 0) { try { return zlib.inflateSync(data); } catch (e) { return null; } }
  return null;
}

/// Subtitle text as the app shows it: plain lines, with <i>, <b> and <u> kept.
function cleanText(track, raw) {
  var s = raw.replace(/\0+$/, '').replace(/\r/g, '');
  if (/ASS|SSA/.test(track.codec)) {
    // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    var parts = s.split(',');
    s = parts.length > 8 ? parts.slice(8).join(',') : s;
    s = s.replace(/\{\\i1\}/g, '<i>').replace(/\{\\i0\}/g, '</i>').replace(/\{\\b1\}/g, '<b>').replace(/\{\\b0\}/g, '</b>')
         .replace(/\{[^}]*\}/g, '').replace(/\\N/gi, '\n').replace(/\\h/g, ' ');
  }
  return s.replace(/<(?!\/?[ibu]>)[^>]*>/gi, '').trim();
}

/// Reads a SimpleBlock or BlockGroup's element from buf at pos: { track, rel, text?, dur } or null.
function block(buf, pos, tracksByNumber, scale) {
  var el = header(buf, pos);
  if (!el || el.unknown || el.data + el.size > buf.length) return null;
  var blockStart = -1, blockEnd = 0, dur = 0;
  if (el.id === ID.SimpleBlock) { blockStart = el.data; blockEnd = el.data + el.size; }
  else if (el.id === ID.BlockGroup) {
    children(buf, el.data, el.data + el.size, function (x, s) {
      if (x.id === ID.Block) { blockStart = x.data; blockEnd = s; }
      else if (x.id === ID.BlockDuration) dur = uint(buf, x.data, s);
    });
  } else return null;
  if (blockStart < 0) return null;
  var tn = readSize(buf, blockStart);
  if (!tn) return null;
  var p = blockStart + tn.length;
  if (p + 3 > blockEnd) return null;
  var rel = buf.readInt16BE(p);
  var flags = buf[p + 2];
  var track = tracksByNumber[tn.value];
  if (!track) return { track: tn.value, rel: rel, dur: dur, size: el.header + el.size };
  if (flags & 0x06) return { track: tn.value, rel: rel, dur: dur, size: el.header + el.size };   // laced: not used for text
  var data = decompress(track, buf.slice(p + 3, blockEnd));
  return { track: tn.value, rel: rel, dur: dur, size: el.header + el.size, text: data ? cleanText(track, data.toString('utf8')) : '' };
}

function toMs(units, scale) { return units * scale / 1e6; }

// MARK: - Fetching lines from the index

/// Fetches the lines of one track whose start falls in [fromMs, untilMs). cb(err, [{ s, e, text }]).
/// cache keeps cluster start times between calls.
function linesBetween(info, trackNumber, fromMs, untilMs, read, cache, cb) {
  var list = info.cues[trackNumber] || [];
  var track = info.tracks.filter(function (t) { return t.number === trackNumber; })[0];
  if (!track) return cb('No such subtitle track');
  var byNumber = {}; byNumber[trackNumber] = track;
  var want = list.filter(function (c) { var ms = toMs(c.t, info.scale); return ms >= fromMs && ms < untilMs && !c.done; }).slice(0, 400);
  var out = [];
  var clusters = cache.clusters = cache.clusters || {};

  function clusterData(pos, done) {
    if (clusters[pos]) return done(clusters[pos]);
    read(pos, 64, function (err, b) {
      if (err || !b) return done(null);
      var el = header(b, 0);
      if (!el || el.id !== ID.Cluster) return done(null);
      var ts = 0;
      children(b, el.data, b.length, function (x, s) { if (x.id === ID.Timestamp) { ts = uint(b, x.data, s); return false; } });
      clusters[pos] = { data: pos + el.header, ts: ts };
      done(clusters[pos]);
    });
  }

  var i = 0, active = 0, failed = 0;
  function pump() {
    while (active < 4 && i < want.length) {
      active++;
      fetchOne(want[i++], function () { active--; if (i >= want.length && !active) finish(); else pump(); });
    }
    if (!want.length) finish();
  }
  function fetchOne(c, done) {
    clusterData(c.cluster, function (cl) {
      if (!cl) { failed++; return done(); }
      var at = cl.data + c.rel;
      read(at, 4096, function (err, b) {
        if (err || !b) { failed++; return done(); }
        var got = block(b, 0, byNumber, info.scale);
        var finishLine = function (g) {
          c.done = true;
          if (!g || g.track !== trackNumber || !g.text) return done();
          var s = toMs(cl.ts + g.rel, info.scale);
          var d = g.dur || c.dur;
          out.push({ s: Math.round(s), e: Math.round(d ? s + toMs(d, info.scale) : s + 4000), text: g.text });
          done();
        };
        if (got || b.length < 16) return finishLine(got);
        // A long block (a big styled line): read exactly its size.
        var el = header(b, 0);
        if (!el || el.size > 1048576) return finishLine(null);
        read(at, el.header + el.size, function (e2, b2) { finishLine(e2 ? null : block(b2, 0, byNumber, info.scale)); });
      });
    });
  }
  var finished = false;
  function finish() {
    if (finished) return;
    finished = true;
    cb(failed && !out.length && want.length ? 'Couldn\'t read the subtitles from this file.' : null, out);
  }
  pump();
}

// MARK: - Watching a stream go by

/// Watches the bytes of a video as they're sent to the player, from any offset, and collects
/// subtitle lines. onLine({ track, s, e, text }).
function Tap(info, onLine) {
  this.info = info;
  this.onLine = onLine;
  this.byNumber = {};
  var self = this;
  info.tracks.forEach(function (t) { if (TEXT_CODECS[t.codec]) self.byNumber[t.number] = t; });
  this.buf = Buffer.alloc(0);
  this.skip = 0;          // bytes of an uninteresting element still to pass
  this.inCluster = false;
  this.clusterEnd = -1;   // bytes left in the current cluster (-1: unknown)
  this.ts = 0;
}
var CLUSTER_ID = Buffer.from([0x1F, 0x43, 0xB6, 0x75]);
Tap.prototype.write = function (chunk) {
  if (!Object.keys(this.byNumber).length) return;
  if (this.skip) {
    var n = Math.min(this.skip, chunk.length);
    this.skip -= n;
    if (this.clusterEnd >= 0) this.clusterEnd -= n;
    chunk = chunk.slice(n);
    if (!chunk.length) return;
  }
  this.buf = this.buf.length ? Buffer.concat([this.buf, chunk]) : chunk;
  var guard = 0;
  while (this.buf.length && guard++ < 100000) {
    if (!this.inCluster) {
      var at = this.buf.indexOf(CLUSTER_ID);
      if (at < 0) { this.buf = this.buf.slice(Math.max(0, this.buf.length - 3)); return; }
      var cl = header(this.buf, at);
      if (!cl) { this.buf = this.buf.slice(at); return; }
      this.inCluster = true;
      this.clusterEnd = cl.unknown ? -1 : cl.size;
      this.ts = 0;
      this.buf = this.buf.slice(cl.data);
      continue;
    }
    var el = header(this.buf, 0);
    if (!el) return;   // need more bytes
    var total = el.header + el.size;
    var sane = el.id === ID.Timestamp || el.id === ID.SimpleBlock || el.id === ID.BlockGroup || el.id === ID.Cluster ||
      el.id === 0xA7 || el.id === 0xAB || el.id === 0xBF || el.id === 0xEC || el.id === ID.Cues || el.id === 0x1254C367;
    if (!sane || el.unknown && el.id !== ID.Cluster || el.size > 64 * 1048576) {
      this.inCluster = false;   // lost track: look for the next cluster
      this.buf = this.buf.slice(1);
      continue;
    }
    if (el.id === ID.Cluster || this.clusterEnd === 0) { this.inCluster = false; continue; }
    if (el.id === ID.Timestamp) {
      if (this.buf.length < total) return;
      this.ts = uint(this.buf, el.data, el.data + el.size);
    } else if (el.id === ID.SimpleBlock || el.id === ID.BlockGroup) {
      // Peek at the track number before buffering: video and sound are just skipped.
      var first = el.id === ID.SimpleBlock ? el.data : -1;
      if (el.id === ID.BlockGroup) {
        var inner = header(this.buf, el.data);
        if (!inner) return;
        first = inner.id === ID.Block ? inner.data : (inner.id === ID.BlockDuration && this.buf.length > inner.data + inner.size ? -2 : -1);
        if (first === -2) {
          var inner2 = header(this.buf, inner.data + inner.size);
          if (!inner2) return;
          first = inner2.id === ID.Block ? inner2.data : -1;
        }
      }
      var tn = first >= 0 ? readSize(this.buf, first) : null;
      if (first >= 0 && !tn) return;
      if (!tn || !this.byNumber[tn.value] || el.size > 1048576) {
        var have = Math.min(total, this.buf.length);
        this.skip = total - have;
        if (this.clusterEnd >= 0) this.clusterEnd -= have;
        this.buf = this.buf.slice(have);
        if (this.skip) { this.buf = Buffer.alloc(0); return; }
        continue;
      }
      if (this.buf.length < total) return;
      var g = block(this.buf, 0, this.byNumber, this.info.scale);
      if (g && g.text) {
        var s = toMs(this.ts + g.rel, this.info.scale);
        this.onLine({ track: g.track, s: Math.round(s), e: Math.round(g.dur ? s + toMs(g.dur, this.info.scale) : s + 4000), text: g.text });
      }
    } else if (this.buf.length < total) {
      // Something else inside the cluster: pass over it.
      var keep = this.buf.length;
      this.skip = total - keep;
      if (this.clusterEnd >= 0) this.clusterEnd -= keep;
      this.buf = Buffer.alloc(0);
      return;
    }
    if (this.clusterEnd >= 0) this.clusterEnd -= total;
    this.buf = this.buf.slice(total);
  }
};

/// What the app's menu shows for a track.
function describe(t) {
  return { number: t.number, lang: t.lang, name: t.name, forced: t.forced, isDefault: t.isDefault,
    supported: !!TEXT_CODECS[t.codec], codec: t.codec };
}

module.exports = { open: open, linesBetween: linesBetween, Tap: Tap, describe: describe, _test: { header: header, block: block, cleanText: cleanText } };
