# Cinestash for Meta Quest

The Cinestash app for Meta Quest 3 (and 3S, Pro, 2). It opens as a normal window you can resize and
place anywhere, with the same screens as the LG TV app, and has a **Cinema mode**: a dark cinema
with a big screen, or a big screen in your own room.

## Install (sideload)

1. In the **Meta Horizon** app on your phone: Menu → Devices → your headset → Headset settings →
   Developer mode → on. (The first time, Meta asks you to make a free developer account.)
2. Restart the headset, plug it into a computer with USB-C, and put it on: allow USB debugging.
3. Install the .apk with **SideQuest** (drag the file onto it) or **Meta Quest Developer Hub**
   (Device Manager → Apps → Add build), or `adb install -r Cinestash-Quest-1.0.0.apk`.
4. On the headset: Library → Applications (or the "Unknown sources" filter) → **Cinestash**.

To update, install the new .apk the same way. Your sources and progress stay.

## Using it

- Point with a controller (or your hand) and pull the trigger (or pinch) to click. The thumbstick
  scrolls pages and rows. **B** or the back gesture goes back.
- **Settings → Add from my iPhone** works like on the TV: scan the code on the iPhone and your
  accounts (MEGA, Google Drive, OneDrive, Dropbox, Box, WebDAV, S3) come across.
- Films play in the window player: MKV and MP4, Dolby Digital, Dolby Digital Plus, DTS and TrueHD
  sound, built-in and separate subtitles. The gear button has the sound tracks and speed; the
  subtitles button picks subtitles.
- **Cinema mode** (top right of the player): the film on a big screen. The control panel is in
  front of you, a little low; grab it to move it. **Screen** changes the size (medium, large, huge),
  **Room** switches between the cinema and your own room, **Window** goes back to the window
  player. Cinestash remembers which one you used last.
- Progress, Continue Watching, next episodes, profiles and linking the iPhone work as on the TV.

## Build

```
TMDB_KEY=your-key ./build.sh      # → dist/Cinestash-Quest-<version>.apk
```

Needs Java 17+ and the Android SDK (`ANDROID_HOME` or `local.properties`) with NDK 29.0.14206865
and CMake 3.31.6. The first build downloads Node.js for Android (nodejs-mobile, MIT licence) into
`app/libnode` and makes a signing key, `cinestash-quest.keystore` with `keystore.properties`.
**Keep those two files** (outside git): every later version must be signed with the same key, or the
headset won't install it over the old one (you'd have to uninstall first and lose your sources).

The TMDB key only goes into the .apk (`js/config.js` is written during the build), never into git.

## How it's made

- `MainActivity` shows the TV app's screens (`../webos`, copied in at build time) in a WebView.
  `web/quest.js` scales the 1920×1080 layout to the window and connects Back and Close.
- `NodeRunner` runs the TV app's background service (`../webos/services/…`, Node.js) inside the app
  on 127.0.0.1:9310 with a random token per launch. It lists cloud folders and passes the videos on.
- `PlayerActivity` plays videos with Media3 (ExoPlayer). Sound the headset can't decode goes
  through FFmpeg (`org.jellyfin.media3:media3-ffmpeg-decoder`).
- `CinemaActivity` is Cinema mode, made with the Meta Spatial SDK: the video goes straight to a
  screen panel; the room is built from simple boxes.
- The screens call the app through `window.CSNative` (play, exit); the players report progress
  back with `CS.player.native(...)` (`webos/js/player.js`).
