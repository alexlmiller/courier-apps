# Courier for Mac and iPhone

## Set up and run

Use Xcode 26+, Python 3 and Node 22. Run `make check`. In a fresh shell, run `unset COURIER_LOCAL_IDENTITY` and `export COURIER_AD_HOC=1`. Follow only the Mac sample inbox steps in [Simulators and test data](README.md#simulators-and-test-data). Replace `/tmp/mock` throughout with a fresh profile path. Verify the offline inbox, then quit the test app with ⌘Q. Keep live accounts and signing credentials out of this run.

## Development

- Follow [Self-builds](README.md#self-builds). Set `COURIER_BUNDLE_ID` to your own ID before
  signing or enrollment. Never sign with the publisher’s ID. Ask before using signing
  credentials, installing on a device or changing a server.
- Use sample data or the [local server](README.md#local-server). Keep tests away from live
  mailboxes. Never open links from mail or commit credentials, private mail or signing files.
- Keep views local. Write changes and their outbox entries in one transaction. Never retry
  a send with an unknown outcome. Check [server capabilities](docs/server-requirements.md).
- Run `make check` and `python3 -B scripts/test_apple_build.py` before a PR. CI runs on
  `main`, manual dispatch or the `run-ci` PR label.
