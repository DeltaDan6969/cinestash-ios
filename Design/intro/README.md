# Launch animation

Shown when the TV apps open: `webos/js/intro.js`, with its pictures and sound in `webos/img`.

1. `render_logo.py OUT` renders the logo's two layers in 3D (needs Blender's `bpy`).
2. `make_layers.py OUT Outfit.ttf webos/img webos/splash.png` makes the pictures. The letters are drawn in Outfit (SIL Open Font License).
3. `make_sounds2.py piano launch.wav` makes the sound from scratch; then `ffmpeg -i launch.wav -b:a 192k webos/img/intro.mp3`. The other sounds tried are in there and in `make_sound.py`.

`index.html?intro=still` holds the animation so `CS.intro.frame(ms)` can draw any moment of it, for recording.
