# App Store listing kit

Everything to paste into App Store Connect, plus how to take the screenshots.
Character limits are Apple's; the counts in brackets are for the text as written.

## Name and subtitle

- **Name** (max 30): `Cinestash` [9]
- **Subtitle** (max 30): `Your cloud movies, beautifully` [30]
- **Category**: Entertainment (primary), Photo & Video (secondary)
- **Age rating**: answer "None" to every content question → 4+. (Cinestash shows the user's own files; it has no built-in content.)

## Promotional text (max 170, can change any time without review)

```
Turn the movies and shows in your own cloud storage into a beautiful library. Now with Dolby Vision, Dolby Atmos, subtitles in Apple's player and download Live Activities.
```

## Description (max 4000)

```
Cinestash turns the videos you already keep in the cloud into a library that feels like a streaming service: posters, descriptions, cast, seasons and episodes, all organised for you.

CONNECT WHAT YOU USE
• iCloud Drive and the Files app (including USB drives and SMB servers)
• Google Drive, Dropbox, OneDrive and Box
• MEGA, including shared folder links
• S3-compatible storage: Amazon S3, Backblaze B2, Wasabi, Cloudflare R2 and more
• WebDAV servers and NAS drives
Your files stay where they are. Nothing is uploaded or copied to anyone's server.

A LIBRARY THAT ORGANISES ITSELF
• Artwork, descriptions, ratings, genres and cast are found automatically
• TV shows grouped into seasons, with Up Next and season progress
• Continue Watching that remembers where you stopped, on all your devices with iCloud
• Search by title, actor, genre or year
• New episodes found in the background, with an optional notification

PLAYS NEARLY ANYTHING
• MKV, MP4, AVI, MOV and many more formats
• 4K, HDR10, Dolby Vision and Dolby Atmos on supported devices and speakers
• Subtitles from your files, inside the video, or downloaded from OpenSubtitles
• Choose audio tracks and subtitles, remembered per show
• Skip Intro, Next Episode, playback speed, AirPlay, Chromecast and Picture in Picture

WATCH OFFLINE
• Download movies and episodes for flights and commutes
• Pause and resume, track progress on the Lock Screen and in the Dynamic Island
• Delete automatically after watching, or set a storage limit

PRIVATE BY DESIGN
No accounts, no ads, no tracking. Your library and watch history stay on your devices.

CINESTASH PRO
Start with a free 7-day trial, then £0.99 a month. Pro unlocks downloads, iCloud sync, Trakt and App Lock. Cancel any time in Settings → Apple ID → Subscriptions.

Cinestash plays videos you own or have the right to watch. It does not provide any movies or shows.

Terms of Use: https://www.apple.com/legal/internet-services/itunes/dev/stdeula/
Privacy Policy: https://deltadan6969.github.io/cinestash-site/privacy/
```

Check the price line matches what you set in App Store Connect for each storefront, and list
exactly the features your Pro tier gates (see `Store.requirePro` calls in the code).

## Keywords (max 100, comma-separated, no spaces needed)

```
video player,mkv,dolby vision,atmos,google drive,dropbox,onedrive,mega,nas,webdav,offline,subtitles
```
[99]

Don't repeat words from the name or subtitle, and don't use other apps' names.

## What's New (first release)

```
Welcome to Cinestash. Connect your cloud storage and start watching.
```

## App Review notes

Reviewers need something to play. Create a free account on one of the supported services
(an S3 bucket or WebDAV folder is simplest), upload two or three short videos you made
yourself or that are clearly public domain, and give the details here:

```
Cinestash plays the user's own videos from their cloud storage. To test:
1. Open the app and tap "Connect Your Storage" (or Sources → +).
2. Choose WebDAV and enter:
   Server: <your test server URL>
   User: <test user>   Password: <test password>
3. Add the "Movies" folder to the library. Posters appear after a few seconds.
4. Tap a movie and press Play.
Pro features can be tested with the sandbox subscription (7-day free trial).
The app has no accounts or servers of its own.
```

Never put your own real storage account here. Use a separate, throwaway test account.

## App Privacy answers ("nutrition label")

- **Do you or your third-party partners collect data from this app?** → **No, we do not collect data from this app.**
  This matches `Cinestash/PrivacyInfo.xcprivacy` and `docs/PRIVACY.md`. Requests to TMDB, OpenSubtitles,
  Trakt and the user's storage come from the user's device on their behalf and aren't collected by you.
- **Google Cast SDK**: the Chromecast library is Google's code. Before answering, read Google's
  "Data disclosure" page for the Google Cast iOS sender SDK (linked from the Cast developer docs) and
  add any data types it lists to your answers and to `docs/PRIVACY.md`. If you'd rather keep
  "Data Not Collected", remove the `GoogleCast` package from `project.yml`: the app compiles without it
  and the Cast button simply disappears.
- **Privacy Policy URL**: https://deltadan6969.github.io/cinestash-site/privacy/
- **Support URL**: https://deltadan6969.github.io/cinestash-site/support/

## Screenshots

### Sizes Apple needs

| Device | Pixels (portrait) | Required |
|---|---|---|
| iPhone 6.9" (iPhone 16 Pro Max) | 1320 × 2868 | Yes (or 6.7"/6.5", Apple scales down for smaller phones) |
| iPad 13" (iPad Pro M4) | 2064 × 2752 | Yes, because the app runs on iPad |

Up to 10 per device; 5–6 strong ones is plenty. PNG or JPEG, no transparency.

### How to take them

1. Use a library of **your own or public-domain** videos. Posters come from TMDB, so pick titles whose
   artwork you're happy to show (public-domain classics such as *Night of the Living Dead* or
   *Nosferatu* work well and avoid trademark questions).
2. In the Simulator (Xcode → iPhone 16 Pro Max): set the clock to 9:41 with
   `xcrun simctl status_bar booted override --time 9:41 --batteryLevel 100 --cellularBars 4`.
3. Press ⌘S in the Simulator to save a full-size screenshot.
4. To show Pro features, start the subscription in the TestFlight build (TestFlight purchases are free and never charged).

### Shot list (in this order; the first two matter most)

1. **Home**: hero banner with a big backdrop, Continue Watching row below.
   Caption: *Your cloud library, beautifully organised*
2. **A movie page**: poster, description, cast, Play button, "Dolby Vision · Atmos" visible if you have such a file.
   Caption: *4K, Dolby Vision and Dolby Atmos*
3. **Add Source screen**: the list of providers.
   Caption: *Google Drive, Dropbox, OneDrive, MEGA, S3 and more*
4. **A TV show page**: season chips with progress, episode list with stills.
   Caption: *Seasons, episodes and Up Next, done for you*
5. **Player** (landscape, rotate the device): a frame with subtitles showing.
   Caption: *Subtitles, audio tracks, Skip Intro*
6. **Downloads + Lock Screen Live Activity** (take on a real device; Live Activities don't show in the Simulator's Lock Screen reliably).
   Caption: *Watch offline, anywhere*

Captions: add them in a simple editor (Keynote or Figma) on an orange-to-black background
matching the app, with the screenshot inside a device frame. Keep text large: people see these at thumbnail size.

### App preview video (optional)

15–30 seconds, recorded with `xcrun simctl io booted recordVideo preview.mov`: open the app → scroll Home →
open a movie → press Play. Only show content you have the rights to.
