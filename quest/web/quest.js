/* Meta Quest: fits the TV screens to the app's window and connects them to the headset.
   Only in the Quest build (the app adds this file); window.CSNative is the app itself. */
(function () {
  if (!window.CSNative) return;
  CS.onQuest = true;
  CS.nativeScroll = true;   // the thumbstick and dragging scroll pages and rows
  document.documentElement.classList.add('quest');
  document.body.classList.add('pointer');

  // The screens are laid out at 1920×1080; scale them to whatever size the window is.
  var meta = document.querySelector('meta[name=viewport]');
  if (meta) meta.setAttribute('content', 'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no');
  function fit() {
    var w = window.innerWidth, hgt = window.innerHeight;
    if (!w || !hgt) return;
    var s = Math.min(w / 1920, hgt / 1080);
    document.body.style.transform = 'translate(' + ((w - 1920 * s) / 2) + 'px,' + ((hgt - 1080 * s) / 2) + 'px) scale(' + s + ')';
  }
  window.addEventListener('resize', fit);
  fit();

  function key(code) {
    var e = new KeyboardEvent('keydown', { bubbles: true, cancelable: true });
    Object.defineProperty(e, 'keyCode', { get: function () { return code; } });
    Object.defineProperty(e, 'which', { get: function () { return code; } });
    document.dispatchEvent(e);
  }

  window.CSQuest = {
    back: function () { key(CS.KEY.BACK); return true; }   // the controller's Back button
  };

  // "Close Cinestash?" → close the app's window.
  window.close = function () { window.CSNative.exit(); };
})();
