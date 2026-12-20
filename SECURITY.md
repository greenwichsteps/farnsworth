# Security

## Reporting a problem

Report it privately: on this repository's Security tab, choose "Report a vulnerability". Please do not open a
public issue. If you have no GitHub account, write to hello@greenwichsteps.com. Include Farnsworth's version (Farnsworth > About), your macOS version, and the steps that show
the problem. Leave real mail out of it.

Farnsworth has one maintainer. You will hear back within 7 days, and we will agree with you
on when the problem can be made public once a fix has shipped.

## What is covered

- The app, its notification extension and the `farnsworth` command line tool, all in this repository.
- The services the app talks to: the notification service at push.farnsworthsteps.com, the update feed at
  updates.farnsworthsteps.com and the site, farnsworthsteps.com. Their code is not in this repository, but report problems with them here too.

Only the newest release is supported. A build from source signs in through your own Google Cloud project and
is covered as far as the code in this repository goes.
