# Cloudy — App Store listing

Everything entered in App Store Connect for the first release, kept here as the source of truth. Uploaded by
`Tools/appstore.mjs` (metadata, screenshots, build attachment, submission).

## App Information

- **Name:** Cloudy: File Management
- **Subtitle (30):** Choose what stays downloaded
- **Bundle ID:** fm.beard.Cloudy (Mac)
- **SKU:** Cloudy
- **Primary category:** Utilities
- **Secondary category:** Productivity
- **Content rights:** Does not contain, show, or access third-party content
- **Age rating:** 4+ (no questionnaire items apply)
- **Price:** Free, all territories
- **Copyright:** 2026 Stephen Robles
- **Privacy Policy URL:** https://beard.fm/app/cloudy/privacy/
- **Support URL:** https://beard.fm/app/support/?app=cloudy
- **Marketing URL:** https://beard.fm/app/cloudy/
- **App privacy:** Data Not Collected
- **App Compliance (China mainland):** Security Assessment: No. AI Generated or Synthetic Content: No. Both are
  answered on the App Compliance page (no API) and a new app cannot be submitted until they are.
- **Apple ID:** 6840383578 (https://apps.apple.com/app/id6840383578 once released)
- **Status:** 1.0 (build 1) and 1.0.1 (build 2) were each withdrawn before review. 1.1 (build 3) was rejected on
  2026-12-11 under guideline 5.2.5 for "Mac" in the subtitle (it was "Pick what stays on your Mac"), and resubmitted
  the same day with the new subtitle. Keep Apple product names (Mac, iCloud) out of the name and subtitle.

## Version Information (1.1, the first release)

**Promotional text (170):**
Choose, folder by folder, which iCloud Drive files stay downloaded on your Mac and which live in iCloud only. Free up space without deleting or moving a single file.

**Description (4000):**
Cloudy lets you decide, folder by folder, what in iCloud Drive stays on your Mac. Keep the folders you work in downloaded and ready offline, send the ones you rarely open back to iCloud, and get the disk space back without deleting or moving anything.

Click the cloud in the menu bar, find a folder, and pick one of three settings.

KEEP DOWNLOADED
• Every file in the folder stays on this Mac, ready when you're offline
• If macOS removes one to save space, Cloudy downloads it again

CLOUD ONLY
• Files live in iCloud and their local copies are removed, freeing the space they used
• Every file still shows in Finder and downloads the moment you open it
• Cloudy removes it again after a delay you choose: right away, 5 minutes, 1 hour or 1 day
• A file that hasn't finished uploading is never removed

AUTOMATIC
• macOS decides, exactly as it does without Cloudy

FOLDERS INSIDE FOLDERS
• A folder without its own setting follows the folder above it
• Keep one project downloaded inside a Cloud Only archive, or send one bulky subfolder to iCloud inside a folder you keep

SEE WHERE YOUR SPACE GOES
• The menu bar panel shows how much of every folder is on this Mac and how much is in iCloud
• Apply Now clears waiting downloads immediately, and Pause leaves everything as it is for a while
• An activity list shows what Cloudy removed and downloaded, with a running total of space freed

MADE FOR THE MENU BAR
• Works with iCloud Drive, plus Desktop and Documents when they are stored in iCloud
• Hide a folder from the menu bar panel and Cloudy keeps managing it in the background
• With only one folder in the menu bar, list what's inside it directly and leave out the folder's own row
• Open at login, and show or hide the Dock icon
• Control it from Shortcuts, a launcher or a script with links such as cloudy://keep, cloudy://cloud, cloudy://apply and cloudy://pause

SAFE AND PRIVATE
• Cloudy never deletes, moves or renames your files. It only changes which ones are downloaded
• You choose the folders it can see, in a standard Open panel
• No account, no analytics, no tracking, and no network access of any kind

Cloudy requires macOS 15 or later and an iCloud account with iCloud Drive turned on.

**Keywords (100):**
icloud,drive,storage,download,offline,sync,folders,disk space,free up,optimize,menu bar,cloud,files

**Support URL:** https://beard.fm/app/support/?app=cloudy
**Marketing URL:** https://beard.fm/app/cloudy/

## App Review Information

- **Sign-in required:** No
- **Contact:** Stephen Robles (the email is passed to `Tools/appstore.mjs` as `ASC_EMAIL`, not kept here)
- **Notes:**
  Cloudy is a menu bar utility that also shows a Dock icon (it can be hidden in Settings). It needs a Mac
  signed in to iCloud with iCloud Drive turned on. On first launch a welcome window appears: click
  "Choose iCloud Drive…", select the iCloud Drive folder in the standard Open panel and click Grant Access.
  Then click the cloud icon in the menu bar. Each folder row has a menu with Automatic, Keep Downloaded and
  Cloud Only. Choosing Cloud Only on a folder whose files are downloaded removes their local copies (the
  files stay in iCloud Drive and still appear in Finder with the cloud badge); choosing Keep Downloaded
  downloads them again. The app only uses the public FileManager APIs evictUbiquitousItem(at:) and
  startDownloadingUbiquitousItem(at:) on folders the person granted, remembered with security-scoped
  bookmarks. It never deletes, moves or renames files, and macOS itself refuses to remove a file that has
  not finished uploading. Settings (click the Dock icon, or the gear in the panel) has open at login, the
  Dock icon switch, the removal delay, the managed folders and an activity list. The app makes no network
  requests and collects no data.

## Screenshots

Mac (2880 × 1800), in `AppStore/screenshots/`, made by `Tools/make-screenshots.swift` from captures of the app
showing sample folders:
- `mac-01-panel.png` — the menu bar panel with a folder tree
- `mac-02-modes.png` — the three settings
- `mac-03-settings.png` — the Settings window
