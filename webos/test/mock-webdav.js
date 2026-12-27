// A tiny WebDAV server for testing Cinestash TV on a computer: PROPFIND (Depth 1), GET with
// Range, and Basic sign-in (user "test", password "secret"). Serves the folder given as the
// first argument on http://127.0.0.1:8090/dav/.
// Usage: node test/mock-webdav.js /path/to/videos
'use strict';
var http = require('http'), fs = require('fs'), path = require('path');
var root = path.resolve(process.argv[2] || '.');
var AUTH = 'Basic ' + Buffer.from('test:secret').toString('base64');

function esc(s) { return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'); }
function entry(href, stat) {
  return '<d:response><d:href>' + esc(href) + '</d:href><d:propstat><d:prop>' +
    '<d:displayname>' + esc(decodeURIComponent(href.replace(/\/$/, '').split('/').pop())) + '</d:displayname>' +
    '<d:resourcetype>' + (stat.isDirectory() ? '<d:collection/>' : '') + '</d:resourcetype>' +
    (stat.isDirectory() ? '' : '<d:getcontentlength>' + stat.size + '</d:getcontentlength>') +
    '<d:getlastmodified>' + stat.mtime.toUTCString() + '</d:getlastmodified>' +
    '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>';
}

http.createServer(function (req, res) {
  if (req.headers.authorization !== AUTH) { res.writeHead(401, { 'WWW-Authenticate': 'Basic realm="dav"' }); return res.end(); }
  var urlPath = decodeURIComponent(req.url.split('?')[0]);
  if (urlPath.indexOf('/dav') !== 0) { res.writeHead(404); return res.end(); }
  var file = path.join(root, urlPath.slice(4));
  if (file.indexOf(root) !== 0 || !fs.existsSync(file)) { res.writeHead(404); return res.end(); }
  var stat = fs.statSync(file);
  if (req.method === 'PROPFIND') {
    var base = req.url.split('?')[0];
    var parts = [entry(base, stat)];
    if (stat.isDirectory()) {
      fs.readdirSync(file).forEach(function (name) {
        var s = fs.statSync(path.join(file, name));
        parts.push(entry(base.replace(/\/?$/, '/') + encodeURIComponent(name) + (s.isDirectory() ? '/' : ''), s));
      });
    }
    var body = '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">' + parts.join('') + '</d:multistatus>';
    res.writeHead(207, { 'Content-Type': 'application/xml; charset=utf-8' });
    return res.end(body);
  }
  if (req.method === 'GET') {
    var range = /bytes=(\d*)-(\d*)/.exec(req.headers.range || '');
    if (range) {
      var start = range[1] ? +range[1] : 0, end = range[2] ? +range[2] : stat.size - 1;
      res.writeHead(206, { 'Content-Range': 'bytes ' + start + '-' + end + '/' + stat.size, 'Content-Length': end - start + 1, 'Accept-Ranges': 'bytes' });
      return fs.createReadStream(file, { start: start, end: end }).pipe(res);
    }
    res.writeHead(200, { 'Content-Length': stat.size, 'Accept-Ranges': 'bytes' });
    return fs.createReadStream(file).pipe(res);
  }
  res.writeHead(405); res.end();
}).listen(8090, '127.0.0.1', function () { console.log('Mock WebDAV on http://127.0.0.1:8090/dav/ (test / secret)'); });
