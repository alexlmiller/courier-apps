# Courier for Mac and iPhone

## Set up and run

On macOS 26+ with Xcode 26+, Python 3 and Node 22, follow only the [Mac sample inbox](docs/development.md#mac-sample-inbox) steps. Use a fresh profile and ad hoc build. Verify a thread and calendar open offline. Quit the test app with ⌘Q. Keep live accounts, signing credentials and device installs out of the demo.

## Development

Read the [product requirements](docs/PRD.md) and [design](docs/DESIGN.md) before changing behavior.

- Use [build storage](docs/development.md#build-storage) for isolated tests and cleanup.
- Follow [Self-builds](docs/development.md#self-builds). Set `COURIER_BUNDLE_ID` to your own ID before
  signing or enrollment. Never sign with the publisher’s ID. Ask before using signing
  credentials, installing on a device or changing a server.
- Use sample data or the [local server](docs/development.md#local-server). Keep tests away from live
  mailboxes. Never open links from mail or commit credentials, private mail or signing files.
- Keep views local. Write changes and their outbox entries in one transaction. Never retry
  a send with an unknown outcome. Check [server capabilities](docs/server-requirements.md).
- Run `make check` and `python3 -B scripts/test_apple_build.py` before a PR. CI runs on
  `main`, manual dispatch or the `run-ci` PR label.
