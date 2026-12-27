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

var SERVICE_ID = 'com.cinestash.tv.service';
var PORT = 9310;
var TOKEN = process.env.CINESTASH_TOKEN || crypto.randomBytes(16).toString('hex');
var sources = {};     // id -> { type: 'webdav'|'s3', ... }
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
  var headers = davHeaders(src);
  if (req.headers.range) headers.Range = req.headers.range;
  var upstream = request('GET', joinURL(src.url, path), headers, null, function (err, up) {
    if (err) { if (!res.headersSent) sendJSON(res, 502, { error: err.message }); else res.end(); return; }
    var out = {};
    ['content-length', 'content-range', 'accept-ranges', 'last-modified', 'etag'].forEach(function (h) {
      if (up.headers[h]) out[h] = up.headers[h];
    });
    var ext = String(path).split('.').pop().toLowerCase();
    out['content-type'] = mimeTypes[ext] || up.headers['content-type'] || 'application/octet-stream';
    if (!out['accept-ranges'] && up.statusCode === 206) out['accept-ranges'] = 'bytes';
    res.writeHead(up.statusCode, out);
    up.pipe(res);
  });
  req.on('close', function () { if (upstream && upstream.abort) upstream.abort(); });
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
      sources = {};
      body.sources.forEach(function (s) { if (s && s.id) sources[s.id] = s; });
      sendJSON(res, 200, { ok: true });
    });
  }

  if (u.pathname === '/list') {
    var src = sources[u.query.source];
    if (!src) return sendJSON(res, 404, { error: 'Unknown source' });
    var fn = src.type === 's3' ? s3List : davList;
    return fn(src, u.query.path || '/', function (err, items) {
      if (err) return sendJSON(res, 502, { error: err });
      sendJSON(res, 200, { items: items });
    });
  }

  if (u.pathname === '/stream') {
    var s = sources[u.query.source];
    if (!s) return sendJSON(res, 404, { error: 'Unknown source' });
    if (s.type === 's3') {
      res.writeHead(302, { Location: s3Link(s, u.query.path) });
      return res.end();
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

module.exports = { s3Presign: s3Presign, decodeXML: decodeXML, tag: tag, blocks: blocks };
