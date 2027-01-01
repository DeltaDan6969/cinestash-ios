// Cinestash TV: Google Drive, OneDrive, Dropbox, Box and MEGA.
//
// The app only knows folders by path ("/Films/Arrival"), like WebDAV. Services that know files by
// id (everything here but Dropbox) get a path → id map that fills in as folders are listed, and
// is rebuilt by walking down from the top when needed.
//
// Sign-ins for Google, Microsoft, Dropbox and Box arrive from the iPhone app with a refresh
// token; this file refreshes access tokens and reports new ones through takeUpdates(), so the
// app can save them.
'use strict';
var https = require('https');
var urlLib = require('url');
var crypto = require('crypto');

var updates = {};     // source id -> fields the app should save (new tokens, MEGA session)
var idCache = {};     // source id -> { path: id }
var megaTrees = {};   // source id -> { at, nodes, children, top }

function takeUpdates() {
  var out = updates;
  updates = {};
  return out;
}

function forget(id) {
  delete idCache[id];
  delete megaTrees[id];
}

// MARK: - HTTP helpers

/// One HTTPS request; calls back (err, status, headers, bodyBuffer). Doesn't follow redirects.
function fetch(method, target, headers, body, cb) {
  var u = urlLib.parse(target);
  var opts = { method: method, hostname: u.hostname, port: u.port, path: u.path, headers: headers || {} };
  if (body && !opts.headers['Content-Length']) opts.headers['Content-Length'] = Buffer.byteLength(body);
  var req = https.request(opts, function (res) {
    var chunks = [];
    res.on('data', function (c) { chunks.push(c); });
    res.on('end', function () { cb(null, res.statusCode, res.headers, Buffer.concat(chunks)); });
    res.on('error', function (e) { cb(e); });
  });
  req.on('error', function (e) { cb(e); });
  req.setTimeout(60000, function () { req.abort(); });
  if (body) req.write(body);
  req.end();
}

function parseJSON(buf) {
  try { return JSON.parse(buf.toString('utf8')); } catch (e) { return null; }
}

function form(params) {
  return Object.keys(params).filter(function (k) { return params[k] != null && params[k] !== ''; })
    .map(function (k) { return encodeURIComponent(k) + '=' + encodeURIComponent(params[k]); }).join('&');
}

function errorText(status, json, fallback) {
  var e = json && (json.error_description || (json.error && (json.error.message || json.error_summary || json.error)) ||
    json.message || json.error_summary);
  if (typeof e === 'object') e = JSON.stringify(e);
  return (fallback || 'The service answered ' + status) + (e ? ': ' + e : '.');
}

// MARK: - OAuth tokens

var tokenURLs = {
  gdrive: 'https://oauth2.googleapis.com/token',
  onedrive: 'https://login.microsoftonline.com/common/oauth2/v2.0/token',
  dropbox: 'https://api.dropboxapi.com/oauth2/token',
  box: 'https://api.box.com/oauth2/token'
};
var refreshing = {};

/// A working access token for this source, refreshing it when it's about to run out.
function accessToken(src, force, cb) {
  if (!force && src.accessToken && (src.expiresAt || 0) - Date.now() > 120000) return cb(null, src.accessToken);
  if (!src.refreshToken) return cb('This account needs signing in again. Send it from the iPhone app again.');
  if (refreshing[src.id]) return refreshing[src.id].push(cb);
  refreshing[src.id] = [cb];
  var params = { grant_type: 'refresh_token', refresh_token: src.refreshToken, client_id: src.clientId };
  if (src.clientSecret) params.client_secret = src.clientSecret;
  if (src.type === 'onedrive') params.scope = 'Files.Read.All User.Read offline_access';
  var body = form(params);
  fetch('POST', src.tokenURL || tokenURLs[src.type], { 'Content-Type': 'application/x-www-form-urlencoded' }, body,
    function (err, status, h, buf) {
      var waiting = refreshing[src.id] || [];
      delete refreshing[src.id];
      var json = buf && parseJSON(buf);
      var result;
      if (err) result = 'Couldn\'t reach the sign-in server (' + err.message + ').';
      else if (status !== 200 || !json || !json.access_token) {
        result = status === 400 || status === 401
          ? 'This account\'s sign-in has run out. Send it from the iPhone app again.'
          : errorText(status, json, 'Signing in failed (' + status + ')');
      }
      if (!result) {
        src.accessToken = json.access_token;
        if (json.refresh_token) src.refreshToken = json.refresh_token;
        src.expiresAt = Date.now() + (json.expires_in || 3600) * 1000;
        updates[src.id] = { accessToken: src.accessToken, refreshToken: src.refreshToken, expiresAt: src.expiresAt };
      }
      waiting.forEach(function (w) { result ? w(result) : w(null, src.accessToken); });
    });
}

/// An API call with the account's token; refreshes once and retries after a 401.
function api(src, method, target, headers, body, cb, retried) {
  accessToken(src, false, function (err, token) {
    if (err) return cb(err);
    var h = {};
    Object.keys(headers || {}).forEach(function (k) { h[k] = headers[k]; });
    h.Authorization = 'Bearer ' + token;
    fetch(method, target, h, body, function (e, status, rh, buf) {
      if (e) return cb('Couldn\'t reach the service (' + e.message + ').');
      if (status === 401 && !retried) {
        src.accessToken = null;
        return api(src, method, target, headers, body, cb, true);
      }
      var json = parseJSON(buf);
      if (status >= 400) return cb(errorText(status, json));
      cb(null, json, rh, status);
    });
  });
}

// MARK: - Path ↔ id

function rootID(src) {
  return { gdrive: 'root', onedrive: '', box: '0', mega: '' }[src.type];
}

function cacheFor(src) {
  if (!idCache[src.id]) idCache[src.id] = { '/': rootID(src) };
  return idCache[src.id];
}

function cleanPath(path) {
  var p = '/' + String(path || '/').split('/').filter(Boolean).join('/');
  return p;
}

/// Finds the id of the folder or file at this path.
function resolve(src, path, cb) {
  path = cleanPath(path);
  var cache = cacheFor(src);
  if (cache.hasOwnProperty(path)) return cb(null, cache[path]);
  var parts = path.split('/');
  var name = parts.pop();
  var parent = parts.join('/') || '/';
  resolve(src, parent, function (err, parentID) {
    if (err) return cb(err);
    listID(src, parentID, function (e, items) {
      if (e) return cb(e);
      items.forEach(function (it) { cache[joinPath(parent, it.name)] = it.id; });
      if (!cache.hasOwnProperty(path)) return cb('"' + name + '" isn\'t there any more.');
      cb(null, cache[path]);
    });
  });
}

function joinPath(parent, name) {
  return (parent === '/' ? '' : parent) + '/' + name;
}

/// Lists a folder by path: [{ name, path, folder, size, modified }].
function list(src, path, cb) {
  if (src.type === 'dropbox') return dropboxList(src, path, cb);
  path = cleanPath(path);
  resolve(src, path, function (err, id) {
    if (err) return cb(err);
    listID(src, id, function (e, items) {
      if (e) return cb(e);
      var cache = cacheFor(src);
      cb(null, items.map(function (it) {
        var p = joinPath(path, it.name);
        cache[p] = it.id;
        return { name: it.name, path: p, folder: it.folder, size: it.size || 0, modified: it.modified || 0 };
      }));
    });
  });
}

function listID(src, id, cb) {
  if (src.type === 'gdrive') return driveList(src, id, cb);
  if (src.type === 'onedrive') return oneDriveList(src, id, cb);
  if (src.type === 'box') return boxList(src, id, cb);
  if (src.type === 'mega') return megaList(src, id, cb);
  cb('Unknown source type.');
}

// MARK: - Google Drive

function driveList(src, id, cb) {
  var out = [];
  (function page(token) {
    var q = { q: '\'' + id + '\' in parents and trashed = false', pageSize: 1000,
      fields: 'nextPageToken,files(id,name,mimeType,size,modifiedTime)',
      supportsAllDrives: 'true', includeItemsFromAllDrives: 'true' };
    if (token) q.pageToken = token;
    api(src, 'GET', 'https://www.googleapis.com/drive/v3/files?' + form(q), {}, null, function (err, json) {
      if (err) return cb(err);
      (json.files || []).forEach(function (f) {
        var folder = f.mimeType === 'application/vnd.google-apps.folder';
        if (!folder && f.mimeType.indexOf('application/vnd.google-apps.') === 0) return;
        out.push({ id: f.id, name: f.name, folder: folder, size: +f.size || 0, modified: Date.parse(f.modifiedTime) || 0 });
      });
      if (json.nextPageToken) page(json.nextPageToken); else cb(null, out);
    });
  })();
}

// MARK: - OneDrive

function oneDriveList(src, id, cb) {
  var out = [];
  var first = 'https://graph.microsoft.com/v1.0/me/drive/' + (id ? 'items/' + id : 'root') +
    '/children?$top=999&$select=id,name,size,lastModifiedDateTime,folder,file';
  (function page(target) {
    api(src, 'GET', target, {}, null, function (err, json) {
      if (err) return cb(err);
      (json.value || []).forEach(function (f) {
        out.push({ id: f.id, name: f.name, folder: !!f.folder, size: f.size || 0, modified: Date.parse(f.lastModifiedDateTime) || 0 });
      });
      if (json['@odata.nextLink']) page(json['@odata.nextLink']); else cb(null, out);
    });
  })(first);
}

// MARK: - Box

function boxList(src, id, cb) {
  var out = [];
  (function page(offset) {
    var target = 'https://api.box.com/2.0/folders/' + id + '/items?fields=id,type,name,size,modified_at&limit=1000&offset=' + offset;
    api(src, 'GET', target, {}, null, function (err, json) {
      if (err) return cb(err);
      var entries = json.entries || [];
      entries.forEach(function (e) {
        if (e.type !== 'file' && e.type !== 'folder') return;
        out.push({ id: e.id, name: e.name, folder: e.type === 'folder', size: e.size || 0, modified: Date.parse(e.modified_at) || 0 });
      });
      var next = offset + entries.length;
      if (entries.length && next < (json.total_count || 0)) page(next); else cb(null, out);
    });
  })(0);
}

// MARK: - Dropbox (paths, no ids needed)

function dropboxRPC(src, endpoint, body, cb) {
  var payload = body == null ? null : JSON.stringify(body);
  var headers = payload == null ? {} : { 'Content-Type': 'application/json' };
  api(src, 'POST', 'https://api.dropboxapi.com/2/' + endpoint, headers, payload, cb);
}

function dropboxList(src, path, cb) {
  path = cleanPath(path);
  var out = [];
  function add(json) {
    (json.entries || []).forEach(function (e) {
      if (e['.tag'] !== 'file' && e['.tag'] !== 'folder') return;
      out.push({ name: e.name, path: joinPath(path, e.name), folder: e['.tag'] === 'folder', size: e.size || 0,
        modified: Date.parse(e.server_modified) || 0 });
    });
  }
  dropboxRPC(src, 'files/list_folder', { path: path === '/' ? '' : path, limit: 2000 }, function (err, json) {
    if (err) return cb(err);
    add(json);
    (function more(j) {
      if (!j.has_more) return cb(null, out);
      dropboxRPC(src, 'files/list_folder/continue', { cursor: j.cursor }, function (e, next) {
        if (e) return cb(e);
        add(next);
        more(next);
      });
    })(json);
  });
}

// MARK: - Playing

/// Works out how the player should fetch a file. Calls back with one of:
///   { redirect: url }                       a link that needs no sign-in
///   { url, headers }                        fetch with these headers (passing the Range on)
///   { mega: node, link }                    MEGA: fetch encrypted, decrypt on the way
function playback(src, path, cb) {
  path = cleanPath(path);
  if (src.type === 'dropbox') {
    return dropboxRPC(src, 'files/get_temporary_link', { path: path }, function (err, json) {
      if (err) return cb(err);
      cb(null, { redirect: json.link });
    });
  }
  resolve(src, path, function (err, id) {
    if (err) return cb(err);
    if (src.type === 'gdrive') {
      return accessToken(src, false, function (e, token) {
        if (e) return cb(e);
        cb(null, { url: 'https://www.googleapis.com/drive/v3/files/' + id + '?alt=media&supportsAllDrives=true',
          headers: { Authorization: 'Bearer ' + token } });
      });
    }
    if (src.type === 'onedrive') {
      return api(src, 'GET', 'https://graph.microsoft.com/v1.0/me/drive/items/' + id + '?$select=id,@microsoft.graph.downloadUrl',
        {}, null, function (e, json) {
          if (e) return cb(e);
          if (json['@microsoft.graph.downloadUrl']) return cb(null, { redirect: json['@microsoft.graph.downloadUrl'] });
          cb('OneDrive didn\'t give a download link for this file.');
        });
    }
    if (src.type === 'box') {
      // /content answers with a redirect to a signed download link.
      return api(src, 'GET', 'https://api.box.com/2.0/files/' + id + '/content', {}, null, function (e, json, h, status) {
        if (e) return cb(e);
        if (h && h.location) return cb(null, { redirect: h.location });
        cb('Box didn\'t give a download link for this file (' + status + ').');
      });
    }
    if (src.type === 'mega') {
      var tree = megaTrees[src.id];
      var node = tree && tree.nodes[id];
      if (!node) return cb('This file is no longer in MEGA.');
      return megaCall(src, { a: 'g', g: 1, ssl: 2, n: id }, function (e, json) {
        if (e) return cb(e);
        if (json.e && json.e < 0) return cb(megaError(json.e));
        if (!json.g) return cb(megaError(-17));
        cb(null, { mega: node, link: json.g, size: json.s || node.size });
      });
    }
    cb('Unknown source type.');
  });
}

// MARK: - MEGA

function b64u(buf) {
  return buf.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
function fromB64u(s) {
  s = String(s || '').replace(/-/g, '+').replace(/_/g, '/');
  while (s.length % 4) s += '=';
  return Buffer.from(s, 'base64');
}

function aesECB(key, data, encrypt) {
  var c = encrypt ? crypto.createCipheriv('aes-128-ecb', key, null) : crypto.createDecipheriv('aes-128-ecb', key, null);
  c.setAutoPadding(false);
  return Buffer.concat([c.update(data), c.final()]);
}

function aesCBCZero(key, data) {
  var usable = data.slice(0, data.length - data.length % 16);
  var d = crypto.createDecipheriv('aes-128-cbc', key, Buffer.alloc(16));
  d.setAutoPadding(false);
  return Buffer.concat([d.update(usable), d.final()]);
}

function megaError(code) {
  var text = {
    '-9': 'Wrong e-mail or password. (After several failed tries MEGA blocks logins for a few minutes.)',
    '-26': 'This account uses two-factor authentication. Enter the 6-digit code.',
    '-15': 'Your MEGA session ran out. Remove the source and add it again.',
    '-16': 'This MEGA account or file is blocked.',
    '-17': 'MEGA transfer quota used up. Free accounts can stream a limited amount a day; try again later.',
    '-18': 'MEGA is busy right now. Try again in a moment.',
    '-11': 'MEGA refused access.',
    '-2': 'MEGA rejected the request.'
  }[String(code)];
  return text || 'MEGA error ' + code + '.';
}

/// One MEGA API command, retrying while MEGA asks us to wait.
function megaRaw(command, sid, folder, cb) {
  var q = 'id=' + Math.floor(Math.random() * 2e9) + (sid ? '&sid=' + encodeURIComponent(sid) : '') +
    (folder ? '&n=' + encodeURIComponent(folder) : '');
  var body = JSON.stringify([command]);
  var delay = 250, tries = 0;
  (function attempt() {
    fetch('POST', 'https://g.api.mega.co.nz/cs?' + q, { 'Content-Type': 'application/json' }, body, function (err, status, h, buf) {
      if (err) return cb('Couldn\'t reach MEGA (' + err.message + ').');
      if (status === 402) return cb(megaError(-9), -9);
      var json = parseJSON(buf);
      var result = Array.isArray(json) ? json[0] : json;
      if (typeof result === 'number' && result < 0) {
        if ((result === -3 || result === -4) && tries++ < 6) { setTimeout(attempt, delay); delay *= 2; return; }
        return cb(megaError(result), result);
      }
      if (status >= 400 || result == null) return cb('MEGA answered ' + status + '.');
      cb(null, result);
    });
  })();
}

/// A command on this source's session, logging in again once if the session ran out.
function megaCall(src, command, cb) {
  megaRaw(command, src.sid, src.folderHandle, function (err, result) {
    if (err && result === -15 && src.email && src.password) {
      return megaLogin(src.email, src.password, null, function (e, session) {
        if (e) return cb(e);
        src.sid = session.sid;
        src.masterKey = session.masterKey;
        updates[src.id] = { sid: src.sid, masterKey: src.masterKey };
        megaRaw(command, src.sid, src.folderHandle, cb);
      });
    }
    cb(err, result);
  });
}

function deriveV1(password, email) {
  var pw = Buffer.from(password, 'utf8');
  var padded = Buffer.alloc(Math.max(16, Math.ceil(pw.length / 16) * 16));
  pw.copy(padded);
  var keys = [];
  for (var i = 0; i < padded.length; i += 16) keys.push(padded.slice(i, i + 16));
  var pkey = Buffer.from([0x93, 0xC4, 0x67, 0xE3, 0x7D, 0xB0, 0xC7, 0xA4, 0xD1, 0xBE, 0x3F, 0x81, 0x01, 0x52, 0xCB, 0x56]);
  var ciphers = keys.map(function (k) { var c = crypto.createCipheriv('aes-128-ecb', k, null); c.setAutoPadding(false); return c; });
  for (var r = 0; r < 0x10000; r++) {
    for (var j = 0; j < ciphers.length; j++) pkey = ciphers[j].update(pkey);
  }
  var em = Buffer.from(email.toLowerCase(), 'utf8');
  var h = Buffer.alloc(16);
  for (var b = 0; b < em.length; b++) h[b % 16] ^= em[b];
  var hasher = crypto.createCipheriv('aes-128-ecb', pkey, null);
  hasher.setAutoPadding(false);
  for (var n = 0; n < 0x4000; n++) h = hasher.update(h);
  return { key: pkey, userHash: b64u(Buffer.concat([h.slice(0, 4), h.slice(8, 12)])) };
}

function readMPI(buf) {
  if (buf.length < 2) return null;
  var len = Math.ceil(((buf[0] << 8) | buf[1]) / 8);
  if (buf.length < 2 + len) return null;
  return { value: BigInt('0x' + (buf.slice(2, 2 + len).toString('hex') || '0')), rest: buf.slice(2 + len) };
}

function modPow(base, exp, mod) {
  var result = BigInt(1), zero = BigInt(0), one = BigInt(1), two = BigInt(2);
  base %= mod;
  while (exp > zero) {
    if (exp % two === one) result = (result * base) % mod;
    exp /= two;
    base = (base * base) % mod;
  }
  return result;
}

function decryptSID(csid, privk) {
  var rest = privk, parts = [];
  for (var i = 0; i < 3; i++) {
    var m = readMPI(rest);
    if (!m) return null;
    parts.push(m.value);
    rest = m.rest;
  }
  var c = readMPI(csid);
  if (!c) return null;
  var plain = modPow(c.value, parts[2], parts[0] * parts[1]).toString(16);
  if (plain.length % 2) plain = '0' + plain;
  var bytes = Buffer.from(plain, 'hex');
  if (bytes.length < 43) return null;
  return b64u(bytes.slice(0, 43));
}

/// Signs in with e-mail and password: { email, password, sid, masterKey } (key as base64url).
function megaLogin(rawEmail, password, mfa, cb) {
  var email = String(rawEmail || '').trim().toLowerCase();
  megaRaw({ a: 'us0', user: email }, null, null, function (err, pre) {
    if (err) return cb(err);
    function withKey(derived) {
      var cmd = { a: 'us', user: email, uh: derived.userHash };
      if (mfa) cmd.mfa = String(mfa).trim();
      megaRaw(cmd, null, null, function (e, r) {
        if (e) return cb(e);
        var k = r && r.k && fromB64u(r.k);
        if (!k || k.length !== 16) return cb('MEGA sent an answer Cinestash couldn\'t read.');
        var master = aesECB(derived.key, k, false);
        var sid = null;
        if (r.csid && r.privk) {
          var pk = fromB64u(r.privk);
          pk = pk.slice(0, pk.length - pk.length % 16);
          sid = decryptSID(fromB64u(r.csid), aesECB(master, pk, false));
        } else if (r.tsid) sid = r.tsid;
        if (!sid) return cb('Couldn\'t open a MEGA session. Check your password.');
        cb(null, { email: email, password: password, sid: sid, masterKey: b64u(master) });
      });
    }
    if (pre && pre.v === 2 && pre.s) {
      crypto.pbkdf2(Buffer.from(password, 'utf8'), fromB64u(pre.s), 100000, 32, 'sha512', function (e, d) {
        if (e) return cb('Couldn\'t work out the MEGA key.');
        withKey({ key: d.slice(0, 16), userHash: b64u(d.slice(16, 32)) });
      });
    } else {
      setImmediate(function () { withKey(deriveV1(password, email)); });
    }
  });
}

/// Accepts https://mega.nz/folder/HANDLE#KEY and the older #F!HANDLE!KEY form.
function parseFolderLink(link) {
  var s = String(link || '').trim(), m;
  if ((m = /\/folder\/([^#\/?]+)#([^\/?]+)/.exec(s)) || (m = /#F!([^!]+)!([^!\/?]+)/.exec(s))) {
    var key = fromB64u(m[2].slice(0, 22));
    if (key.length === 16) return { folderHandle: m[1], masterKey: b64u(key) };
  }
  return null;
}

function loadMegaTree(src, force, cb) {
  var t = megaTrees[src.id];
  if (!force && t && Date.now() - t.at < 120000) return cb(null, t);
  var cmd = { a: 'f', c: 1 };
  if (src.folderHandle) cmd.r = 1;
  megaCall(src, cmd, function (err, resp) {
    if (err) return cb(err);
    var master = fromB64u(src.masterKey);
    var raw = resp.f || [];
    var shareKeys = {};
    (resp.ok || []).forEach(function (ok) {
      var k = fromB64u(ok.k);
      if (ok.h && k.length === 16) shareKeys[ok.h] = aesECB(master, k, false);
    });
    raw.forEach(function (n) {
      var sk = n.sk && fromB64u(n.sk);
      if (n.h && sk && sk.length === 16) shareKeys[n.h] = aesECB(master, sk, false);
    });
    var nodes = {}, cloudRoot = null, hidden = {};
    raw.forEach(function (n) {
      if (n.t === 2) { cloudRoot = n.h; return; }
      if (n.t === 3 || n.t === 4) { hidden[n.h] = true; return; }
      if ((n.t !== 0 && n.t !== 1) || !n.k || !n.a) return;
      var entries = String(n.k).split('/');
      for (var i = 0; i < entries.length; i++) {
        var pair = entries[i].split(':');
        if (pair.length < 2) continue;
        var enc = fromB64u(pair[1]);
        if (enc.length !== 16 && enc.length !== 32) continue;
        var key = aesECB(shareKeys[pair[0]] || master, enc, false);
        var aes = key, nonce = Buffer.alloc(8);
        if (key.length === 32) {
          aes = Buffer.alloc(16);
          for (var b = 0; b < 16; b++) aes[b] = key[b] ^ key[b + 16];
          nonce = key.slice(16, 24);
        }
        var attrs;
        try {
          var plain = aesCBCZero(aes, fromB64u(n.a));
          if (plain.slice(0, 4).toString() !== 'MEGA') continue;
          attrs = JSON.parse(plain.slice(4).toString('utf8').replace(/\0+$/, ''));
        } catch (e) { continue; }
        if (!attrs || !attrs.n) continue;
        nodes[n.h] = { id: n.h, parent: n.p, folder: n.t === 1, name: attrs.n, size: n.s || 0,
          modified: (n.ts || 0) * 1000, key: aes, nonce: nonce };
        break;
      }
    });
    var children = {}, top = [];
    Object.keys(nodes).forEach(function (h) {
      var node = nodes[h];
      if (node.parent) (children[node.parent] = children[node.parent] || []).push(h);
      if (!(node.parent && nodes[node.parent]) && node.parent !== cloudRoot && !hidden[node.parent]) top.push(h);
    });
    if (cloudRoot) top = top.concat(children[cloudRoot] || []);
    if (!cloudRoot && top.length === 1 && nodes[top[0]].folder) top = children[top[0]] || [];
    t = megaTrees[src.id] = { at: Date.now(), nodes: nodes, children: children, top: top };
    cb(null, t);
  });
}

function megaList(src, id, cb) {
  loadMegaTree(src, !id, function (err, t) {
    if (err) return cb(err);
    var handles = id ? (t.children[id] || []) : t.top;
    cb(null, handles.map(function (h) { return t.nodes[h]; }).filter(Boolean).map(function (n) {
      return { id: n.id, name: n.name, folder: n.folder, size: n.size, modified: n.modified };
    }));
  });
}

/// The account's e-mail, for MEGA sources signed in on the TV.
function megaCheck(src, cb) {
  loadMegaTree(src, true, function (err) { cb(err || null); });
}

/// Decrypts MEGA file bytes (AES-128-CTR) that start at a 16-byte boundary `aligned`.
function megaDecipher(node, aligned) {
  var iv = Buffer.alloc(16);
  node.nonce.copy(iv, 0, 0, 8);
  var block = Math.floor(aligned / 16);
  iv.writeUInt32BE(Math.floor(block / 0x100000000), 8);
  iv.writeUInt32BE(block % 0x100000000, 12);
  return crypto.createDecipheriv('aes-128-ctr', node.key, iv);
}

/// Asks MEGA for the files again next time, as a check for new videos has begun. Films can still start meanwhile.
function stale(id) {
  var t = megaTrees[id];
  if (t && Date.now() - t.at > 15000) t.at = 0;
}

module.exports = {
  stale: stale,
  list: list, playback: playback, takeUpdates: takeUpdates, forget: forget,
  megaLogin: megaLogin, parseFolderLink: parseFolderLink, megaCheck: megaCheck, megaDecipher: megaDecipher,
  _test: { deriveV1: deriveV1, decryptSID: decryptSID, modPow: modPow, b64u: b64u, fromB64u: fromB64u, aesECB: aesECB }
};
