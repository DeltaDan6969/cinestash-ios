# Cinestash for LG TVs (webOS)

The full Cinestash app for LG TVs: browse your films and TV shows with the remote and play them
on the TV. The TV reads your videos from a **WebDAV server** or **S3 storage** (Amazon S3,
Backblaze B2, Cloudflare R2, Wasabi, MinIO...). For Google Drive, Dropbox, OneDrive or MEGA, run
`rclone serve webdav` on a computer or NAS and add it as a WebDAV server.

Files that live only on the iPhone can't be reached from the TV.

## Installing on a rooted TV (Homebrew Channel)

1. Build the package (or use the one you were sent): `npm i -g @webos-tools/cli`, then `./package.sh`.
   This makes `dist/com.cinestash.tv_1.0.0_all.ipk`.
2. Install it with **one** of these:
   - **webOS Dev Manager** (Windows/Mac/Linux): add the TV, then drag the .ipk onto it.
   - **SSH** (Homebrew Channel → Settings → turn on SSH): copy the file over and run
     `luna-send-pub -n 1 luna://com.webos.appInstallService/dev/install '{"id":"com.ares.defaultName","ipkUrl":"/tmp/com.cinestash.tv_1.0.0_all.ipk","subscribe":true}'`
3. Open **Cinestash** from the TV's app list.

## First run

1. **Add a source**: pick WebDAV or S3 and type the details with the TV keyboard.
2. Pick the folder that holds your films or shows and press **Add this folder to the library**.
3. Optional: in **Settings**, paste a free TMDB key (themoviedb.org → Settings → API) to get
   posters, descriptions and episode names.

New videos are picked up when the app opens (at most every 30 minutes) or with
**Settings → Scan for new videos**.

## Remote

| Button | What it does |
| --- | --- |
| Arrows / OK | Move and choose |
| Back | Go back; in a video, hide the controls, then stop |
| Left / Right (controls hidden) | Skip back / forward; hold to skip faster |
| Play, Pause, Stop, ⏩, ⏪ | Work as normal |

## How it works

- `index.html` and `js/`: the app (plain scripts, no build step).
- `services/com.cinestash.tv.service`: a small background service on the TV. It lists folders
  and streams files, adding the sign-in for WebDAV and making signed links for S3, so the TV's
  own video player can play them. It only listens on the TV itself (127.0.0.1) and needs a
  random token made at start-up.
- Passwords and keys are kept in the app's storage on the TV only.

## Testing on a computer

```sh
node test/mock-webdav.js /path/to/videos          # WebDAV on 127.0.0.1:8090/dav, user test / secret
CINESTASH_TOKEN=dev node services/com.cinestash.tv.service/service.js
# then open index.html?token=dev in Chrome at 1920×1080
```

What plays depends on the TV: LG's player handles MKV and MP4 with H.264, HEVC, VP9 and AV1,
and AAC, AC3, EAC3 sound. DTS only plays on some models.
