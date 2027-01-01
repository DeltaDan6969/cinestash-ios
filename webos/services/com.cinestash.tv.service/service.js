// Cinestash TV background service (runs on the TV in webOS's Node.js).
//
// The app's web page can't send a WebDAV password with a <video> request, and most servers don't
// allow a page to read their folder listings (CORS). This service does both: it lists folders
// (WebDAV PROPFIND, S3 ListObjectsV2) and serves videos to the TV's player on 127.0.0.1, adding the
// sign-in and passing Range requests through so seeking works. S3 videos are not proxied: the
// player is sent to a presigned link and fetches straight from the bucket.
//
// Written in ES5 with Node's built-in modules only: older TVs run old Node versions.
'use strict';

var http = require('http');
var https = require('https');
var urlLib = require('url');
var crypto = require('crypto');
var os = require('os');
var stream = require('stream');
var clouds = require('./clouds');
var mkv = require('./mkv');
var osubs = require('./osubs');

var SERVICE_ID = 'com.cinestash.tv.service';
var PORT = 9310;
var TOKEN = process.env.CINESTASH_TOKEN || crypto.randomBytes(16).toString('hex');
var sources = {};     // id -> { type: 'webdav'|'s3'|'gdrive'|'onedrive'|'dropbox'|'box'|'mega', ... }
var CLOUD = { gdrive: 1, onedrive: 1, dropbox: 1, box: 1, mega: 1 };
var PAIR_PORT = 9311;
var server = null;
var listening = false;
var waiting = [];

// MARK: - Small helpers

function decodeXML(s) {
  return String(s)
    .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&apos;/g, "'")
    .replace(/&#x([0-9a-fA-F]+);/g, function (m, h) { return String.fromCharCode(parseInt(h, 16)); })
    .replace(/&#(\d+);/g, function (m, d) { return String.fromCharCode(parseInt(d, 10)); })
    .replace(/&amp;/g, '&');
}

/// The text of the first element with this local name (any namespace prefix), or null.
function tag(xml, name) {
  var re = new RegExp('<(?:[\\w-]+:)?' + name + '(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[\\w-]+:)?' + name + '>', 'i');
  var m = re.exec(xml);
  return m ? decodeXML(m[1].trim()) : null;
}

/// Every element with this local name, as raw inner XML.
function blocks(xml, name) {
  var re = new RegExp('<(?:[\\w-]+:)?' + name + '(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[\\w-]+:)?' + name + '>', 'gi');
  var out = [], m;
  while ((m = re.exec(xml))) out.push(m[1]);
  return out;
}

function request(method, target, headers, body, cb, redirects) {
  var u = urlLib.parse(target);
  var lib = u.protocol === 'http:' ? http : https;
  var opts = { method: method, hostname: u.hostname, port: u.port, path: u.path, headers: headers || {} };
  var req = lib.request(opts, function (res) {
    var loc = res.headers.location;
    if (loc && [301, 302, 303, 307, 308].indexOf(res.statusCode) >= 0 && (redirects || 0) < 4) {
      res.resume();
      return request(method, urlLib.resolve(target, loc), headers, body, cb, (redirects || 0) + 1);
    }
    cb(null, res);
  });
  req.on('error', function (e) { cb(e); });
  req.setTimeout(30000, function () { req.abort(); });
  if (body) req.write(body);
  req.end();
  return req;
}

function readAll(res, cb) {
  var chunks = [];
  res.on('data', function (c) { chunks.push(c); });
  res.on('end', function () { cb(Buffer.concat(chunks).toString('utf8')); });
  res.on('error', function () { cb(''); });
}

function joinURL(base, path) {
  var b = base.replace(/\/+$/, '');
  var p = String(path || '/').split('/').map(function (part) { return encodeURIComponent(part); }).join('/');
  if (p.charAt(0) !== '/') p = '/' + p;
  return b + p;
}

// MARK: - WebDAV

function davHeaders(src) {
  var h = {};
  if (src.username || src.password) {
    var pair = String(src.username || '') + ':' + String(src.password || '');
    h.Authorization = 'Basic ' + (Buffer.from ? Buffer.from(pair, 'utf8') : new Buffer(pair, 'utf8')).toString('base64');
  }
  return h;
}

/// Lists one WebDAV folder: [{ name, path, folder, size, modified }].
function davList(src, path, cb) {
  var target = joinURL(src.url, path);
  if (target.charAt(target.length - 1) !== '/') target += '/';
  var body = '<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop>' +
    '<d:displayname/><d:resourcetype/><d:getcontentlength/><d:getlastmodified/></d:prop></d:propfind>';
  var headers = davHeaders(src);
  headers.Depth = '1';
  headers['Content-Type'] = 'application/xml; charset=utf-8';
  headers['Content-Length'] = Buffer.byteLength(body);
  request('PROPFIND', target, headers, body, function (err, res) {
    if (err) return cb('Couldn\'t reach the server (' + err.message + ').');
    readAll(res, function (xml) {
      if (res.statusCode === 401 || res.statusCode === 403) return cb('The server refused the user name or password.');
      if (res.statusCode >= 400) return cb('The server answered ' + res.statusCode + ' for this folder.');
      var self = urlLib.parse(target).pathname.replace(/\/+$/, '');
      var basePath = urlLib.parse(src.url).pathname.replace(/\/+$/, '');
      var items = [];
      blocks(xml, 'response').forEach(function (r) {
        var href = tag(r, 'href');
        if (!href) return;
        var hrefPath = urlLib.parse(href).pathname || href;
        var clean = hrefPath.replace(/\/+$/, '');
        var decoded;
        try { decoded = decodeURIComponent(clean); } catch (e) { decoded = clean; }
        var selfDecoded;
        try { selfDecoded = decodeURIComponent(self); } catch (e2) { selfDecoded = self; }
        if (decoded === selfDecoded) return;
        var rel = decoded.indexOf(decodeURIComponent(basePath)) === 0 ? decoded.slice(decodeURIComponent(basePath).length) : decoded;
        if (rel.charAt(0) !== '/') rel = '/' + rel;
        var rt = /<(?:[\w-]+:)?resourcetype[^>]*>([\s\S]*?)<\/(?:[\w-]+:)?resourcetype>/i.exec(r);
        var folder = !!(rt && /collection/i.test(rt[1]));
        var name = rel.split('/').pop();
        var size = parseInt(tag(r, 'getcontentlength') || '0', 10) || 0;
        var modified = Date.parse(tag(r, 'getlastmodified') || '') || 0;
        items.push({ name: name, path: rel, folder: folder, size: size, modified: modified });
      });
      cb(null, items);
    });
  });
}

// MARK: - S3 (AWS Signature Version 4)

function hmac(key, data) { return crypto.createHmac('sha256', key).update(data, 'utf8').digest(); }
function sha256(data) { return crypto.createHash('sha256').update(data, 'utf8').digest('hex'); }

function s3Encode(s, keepSlash) {
  return encodeURIComponent(s).replace(/[!'()*]/g, function (c) {
    return '%' + c.charCodeAt(0).toString(16).toUpperCase();
  }).replace(keepSlash ? /%2F/g : /$^/, '/');
}

function s3Endpoint(src) {
  var e = String(src.endpoint || '').trim().replace(/\/+$/, '');
  if (!/^https?:\/\//i.test(e)) e = 'https://' + e;
  return urlLib.parse(e);
}

/// A presigned GET link for a bucket path ("" for the bucket itself) with these query items.
function s3Presign(src, key, query, expires, now) {
  var ep = s3Endpoint(src);
  var host = ep.host;
  var path;
  if (src.pathStyle !== false) {
    path = '/' + s3Encode(src.bucket) + '/' + s3Encode(key, true);
  } else {
    host = src.bucket + '.' + ep.host;
    path = '/' + s3Encode(key, true);
  }
  var region = src.region || 'us-east-1';
  var date = now || new Date();
  var amzDate = date.toISOString().replace(/[:-]|\.\d{3}/g, '');
  var day = amzDate.slice(0, 8);
  var scope = day + '/' + region + '/s3/aws4_request';
  var q = (query || []).slice();
  q.push(['X-Amz-Algorithm', 'AWS4-HMAC-SHA256']);
  q.push(['X-Amz-Credential', src.accessKey + '/' + scope]);
  q.push(['X-Amz-Date', amzDate]);
  q.push(['X-Amz-Expires', String(expires || 86400)]);
  q.push(['X-Amz-SignedHeaders', 'host']);
  var canonicalQuery = q.map(function (p) { return [s3Encode(p[0]), s3Encode(p[1])]; })
    .sort(function (a, b) { return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : (a[1] < b[1] ? -1 : 1); })
    .map(function (p) { return p[0] + '=' + p[1]; }).join('&');
  var canonical = ['GET', path, canonicalQuery, 'host:' + host, '', 'host', 'UNSIGNED-PAYLOAD'].join('\n');
  var toSign = ['AWS4-HMAC-SHA256', amzDate, scope, sha256(canonical)].join('\n');
  var k = hmac('AWS4' + src.secretKey, day);
  k = hmac(k, region); k = hmac(k, 's3'); k = hmac(k, 'aws4_request');
  var signature = crypto.createHmac('sha256', k).update(toSign, 'utf8').digest('hex');
  return ep.protocol + '//' + host + path + '?' + canonicalQuery + '&X-Amz-Signature=' + signature;
}

function s3Root(src) {
  var p = String(src.prefix || '').replace(/^\/+|\/+$/g, '');
  return p ? p + '/' : '';
}

/// Lists one "folder" (key prefix) of a bucket. Paths are relative to the source's prefix.
function s3List(src, path, cb) {
  var rel = String(path || '/').replace(/^\/+/, '');
  if (rel && rel.charAt(rel.length - 1) !== '/') rel += '/';
  var prefix = s3Root(src) + rel;
  var items = [];
  function page(token) {
    var q = [['list-type', '2'], ['delimiter', '/'], ['prefix', prefix], ['max-keys', '1000']];
    if (token) q.push(['continuation-token', token]);
    request('GET', s3Presign(src, '', q, 600), {}, null, function (err, res) {
      if (err) return cb('Couldn\'t reach the bucket (' + err.message + ').');
      readAll(res, function (xml) {
        if (res.statusCode >= 400) {
          return cb((tag(xml, 'Message') || ('The bucket answered ' + res.statusCode)) + '.');
        }
        var root = s3Root(src);
        blocks(xml, 'CommonPrefixes').forEach(function (b) {
          var p = tag(b, 'Prefix') || '';
          var r = '/' + p.slice(root.length).replace(/\/+$/, '');
          items.push({ name: r.split('/').pop(), path: r, folder: true, size: 0, modified: 0 });
        });
        blocks(xml, 'Contents').forEach(function (b) {
          var key = tag(b, 'Key') || '';
          if (key === prefix || key.charAt(key.length - 1) === '/') return;
          var r = '/' + key.slice(root.length);
          items.push({ name: r.split('/').pop(), path: r, folder: false,
                       size: parseInt(tag(b, 'Size') || '0', 10) || 0, modified: Date.parse(tag(b, 'LastModified') || '') || 0 });
        });
        var next = tag(xml, 'NextContinuationToken');
        if (tag(xml, 'IsTruncated') === 'true' && next) return page(next);
        cb(null, items);
      });
    });
  }
  page(null);
}

function s3Link(src, path) {
  var key = s3Root(src) + String(path || '').replace(/^\/+/, '');
  return s3Presign(src, key, [], 6 * 3600);
}

// MARK: - HTTP server

function cors(res) {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, X-Token, Range');
  res.setHeader('Access-Control-Expose-Headers', 'Content-Length, Content-Range, Accept-Ranges');
}

function sendJSON(res, status, obj) {
  var body = JSON.stringify(obj);
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': Buffer.byteLength(body) });
  res.end(body);
}

function readJSON(req, cb) {
  var chunks = [];
  req.on('data', function (c) { chunks.push(c); });
  req.on('end', function () {
    try { cb(JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}')); } catch (e) { cb(null); }
  });
}

var mimeTypes = { mkv: 'video/x-matroska', mp4: 'video/mp4', m4v: 'video/mp4', mov: 'video/quicktime',
  webm: 'video/webm', avi: 'video/x-msvideo', ts: 'video/mp2t', m2ts: 'video/mp2t', mts: 'video/mp2t',
  srt: 'text/plain; charset=utf-8', vtt: 'text/vtt; charset=utf-8', ass: 'text/plain; charset=utf-8' };

/// Passes the player's request (with its Range) on to the WebDAV server, signed in.
function proxyDav(src, path, req, res) {
  proxyURL(joinURL(src.url, path), davHeaders(src), path, req, res);
}

/// Fetches a file for the player, passing its Range on and adding the sign-in headers.
function proxyURL(target, headers, path, req, res) {
  headers = headers || {};
  if (req.headers.range) headers.Range = req.headers.range;
  var upstream = request('GET', target, headers, null, function (err, up) {
    if (err) { if (!res.headersSent) sendJSON(res, 502, { error: err.message }); else res.end(); return; }
    var out = {};
    ['content-length', 'content-range', 'accept-ranges', 'last-modified', 'etag'].forEach(function (h) {
      if (up.headers[h]) out[h] = up.headers[h];
    });
    var ext = String(path).split('.').pop().toLowerCase();
    out['content-type'] = mimeTypes[ext] || up.headers['content-type'] || 'application/octet-stream';
    if (!out['accept-ranges'] && up.statusCode === 206) out['accept-ranges'] = 'bytes';
    res.writeHead(up.statusCode, out);
    var tap = subtitleTap(req);
    if (tap) up.on('data', function (c) { try { tap.write(c); } catch (e) {} });
    feed(up, res);
  });
  req.on('close', function () { if (upstream && upstream.abort) upstream.abort(); });
}

var QUIET = 20000;   // ms without data, while the player wants some, before a connection counts as dead

/// Pipes a download to the player. A player with a full buffer stops reading for a minute or more, and that
/// isn't a fault. If the download does break, the player's connection is closed, so it asks again straight away
/// instead of freezing while it waits.
function feed(up, res) {
  var last = Date.now(), done = false;
  if (up.req && up.req.setTimeout) up.req.setTimeout(0);
  var timer = setInterval(function () {
    if (up._readableState && up._readableState.flowing === false) last = Date.now();   // waiting for the player
    else if (Date.now() - last > QUIET) broken();
  }, 2000);
  function stop() { done = true; clearInterval(timer); }
  function broken() {
    if (done) return;
    stop();
    up.unpipe(res);
    if (up.destroy) up.destroy();
    hangUp(res);
  }
  up.on('data', function () { last = Date.now(); });
  up.on('end', stop);
  up.on('aborted', broken);
  up.on('error', broken);
  res.on('close', function () { stop(); if (up.destroy) up.destroy(); });
  up.pipe(res);
}

function hangUp(res) {
  var s = res.socket || res.connection;
  if (s) s.destroy();
}

var FIRST_PART = 256 * 1024, PART = 2 * 1024 * 1024, LANES = 4, TRIES = 6;
var keepHTTP = new http.Agent({ keepAlive: true, maxSockets: 12 });
var keepHTTPS = new https.Agent({ keepAlive: true, maxSockets: 12 });

/// Downloads bytes start...end of a MEGA file's link into a buffer. cb(error, buffer, status); returns a cancel function.
function megaPart(link, start, end, cb) {
  var u = urlLib.parse(link + '/' + start + '-' + end), secure = u.protocol !== 'http:';
  var finished = false, chunks = [], got = 0, want = end - start + 1;
  function done(e, b, status) { if (!finished) { finished = true; cb(e, b, status); } }
  var r = (secure ? https : http).request({ method: 'GET', hostname: u.hostname, port: u.port, path: u.path,
    agent: secure ? keepHTTPS : keepHTTP }, function (up) {
    if (up.statusCode >= 400) { up.resume(); return done('MEGA answered ' + up.statusCode, null, up.statusCode); }
    up.on('data', function (c) { chunks.push(c); got += c.length; });
    up.on('end', function () { done(got === want ? null : 'MEGA sent only part of the video', Buffer.concat(chunks)); });
    up.on('aborted', function () { done('MEGA closed the connection'); });
    up.on('error', function (e) { done(e.message); });
  });
  r.on('error', function (e) { done(e.message || 'Couldn\'t reach MEGA'); });
  r.setTimeout(12000, function () { r.abort(); done('MEGA stopped answering'); });
  r.end();
  return function () { finished = true; r.abort(); };
}

/// MEGA files are encrypted, and MEGA limits how fast each connection goes. So the file is fetched in parts that
/// start on a 16-byte block, a few at a time, then decrypted and sent in order. A part that fails is asked for
/// again. renew(cb), when given, gets a new download link for when MEGA refuses the old one.
function proxyMega(info, path, req, res, renew) {
  var size = info.size;
  var start = 0, end = size - 1, partial = false;
  var m = /bytes=(\d*)-(\d*)/.exec(req.headers.range || '');
  if (m && (m[1] || m[2])) {
    partial = true;
    if (m[1]) { start = +m[1]; if (m[2]) end = Math.min(+m[2], size - 1); }
    else { start = Math.max(0, size - +m[2]); }
  }
  if (start > end || start >= size) {
    res.writeHead(416, { 'Content-Range': 'bytes */' + size });
    return res.end();
  }
  var link = info.link, next = start - start % 16, length = FIRST_PART;
  var parts = [], closed = false, sending = false, renewing = null;
  var tap = subtitleTap(req);

  function close() {
    if (closed) return;
    closed = true;
    parts.forEach(function (p) { clearTimeout(p.timer); if (p.cancel) p.cancel(); });
    parts = [];
  }
  function fail(message) {
    if (closed) return;
    var begun = res.headersSent;
    close();
    if (begun) hangUp(res); else sendJSON(res, 502, { error: message });
  }
  function newLink(old, cb) {
    if (link !== old || !renew) return cb();
    if (renewing) return renewing.push(cb);
    renewing = [cb];
    renew(function (err, fresh) {
      if (!err && fresh && fresh.link) link = fresh.link;
      var all = renewing;
      renewing = null;
      all.forEach(function (f) { f(); });
    });
  }
  function load(p) {
    if (closed) return;
    var used = link;
    p.cancel = megaPart(used, p.start, p.end, function (err, data, status) {
      if (closed) return;
      p.cancel = null;
      if (!err) { p.data = data; return send(); }
      // 509: the account's allowance is used up, so asking again won't help.
      if (status === 509 || ++p.tries >= TRIES) { p.error = err; return send(); }
      var again = function () { if (!closed) p.timer = setTimeout(function () { load(p); }, 300 * p.tries); };
      if (status) newLink(used, again); else again();
    });
  }
  function fill() {
    while (!closed && parts.length < LANES && next <= end) {
      // Ends on a block, so the following part starts on one.
      var p = { start: next, end: Math.min(next + length - 1, end), tries: 0 };
      next = p.end + 1;
      length = PART;
      parts.push(p);
      load(p);
    }
  }
  function send() {
    if (closed || sending) return;
    var p = parts[0];
    if (!p) { if (next > end) { closed = true; res.end(); } return; }
    if (p.error) return fail(p.error);
    if (!p.data) return;
    if (!res.headersSent) {
      var ext = String(path).split('.').pop().toLowerCase();
      var headers = { 'Content-Type': mimeTypes[ext] || 'application/octet-stream', 'Accept-Ranges': 'bytes', 'Content-Length': end - start + 1 };
      if (partial) headers['Content-Range'] = 'bytes ' + start + '-' + end + '/' + size;
      res.writeHead(partial ? 206 : 200, headers);
    }
    var out = clouds.megaDecipher(info.mega, p.start).update(p.data);
    if (p.start < start) out = out.slice(start - p.start);
    p.data = null;
    if (tap) { try { tap.write(out); } catch (e) {} }
    sending = true;
    // Waits for the player to take it before fetching more, so memory use stays small.
    res.write(out, function () {
      if (closed) return;
      sending = false;
      parts.shift();
      fill();
      send();
    });
  }
  req.on('close', function () { if (!req.complete || (res.socket && res.socket.destroyed)) close(); });
  res.on('close', close);
  fill();
}

// MARK: - Reading part of a file (for subtitles inside MKVs)

var targets = {};   // source|path -> { target, at }: cloud download links, reused for 5 minutes

function fileTarget(src, path, cb) {
  if (src.type === 'webdav') return cb(null, { url: joinURL(src.url, path), headers: davHeaders(src) });
  if (src.type === 's3') return cb(null, { url: s3Link(src, path), headers: {} });
  var k = src.id + '|' + path, t = targets[k];
  if (t && Date.now() - t.at < 5 * 60 * 1000) return cb(null, t.target);
  clouds.playback(src, path, function (err, info) {
    if (err) return cb(err);
    var target = info.mega ? { mega: info } : { url: info.redirect || info.url, headers: info.redirect ? {} : (info.headers || {}) };
    targets[k] = { target: target, at: Date.now() };
    cb(null, target);
  });
}

/// Fetches length bytes from start. cb(err, buffer); the buffer is shorter at the end of the file.
function readRange(src, path, start, length, cb) {
  fileTarget(src, path, function (err, t) {
    if (err) return cb(err);
    var end = start + length - 1, aligned = start, url, headers = {};
    if (t.mega) {
      if (start >= t.mega.size) return cb(null, Buffer.alloc(0));
      end = Math.min(end, t.mega.size - 1);
      aligned = start - start % 16;
      url = t.mega.link + '/' + aligned + '-' + end;
    } else {
      url = t.url;
      Object.keys(t.headers || {}).forEach(function (h) { headers[h] = t.headers[h]; });
      headers.Range = 'bytes=' + start + '-' + end;
    }
    var finished = false;
    function done(e, b) { if (!finished) { finished = true; cb(e, b); } }
    var upstream = request('GET', url, headers, null, function (e, res) {
      if (e) return done(e.message || String(e));
      if (res.statusCode === 416) { res.resume(); return done(null, Buffer.alloc(0)); }
      if (res.statusCode >= 400) { res.resume(); delete targets[src.id + '|' + path]; return done('Storage answered ' + res.statusCode); }
      // A server that ignores Range sends the whole file: only accept that near the start.
      var skip = !t.mega && res.statusCode === 200 ? start : 0;
      if (skip > 8 * 1048576) { res.resume(); if (upstream && upstream.abort) upstream.abort(); return done('This storage can\'t send part of a file.'); }
      var body = t.mega ? res.pipe(clouds.megaDecipher(t.mega.mega, aligned)) : res;
      var chunks = [], got = 0, want = skip + (start - aligned) + length;
      body.on('data', function (c) {
        chunks.push(c); got += c.length;
        if (got >= want) { if (upstream && upstream.abort) upstream.abort(); finish(); }
      });
      body.on('end', finish);
      body.on('error', function () { finish(); });
      function finish() {
        var all = Buffer.concat(chunks);
        done(null, all.slice(skip + (start - aligned), skip + (start - aligned) + length));
      }
    });
  });
}

// MARK: - Subtitles inside MKV files

var subFiles = {};   // source|path -> { info, error, waiting, lines: { track: { key: line } }, cache, used }

function subFile(src, path, cb) {
  var k = src.id + '|' + path, f = subFiles[k];
  if (f && (f.info || f.error)) { f.used = Date.now(); return cb(f.error, f); }
  if (f) return f.waiting.push(cb);
  // Keep a handful of files.
  var keys = Object.keys(subFiles);
  if (keys.length > 6) {
    keys.sort(function (a, b) { return (subFiles[a].used || 0) - (subFiles[b].used || 0); });
    delete subFiles[keys[0]];
  }
  f = subFiles[k] = { waiting: [cb], lines: {}, cache: {}, used: Date.now() };
  mkv.open(function (start, length, done) { readRange(src, path, start, length, done); }, function (err, info) {
    f.error = err || null;
    f.info = info || null;
    if (err) setTimeout(function () { if (subFiles[k] === f) delete subFiles[k]; }, 60000);
    f.waiting.splice(0).forEach(function (w) { w(f.error, f); });
  });
}

function addLine(f, line) {
  var t = f.lines[line.track] = f.lines[line.track] || {};
  t[line.s + '|' + line.text] = { s: line.s, e: line.e, text: line.text };
}

/// For the player's video requests: a tap that collects subtitle lines from MKVs whose track list
/// is already known (the app asks for it as soon as a video opens).
function subtitleTap(req) {
  var u = urlLib.parse(req.url, true);
  if (!/\.mkv$/i.test(u.query.path || '')) return null;
  var f = subFiles[u.query.source + '|' + u.query.path];
  if (!f || !f.info || !f.info.tracks.length) return null;
  return new mkv.Tap(f.info, function (line) { addLine(f, line); });
}

// MARK: - Receiving accounts from the iPhone app
//
// While the "Add from iPhone" page is open, a second server listens on the home network. The
// QR code on screen holds its address and a one-off key; the iPhone encrypts the accounts with
// that key (AES-256-GCM), so nobody else on the Wi-Fi can read or fake them.

var pair = null;   // { id, key, received, timer }
var lan = null;    // the home-network server: pairing while the page is open, then linked iPhones
var links = [];    // [{ id, key (Buffer), name }] from the app; a linked iPhone can use the remote and swap progress
var events = [];   // for the app: { type: 'key' | 'text' | 'progress' | 'link', ... }
var waiting = [];  // /events requests waiting for something to happen
var snapshot = { items: {} };   // the TV's watch progress, kept up to date by the app
var seenNonces = [];

function pushEvent(e) {
  events.push(e);
  if (events.length > 200) events.splice(0, events.length - 200);
  waiting.splice(0).forEach(function (w) { clearTimeout(w.timer); sendJSON(w.res, 200, { events: events.splice(0) }); });
}

function seal(key, obj) {
  var iv = crypto.randomBytes(12);
  var c = crypto.createCipheriv('aes-256-gcm', key, iv);
  var body = Buffer.concat([c.update(Buffer.from(JSON.stringify(obj), 'utf8')), c.final()]);
  return Buffer.concat([iv, body, c.getAuthTag()]).toString('base64');
}
function open(key, text) {
  var box = text && Buffer.from(String(text), 'base64');
  if (!box || box.length <= 28) return null;
  try {
    var d = crypto.createDecipheriv('aes-256-gcm', key, box.slice(0, 12));
    d.setAuthTag(box.slice(box.length - 16));
    return { nonce: box.slice(0, 12).toString('hex'),
             value: JSON.parse(Buffer.concat([d.update(box.slice(12, box.length - 16)), d.final()]).toString('utf8')) };
  } catch (e) { return null; }
}
function readBody(req, cb) {
  var chunks = [], total = 0;
  req.on('data', function (c) { total += c.length; if (total < 2e6) chunks.push(c); });
  req.on('end', function () {
    try { cb(JSON.parse(Buffer.concat(chunks).toString('utf8'))); } catch (e) { cb(null); }
  });
}

/// A message from a linked iPhone: a remote button, typed text, or its watch progress.
function linkHandle(id, req, res) {
  var link = links.filter(function (l) { return l.id === id; })[0];
  if (!link || req.method !== 'POST') { res.writeHead(404); return res.end(); }
  readBody(req, function (body) {
    var got = open(link.key, body && body.box);
    var msg = got && got.value;
    // Stale or replayed messages are ignored.
    if (!msg || Math.abs(Date.now() - (msg.t || 0)) > 5 * 60 * 1000 || seenNonces.indexOf(got.nonce) >= 0) {
      return sendJSON(res, 400, { error: 'This iPhone needs linking again.' });
    }
    seenNonces.push(got.nonce);
    if (seenNonces.length > 500) seenNonces.splice(0, 250);
    var reply = { ok: true };
    if (msg.type === 'hello') reply.name = 'Cinestash on the TV';
    else if (msg.type === 'key' && typeof msg.key === 'string') pushEvent({ type: 'key', key: msg.key.slice(0, 20) });
    else if (msg.type === 'text' && typeof msg.text === 'string') pushEvent({ type: 'text', text: msg.text.slice(0, 200) });
    else if (msg.type === 'progress' && msg.items && typeof msg.items === 'object') {
      pushEvent({ type: 'progress', items: msg.items });
      reply.items = snapshot.items;
    }
    sendJSON(res, 200, { box: seal(link.key, reply) });
  });
}

function lanHandle(req, res) {
  var path = req.url.split('?')[0];
  var m = /^\/link\/([\w-]+)$/.exec(path);
  if (m) return linkHandle(m[1], req, res);
  return pairHandle(req, res);
}

function ensureLan(cb) {
  if (lan) return cb(null);
  var server = http.createServer(lanHandle);
  server.on('error', function (e) { if (lan === server) lan = null; cb(e.message); });
  server.listen(PAIR_PORT, '0.0.0.0', function () { lan = server; cb(null); });
}

function lanAddresses() {
  var out = [];
  var ifaces = {};
  try { ifaces = os.networkInterfaces(); } catch (e) { ifaces = {}; }
  Object.keys(ifaces).forEach(function (name) {
    (ifaces[name] || []).forEach(function (a) {
      if ((a.family === 'IPv4' || a.family === 4) && !a.internal) out.push(a.address);
    });
  });
  // On the Meta Quest the app passes the headset's addresses in (Android hides them from Node).
  if (!out.length && process.env.CINESTASH_LAN) out = process.env.CINESTASH_LAN.split(',').filter(Boolean);
  return out;
}

/// Turns an account from the iPhone into a TV source.
function fromPhone(a) {
  var s = { type: a.kind, name: a.name || '', detail: a.detail || '' };
  var o = a.oauth || {}, m = a.mega || {}, d = a.webdav || {}, b = a.s3 || {};
  if (CLOUD[a.kind] && a.kind !== 'mega') {
    s.clientId = o.clientId; s.clientSecret = o.clientSecret || ''; s.tokenURL = o.tokenURL || '';
    s.refreshToken = o.refreshToken; s.accessToken = o.accessToken || ''; s.expiresAt = o.expiresAt || 0;
    if (!s.clientId || !s.refreshToken) return null;
  } else if (a.kind === 'mega') {
    s.email = m.email || ''; s.password = m.password || ''; s.sid = m.sid || '';
    s.masterKey = m.masterKey; s.folderHandle = m.folderHandle || '';
    if (!s.masterKey) return null;
  } else if (a.kind === 'webdav') {
    s.url = d.url; s.username = d.username || ''; s.password = d.password || '';
    if (!s.url) return null;
  } else if (a.kind === 's3') {
    s.endpoint = b.endpoint; s.region = b.region || 'us-east-1'; s.bucket = b.bucket; s.prefix = b.prefix || '';
    s.pathStyle = b.pathStyle !== false; s.accessKey = b.accessKey; s.secretKey = b.secretKey;
    if (!s.endpoint || !s.bucket) return null;
  } else return null;
  return s;
}

function pairHandle(req, res) {
  var m = /^\/pair\/([\w-]+)$/.exec(req.url.split('?')[0]);
  if (!pair || req.method !== 'POST' || !m || m[1] !== pair.id) { res.writeHead(404); return res.end(); }
  readBody(req, function (body) {
    if (!pair) { res.writeHead(410); return res.end(); }
    var got = open(pair.key, body && body.box);
    var payload = got && got.value;
    if (!payload || !Array.isArray(payload.accounts)) return sendJSON(res, 400, { error: 'This code has changed. Scan the code on the TV again.' });
    var added = payload.accounts.map(fromPhone).filter(Boolean);
    pair.received = pair.received.concat(added);
    var reply = { ok: true, added: added.length };
    // "Keep this iPhone linked": a lasting key for the remote and shared progress, sent back
    // encrypted with the code's key so only that iPhone can read it.
    if (payload.link) {
      var l = { id: crypto.randomBytes(8).toString('hex'), key: crypto.randomBytes(32),
                name: String(payload.link.name || 'iPhone').slice(0, 60) };
      links.push(l);
      pushEvent({ type: 'link', link: { id: l.id, key: l.key.toString('base64'), name: l.name, at: Date.now() } });
      reply.link = seal(pair.key, { id: l.id, key: l.key.toString('base64') });
    }
    sendJSON(res, 200, reply);
  });
}

function pairStop() {
  if (!pair) return;
  clearTimeout(pair.timer);
  pair = null;
}

function pairStart(cb) {
  if (pair) return cb(null);
  ensureLan(function (err) {
    if (err) return cb(err);
    pair = { id: crypto.randomBytes(6).toString('hex'), key: crypto.randomBytes(32), received: [] };
    pair.timer = setTimeout(pairStop, 20 * 60 * 1000);
    cb(null);
  });
}

function handle(req, res) {
  cors(res);
  if (req.method === 'OPTIONS') { res.writeHead(204); return res.end(); }
  var u = urlLib.parse(req.url, true);
  var token = req.headers['x-token'] || u.query.t;
  if (token !== TOKEN) return sendJSON(res, 403, { error: 'Wrong token' });

  if (u.pathname === '/ping') return sendJSON(res, 200, { ok: true, sources: Object.keys(sources).length });

  if (u.pathname === '/sources' && req.method === 'POST') {
    return readJSON(req, function (body) {
      if (!body || !body.sources) return sendJSON(res, 400, { error: 'No sources' });
      var old = sources;
      sources = {};
      body.sources.forEach(function (s) {
        if (!s || !s.id) return;
        var before = old[s.id];
        // Keep tokens refreshed here that the app hasn't saved yet.
        if (before && (before.expiresAt || 0) > (s.expiresAt || 0)) {
          ['accessToken', 'refreshToken', 'expiresAt'].forEach(function (k) { s[k] = before[k]; });
        }
        if (before && before.sid && before.type === 'mega' && s.sid !== before.sid) s.sid = before.sid;
        sources[s.id] = s;
      });
      Object.keys(old).forEach(function (id) { if (!sources[id]) clouds.forget(id); });
      sendJSON(res, 200, { ok: true });
    });
  }

  // New tokens (and MEGA sessions) for the app to save.
  if (u.pathname === '/updates') return sendJSON(res, 200, { updates: clouds.takeUpdates() });
  // Linked iPhones, from the app's storage. Listening starts once there is at least one.
  if (u.pathname === '/links' && req.method === 'POST') {
    return readBody(req, function (body) {
      links = ((body && body.links) || []).filter(function (l) { return l && l.id && l.key; })
        .map(function (l) { return { id: String(l.id), key: Buffer.from(String(l.key), 'base64'), name: l.name || '' }; })
        .filter(function (l) { return l.key.length === 32; });
      if (!links.length) return sendJSON(res, 200, { ok: true, listening: !!lan });
      ensureLan(function (err) { sendJSON(res, 200, { ok: !err, listening: !!lan, error: err || undefined }); });
    });
  }
  if (u.pathname === '/progress' && req.method === 'POST') {
    return readBody(req, function (body) {
      if (body && body.items && typeof body.items === 'object') snapshot = { items: body.items };
      sendJSON(res, 200, { ok: true });
    });
  }
  if (u.pathname === '/events') {
    if (events.length) return sendJSON(res, 200, { events: events.splice(0) });
    var w = { res: res };
    w.timer = setTimeout(function () { waiting = waiting.filter(function (x) { return x !== w; }); sendJSON(res, 200, { events: [] }); }, 25000);
    waiting.push(w);
    req.on('close', function () { clearTimeout(w.timer); waiting = waiting.filter(function (x) { return x !== w; }); });
    return;
  }

  if (u.pathname === '/mega/login' && req.method === 'POST') {
    return readJSON(req, function (body) {
      if (!body) return sendJSON(res, 400, { error: 'Nothing sent' });
      var done = function (err, session) {
        if (err) return sendJSON(res, 400, { error: err });
        sendJSON(res, 200, { session: session });
      };
      if (body.link) {
        var parsed = clouds.parseFolderLink(body.link);
        if (!parsed) return done('That isn\'t a MEGA folder link. It should look like https://mega.nz/folder/…#…');
        var test = { id: 'check-' + Date.now(), type: 'mega', masterKey: parsed.masterKey, folderHandle: parsed.folderHandle };
        return clouds.megaCheck(test, function (err) { clouds.forget(test.id); done(err, parsed); });
      }
      clouds.megaLogin(body.email, body.password || '', body.mfa, done);
    });
  }

  if (u.pathname === '/pair/start') {
    return pairStart(function (err) {
      if (err) return sendJSON(res, 500, { error: 'Couldn\'t listen on the home network (' + err + ').' });
      sendJSON(res, 200, { id: pair.id, key: pair.key.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, ''),
        hosts: lanAddresses(), port: PAIR_PORT });
    });
  }
  if (u.pathname === '/pair/status') {
    var got = pair ? pair.received.splice(0) : [];
    return sendJSON(res, 200, { open: !!pair, received: got });
  }
  if (u.pathname === '/pair/stop') { pairStop(); return sendJSON(res, 200, { ok: true }); }

  if (u.pathname === '/list') {
    var src = sources[u.query.source];
    if (!src) return sendJSON(res, 404, { error: 'Unknown source' });
    if (u.query.fresh) clouds.stale(src.id);
    var fn = CLOUD[src.type] ? clouds.list : src.type === 's3' ? s3List : davList;
    return fn(src, u.query.path || '/', function (err, items) {
      if (err) return sendJSON(res, 502, { error: err });
      sendJSON(res, 200, { items: items });
    });
  }

  if (u.pathname === '/subs/tracks' || u.pathname === '/subs/lines') {
    var ss = sources[u.query.source];
    if (!ss) return sendJSON(res, 404, { error: 'Unknown source' });
    var sp = u.query.path || '/';
    if (!/\.mkv$/i.test(sp)) return sendJSON(res, 200, { tracks: [], lines: [] });
    return subFile(ss, sp, function (err, f) {
      if (err) return sendJSON(res, 200, { tracks: [], lines: [], error: err });
      if (u.pathname === '/subs/tracks') {
        return sendJSON(res, 200, { tracks: f.info.tracks.map(mkv.describe), index: f.info.hasIndex });
      }
      var track = +u.query.track, from = +u.query.from || 0, to = +u.query.to || from + 120000;
      function reply(e) {
        var t = f.lines[track] || {};
        var lines = Object.keys(t).map(function (k) { return t[k]; })
          .filter(function (l) { return l.e >= from && l.s < to; })
          .sort(function (a, b) { return a.s - b.s; });
        sendJSON(res, 200, { lines: lines, index: f.info.hasIndex, error: e || undefined });
      }
      if (!f.info.cues[track]) return reply();
      mkv.linesBetween(f.info, track, from, to, function (start, length, done) { readRange(ss, sp, start, length, done); },
        f.cache, function (e, lines) { (lines || []).forEach(function (l) { l.track = track; addLine(f, l); }); reply(e); });
    });
  }

  if (u.pathname === '/osubs/config' && req.method === 'POST') {
    return readJSON(req, function (body) { osubs.setConfig(body || {}); sendJSON(res, 200, { ok: true }); });
  }
  if (u.pathname === '/osubs/test') {
    return osubs.signIn(function (err) {
      if (err) return sendJSON(res, 502, { error: err });
      osubs.search({ kind: 'movie', tmdb: 550 }, function (e) { sendJSON(res, e ? 502 : 200, e ? { error: e } : { ok: true }); });
    });
  }
  if (u.pathname === '/osubs/search') {
    return osubs.search(u.query, function (err, results) { sendJSON(res, err ? 502 : 200, err ? { error: err } : { results: results }); });
  }
  if (u.pathname === '/osubs/file') {
    return osubs.file(u.query.id, function (err, text) {
      if (err) return sendJSON(res, 502, { error: err });
      res.writeHead(200, { 'Content-Type': mimeTypes.srt, 'Content-Length': text.length });
      res.end(text);
    });
  }

  // For an app whose own player can fetch (and decrypt) the video itself, without it passing through here.
  if (u.pathname === '/direct') {
    var ds = sources[u.query.source], dp = u.query.path || '/';
    if (!ds) return sendJSON(res, 404, { error: 'Unknown source' });
    if (ds.type === 's3') return sendJSON(res, 200, { url: s3Link(ds, dp), headers: {} });
    if (!CLOUD[ds.type]) return sendJSON(res, 200, { url: joinURL(ds.url, dp), headers: davHeaders(ds) });
    return clouds.playback(ds, dp, function (err, info) {
      if (err) return sendJSON(res, 502, { error: err });
      if (info.mega) {
        return sendJSON(res, 200, { mega: info.link, size: info.size, key: info.mega.key.toString('base64'), nonce: info.mega.nonce.slice(0, 8).toString('base64') });
      }
      sendJSON(res, 200, { url: info.redirect || info.url, headers: info.redirect ? {} : (info.headers || {}) });
    });
  }

  if (u.pathname === '/stream') {
    var s = sources[u.query.source];
    if (!s) return sendJSON(res, 404, { error: 'Unknown source' });
    if (s.type === 's3') {
      res.writeHead(302, { Location: s3Link(s, u.query.path) });
      return res.end();
    }
    if (CLOUD[s.type]) {
      var spath = u.query.path || '/';
      return clouds.playback(s, spath, function (err, info) {
        if (err) return sendJSON(res, 502, { error: err });
        if (info.redirect) { res.writeHead(302, { Location: info.redirect }); return res.end(); }
        if (info.mega) return proxyMega(info, spath, req, res, function (done) { clouds.playback(s, spath, done); });
        proxyURL(info.url, info.headers, spath, req, res);
      });
    }
    return proxyDav(s, u.query.path || '/', req, res);
  }

  sendJSON(res, 404, { error: 'Not found' });
}

function startServer(cb) {
  if (listening) return cb(PORT);
  waiting.push(cb);
  if (server) return;
  server = http.createServer(handle);
  server.on('error', function (e) {
    console.error('Cinestash service: ' + e.message);
    waiting.splice(0).forEach(function (w) { w(0, e.message); });
    server = null;
  });
  server.listen(PORT, '127.0.0.1', function () {
    listening = true;
    waiting.splice(0).forEach(function (w) { w(PORT); });
  });
}

// MARK: - Luna (on the TV) or standalone (for testing on a computer)

var Service = null;
try { Service = require('webos-service'); } catch (e) { Service = null; }

if (Service) {
  var service = new Service(SERVICE_ID);
  var keepAlive = null;
  service.register('start', function (message) {
    if (!keepAlive && service.activityManager) {
      service.activityManager.create('cinestash-keepalive', function (activity) { keepAlive = activity; });
    }
    startServer(function (port, error) {
      if (!port) return message.respond({ returnValue: false, errorText: error || 'Couldn\'t start' });
      message.respond({ returnValue: true, port: port, token: TOKEN });
    });
  });
  // The app keeps this subscription open while it runs, so webOS doesn't stop the service.
  service.register('keepAlive', function (message) {
    message.respond({ returnValue: true, subscribed: !!message.isSubscription });
  }, function () {});
} else if (require.main === module) {
  startServer(function (port) { console.log('Cinestash service on http://127.0.0.1:' + port + ' token ' + TOKEN); });
}

module.exports = { proxyURL: proxyURL, readRange: readRange, subFiles: subFiles, proxyMega: proxyMega, handle: handle, fromPhone: fromPhone, s3Presign: s3Presign, decodeXML: decodeXML, tag: tag, blocks: blocks };
