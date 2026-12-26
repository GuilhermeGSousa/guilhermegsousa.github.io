// Loads a game build into an iframe only when the visitor asks for it,
// so the wasm and its assets are not downloaded on every page view.
(function () {
  var player = document.getElementById('player');
  var start = document.getElementById('player-start');
  var fullscreen = document.getElementById('player-fullscreen');
  if (!player || !start) return;

  var frame = null;

  function focusGame() {
    if (!frame) return;
    try {
      // Same-origin builds: hand keyboard focus straight to the game's canvas.
      var canvas = frame.contentDocument && frame.contentDocument.querySelector('canvas');
      if (canvas) {
        canvas.focus();
        return;
      }
      frame.contentWindow.focus();
    } catch (e) {
      frame.focus();
    }
  }

  start.addEventListener('click', function () {
    frame = document.createElement('iframe');
    frame.src = player.dataset.src;
    frame.title = player.dataset.title || 'Game';
    frame.allow = 'fullscreen; gamepad; autoplay';
    frame.allowFullscreen = true;
    frame.addEventListener('load', focusGame);

    player.classList.add('is-playing');
    player.replaceChildren(frame);
    frame.focus();

    if (fullscreen && frame.requestFullscreen) fullscreen.hidden = false;
  });

  if (fullscreen) {
    fullscreen.addEventListener('click', function () {
      if (!frame) return;
      frame.requestFullscreen().then(focusGame).catch(function () {});
    });
  }
})();
