# GR Import

A native iPhone app for importing photos from a Ricoh GR IV, built to be faster and more dependable than GR WORLD, plus a way to write your looks into the camera's Custom 1–3 Image Control slots.

## What it does

- **Hands-off connection.** Pair once over Bluetooth. After that the app wakes the camera (even when it's off), turns its Wi-Fi on, reads the password and joins the network itself.
- **Imports what's new.** The grid opens on shots you haven't imported yet. Shots you've already imported are dimmed, so nothing comes over twice.
- **Full-screen viewer.** Tap a thumbnail to open it, swipe between shots in grid order, pinch or double-tap to zoom, swipe down to close. It shows the camera preview at once, then the full-size JPEG (from Photos if it was already imported, otherwise from the camera). The ⓘ button has the exposure check and the RAW and import switches.
- **JPG by default, RAW only when it matters.** A DNG comes over only when:
  - the JPEG is **over-exposed** (too much clipped white, or exposure compensation past a limit),
  - the JPEG is **under-exposed** (too much crushed black, or compensation past a limit),
  - you **picked** it ("Bring the RAW" on a photo), or
  - **Always** is on.

  The thresholds are adjustable. A badge on each thumbnail says why its RAW is coming (☀ over, ☾ under, ● picked), and you can override any shot either way.
- **Auto-fix bad shots.** When an over- or under-exposed shot comes with its DNG, the app develops the DNG on the phone (Core Image RAW: exposure, highlight recovery, shadow lift, white balance, noise reduction, auto-enhance) and lists it under **Auto-fixed** with a before/after divider and sliders. Accept or revert each, then **Save N as HEIC** (or JPEG). By default a fix is saved as an edit of the photo, so Revert in Photos brings the camera JPEG back; it can add a new photo instead.
- **JPG + DNG as one photo.** Both files of a shot are saved together, like an SD card import in Photos (the DNG as the RAW alternate). This can be switched off.
- **Survives interruptions.** The selection, the RAW picks, the queue and each file's progress are journaled to disk on every change. If the camera sleeps, the app wakes it over Bluetooth, rejoins and carries on. If the app is killed, the queue resumes on the next launch. On iOS 26 and later, an import keeps running in the background, with a system progress bar.
- **Card fully imported.** When everything on the SD card (or internal memory) is in Photos, the app says so, and can send a notification, so you know it's safe to format the card on the camera.
- **Looks (Custom 1–3).** Read the three Custom slots over Bluetooth, edit a look (base image, saturation, key, contrast, shading, clarity, toning, filter, grain and so on, only the controls that base supports), keep a library, and write any look into Custom 1, 2 or 3.

## What the camera allows (honestly)

- **Deleting photos: not possible from any app.** The GR IV's Wi-Fi server answers photo requests with reads only, Bluetooth has no delete, and over USB the camera rejects PTP DeleteObject with OperationNotSupported. GR WORLD can't delete from the camera either; its delete only removes photos from its own library. So the app tells you when a card is fully imported, and you format it on the camera. Source: jeph/gr-photo `research/protocol/http-api.md` §2.6 and `usb.md` (GR IV firmware 1.20, decompiled). The Delete setting stays visible but locked, with the reason.
- **U1–U3 can't be written directly.** No app can write the USER modes, Ricoh's included. What can be written over Bluetooth is the **Custom 1–3 Image Control slots**. After writing one, the app shows the two steps on the camera that tie it to a USER mode: set the dial to U1/U2/U3, set Image Control to Custom N, then MENU → Save USER Mode Settings.
- **Downloads have no byte-range resume.** The camera always sends a whole file, so a file cut off mid-download starts again from zero. Files that finished are never fetched twice.

## Layout

| Path | What |
|---|---|
| `Package.swift`, `Sources/GRKit` | Platform-neutral core: the camera's HTTP API, import rules, exposure analysis, crash-safe journal, resumable download engine, Image Control blob codec, card status. Builds and tests on Linux and macOS (`swift test`). |
| `Tests/GRKitTests`, `mock-camera/` | Unit tests, including networking against a mock camera server. |
| `App/Sources` | The SwiftUI app: Bluetooth (CoreBluetooth), Wi-Fi join (NEHotspotConfiguration), Photos (PhotoKit), screens. |
| `project.yml` | XcodeGen spec. Run `xcodegen generate` to get `GRImport.xcodeproj` (gitignored). |
| `.github/workflows` | `build.yml` builds and tests on every push. `testflight.yml` uploads to TestFlight. |
| `docs/mock.png` | The design mockups. |

## Run it from a Mac

1. `brew install xcodegen`, then `xcodegen generate`.
2. Copy `Config/Secrets.example.xcconfig` to `Config/Secrets.xcconfig` and set your Team ID.
3. Open `GRImport.xcodeproj` and run it on your iPhone. The Wi-Fi and Bluetooth parts need a real device.

## TestFlight (no Mac needed)

`.github/workflows/testflight.yml` is the same pipeline as Shebang (parthsdoshi/almanac): it builds on a GitHub Mac runner, signs with Apple's cloud-managed signing and uploads. Start it from Actions > TestFlight > Run workflow, or push to the `testflight` branch.

One-time setup:

1. **Create the app in App Store Connect:** Apps > + > New App, iOS, any free name (e.g. "GR Import"), bundle ID `com.parthsdoshi.grimport` (register it under Identifiers first if it isn't offered), any SKU.
2. **Add the repo secrets** (Settings > Secrets and variables > Actions). They're the same five values as almanac's:

   | Secret | Value |
   | --- | --- |
   | `APPLE_TEAM_ID` | your Team ID |
   | `APP_BUNDLE_ID` | `com.parthsdoshi.grimport` |
   | `ASC_KEY_ID` | the App Store Connect API key's Key ID |
   | `ASC_ISSUER_ID` | the Issuer ID |
   | `ASC_KEY_P8` | the whole contents of the key's `.p8` file |
3. Run the workflow. When App Store Connect has processed the build, add yourself under TestFlight > Internal Testing.

**SDK deadline:** builds 2 and 3 (December 2026) got Apple's warning ITMS-90725: they were built with the iOS 26.5 SDK, and uploads after April 2027 must use the iOS 27 SDK. The workflows pick the newest released Xcode on the runner, so once GitHub's `macos-26` image has Xcode 27 (or the `MAC_RUNNER` variable points at a runner that does), nothing else needs to change. Check this before April 2027.

The app uses the **Hotspot Configuration** capability, which lets it join the camera's Wi-Fi. Automatic signing turns it on for the App ID. If the upload step complains about it, tick it by hand: developer.apple.com > Identifiers > the app > Hotspot.

## Credits

This app stands on other people's reverse-engineering. Thank you:

- **jeph/gr-photo**: `research/` documents the GR IV's Wi-Fi API, Bluetooth services, power-on and Wi-Fi hand-off, the Custom slot blob format with its parameter tables, and the no-delete finding, all from GR WORLD and firmware analysis plus hardware tests. The UUIDs, sequences and blob layout here come from it. https://github.com/jeph/gr-photo
- **Maxwooow/Ricoh-GRMod**: GR camera internals and an open-source iOS camera plugin. https://github.com/Maxwooow/Ricoh-GRMod
- **rock3r/CameraSync**: Ricoh BLE, Wi-Fi hand-off and Image Control notes (`docs/ricoh`). https://github.com/rock3r/CameraSync
- **davidevanharris/camera-transfer**: a SwiftUI multi-camera importer with GR IV support, for its BLE → hotspot flow and RAW pairing ideas. https://github.com/davidevanharris/camera-transfer
- **Grid** by Lucas (lucas.io/grid/making-of-grid): notes confirming that the GR IV uses the GR III's UUIDs and endpoints.

Ricoh, GR and GR WORLD are trademarks of Ricoh Imaging. This project is not affiliated with Ricoh.
