# Cinestash

<img src="Design/AppIcon-preview.png" alt="Cinestash app icon" width="420">

A video player for iPhone and iPad that streams movies and TV shows straight from **the user's own storage**. There is no server, no hosting bill and nothing gets uploaded. Each person connects their own accounts.

| Source | How it connects | Setup you need |
|---|---|---|
| **Files & iCloud Drive** | Folder picker: iCloud Drive, On My iPhone, USB drives, SMB shares added in Files, and any cloud app with a Files extension (Proton Drive, Sync.com, Tresorit, Synology Drive…) | None |
| **MEGA** | E-mail and password (with 2FA), **or** a shared folder link. End-to-end encrypted: names and video are decrypted on the phone while streaming | None |
| **WebDAV** | Built-in presets for pCloud, Yandex Disk, Koofr, Icedrive, 4shared, HiDrive, OpenDrive, Mail.ru Cloud, MagentaCLOUD, Jianguoyun, InfiniCLOUD, Hetzner Storage Box, Seafile, DriveHQ, Nextcloud/ownCloud, Synology/QNAP, `rclone serve` | None |
| **S3-compatible** | Presets for Amazon S3, Backblaze B2, Wasabi, Cloudflare R2, Google Cloud Storage, DigitalOcean Spaces, Scaleway, iDrive e2, Storj, MinIO | None |
| **Google Drive** | Users sign in with Google (OAuth) | A free Google client ID |
| **Dropbox** | Users sign in with Dropbox (OAuth) | A free Dropbox app key |
| **OneDrive** | Users sign in with Microsoft (OAuth) | A free Azure client ID |
| **Box** | Users sign in with Box (OAuth) | A free Box client ID + secret |

The "None" rows work as soon as the app builds. With `rclone serve webdav` running on a computer, Cinestash can also reach any of rclone's 70+ other backends.

## Features

- **Library**: add folders and Cinestash scans them, recognises movies and episodes from file names (`Show.S01E02…`, `Movie (2019)…`) and pulls posters, descriptions, genres, runtime, ratings, cast and collections from TMDB. **Fix Match** corrects wrong guesses.
- **Home**: a swipeable banner, Continue Watching, Up Next, Recently Watched, and new movies and shows sorted by date added or release date.
- **Movies / TV Shows**: poster grids with sort (title, date added, release date, rating) and filters (genre, unwatched), movie collections, watched ticks and unwatched-episode counts. Detail pages with backdrop, cast, Resume with time left and season tabs.
- **Search** across movies, shows, episodes and genres. iPad gets a sidebar.
- **Cinestash Player**, the app's own engine:
  - Apple's hardware decoders for HDR, Dolby Vision and Dolby Atmos; FFmpeg (built by `scripts/build-ffaudio.sh`) for what they can't take: 10-bit H.264, VC-1, TrueHD, DTS and more.
  - Audio and subtitle track pickers, styled (ASS) and picture (PGS, VobSub) subtitles, Picture in Picture. Gestures (double-tap to skip, swipe for brightness and volume, pinch to fill), speed, sleep timer.
  - AirPlay hands the video to Apple's player, so the TV fetches and decodes it itself.
- **Episodes**: Up Next card with auto-play of the next episode, Skip Intro button.
- **Subtitles**: `.srt`/`.ass`/`.vtt` files next to the video load automatically; search and download from OpenSubtitles; size and timing controls. Audio and subtitle choices are remembered per show.
- **Downloads** for offline viewing, with a storage manager.
- **Sync**: watch progress over iCloud between your devices, and optional **Trakt** scrobbling and history import.
- **Face ID lock**, **Siri & Shortcuts** ("Continue watching in Cinestash", "Play the next episode of … in Cinestash"), a **Home Screen widget**, and on-device **crash reports** users can share.
- **Resume** playback at the saved position on any file.
- **Streams without downloading.** Dropbox, OneDrive and S3 give short-lived direct links. For everything else, a small HTTP server inside the app (on `127.0.0.1`) sits between the player and the cloud. It adds auth headers (Google Drive, Box, WebDAV) or decrypts MEGA's AES-CTR stream on the fly, and handles seek (byte-range) requests. The player can then jump anywhere in a file instantly.
- Tokens and passwords are stored in the iOS Keychain, and OAuth tokens refresh automatically, even in the middle of playback.

## Optional features that need setup

Everything below is off until configured, so a plain build always signs and runs.

| Feature | What to do |
|---|---|
| Online subtitles | Create an API consumer at opensubtitles.com, set `OPENSUBTITLES_API_KEY` (or users paste their own in Settings). |
| Trakt | Create an app at trakt.tv/oauth/applications with redirect URI `urn:ietf:wg:oauth:2.0:oob`; set `TRAKT_CLIENT_ID` and `TRAKT_CLIENT_SECRET`. |
| iCloud sync | Enable **iCloud → Key-value storage** and **App Groups** on the App ID, create an App Group (e.g. `group.com.you.cinestash`), set `CINESTASH_APP_GROUP` and `CINESTASH_ENTITLEMENTS = Cinestash/Cinestash.entitlements`, then regenerate the provisioning profile. |
| Widget | Do the iCloud/App Group steps, register `<bundle id>.widget` with the same App Group and its own profile, and run `CINESTASH_WIDGET=YES xcodegen generate`. |
| Privacy policy link | Host `docs/PRIVACY.md` somewhere public and set `CINESTASH_PRIVACY_URL` (write `https:/$()/…` because `//` starts a comment in xcconfig). |

## Run it (on a Mac)

You need a Mac with **Xcode 16 or newer**.

```bash
./setup.sh
```

The script installs XcodeGen if it's missing, creates `Config/Secrets.xcconfig`, generates `Cinestash.xcodeproj` and opens it. In Xcode, pick your iPhone or a simulator and press **Run**.

**Files & iCloud Drive**, **MEGA**, **WebDAV** and **S3** work right away. The cloud sign-ins below are optional: each one appears in the app once its key is filled in.

To run on a real iPhone, put your Apple Developer Team ID in `CINESTASH_TEAM_ID` and use a unique bundle ID in `CINESTASH_BUNDLE_ID` (e.g. `com.yourname.cinestash`), both in `Config/Secrets.xcconfig`.

## Apple TV

`tv.yml` holds the Apple TV app. It shares the library, sources and player engine with the iPhone app; its own screens are in `CinestashTV/`.

```bash
FFAUDIO_TV=1 scripts/build-ffaudio.sh   # optional: TrueHD, DTS and older video formats
CINESTASH_TV=YES xcodegen generate      # adds the CinestashTV scheme
```

Google Drive, Dropbox, OneDrive and Box aren't offered there, because Apple TV has no browser to sign in with. For TestFlight, add the tvOS platform to the app in App Store Connect and make a tvOS provisioning profile.

## Languages

Text is in `Shared/Localizable.xcstrings` (English, Spanish, French, German). Wrap new text in `String(localized:)` unless it goes straight into a SwiftUI view. `scripts/check-translations.py <DerivedData>` lists what isn't translated; GitHub runs it on every build. The translations haven't been checked by native speakers.

## Getting the keys (all free)

These keys identify **your app**, not you. Your users sign in with their own accounts and use their own storage.

### Google Drive → `GOOGLE_CLIENT_ID`
1. Go to [console.cloud.google.com](https://console.cloud.google.com), create a project and enable the **Google Drive API**.
2. Open **OAuth consent screen**, choose *External*, then add yourself under *Test users*.
3. Open **Credentials → Create credentials → OAuth client ID → iOS** and enter your bundle ID.
4. Copy the client ID (`1234-abc.apps.googleusercontent.com`).

> Before releasing to the public, Google has to verify apps that use the `drive.readonly` scope. Until then, up to 100 test users can sign in.

### Dropbox → `DROPBOX_APP_KEY`
1. Go to [dropbox.com/developers/apps](https://www.dropbox.com/developers/apps) and choose **Create app → Scoped access → Full Dropbox**.
2. Under **Permissions**, tick `account_info.read`, `files.metadata.read` and `files.content.read`, then submit.
3. Under **Settings → OAuth 2 → Redirect URIs**, add `db-<YOUR_APP_KEY>://2/token`.
4. Copy the **App key**.

### OneDrive → `MICROSOFT_CLIENT_ID`
1. Go to [portal.azure.com](https://portal.azure.com) and open **App registrations → New registration**. Choose *Accounts in any organizational directory and personal Microsoft accounts*.
2. Under **Authentication → Add a platform → iOS / macOS**, enter your bundle ID. This creates the redirect `msauth.<bundle id>://auth`.
3. Under **API permissions**, add the Microsoft Graph delegated permissions `Files.Read.All`, `User.Read` and `offline_access`.
4. Copy the **Application (client) ID**.

### Box → `BOX_CLIENT_ID` + `BOX_CLIENT_SECRET`
1. Go to [app.box.com/developers/console](https://app.box.com/developers/console) and choose **Create New App → Custom App → User Authentication (OAuth 2.0)**.
2. Under **Configuration → OAuth 2.0 Redirect URIs**, add `http://127.0.0.1:53682/oauth/box`. Box only accepts web or loopback redirects, so the app's built-in local server receives the sign-in.
3. Under **Application Scopes**, keep "Read all files and folders".
4. Copy the **Client ID** and **Client Secret**. Box has no secret-free flow for mobile apps, so the secret ships inside the app, as with every Box mobile client.

### Posters → `TMDB_API_KEY` (optional)
Get a free key at [themoviedb.org](https://www.themoviedb.org/settings/api). If you leave it empty, users can paste their own key in **Settings** inside the app.

## Project layout

```
Cinestash/
  App/        App entry and tab layout
  Core/       Data models (SwiftData), Keychain, HTTP, config
  Sources/    One file per storage provider + OAuth (PKCE / loopback)
    Mega/     MEGA API client, crypto (key derivation, RSA, AES-CTR) and a tiny BigUInt
  Library/    File-name parser, TMDB client, folder scanner
  Player/     Playback coordinator, engine, AirPlay player, local streaming proxy + range plans
  UI/         SwiftUI screens
  Assets.xcassets/  App icon and logo
Design/       Editable app icon source (AppIcon.svg) and preview
project.yml   XcodeGen spec (generates the .xcodeproj)
```

To add another provider, implement the `MediaSource` protocol (`list(folderID:)` and `playbackRequest(for:)`) and add a case to `SourceKind`.

## MEGA notes

- Cinestash implements MEGA's protocol natively: login with both old and new key derivation, RSA session decryption, decrypted file names, and AES-CTR streaming with seeking. No MEGA SDK is needed.
- Free MEGA accounts have a **transfer quota** (a few GB per day, varying by IP). When it runs out, playback stops with a clear message until the quota resets. Pro accounts have much larger quotas.
- Files in folders others share with you show up at the top level. A few shares that use RSA-wrapped keys may not appear yet.

## Notes for the App Store

- FFmpeg and AMSMB2 are LGPL. Both are separate frameworks in the app, but read the LGPL obligations before shipping.
- Dolby and DTS audio decoding in FFmpeg is a patent and licensing grey area for commercial apps. Commercial players license these codecs.
- Don't advertise or bundle access to copyrighted content. Market the app as a player for the user's own files.

## Ideas for next steps

- Chromecast (needs the Google Cast SDK and a registered Cast app ID).
- MEGA public *file* links, plus shares that use RSA-wrapped keys.
- Automatic intro detection (today Skip Intro jumps a fixed number of seconds).
