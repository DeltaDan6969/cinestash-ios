# Cinestash: App Store Connect, step by step

A checklist for whoever fills in App Store Connect (a person, or an AI helping on the owner's computer).
Every field has the exact value to type. Where it says **ASK THE OWNER**, stop and ask: don't guess.

## Rules for the helper

- Work in **appstoreconnect.apple.com** and **developer.apple.com** in a desktop browser.
- **Never** type, copy or upload: passwords, 2-factor codes, bank details, tax numbers, API keys (`.p8`),
  certificates (`.p12`) or provisioning profiles. The owner does those themselves.
- Don't press **Submit for Review**, accept any agreement, or change prices without the owner saying yes.
- Only use videos and artwork the owner has the right to show (see Screenshots).
- If a screen doesn't match this guide, stop and ask: Apple moves things around.

## Already done (don't redo)

- Paid Apps agreement accepted; bank account added (Apple is checking it).
- Tax form W-8BEN filled in (or being filled in) by the owner.
- Privacy and support pages are written and pushed. The owner has to switch on GitHub Pages once
  (github.com/DeltaDan6969/cinestash-site → Settings → Pages → Deploy from branch `main`, `/ (root)`).
  Check these open before using them:
  - Privacy: https://deltadan6969.github.io/cinestash-site/privacy/
  - Support: https://deltadan6969.github.io/cinestash-site/support/
  - Marketing (optional): https://deltadan6969.github.io/cinestash-site/
- Support email: **cinestash_support@icloud.com**

---

## Step 1. Bundle ID and App Group (developer.apple.com → Certificates, IDs & Profiles → Identifiers)

**ASK THE OWNER** which bundle ID to use. Suggest `com.deltadan.cinestash`. It can never be changed once the app is live.
Below, `<BUNDLE>` means that ID.

1. **Identifiers → + → App IDs → App**
   - Description: `Cinestash`
   - Bundle ID: Explicit, `<BUNDLE>`
   - Capabilities to tick: **App Groups**, **iCloud** (choose "Include CloudKit support" off; key-value storage is enough),
     **Push Notifications** is not needed.
2. **Identifiers → + → App Groups**
   - Description: `Cinestash`
   - Identifier: `group.<BUNDLE>` (e.g. `group.com.deltadan.cinestash`)
3. Edit the App ID from step 1 → App Groups → **Configure** → tick `group.<BUNDLE>` → Save.
4. **Identifiers → + → App IDs → App** for the widget:
   - Description: `Cinestash Widget`
   - Bundle ID: `<BUNDLE>.widget`
   - Capabilities: **App Groups** → Configure → tick the same `group.<BUNDLE>`.

Tell the owner the two values (`<BUNDLE>` and `group.<BUNDLE>`): they go into the build settings
(`CINESTASH_BUNDLE_ID`, `CINESTASH_APP_GROUP`, and `CINESTASH_TEAM_ID` from Membership details).

## Step 2. Create the app (App Store Connect → Apps → + → New App)

| Field | Value |
|---|---|
| Platforms | iOS |
| Name | `Cinestash` |
| Primary language | English (U.K.) |
| Bundle ID | `<BUNDLE>` (from step 1) |
| SKU | `cinestash-ios` |
| User access | Full Access |

If the name "Cinestash" is taken, **ASK THE OWNER** (e.g. `Cinestash: Cloud Video Player`).

## Step 3. App Information (left menu → General → App Information)

| Field | Value |
|---|---|
| Subtitle (max 30) | `Your cloud movies, beautifully` |
| Category | Primary **Entertainment**, Secondary **Photo & Video** |
| Content Rights | **Yes, it contains, shows or accesses third-party content, and I have the necessary rights.** (Artwork and descriptions come from TMDB under their API terms; the app shows TMDB's required notice in Settings → About.) |
| Age Rating | Answer **No / None** to every question. Result should be **4+**. If any question doesn't fit (e.g. "unrestricted web access" or "user-generated content"), **ASK THE OWNER**. The app only plays the user's own files and has no built-in content. |
| Privacy Policy URL (in App Privacy) | `https://deltadan6969.github.io/cinestash-site/privacy/` |

## Step 4. Pricing and Availability

- Price: **Free** (USD 0 / Tier 0). Money comes from the subscription.
- Availability: **ASK THE OWNER**: all countries, or United Kingdom only to start.

## Step 5. The subscription (left menu → Monetisation → Subscriptions)

1. **Subscription Groups → +**: Reference name `Cinestash Pro`.
   Group localisation (English U.K.): Display name `Cinestash Pro`.
2. **Create subscription** in that group:

| Field | Value |
|---|---|
| Reference name | `Cinestash Pro Monthly` |
| Product ID | **`cinestash.pro.monthly`**: exactly this; the app looks for it |
| Duration | 1 month |
| Availability | Same as the app |
| Price | **£0.99** (UK); let Apple fill in the other countries |
| Family Sharing | Off |
| Localisation, English (U.K.): Display name | `Cinestash Pro` |
| Localisation: Description (max 55) | `Downloads, iCloud sync, Trakt and App Lock.` |
| Review screenshot | The Pro screen (paywall) from the app, 1290 × 2796 or the phone's own size |
| Review notes | `Unlocks downloads, iCloud sync, Trakt and App Lock. Everything else is free.` |

3. **Introductory offer → +**: Free, **1 week**, all countries, for new subscribers.
4. Leave the status **Ready to Submit**: it's submitted with the first app version (step 9).

## Step 6. App Privacy (left menu → Trust & Safety → App Privacy)

- Privacy Policy URL: `https://deltadan6969.github.io/cinestash-site/privacy/`
- "Do you or your third-party partners collect data from this app?" → **No, we do not collect data from this app.**
- **Check first:** the app includes Google's Cast library (Chromecast). Open Google's "Google Cast SDK data disclosure"
  page (in Google's Cast developer docs). If it lists any data types collected, **don't answer "No"**: tell the owner
  what it lists and **ASK THE OWNER** whether to declare them or have the Cast library removed.

## Step 7. Version page (left menu → iOS App → 1.0 Prepare for Submission)

### Text

**Promotional text** (max 170, can change any time):
```
Turn the movies and shows in your own cloud storage into a beautiful library, with Dolby Vision, Dolby Atmos, subtitles, downloads and AirPlay.
```

**Description** (max 4000):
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

PLAYS NEARLY ANYTHING
• MKV, MP4, AVI, MOV and many more formats
• 4K, HDR10, Dolby Vision and Dolby Atmos on supported devices and speakers
• Subtitles from your files, inside the video, or downloaded from OpenSubtitles
• Choose audio tracks and subtitles, remembered per show
• Skip Intro, Next Episode, playback speed, AirPlay, Chromecast and Picture in Picture

WATCH OFFLINE
• Download movies and episodes for flights and commutes
• Track downloads on the Lock Screen and in the Dynamic Island

PRIVATE BY DESIGN
No accounts, no ads, no tracking. Your library and watch history stay on your devices.

CINESTASH PRO
Start with a free 7-day trial, then £0.99 a month. Pro unlocks downloads, iCloud sync, Trakt and App Lock. Cancel any time in Settings → your name → Subscriptions.

Cinestash plays videos you own or have the right to watch. It does not provide any movies or shows.

Terms of Use: https://www.apple.com/legal/internet-services/itunes/dev/stdeula/
Privacy Policy: https://deltadan6969.github.io/cinestash-site/privacy/
```

**Keywords** (max 100):
```
video player,mkv,dolby vision,atmos,google drive,dropbox,onedrive,mega,nas,webdav,offline,subtitles
```

| Field | Value |
|---|---|
| Support URL | `https://deltadan6969.github.io/cinestash-site/support/` |
| Marketing URL | `https://deltadan6969.github.io/cinestash-site/` |
| Version | `1.0` (must match the build; the build is currently 0.1.0: **ASK THE OWNER** to set 1.0 before the release build) |
| Copyright | `2026 ` followed by the owner's name as shown on the developer account |
| What's New | (not shown for the first version) |

### Build
Pick the build uploaded from Codemagic or Xcode (appears after processing, ~15–30 min after upload).
Export compliance questions, if asked:
- "Does your app use encryption?" → **Yes** (HTTPS, and decrypting MEGA files).
- Type of algorithms → **None of the algorithms mentioned above**. The app's own encryption goes through Apple's
  built-in CommonCrypto/CryptoKit. If Apple asks anything beyond this, **ASK THE OWNER**.

### In-App Purchases and Subscriptions
In the version page's **In-App Purchases and Subscriptions** section, click **+** and add `Cinestash Pro Monthly`,
so it's reviewed with this version.

## Step 8. App Review Information (bottom of the version page)

| Field | Value |
|---|---|
| Sign-in required | **No** (the app has no accounts) |
| Contact | Owner's name and phone: **ASK THE OWNER** (Apple only uses it during review). Email `cinestash_support@icloud.com` |
| Attachment | Optional |

**Notes**: the reviewer needs videos to play. **ASK THE OWNER** for a **throwaway** test account (never their real one):
a WebDAV folder or S3 bucket with 2–3 short videos they made themselves or that are clearly public domain, in a folder called `Movies`.
Then paste, filling in the details:
```
Cinestash plays the user's own videos from their cloud storage. It has no accounts or servers of its own.

To test:
1. Open the app and tap "Connect Your Storage" (or Sources → +).
2. Choose WebDAV and enter:
   Server: <test server URL>
   User: <test user>
   Password: <test password>
3. Add the "Movies" folder to the library. Posters appear after a few seconds.
4. Tap a movie and press Play.

Cinestash Pro (downloads, iCloud sync, Trakt, App Lock) can be tested with the sandbox subscription, which has a 7-day free trial.
```

## Step 9. Submit (only when the owner says so)

Everything above filled in, screenshots uploaded, build chosen, subscription attached → **Add for Review** → **Submit**.
First review usually takes 1–3 days.

---

## Screenshots: what to show

### What content to use

- **Only videos the owner has rights to.** Best: public-domain films (their posters come from TMDB and are fine to show).
  Good picks: *Night of the Living Dead* (1968), *Nosferatu* (1922), *The General* (1926), *Metropolis* (1927),
  *Charade* (1963), *His Girl Friday* (1940), *The Kid* (1921), *Plan 9 from Outer Space* (1959).
  For a TV show: a public-domain series, or the owner's own home videos named like `Holiday S01E01.mp4`.
- **Never** show Marvel, Disney, Netflix shows, current films or anything pirated-looking: it's the fastest way to get rejected.
- Name the files like `Metropolis (1927).mp4` so the posters match.
- To show Pro features without locks, start the subscription in the TestFlight build (TestFlight purchases are free and never charged).
- Clean status bar: full battery, Wi-Fi, no notifications. Time 9:41 if possible.

### Sizes Apple requires

| Device | Size (portrait) | Needed |
|---|---|---|
| iPhone 6.9" | **1320 × 2868** (or 1290 × 2796) | **Yes** |
| iPad 13" | **2064 × 2752** (or 2048 × 2732) | **Yes**, because the app runs on iPad |

- 5 or 6 per device is plenty (max 10). PNG or JPEG, no transparency.
- Taken on a smaller iPhone? Put the screenshot inside a phone frame on a 1290 × 2796 canvas with a caption
  (normal "marketing" screenshots). Don't stretch it.
- iPad screenshots must show the **real iPad app**, not iPhone screens in an iPad frame. No iPad to hand? Use the iPad
  simulator on a Mac, borrow one, or **ASK THE OWNER** whether to make the app iPhone-only for now
  (then no iPad screenshots are needed).

### Shot list (in this order; the first two matter most)

| # | Screen | How to get there | Caption |
|---|---|---|---|
| 1 | **Home** | Open the app with a full library: the big banner at the top and Continue Watching below (watch a few minutes of 2–3 films first) | **Your cloud library, beautifully organised** |
| 2 | **A movie page** | Tap a film with a good backdrop (e.g. *Metropolis*): poster, description, cast, Play button | **Every film, with artwork and details** |
| 3 | **Add a source** | Sources → + : the list of storage providers | **Google Drive, Dropbox, OneDrive, MEGA and more** |
| 4 | **A TV show page** | Tap a show: season tabs and the episode list | **Seasons, episodes and Up Next, done for you** |
| 5 | **The player** | Play a film, turn the phone sideways, show subtitles; tap once so the controls show | **Plays nearly anything, with subtitles** |
| 6 | **Downloads** | Download two items, open the Downloads screen | **Watch offline, anywhere** |

Optional 7th: Settings showing App Lock and iCloud Sync, caption **Private by design. No accounts, no ads.**

### How to make them look good

- Background: dark, with the app's orange-to-red glow (like the icon), screenshot centred in a device frame.
- Caption at the top, white, large and bold: two to six words, readable at thumbnail size.
- Same style for every image. Tools: Canva, Figma, Keynote, or an online App Store screenshot maker.
- Shot 5 is landscape: either rotate it inside a portrait canvas, or make that one image landscape (2868 × 1320).
- Upload: version page → **Previews and Screenshots** → iPhone 6.9" and iPad 13" → drag them in, in the order above.

### App preview video (optional, can skip)

15–30 seconds: open the app → scroll Home → open a film → press Play. Screen-record on the device. Public-domain content only.
