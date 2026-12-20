# Contributing

Thank you for looking. Farnsworth has one maintainer, so the most useful thing is a clear bug report.

## Reporting a bug

Open a GitHub issue with your macOS version, Farnsworth's version (Farnsworth > About), whether you
downloaded it or built it, what you did, what
you expected and what happened. Leave out anything from your mail you would not want public. Security
problems go through [SECURITY.md](SECURITY.md), not an issue.

## Running the tests

Both suites run from a fresh clone with no Google account. They need Xcode 26 or later:

```bash
swift test --package-path foundation/FarnsworthKit
swift test --package-path app/FarnsworthUI
```

Building the app itself is covered in [app/BUILDING.md](app/BUILDING.md).

## Pull requests

Pull requests can't be accepted yet. They will need a contributor agreement that lets Greenwich Steps LLC
license your contribution under other terms as well as the GPL, which keeps the paid app and this repository
the same code. That agreement is not ready, so please open an issue instead. Describe the change in
words and leave code out: until the agreement exists we can't use it.

The GPL lets you change and share your own copy in the meantime, under another name and icon. Give it its own
bundle identifier too, so it does not share mail and sign-ins with Farnsworth on the same Mac.
