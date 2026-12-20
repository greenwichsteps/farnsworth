# Sign in through your personal Google Cloud project

Farnsworth can sign each account in through a Google Cloud project you make yourself, in Google's Personal
mode. Google does not review Personal-mode projects and does not make you sign in again every week. Each
one works for one Google account only: the account that made it. With two accounts, make two.

An account signed in through its own project cannot get notifications while Farnsworth is closed. Banners still show
while it is open.

## 1. Make the client

Sign in to Google Cloud as the account you want to add (not another one), then open
<https://console.cloud.google.com/auth/overview/personal>.

| Field | What to put |
|---|---|
| Select Project | Create a new project |
| Application type | Desktop app. Any other type cannot sign in to a Mac app. |
| Name | Farnsworth, or anything. Only you see it. |
| Use this client for an AI-powered agent | Leave it unchecked. |
| I agree to the Google API Services: User Data Policy | Check it. |

Click Continue. Google lists the new client (type Desktop). Click its name, and on its page, at the right
end of the Client secret row, click the download button. That saves a JSON file with the client ID and
secret; Farnsworth reads it.

A new client can take from 5 minutes to a few hours to start working. If Google refuses your first sign-in,
wait and try again.

## 2. Turn on Gmail for the project

A new project can use no Google APIs until you turn them on. With the new project selected at the top of
the console, open each page below and click Enable:

- Gmail API (required): <https://console.cloud.google.com/apis/library/gmail.googleapis.com>
- People API, for contacts: <https://console.cloud.google.com/apis/library/people.googleapis.com>
- Google Calendar API, for calendar invitations:
  <https://console.cloud.google.com/apis/library/calendar-json.googleapis.com>

## 3. Add it to Farnsworth

On Farnsworth's welcome screen, or in Settings > Accounts > + for another account, click Continue under
"Run it yourself". (A copy you built yourself has no such choice: it goes straight to the next step.) To move
an account you already have, select it in Settings > Accounts and click "Use Your Personal Project…" beside
"Signs in through". Drop the file in, or paste the client ID and secret, and continue to Google. Choose the
account that made the project.

When Google asks what Farnsworth may access, tick every box. They start unticked, and Farnsworth cannot open
your mailbox without the Gmail ones.

If Google refuses the sign-in, check that you chose the same account that made the client. With a Google
Workspace account, your administrator may have to allow it first.
