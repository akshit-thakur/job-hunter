# Browser integration

The extension in `extension/` sends the current page's title and link to JobHunter. It uses the browser's
native-messaging channel, so there is no server and no port. Paths below are relative to the repository's
`macos/` folder.

```
extension popup ──native message──▶ NativeMessagingHost ──jobhunter://quick-add──▶ JobHunter
                                                                                  ├─ saves it (Save straight away)
                                                                                  └─ or opens Quick Add prefilled
```

- The helper checks the message (size limit, field lengths, `http`/`https` links only) and opens
  `jobhunter://quick-add`. It never reads or writes the database.
- **Save straight away** (on by default, remembered by the popup) adds `autosave=1` to the link. JobHunter
  then saves the application at once as Applied, dated today (India time), with the chosen source or the one the link
  implies, and shows a "Saved …" notification; clicking it opens the application.
- Only links from the helper can save without review. JobHunter keeps a random token in its data folder
  (`autosave-token`, readable by your user only); the helper adds it to the link, and JobHunter saves straight
  away only when it matches. A `jobhunter://` link from anywhere else, such as a web page, opens Quick Add for
  review. Safari can read the token only from the default data folder; with a custom folder, Safari's
  captures always open Quick Add and its popup shows no counts.
- JobHunter opens Quick Add instead, prefilled and with the reason at the top, when the company or role is
  missing, when an active application with the same company and role exists (press **Save Anyway** to keep
  both), or when the save fails. With **Save straight away** off, Quick Add always opens and nothing is saved
  until you press **Save**.
- The helper tells the extension whether JobHunter really opened, and the popup shows that answer.
- The popup fills in the page's address only for `http` and `https` pages; on any other tab the link field
  stays empty, because the helper refuses other links.
- The popup shows active applications, this week's count against the target, and interviews. The app writes
  these counts to `browser-stats.json` in its data folder after every reload, and the helper reads that file.
  The helper still never opens the database.

## Safari

Safari runs extensions from inside an app, so the extension is built into `JobHunter.app`
(`Contents/PlugIns/JobHunterSafari.appex`) and there is no helper to install. Safari passes the popup's
message to `SafariExtension/SafariWebExtensionHandler.swift`, which answers with the same code as the helper
(`Sources/NativeMessagingHost/Handoff.swift`).

1. Build with `Packaging/build-app.sh`, install `JobHunter.app` in `/Applications`, and launch it once.
2. Safari → Settings → Extensions → turn on **JobHunter Quick Add**, and allow it on all websites (it only
   reads the current tab's title and address when you open the popup).

`build-app.sh` signs with your "Apple Development" certificate; a free Apple ID is enough because the
extension uses no capability that needs a provisioning profile. Safari switches off extensions that are
only signed ad hoc each time it quits.

## Chrome, other Chromium browsers, Firefox and Zen

1. Install `JobHunter.app` in `/Applications` and launch it once (this registers `jobhunter://`).
2. In JobHunter, open **Settings → Browser integration**, pick the browser, and press **Install Browser Helper**.
   For a Chromium browser, enter the extension's 32-letter ID first; **Install for All Chromium Browsers**
   writes the manifest for every Chromium browser that has been run on this Mac.
3. Load the extension from `BrowserIntegration/extension/`:
   - Firefox or Zen: `about:debugging` → This Firefox → Load Temporary Add-on → choose `manifest.json`.
   - Chrome: `chrome://extensions` → Developer mode → Load unpacked → choose the folder.
4. Restart the browser so it reads the new manifest.

Settings shows "Installed, but the helper is missing" when a manifest is there but the helper it points at is
not (for example after JobHunter.app was moved); press **Install Browser Helper** again.

Settings writes the same manifest as `Packaging/install-browser-host.sh`, which remains for scripted installs:
`Packaging/install-browser-host.sh /Applications/JobHunter.app firefox job-tracker-quick-add@local`
(browsers: `firefox`, `chrome`, `chrome-canary`, `chromium`, `edge`, `brave`, `arc`, `vivaldi`).

Manifest locations, all under `~/Library/Application Support/`:

| Browser | Folder |
|---|---|
| Firefox | `Mozilla/NativeMessagingHosts/` |
| Zen | `Mozilla/NativeMessagingHosts/`, and `zen/NativeMessagingHosts/` when Zen is installed |
| Chrome | `Google/Chrome/NativeMessagingHosts/` |
| Chrome Canary | `Google/Chrome Canary/NativeMessagingHosts/` |
| Chromium | `Chromium/NativeMessagingHosts/` |
| Microsoft Edge | `Microsoft Edge/NativeMessagingHosts/` |
| Brave | `BraveSoftware/Brave-Browser/NativeMessagingHosts/` |
| Arc | `Arc/User Data/NativeMessagingHosts/` |
| Vivaldi | `Vivaldi/NativeMessagingHosts/` |

Which of Zen's two folders Zen reads has not been checked in a real Zen; writing both covers either.

## Notes

- The extension's shortcut is ⌥⇧J on every platform. ⌘⇧J is JobHunter's own system-wide Quick Add shortcut, and
  ⌘⇧K opens Firefox's Web Console, so the extension uses neither.
- To test the helper without opening the app, set `JOBHUNTER_HOST_DRY_RUN=1`; it then replies with the link it
  would have opened.
