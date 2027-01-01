/* Cinestash TV: the big animated logo when the app opens. Any button skips it. */
(function () {
  var LENGTH = 4300, LEAVE = 3600, SIZE = 1100, UNIT = SIZE / 800;   // the pictures are 800 icon units wide
  var END = Math.atan2(216, 208);                                     // where the C's ends are
  var root = document.createElement('div');
  root.id = 'intro';
  var word = 'CINESTASH', letters = '', dust = '', i;
  for (i = 0; i < word.length; i++) letters += '<i class="in-l" style="background-position:' + (-i * 120) + 'px 0"></i>';
  for (i = 0; i < 16; i++) dust += '<i class="in-d"></i>';
  root.innerHTML = '<div class="in-beam"></div><div class="in-dust">' + dust + '</div>' +
    '<div class="in-stage"><img class="in-glow" src="img/intro-glow.png" alt=""><div class="in-wave"></div>' +
    '<canvas class="in-c" width="' + SIZE + '" height="' + SIZE + '"></canvas>' +
    '<img class="in-play" src="img/intro-play.png" alt=""><div class="in-spark"></div></div>' +
    '<div class="in-word">' + letters + '</div>';
  document.body.appendChild(root);

  function q(s) { return root.querySelector(s); }
  var beam = q('.in-beam'), stage = q('.in-stage'), glow = q('.in-glow'), wave = q('.in-wave'), canvas = q('.in-c'),
    play = q('.in-play'), spark = q('.in-spark'), line = q('.in-word'),
    ls = root.querySelectorAll('.in-l'), ds = root.querySelectorAll('.in-d'), ctx = canvas.getContext('2d'), drawn = '';
  var ring = new Image();

  function part(t, a, b) { return Math.max(0, Math.min(1, (t - a) / (b - a))); }
  function smooth(x) { return x * x * (3 - 2 * x); }
  function out(x) { return 1 - Math.pow(1 - x, 3); }
  function back(x) { x -= 1; return 1 + 2.4 * x * x * x + 1.4 * x * x; }
  function set(el, opacity, transform) {
    el.style.opacity = opacity;
    el.style.webkitTransform = el.style.transform = transform;
  }

  /** The C drawn round to `sweep` (0–1), with a band of light across it at `shine` (0–1). */
  function drawC(sweep, shine) {
    var state = sweep + '/' + shine;
    if (state === drawn) return;
    drawn = state;
    ctx.globalCompositeOperation = 'source-over';
    ctx.clearRect(0, 0, SIZE, SIZE);
    if (!sweep) return;
    if (sweep < 1) {
      ctx.lineWidth = 138 * UNIT; ctx.lineCap = 'round'; ctx.strokeStyle = '#fff';
      ctx.beginPath(); ctx.arc(SIZE / 2, SIZE / 2, 300 * UNIT, -END, -END - sweep * 2 * (Math.PI - END), true); ctx.stroke();
      ctx.globalCompositeOperation = 'source-in';
    }
    ctx.drawImage(ring, 0, 0, SIZE, SIZE);
    if (shine > 0 && shine < 1) {
      var x = (shine * 2.2 - 0.6) * SIZE, g = ctx.createLinearGradient(x - 130, 0, x + 130, 110);
      g.addColorStop(0, 'rgba(255,255,255,0)'); g.addColorStop(0.5, 'rgba(255,255,255,0.75)'); g.addColorStop(1, 'rgba(255,255,255,0)');
      ctx.globalCompositeOperation = 'source-atop';
      ctx.fillStyle = g; ctx.fillRect(0, 0, SIZE, SIZE);
    }
  }

  function frame(t) {
    var sweep = smooth(part(t, 350, 1500)), leave = part(t, LEAVE, LENGTH), pop = part(t, 1300, 1850), k, p;
    drawC(sweep, part(t, 2150, 3000));
    set(beam, out(part(t, 0, 800)) * (0.85 + 0.15 * Math.sin(t / 260)), 'scaleX(' + (0.55 + 0.45 * out(part(t, 0, 1100))) + ')');
    set(glow, sweep * (0.75 + 0.25 * Math.sin(t / 330)), 'none');
    var a = -END - sweep * 2 * (Math.PI - END), r = 300 * 0.9;
    set(spark, !sweep ? 0 : sweep < 1 ? 1 : 1 - part(t, 1500, 1750), 'translate(' + r * Math.cos(a) + 'px,' + r * Math.sin(a) + 'px) scale(' + (0.9 + 0.2 * Math.sin(t / 30)) + ')');
    set(play, Math.min(1, pop * 3), 'scale(' + (pop ? 0.3 + 0.7 * back(pop) : 0.3) + ')');
    p = part(t, 1480, 2250);
    set(wave, p ? (1 - p) * 0.8 : 0, 'scale(' + (0.35 + 1.5 * out(p)) + ')');
    for (k = 0; k < ls.length; k++) {
      p = out(part(t, 1650 + k * 65, 2250 + k * 65));
      set(ls[k], p, 'translateY(' + (1 - p) * 70 + 'px)');
    }
    for (k = 0; k < ds.length; k++) {
      p = (t / 5200 + k * 0.37) % 1;
      set(ds[k], part(t, 300, 1100) * Math.sin(p * Math.PI) * 0.7,
        'translate(' + (960 + Math.sin(k * 2.4) * (120 + p * 420) + 18 * Math.sin(t / 700 + k)) + 'px,' + p * 1000 + 'px) scale(' + (0.5 + (k % 4) * 0.3) + ')');
    }
    // Slowly closer all the way through, then on through the logo into the app.
    set(stage, 1, 'scale(' + (0.94 + 0.06 * out(part(t, 300, LEAVE)) + 1.5 * leave * leave * leave) + ')');
    set(line, 1 - part(t, LEAVE, LEAVE + 250), 'none');
    root.style.opacity = 1 - smooth(part(t, LEAVE + 200, LENGTH));
  }

  var began = 0, offset = 0, done = false, sound = null;
  /** The sound fades out over `ms`, then stops. */
  function hush(ms) {
    var a = sound, v = a ? a.volume : 0, n = 0;
    sound = null;
    if (!a) return;
    var timer = setInterval(function () {
      n += 40;
      if (n >= ms) { clearInterval(timer); a.pause(); a.removeAttribute('src'); return; }
      a.volume = v * (1 - n / ms);
    }, 40);
  }
  function startSound() {
    if (!sound) return;
    sound.volume = 0.7;
    // A TV that doesn't allow it just shows the picture.
    try { var p = sound.play(); if (p && p.catch) p.catch(function () {}); } catch (e) {}
  }
  function finish() {
    if (done) return;
    done = true;
    document.removeEventListener('keydown', skip, true);
    if (root.parentNode) root.parentNode.removeChild(root);
    setTimeout(function () { hush(300); }, began ? 500 : 0);
  }
  function skip(e) {
    e.preventDefault(); e.stopPropagation(); if (e.stopImmediatePropagation) e.stopImmediatePropagation();
    if (!began) return finish();
    var t = performance.now() - began + offset;
    if (t < LEAVE) { offset += LEAVE - t; hush(500); }
  }
  function tick(now) {
    if (done) return;
    if (!began) { began = now; startSound(); }
    var t = now - began + offset;
    if (t >= LENGTH) return finish();
    frame(Math.max(0, t));
    requestAnimationFrame(tick);
  }

  CS.intro = { frame: frame, length: LENGTH, ready: false };
  frame(0);
  if (/[?&]intro=still/.test(location.search)) { ring.onload = function () { CS.intro.ready = true; }; ring.src = 'img/intro-c.png'; return; }   // for recording it
  document.addEventListener('keydown', skip, true);
  // Starts once the sound is ready too, but never waits long for it.
  var waiting = 3;
  function go() { if (--waiting === 0) settle(0, 0, performance.now()); }
  // The app is drawing the library behind it: starts when that's done and the picture runs smoothly.
  function settle(good, last, since) {
    requestAnimationFrame(function () {
      var now = performance.now();
      good = last && now - last < 40 ? good + 1 : 0;
      if (good >= 4 || now - since > 1500) requestAnimationFrame(tick); else settle(good, now, since);
    });
  }
  function once(f) { var did = false; return function () { if (!did) { did = true; f(); } }; }
  var heard = once(go);
  try {
    sound = new Audio();
    sound.preload = 'auto';
    sound.addEventListener('canplaythrough', heard);
    sound.addEventListener('error', function () { sound = null; heard(); });
    sound.src = 'img/intro.mp3';
  } catch (e) { sound = null; }
  setTimeout(heard, 600);
  var built = once(go);
  if (document.readyState === 'complete') built(); else window.addEventListener('load', built);
  setTimeout(built, 1500);
  ring.onload = go;
  ring.onerror = finish;
  ring.src = 'img/intro-c.png';
  setTimeout(finish, LENGTH + 4000);   // never in the way, whatever happens
})();
