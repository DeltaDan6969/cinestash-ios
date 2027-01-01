// Subtitles from opensubtitles.com (REST API v1), with the user's own free key. Found subtitles
// are kept in a temporary folder, because each download counts towards the account's daily limit.
'use strict';

var http = require('http');
var https = require('https');
var urlLib = require('url');
var fs = require('fs');
var os = require('os');
var path = require('path');

var BASE = process.env.CINESTASH_OSUBS || 'https://api.opensubtitles.com/api/v1';
var AGENT = 'Cinestash v1.0';
var config = { key: '', user: '', password: '', language: 'en' };
var login = null;       // { token, at }

function send(method, target, headers, body, cb, hops) {
  var u = urlLib.parse(target), done = false;
  function finish(err, status, text) { if (!done) { done = true; cb(err, status, text); } }
  var req = (u.protocol === 'http:' ? http : https).request(
    { method: method, hostname: u.hostname, port: u.port, path: u.path, headers: headers }, function (res) {
      if (res.headers.location && res.statusCode >= 300 && res.statusCode < 400 && (hops || 0) < 4) {
        res.resume();
        var next = urlLib.resolve(target, res.headers.location), onward = headers;
        if (urlLib.parse(next).host !== u.host) onward = { 'User-Agent': AGENT };   // the key goes only to OpenSubtitles
        return send(method, next, onward, body, finish, (hops || 0) + 1);
      }
      var chunks = [], size = 0;
      res.on('data', function (c) { size += c.length; if (size < 8e6) chunks.push(c); });
      res.on('end', function () { finish(null, res.statusCode, Buffer.concat(chunks)); });
      res.on('error', function (e) { finish(e.message); });
    });
  req.on('error', function (e) { finish(e.message); });
  req.setTimeout(20000, function () { req.abort(); });
  if (body) req.write(body);
  req.end();
}

function api(method, route, body, token, cb) {
  if (!config.key) return cb('Add your OpenSubtitles key in Settings first.');
  var headers = { 'Api-Key': config.key, 'User-Agent': AGENT, Accept: 'application/json' };
  var text = body ? JSON.stringify(body) : null;
  if (text) { headers['Content-Type'] = 'application/json'; headers['Content-Length'] = Buffer.byteLength(text); }
  if (token) headers.Authorization = 'Bearer ' + token;
  send(method, BASE + route, headers, text, function (err, status, data) {
    if (err) return cb('Couldn\'t reach OpenSubtitles.');
    var reply = null;
    try { reply = JSON.parse(data.toString('utf8')); } catch (e) { reply = null; }
    if (status === 406) return cb('You\'ve used today\'s OpenSubtitles downloads. They start again tomorrow.');
    if (status === 429) return cb('OpenSubtitles is busy. Try again in a moment.');
    if (status === 401 || status === 403) return cb(route === '/login' ? 'OpenSubtitles didn\'t accept that username and password.'
                                                                       : 'OpenSubtitles didn\'t accept the key. Check it in Settings.', status);
    if (status < 200 || status >= 300 || !reply) return cb('OpenSubtitles had a problem (' + status + ').');
    cb(null, reply);
  });
}

function setConfig(c) {
  var next = { key: String(c.key || '').trim(), user: String(c.user || '').trim(), password: String(c.password || ''),
               language: /^[a-z]{2}(-[a-z]{2})?$/i.test(c.language || '') ? c.language.toLowerCase() : 'en' };
  if (next.key !== config.key || next.user !== config.user || next.password !== config.password) login = null;
  config = next;
}

/// Signs in when there's an account (it raises the daily limit); cb(err, token or null).
function signIn(cb) {
  if (!config.user || !config.password) return cb(null, null);
  if (login && Date.now() - login.at < 12 * 3600 * 1000) return cb(null, login.token);
  api('POST', '/login', { username: config.user, password: config.password }, null, function (err, r) {
    if (err) return cb(err);
    login = r.token ? { token: r.token, at: Date.now() } : null;
    cb(null, r.token || null);
  });
}

/// q: { kind: 'movie' | 'episode', tmdb, season, episode, query }. cb(err, [{ id, language, release, downloads, hearing }])
function search(q, cb) {
  var p = { languages: config.language };
  if (q.tmdb) p[q.kind === 'episode' ? 'parent_tmdb_id' : 'tmdb_id'] = q.tmdb; else p.query = String(q.query || '').toLowerCase();
  if (q.kind === 'episode') { if (q.season) p.season_number = q.season; if (q.episode) p.episode_number = q.episode; }
  // The API wants the parameters in alphabetical order.
  var route = '/subtitles?' + Object.keys(p).sort().map(function (k) { return k + '=' + encodeURIComponent(p[k]); }).join('&');
  api('GET', route, null, null, function (err, r) {
    if (err) return cb(err);
    cb(null, (r.data || []).map(function (d) {
      var a = d.attributes || {}, f = (a.files || [])[0];
      if (!f || !f.file_id) return null;
      return { id: f.file_id, language: a.language || config.language, release: a.release || f.file_name || 'Subtitles',
               downloads: a.download_count || 0, hearing: !!a.hearing_impaired };
    }).filter(Boolean).sort(function (a, b) { return b.downloads - a.downloads; }).slice(0, 40));
  });
}

/// The subtitle's text, downloaded the first time. cb(err, Buffer)
function file(id, cb) {
  if (!/^\d{1,12}$/.test(String(id))) return cb('No such subtitle.');
  var kept = path.join(os.tmpdir(), 'cinestash-sub-' + id + '.srt');
  fs.readFile(kept, function (missing, data) {
    if (!missing && data.length) return cb(null, data);
    signIn(function (err, token) {
      if (err) return cb(err);
      api('POST', '/download', { file_id: +id, sub_format: 'srt' }, token, function (e, r) {
        if (e) return cb(e);
        if (!r.link) return cb('OpenSubtitles didn\'t send the subtitles.');
        send('GET', r.link, { 'User-Agent': AGENT }, null, function (e2, status, text) {
          if (e2 || status !== 200 || !text.length) return cb('The subtitles didn\'t download. Try another one.');
          fs.writeFile(kept, text, function () { cb(null, text); });
        });
      });
    });
  });
}

module.exports = { setConfig: setConfig, signIn: signIn, search: search, file: file };
