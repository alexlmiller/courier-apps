# Courier for Mac and iPhone

Connect to [your own Courier Server](https://github.com/alexlmiller/courier-server)
for mail and calendars. Each mailbox has its own offline cache and outbox.

<p>
  <a href="docs/screenshots/mac.png"><img src="docs/screenshots/mac.png" width="28%" alt="Mac inbox with custom splits"></a>
  <a href="docs/screenshots/iphone.png"><img src="docs/screenshots/iphone.png" width="12%" alt="iPhone inbox with Important and Other"></a>
</p>

On the sign-in screen, choose **Try sample mail and calendar** to explore offline.
Edits stay on this device. Remove the sample account to delete them.

## Try it with an agent

```text
Read AGENTS.md in https://github.com/alexlmiller/courier-apps.
On my Mac, open the offline sample inbox and show me a thread and the calendar.
Skip device installs, signing credentials and real accounts. Tell me how to quit.
```

## Self-builds

The apps require macOS 26+ or iOS 26+. On a Mac with Xcode 26+, Python 3 and Node 22, download the
[latest source](https://github.com/alexlmiller/courier-apps/archive/refs/heads/main.zip)
or [beta 4](https://github.com/alexlmiller/courier-apps/releases/download/v1.0.0-beta.4/courier-apps-v1.0.0-beta.4.zip).
Use the latest source for default apps and calendar file imports.

[Build with your own app ID](docs/development.md#self-builds) · [Try the Mac sample inbox](docs/development.md#mac-sample-inbox)

**Have a server?** Open **My account → Apps** on your server. Add a passkey if you need one.
Copy the server address or scan the QR code on iPhone. Sign in with your own login and
passkey. Shared inboxes appear automatically. App passwords sync mail only.

[Calendar and app settings](docs/calendar.md) · [Shared inboxes](docs/server-requirements.md#shared-stacks) · [Server requirements](docs/server-requirements.md)

## Development

[Build and test](docs/development.md) · [Notifications and signing](docs/development.md#notifications-and-signing) · [Source layout](Package.swift)

## License

[Apache-2.0](LICENSE) · [Third-party notices](THIRD_PARTY.md)
