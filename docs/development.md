# Building and testing Courier

Requires Xcode 26 or later (Swift 6.2), Python 3 and Node 22.

## Build storage

Use `make test FILTER=SuiteName` or `make check`. The [storage helper](../scripts/apple-storage.py)
isolates builds by checkout under `DEV_BUILD_ROOT` when configured. Only the primary
checkout keeps its default Swift test cache in `.build`. For concurrent tests in
one checkout, set a separate `SCRATCH_PATH` and clean that path yourself.

Run `make cleanup-storage` once the checkout is idle, even with an open PR.
Keep any needed apps and archives before removing the checkout.

## Self-builds

Open the project folder in Codex or Claude Code and paste this prompt.

```text
Help me build https://github.com/alexlmiller/courier-apps for my server.
Read AGENTS.md and the Self-builds section of docs/development.md.
Ask which devices I use and whether I want push. Check that my bundle ID matches
the server’s enrollment settings. Start with sample mail. Ask before changing
anything on the server, using signing credentials or installing on a device.
```

Set `COURIER_BUNDLE_ID` to your own lowercase reverse-DNS ID before building.
The app ID determines the OAuth
scheme, Keychain service and Mac data directory. Add the ID to the server’s enrollment
callbacks with [`--devices --app-id <id>`](https://github.com/alexlmiller/courier-server/blob/main/docs/install.md#review-and-install). On **My account → Apps**, copy the HTTPS origin
or scan it on iPhone. Check the hostname before you sign in.

```sh
export COURIER_BUNDLE_ID=org.example.courier
COURIER_AD_HOC=1 scripts/build-mac-app.sh --debug
scripts/build-ios-app.sh --run
python3 -B scripts/test_apple_build.py
```

The script prefers a booted iPhone. Pass `--run "Simulator Name"` or a UDID to pick one.
If needed, [create a simulator in Xcode](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub).

These builds need no Apple team.
For a persistent local Mac signature, set `COURIER_LOCAL_IDENTITY`. The standard Mac script
prefers a matching development profile. The Simulator has no push, and iPhone development
builds with a wildcard profile omit push and sharing.

For default email on iPhone, the Apple Account Holder must request the
[mail client entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.mail-client)
and refresh the iOS app profiles after approval. Local signed builds use the grant
automatically. Set `COURIER_REQUIRE_DEFAULT_MAIL=1` to require it or to include it in
a project generated for automatic signing. Leave it unset for Simulator builds.

## Build commands

Set your own bundle ID first. Run only the command you need. Get approval for device installs and signing credentials.

```sh
make check                      # Swift tests, doc links and colors
scripts/build-mac-app.sh        # build/courier.app (release), --debug for a debug build
scripts/build-mac-app.sh --bench  # build/courier-bench.app: release with the debug-only --profile and --bench
scripts/build-ios-app.sh        # build/courier-ios.app for the iOS Simulator; --release, or --run [device] to install and launch
scripts/build-ios-app.sh --device <name|udid>  # debug build for a connected iPhone, installed and launched there
```

## Notifications and signing

Use one team. Register the base ID on both platforms, `<id>.notifications` for the service
on both and `<id>.notification-content` on iPhone. Give them App Group `group.<id>` and
Keychain group `<team>.<id>` first. Enable Push Notifications and Time Sensitive Notifications
on the apps and Communication Notifications on the iPhone app and service.
Install explicit development profiles. Use profile names for the Mac.

```sh
export COURIER_TEAM_ID=EXAMPLE123 COURIER_PUSH_MODE=direct COURIER_REQUIRE_PUSH=1
export COURIER_MAC_PROFILE="Courier Mac Development" COURIER_SERVICE_PROFILE="Courier Mac Service Development"
scripts/build-mac-app.sh
scripts/build-ios-app.sh --device "My iPhone"
```

Mac push requires `COURIER_REQUIRE_PUSH=1` for a direct build. The script then includes the
service extension and prints the app path. With this flag both scripts verify signed push and
sharing entitlements. The Mac extension build runs in App Sandbox. Test with a separate ID first. Its container is separate
from the unsandboxed Mac build. Verify your accounts and unsent work before switching builds.

Use `direct` with your team’s APNs key and approved app ID on the server. Use `relay` for
the publisher’s production relay build. Shared and relay alerts start off. Enable them for each mailbox in **Settings → Notifications**. Notification
details are encrypted for the device. The relay sees the sending server, device token,
opaque identifiers, size, priority and timing. See [delivery](server-requirements.md#push-and-calendar).

Set `COURIER_PUSH_MODE=off` and unset `COURIER_REQUIRE_PUSH` to disable registration.
Development uses direct delivery through the APNs sandbox. Test delivery with new synthetic
mail and an event on a real device. The in-app test posts locally.

## Release archives

Use installed Apple Distribution signing identities and App Store provisioning profiles.
Select the service profile for each platform. Custom IDs use `COURIER_PUSH_MODE=direct`.
For an official build, configure the publisher relay and use the publisher’s team and app ID.

```sh
export COURIER_BUNDLE_ID=org.example.courier COURIER_PUSH_MODE=direct COURIER_TEAM_ID=EXAMPLE123
export COURIER_BUILD_NUMBER=17 COURIER_VERSION=1.0
export COURIER_IOS_PROFILE="Courier iOS" COURIER_CONTENT_PROFILE="Courier iOS Content"
COURIER_SERVICE_PROFILE="Courier iOS Service" scripts/build-ios-app.sh --archive
export COURIER_MAC_PROFILE="Courier Mac"
COURIER_SERVICE_PROFILE="Courier Mac Service" scripts/build-mac-app.sh --archive
```

The scripts generate native Xcode targets from the Swift package under `build/archive-ios/`
and `build/archive-mac/`. They verify production APNs, both shared groups, the callback,
extensions, versions and Mac sandbox, then export a local IPA or PKG. They do not upload.
Review the privacy report, including GRDB and service-specific data collection, and test
production push through TestFlight before publishing an invite.

## Simulators and test data

iPhone Duo (checked 2026-12-06, Xcode 27.2): the device type runs only on its own Duo runtime
(`com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4`, installed from Xcode › Settings › Components). Create it
without naming a runtime so simctl picks that one, and capture the inner screen by display, since the device has two:

```sh
xcrun simctl create "iPhone Duo" com.apple.CoreSimulator.SimDeviceType.iPhone-Duo
scripts/build-ios-app.sh --run "iPhone Duo"
xcrun simctl io "iPhone Duo" enumerate      # the inner screen is the display with Default width 2007
xcrun simctl io "iPhone Duo" screenshot --display=<UUID> inner.png
```

## Mac sample inbox

Use a fresh shell and a clean checkout. The debug build replaces `build/courier.app`.
The synthetic sign-in code lasts ten minutes. Generate a new profile for each run.

```sh
unset COURIER_LOCAL_IDENTITY COURIER_REQUIRE_PUSH
export COURIER_BUNDLE_ID=org.example.courier COURIER_AD_HOC=1 COURIER_PUSH_MODE=off
scripts/build-mac-app.sh --debug &&
  scratch=$(python3 scripts/apple-storage.py root) &&
  PROFILE=$(mktemp -d) &&
  swift run --scratch-path "$scratch/mac" courier-bench make-mockup "$PROFILE" &&
  build/courier.app/Contents/MacOS/CourierMac --profile "$PROFILE" --window-size 1280x800
```

## iPhone sample data

After quitting the Mac app, use the same shell. The profile must sit inside the iPhone app's data container.
Use a fresh test installation with the same ID. Get approval before copying to a device.

```sh
APP_ID=$COURIER_BUNDLE_ID
C=$(xcrun simctl get_app_container "iPhone Duo" "$APP_ID" data) && cp -R "$PROFILE" "$C/Library/mock"
xcrun simctl launch "iPhone Duo" "$APP_ID" --profile "$C/Library/mock"
# a real iPhone: "~" in --profile is the app's data container
xcrun devicectl device copy to --device <udid> --domain-type appDataContainer --domain-identifier "$APP_ID" \
  --source "$PROFILE" --destination Library/mock
xcrun devicectl device process launch --device <udid> --terminate-existing "$APP_ID" -- --profile '~/Library/mock'
```

## Debug controls

Debug Mac builds also take `--drive <dir>`: the app runs the lines of `<dir>/cmd` each time it changes (`key j`,
`key cmd+k`, `type text`, `wait 300`, `shot name`, `appearance dark`, `size 1440x900`, `click x y`), saves shots as
`<dir>/<name>.png` without Screen Recording access, and writes `<dir>/done` (`Sources/CourierMac/Drive.swift`). Web
content (message bodies) doesn't draw into shots.

Alerts and the long-press card can be checked on a Simulator with a synthetic payload: `xcrun simctl push "iPhone Duo"
"$COURIER_BUNDLE_ID" alert.json`, where the JSON has `"Simulator Target Bundle"`, an `aps` alert with `category` and
`mutable-content`, and the fields of Courier Server's apns.md "Payload". The service extension doesn't run for a
Simulator push, so the alert shows as written and has no avatar; a long press shows the card from the alert's own fields.

The app uses the configured bundle ID for its storage and Keychain service. Set
`COURIER_DATA_DIR` to keep an unsandboxed debug run's data elsewhere.

## Local server

Use a [Courier Server checkout](https://github.com/alexlmiller/courier-server) with its locked dependencies installed and Node 24 on the path.
This script starts a fresh Miniflare profile on loopback with a local email binding. It leaves
the checkout's settings and existing mail alone. Stop it with Control-C.

```sh
scripts/local-mail-server.sh ../courier-server
```

Seed synthetic mail, then open a debug build against it:

```sh
scripts/build-mac-app.sh --debug
COURIER_IT_TOKEN=courier-dev-token scripts/seed-dev-server.sh 12
open -n build/courier.app --env COURIER_DATA_DIR=$PWD/.build/dev-data \
  --env COURIER_DEV_SESSION_URL=http://127.0.0.1:8799/.well-known/jmap --env COURIER_DEV_TOKEN=courier-dev-token
```

## Shared inbox check

With both checkouts side by side and the [local server prerequisites](#local-server) in place, run
`scripts/check-household.sh ../courier-server`. This checks two members against the
local Worker and verifies its responses and live changes in Swift.

## Live loop test

Receive, read, archive, draft, send, kill and restart, and push against a real server. It imports
synthetic mail and sends to `example.test`, so it runs only when the session URL and the advertised
`apiUrl` are on localhost.

```sh
COURIER_IT_URL=http://127.0.0.1:8799/.well-known/jmap COURIER_IT_TOKEN=courier-dev-token \
  make test FILTER=LiveServerTests
```

`LiveCalendarTests` runs the calendar the same way: create, edit and delete in a named zone, a
series with `UNTIL`, one occurrence and an `EXDATE`, a guest event held and undone, an answer, and
event alerts with snooze. `COURIER_IT_INGEST=1` adds an invitation delivered through `wrangler dev`'s
local email handler (`/cdn-cgi/handler/email`). Start a separate profile with sending off using
`COURIER_IT_CALENDAR=1 scripts/local-mail-server.sh ../courier-server`.

```sh
COURIER_IT_INGEST=1 COURIER_IT_URL=http://127.0.0.1:8799/.well-known/jmap COURIER_IT_TOKEN=courier-dev-token \
  make test FILTER=LiveCalendarTests
```
