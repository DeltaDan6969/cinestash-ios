# Cinestash for LG TVs (webOS)

The full Cinestash app for LG TVs: browse your films and TV shows with the remote and play them
on the TV. It plays from:

- **Google Drive, OneDrive, Dropbox and Box**: sent from the Cinestash iPhone app. On the TV choose
  **Add a source → From my iPhone**, scan the code with the iPhone Camera and tap **Send to TV**.
  These services only allow signing in through a web browser, which TVs don't have.
- **MEGA**: sign in on the TV with your e-mail and password (or a shared folder link), or send it
  from the iPhone.
- **WebDAV servers** and **S3 storage** (Amazon S3, Backblaze B2, Cloudflare R2, Wasabi, MinIO...).

Files that live only on the iPhone can't be reached from the TV.

## Installing on a rooted TV (Homebrew Channel)

1. Build the package (or use the one you were sent): `npm i -g @webos-tools/cli`, then `./package.sh`.
   `TMDB_KEY=yourkey ./package.sh` builds a TMDB key in (it isn't stored in git).
   This makes `dist/com.cinestash.tv_1.5.0_all.ipk`.
2. Install it with **one** of these:
   - **webOS Dev Manager** (Windows/Mac/Linux): add the TV, then drag the .ipk onto it.
   - **SSH** (Homebrew Channel → Settings → turn on SSH): copy the file over and run
     `luna-send-pub -n 1 luna://com.webos.appInstallService/dev/install '{"id":"com.ares.defaultName","ipkUrl":"/tmp/com.cinestash.tv_1.5.0_all.ipk","subscribe":true}'`
3. Open **Cinestash** from the TV's app list.

## First run

1. **Add a source**: pick WebDAV or S3 and type the details with the TV keyboard.
2. Pick the folder that holds your films or shows and press **Add this folder to the library**.
3. Optional: in **Settings**, paste a free TMDB key (themoviedb.org → Settings → API) to get
   posters, descriptions and episode names.

New videos are picked up when the app opens (at most every 30 minutes), every 3 hours while it
stays open, or with **Settings → Scan for new videos**.

## Favourites, Watchlist, trailers and online subtitles

- A film or show's page has **Trailer** (opens the TV's YouTube app), **Watchlist**, and **More → Add to
  Favourites**. Search also finds titles that aren't in the library, to put on the Watchlist.
- **Settings → Home rows** chooses which rows Home shows, and their order.
- **Settings → Online subtitles** takes a free opensubtitles.com API key. Then, while a film plays,
  **Subtitles → Search online**. `OPENSUBTITLES_KEY=... ./package.sh` builds a key in.

## Profiles

**Settings → Profiles** adds people. Each profile has its own Continue Watching and watched
ticks. A **kids profile** only shows films and shows that TMDB lists as Family, Animation or Kids,
and can't open Settings. Any profile can have a 4-digit **PIN**, so give yours one if there's a
kids profile. Only the first profile's progress is shared with a linked iPhone.

## Remote

| Button | What it does |
| --- | --- |
| Arrows / OK | Move and choose |
| Back | Go back; in a video, hide the controls, then stop |
| Left / Right (controls hidden) | Skip back / forward; hold to skip further each time |
| Up to the progress bar, then Left / Right | Skip while the controls show; OK plays or pauses |
| Play, Pause, Stop, ⏩, ⏪ | Work as normal |
| Red | Subtitles (and their style and timing) |
| Green | Sound track |
| Yellow | Subtitle timing (earlier or later) |
| Blue | Next episode |
| 0–9 | Jump through the video: 5 is half way, 0 the start |
| Magic Remote | Point and click; the wheel scrolls; click the bar to jump |

Sound out of step with the picture can't be fixed by an app on webOS; use the TV's own
**Settings → Sound → AV Sync Adjustment**.

## Linking an iPhone

**Settings → Linked iPhones → Link an iPhone** shows a code. Scan it with the iPhone Camera, leave
**Link this iPhone** on and tap **Link** (or send accounts at the same time). Then:

- **iPhone Settings → TV Remote** has arrows, OK, back, play/pause, skip and a box for typing on
  the TV (searches and forms).
- What you watch is shared both ways with the TV's first profile, matched by TMDB number or file
  name; the newer change wins. It's swapped whenever the iPhone app opens or a video ends there.

The app on the TV needs to be open for either to work.

## How it works

- `index.html` and `js/`: the app (plain scripts, no build step).
- `services/com.cinestash.tv.service`: a small background service on the TV. It lists folders
  and streams files, adding the sign-in for WebDAV and making signed links for S3, so the TV's
  own video player can play them. It only listens on the TV itself (127.0.0.1) and needs a
  random token made at start-up.
- Passwords and keys are kept in the app's storage on the TV only.
- **From my iPhone** opens a second listener on the home network (port 9311). The QR code holds
  a one-off key, valid while that page is open (20 minutes at most); the iPhone encrypts the
  accounts with it (AES-256-GCM), so nothing else on the Wi-Fi can read or fake them.
- Linking makes a lasting key for that iPhone, sent back encrypted with the one-off key. The
  listener then stays on while the app runs, and only answers messages sealed with a linked
  iPhone's key, less than 5 minutes old, and not seen before. Unlink in Settings to cut it off.
- Text subtitles inside MKV files are read by the service a few minutes at a time, using the
  file's index (or as the video streams, for files without one).

## Testing on a computer

```sh
node test/mock-webdav.js /path/to/videos          # WebDAV on 127.0.0.1:8090/dav, user test / secret
CINESTASH_TOKEN=dev node services/com.cinestash.tv.service/service.js
# then open index.html?token=dev in Chrome at 1920×1080
```

What plays depends on the TV: LG's player handles MKV and MP4 with H.264, HEVC, VP9 and AV1,
and AAC, AC3, EAC3 sound. DTS only plays on some models.
