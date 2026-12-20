# Building Farnsworth yourself

You need macOS 26 or later, Xcode 26 or later and XcodeGen (`brew install xcodegen`). No Apple developer
account is needed.

```bash
cd app
xcodegen generate
xcodebuild -project Farnsworth.xcodeproj -scheme Farnsworth -configuration Release \
  -derivedDataPath build \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  FARNSWORTH_ENTITLEMENTS_SUFFIX=-Local \
  build
open build/Build/Products/Release/Farnsworth.app
```

Xcode also installs on macOS 15, but there its icon compiler crashes on the app's icon. The app you build runs on
macOS 15 and later.

`CODE_SIGN_IDENTITY=-` signs the app for this Mac only, which macOS requires before it will run anything on
Apple silicon. `FARNSWORTH_ENTITLEMENTS_SUFFIX=-Local` leaves out the two permissions that need our Apple
team: a Keychain group shared with the notification extension (your sign-ins are kept in the login Keychain
instead) and push.

Xcode's own Run button builds with our team's settings and fails to sign. Use the command above, or set your own
team and `FARNSWORTH_ENTITLEMENTS_SUFFIX = -Local` in the project's build settings.

## What is different from the downloaded app

- Every account signs in through your own personal Google Cloud project: the guide is
  [own-client-setup.md](own-client-setup.md). The source has no Google client of ours.
- No notifications while Farnsworth is closed. Banners still show while it is open.
- Shortcuts, AppleScript and the `farnsworth` tool can open things in the app, but the switches in Settings >
  General > Other apps that let them read, organize or send mail stay off: they are kept in the shared
  Keychain group, so that no script can turn them on.
- It does not update itself. Pull and build again for a newer version (the downloaded app's updates are
  signed by our Apple team, so a copy you built never checks for them).
- macOS may ask once for permission to read your sign-in from the Keychain after each rebuild, because a
  build signed for this Mac only changes its signature every time. Choose Always Allow.
- Do not run it beside the downloaded Farnsworth: both use the same mail folder and Keychain entries.

## Tests

From the top of the repository:

```bash
swift test --package-path foundation/FarnsworthKit
swift test --package-path app/FarnsworthUI
```

Neither needs a Google client or signing: every test talks to a fake Gmail.
