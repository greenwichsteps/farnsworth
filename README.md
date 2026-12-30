# Farnsworth

[![License: GPL-3.0-or-later](https://img.shields.io/badge/license-GPL--3.0--or--later-blue)](LICENSE)
[![macOS 15 or later](https://img.shields.io/badge/macOS-15%2B-black)](#what-it-needs)
[![CI](https://github.com/greenwichsteps/farnsworth/actions/workflows/ci.yml/badge.svg)](https://github.com/greenwichsteps/farnsworth/actions/workflows/ci.yml)

A native Mac app for Gmail, built on the Gmail API. It talks to Gmail directly from your Mac: your mail, labels, filters and drafts
stay in Gmail, and a copy is kept on your Mac for speed and search. No Farnsworth server sits between you and
your mail.

**[Download for Mac](https://farnsworthsteps.com/download)** · [Website](https://farnsworthsteps.com) ·
[Set up the free edition](https://farnsworthsteps.com/setup/)

![Farnsworth's inbox with two accounts, each marked by its own color, and a conversation open](.github/screenshots/inbox.png)

## What it does

- **Built on the Gmail API, not IMAP.** Labels stay labels instead of folders, and inbox categories,
  server-side filters, aliases and the vacation responder work as they do in Gmail. It all lives in Gmail, so
  nothing changes when you open Gmail on the web or your phone.
- **All your Gmail accounts in one window**, with a unified inbox and a color for each account.
- **Fast local search** that understands Gmail's search operators, and also asks Gmail for older mail.
- **Works offline**, with undo send, Send and Archive, and Gmail's keyboard shortcuts.
- **Scripts and AI agents** through Shortcuts, AppleScript and the `farnsworth` command line tool, within
  limits you set. Farnsworth has no AI features of its own.
- **Tracking prevention**: remote images, and the tracking pixels hidden among them, stay off until you load
  them, once or for senders you trust.

![A search of all mail across both accounts, with three results](.github/screenshots/search.png)

## Two ways to run it

- **Free, with your own Google Cloud project.** Download the signed app
  (https://farnsworthsteps.com/download) or build it yourself ([app/BUILDING.md](app/BUILDING.md)). Each Gmail
  account signs in through a Google Cloud project you make, in Google's Personal mode: no Google review and no
  weekly sign-in. How to set it up: https://farnsworthsteps.com/setup/. New mail notifications show while
  Farnsworth is open.
- **$12 a year, no setup.** Sign in with Google and go, with new mail notifications even when Farnsworth is
  closed, through a small service we run. One subscription covers up to 3 Macs, and the first 14 days are
  free with no credit card. It opens from the waitlist a few people at a time: https://farnsworthsteps.com

## What it needs

macOS 15 Sequoia or later, and a Gmail or Google Workspace account. Gmail only, no other mail services. A
Workspace administrator may have to allow the app to reach Gmail.

## Privacy

Your mail goes between your Mac and Google, nowhere else. What reaches us:

- the update check, once a day, which names the app and its version and nothing about you;
- a feedback report, only if you send one from Help > Send Feedback;
- a check of what this Mac's subscription allows, when the app opens and once a day, whichever way you sign in.
  It carries a random identifier and the Mac's model name, and we keep nothing from it unless that Mac is on a
  subscription;
- with the $12 version, our notification service, which learns that an account has new mail and never what it
  is.

A copy you build yourself makes neither the update check nor the subscription check.

The full page: https://farnsworthsteps.com/privacy/

## Scripts and AI agents

Shortcuts, AppleScript and the `farnsworth` command line tool can work with your mail as far as you allow in
Settings > General > Other apps. No script can trash or delete mail, mark it as spam, or change filters or
settings. The guide for agents: [app/scripting/AGENTS.md](app/scripting/AGENTS.md).

## In this repository

- `foundation/FarnsworthKit`: a Swift package with the Gmail API client, sync and the local store.
- `app/`: the app, its notification extension, the command line tool, and `FarnsworthUI`, a Swift package
  with the interface.

Comments sometimes cite an issue (`GRE-` and a number) or a design note that is not in this repository.

Both test suites run with no Google account. They need Xcode 26 or later, and a network only for the first
run, to fetch one open source package:

```bash
swift test --package-path foundation/FarnsworthKit
swift test --package-path app/FarnsworthUI
```

## License

GPL-3.0-or-later. See [LICENSE](LICENSE). Copyright Greenwich Steps LLC.

As section 7 of the GPL allows, the license gives no right to the name "Farnsworth" or its icon as trademarks. You
may build and share this code unchanged under them; a changed version you share must use its own name and
icon. The Google sign-in button images are Google's.

## Contributing and security

Bug reports and ideas are welcome as GitHub issues. Pull requests are not open yet: see
[CONTRIBUTING.md](CONTRIBUTING.md).
To report a security problem, see [SECURITY.md](SECURITY.md) and do not open a public issue.
