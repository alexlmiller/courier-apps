#!/bin/zsh
# Builds the CourieriOS product into an app bundle.
#   scripts/build-ios-app.sh                  debug build for the iOS Simulator: build/courier-ios.app
#   scripts/build-ios-app.sh --release        release build for the iOS Simulator
#   scripts/build-ios-app.sh --run [device]   simulator debug build, then install and launch it on a simulator
#                                             (prefers a booted iPhone). COURIER_DEV_SESSION_URL and
#                                             COURIER_DEV_TOKEN, when set, are passed to the app.
#   scripts/build-ios-app.sh --device <name|udid>
#                                             debug build for a paired iPhone, over the cable or Wi-Fi
#                                             (build/courier-ios-device.app),
#                                             signed with a development profile that lists it, then installed
#                                             and launched there
# Builds include the notification extensions when signing permits: the service extension (CourierNotifications.appex) and the
# long-press card (CourierNotificationContent.appex). A device build gets push, the app group and the shared Keychain
# group only from explicit profiles for the app and the extensions that grant them, and alert avatars (communication
# notifications) only where the profiles grant that capability; with the team wildcard profile it builds without them.
set -euo pipefail
cd "${0:A:h}/.."
BUNDLE=$(python3 scripts/apple_build.py validate)
EXT_BUNDLE=$BUNDLE.notifications
CARD_BUNDLE=$BUNDLE.notification-content
GROUP=group.$BUNDLE
PUSH_MODE=${COURIER_PUSH_MODE:-direct}
CONFIG=Debug
RUN=""
DEVICE=""
PHONE=""
case "${1:-}" in
  --archive) exec python3 -B scripts/archive.py ios ;;
  --release) CONFIG=Release ;;
  --run) RUN=1; DEVICE="${2:-$DEVICE}" ;;
  --device) PHONE="${2:?--device needs a device name or UDID from: xcrun devicectl list devices}" ;;
  "") ;;
  *) echo "Expected --archive, --release, --run or --device" >&2; exit 1 ;;
esac
if [[ -n "$RUN" && -z "$DEVICE" ]]; then
  DEVICE=$(xcrun simctl list devices available --json | python3 -c '
import json, sys
phones = [d for runtime, devices in json.load(sys.stdin)["devices"].items()
          if ".iOS-" in runtime for d in devices if ".iPhone-" in d.get("deviceTypeIdentifier", "")]
if not phones:
    sys.exit("Create an iPhone simulator in Xcode or pass --run <name|UDID>.")
print(next((d for d in phones if d["state"] == "Booted"), phones[0])["udid"])
')
  echo "Using iPhone simulator $DEVICE"
fi
if [[ $PUSH_MODE == relay ]]; then
  echo "Relay delivery needs a production --archive build. Use direct or off for development." >&2
  exit 1
fi
if [[ -z "$PHONE" && ${COURIER_REQUIRE_PUSH:-0} == 1 ]]; then
  echo "The Simulator has no push entitlement. Unset COURIER_REQUIRE_PUSH or build for a device." >&2
  exit 1
fi

# A development profile for the bundle id $2 (default $BUNDLE) that lists the device, is not expired, and has a
# signing identity in this Keychain: an explicit one if any, else the team wildcard; on team $3 when given. Sets
# PROFILE, TEAM, IDENTITY (a certificate SHA-1), PROFILE_ENT (the profile's entitlements as XML) and WILDCARD.
find_profile() {
  local udid=$1 bundle=${2:-$BUNDLE} want_team=${3:-${COURIER_TEAM_ID:-}} now f p appid team exp i der sha best_exp="" best_rank=0 rank
  local identities=$(security find-identity -v -p codesigning)
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  for f in ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/*.mobileprovision(N) \
           ~/Library/MobileDevice/Provisioning\ Profiles/*.mobileprovision(N); do
    p=$(security cms -D -i "$f" 2>/dev/null) || continue
    appid=$(plutil -extract Entitlements.application-identifier raw -o - - <<<"$p" 2>/dev/null) || continue
    team=${appid%%.*}
    [[ -z "$want_team" || "$team" == "$want_team" ]] || continue
    if [[ "$appid" == "$team.$bundle" ]]; then rank=2; elif [[ "$appid" == "$team.*" ]]; then rank=1; else continue; fi
    [[ $(plutil -extract Entitlements.get-task-allow raw -o - - <<<"$p" 2>/dev/null) == true ]] || continue
    plutil -extract ProvisionedDevices xml1 -o - - <<<"$p" 2>/dev/null | grep -q "<string>$udid</string>" || continue
    exp=$(plutil -extract ExpirationDate raw -o - - <<<"$p" 2>/dev/null) || continue
    [[ "$exp" > "$now" ]] || continue
    (( rank > best_rank )) || [[ $rank == $best_rank && "$exp" > "$best_exp" ]] || continue
    i=0
    while der=$(plutil -extract "DeveloperCertificates.$i" raw -o - - <<<"$p" 2>/dev/null); do
      sha=$(base64 -D <<<"$der" | shasum -a 1 | cut -c1-40 | tr a-f A-F)
      if [[ "$identities" == *"$sha"* ]]; then
        PROFILE=$f TEAM=$team IDENTITY=$sha best_exp=$exp best_rank=$rank
        PROFILE_ENT=$(plutil -extract Entitlements xml1 -o - - <<<"$p")
        WILDCARD=$(( rank == 1 ))
        break
      fi
      (( i += 1 ))
    done
  done
  [[ -n "$best_exp" ]]
}

# Whether the profile entitlements $1 grant the app group and the app's own Keychain group on team $TEAM.
grants_sharing() {
  plutil -extract 'com\.apple\.security\.application-groups' xml1 -o - - <<<"$1" 2>/dev/null | grep -q "<string>$GROUP</string>" || return 1
  plutil -extract keychain-access-groups xml1 -o - - <<<"$1" 2>/dev/null | grep -qE "<string>$TEAM\.(\*|${BUNDLE//./\\.})</string>"
}

# Entitlements for the bundle id $1 on team $TEAM: what every development build has, plus push (the app only) when
# the profile in PROFILE_ENT grants it, and the app group and the shared Keychain group when SHARING is 1 (both
# profiles grant them).
entitlements() {
  local id=$1 aps="" extra=""
  aps=$(plutil -extract aps-environment raw -o - - <<<"$PROFILE_ENT" 2>/dev/null) || aps=""
  [[ $id == $BUNDLE && -n $aps && $PUSH_MODE != off && ${SHARING:-0} == 1 ]] && extra="<key>aps-environment</key><string>$aps</string>"
  # Alert avatars (Communication Notifications) and sign-in alerts that break through Focus (Time Sensitive), where
  # the profile grants them.
  if plutil -extract 'com\.apple\.developer\.usernotifications\.communication' raw -o - - <<<"$PROFILE_ENT" 2>/dev/null | grep -q true; then
    extra+="<key>com.apple.developer.usernotifications.communication</key><true/>"
  fi
  if [[ $id == $BUNDLE ]] && plutil -extract 'com\.apple\.developer\.usernotifications\.time-sensitive' raw -o - - <<<"$PROFILE_ENT" 2>/dev/null | grep -q true; then
    extra+="<key>com.apple.developer.usernotifications.time-sensitive</key><true/>"
  fi
  if [[ ${SHARING:-0} == 1 ]]; then
    extra+="<key>com.apple.security.application-groups</key><array><string>$GROUP</string></array>"
    # The extension reads the app's Keychain items, which stay in the app's own default group.
    extra+="<key>keychain-access-groups</key><array><string>$TEAM.$BUNDLE</string></array>"
  fi
  print -r -- '<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
  print -r -- "<plist version=\"1.0\"><dict><key>application-identifier</key><string>$TEAM.$id</string><key>com.apple.developer.team-identifier</key><string>$TEAM</string><key>get-task-allow</key><true/>$extra</dict></plist>"
}

if [[ -n "${DEV_BUILD_ROOT:-}" && -d "${DEV_BUILD_ROOT}" ]]; then
  DD_BASE="${DEV_BUILD_ROOT}/courier-apps"
else
  DD_BASE="$PWD/.build"
fi
mkdir -p "$DD_BASE"
[[ "$DD_BASE" == "$PWD/.build" ]] && tmutil addexclusion "$DD_BASE" 2>/dev/null || true

if [[ -n "$PHONE" ]]; then
  SDK=iphoneos DEST='generic/platform=iOS' DD="$DD_BASE/ios-device-dd" APP=build/courier-ios-device.app PLATFORM=2
  UDID=$(xcrun devicectl device info details --device "$PHONE" -q -j - 2>/dev/null | plutil -extract result.hardwareProperties.udid raw -o - -)
  if ! find_profile "$UDID"; then
    echo "No development profile for $BUNDLE lists $UDID. Register the device with the team once: build any app" >&2
    echo "for it from Xcode with automatic signing (or xcodebuild -allowProvisioningUpdates" >&2
    echo "-allowProvisioningDeviceRegistration), which also refreshes the team profile." >&2
    exit 1
  fi
  (( WILDCARD )) && echo "Only the team wildcard profile lists $UDID: building without push, the app group and the shared Keychain group." >&2
else
  SDK=iphonesimulator DEST='generic/platform=iOS Simulator' DD="$DD_BASE/ios-dd" APP=build/courier-ios.app PLATFORM=7
fi

xcodebuild -scheme CourieriOS -configuration "$CONFIG" -destination "$DEST" -derivedDataPath "$DD" build -quiet
xcodebuild -scheme CourierNotifications -configuration "$CONFIG" -destination "$DEST" -derivedDataPath "$DD" build -quiet
xcodebuild -scheme CourierNotificationContent -configuration "$CONFIG" -destination "$DEST" -derivedDataPath "$DD" build -quiet
PRODUCTS="$DD/Build/Products/$CONFIG-$SDK"
rm -rf "$APP" && mkdir -p "$APP"
tmutil addexclusion build 2>/dev/null || true
cp Resources/Info-iOS.plist "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git rev-list --count HEAD 2>/dev/null || echo 1)" "$APP/Info.plist"
cp "$PRODUCTS/CourieriOS" "$APP/CourieriOS"
# SwiftPM links the executable with its SDK version set to the deployment target (26.0). iOS reads that as
# "built with the iOS 26 SDK" and runs the app letterboxed on the iPhone Duo's inner screen. Record the SDK
# it was really built with. Its warning that the signature is now invalid is expected (codesign runs below);
# anything else it says is shown.
vtool -set-build-version "$PLATFORM" 26.0 "$(xcrun --sdk "$SDK" --show-sdk-version)" -replace -output "$APP/CourieriOS" "$APP/CourieriOS" \
  2> >(grep -v 'code signature will be invalid' >&2)
for b in "$PRODUCTS"/*.bundle(N); do cp -R "$b" "$APP/"; done
# The notification extension, built as a plain executable and wrapped here (SwiftPM has no app extension product).
EXT="$APP/PlugIns/CourierNotifications.appex"
mkdir -p "$EXT"
cp Resources/Info-Notifications.plist "$EXT/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git rev-list --count HEAD 2>/dev/null || echo 1)" "$EXT/Info.plist"
vtool -set-build-version "$PLATFORM" 26.0 "$(xcrun --sdk "$SDK" --show-sdk-version)" -replace -output "$EXT/CourierNotifications" \
  "$PRODUCTS/CourierNotifications" 2> >(grep -v 'code signature will be invalid' >&2)
# The long-press card, wrapped the same way.
CARD="$APP/PlugIns/CourierNotificationContent.appex"
mkdir -p "$CARD"
cp Resources/Info-NotificationContent.plist "$CARD/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git rev-list --count HEAD 2>/dev/null || echo 1)" "$CARD/Info.plist"
vtool -set-build-version "$PLATFORM" 26.0 "$(xcrun --sdk "$SDK" --show-sdk-version)" -replace -output "$CARD/CourierNotificationContent" \
  "$PRODUCTS/CourierNotificationContent" 2> >(grep -v 'code signature will be invalid' >&2)
# The alert sounds the server names (mail.caf, calendar.caf) sit at the bundle's top level.
cp Resources/Sounds/*.caf Resources/PrivacyInfo.xcprivacy THIRD_PARTY.md "$APP/"
python3 scripts/apple_build.py info "$EXT/Info.plist"
python3 scripts/apple_build.py info "$CARD/Info.plist"
# The app icon (an Icon Composer document) compiles to Assets.car, plus the Info.plist keys naming it.
# actool exits 0 even when it builds nothing, so the check is that Assets.car exists. Its paths are absolute: actool
# hands them to a shared daemon, which resolves a relative one against whichever checkout started it.
xcrun actool "$PWD/Resources/AppIcon.icon" --compile "$PWD/$APP" --platform "$SDK" --target-device iphone --minimum-deployment-target 26.0 \
  --app-icon AppIcon --output-partial-info-plist "$DD/AppIcon.plist" --errors --warnings \
  --output-format human-readable-text | grep -iE 'error|warning' >&2 || true
[[ -f "$APP/Assets.car" ]] || { echo "actool built no icon from Resources/AppIcon.icon" >&2; exit 1; }
/usr/libexec/PlistBuddy -c "Merge $DD/AppIcon.plist" "$APP/Info.plist"

if [[ -n "$PHONE" ]]; then
  find_profile "$UDID"
  APP_PROFILE=$PROFILE APP_IDENTITY=$IDENTITY APP_ENT=$PROFILE_ENT
  # Each extension signs on the app's team with its own profile. The shared groups go to an extension only when its
  # profile and the app's both grant them, and to the app when the notification extension gets them.
  SHARED=0
  if find_profile "$UDID" "$EXT_BUNDLE" "$TEAM"; then
    SHARING=0
    grants_sharing "$APP_ENT" && grants_sharing "$PROFILE_ENT" && SHARING=1 SHARED=1
    cp "$PROFILE" "$EXT/embedded.mobileprovision"
    entitlements "$EXT_BUNDLE" > "$DD/notifications.entitlements"
    codesign --force --sign "$IDENTITY" --entitlements "$DD/notifications.entitlements" --generate-entitlement-der "$EXT"
  else
    echo "No profile for $EXT_BUNDLE on team $TEAM lists $UDID: building without the notification extension." >&2
    rm -rf "$EXT"
  fi
  # The card reads the app group and the Keychain to fetch a message. It goes in only beside a service extension
  # with them: that extension checks each alert's account (alerts on, one account) and names the card's category,
  # so the card never shows an alert no account claims.
  if (( SHARED )) && find_profile "$UDID" "$CARD_BUNDLE" "$TEAM" && grants_sharing "$PROFILE_ENT"; then
    SHARING=1
    cp "$PROFILE" "$CARD/embedded.mobileprovision"
    entitlements "$CARD_BUNDLE" > "$DD/card.entitlements"
    codesign --force --sign "$IDENTITY" --entitlements "$DD/card.entitlements" --generate-entitlement-der "$CARD"
  else
    echo "No matching profiles with shared groups for both extensions. Building without the long-press card." >&2
    rm -rf "$CARD"
  fi
  [[ -d "$APP/PlugIns" ]] && [[ -z "$(ls "$APP/PlugIns")" ]] && rm -rf "$APP/PlugIns"
  if (( ! SHARED )); then
    echo "Service extension or shared groups unavailable. This build disables remote notifications." >&2
  fi
  SHARING=$SHARED
  PROFILE=$APP_PROFILE IDENTITY=$APP_IDENTITY PROFILE_ENT=$APP_ENT
  cp "$PROFILE" "$APP/embedded.mobileprovision"
  ENT="$DD/courier.entitlements"
  entitlements "$BUNDLE" > "$ENT"
  python3 scripts/apple_build.py ios-device-info "$APP/Info.plist" "$ENT" <<<"$APP_ENT"
  codesign --force --sign "$IDENTITY" --entitlements "$ENT" --generate-entitlement-der "$APP"
  python3 scripts/apple_build.py verify "$APP"
  echo "Built $APP ($CONFIG, team $TEAM)"
  # The device's tunnel sometimes drops right after it connects ("disconnected immediately after connecting"):
  # try the install three times.
  for try in 1 2 3; do
    xcrun devicectl device install app --device "$PHONE" "$APP" -q && break
    (( try < 3 )) || exit 1
    sleep 5
  done
  xcrun devicectl device process launch --device "$PHONE" --terminate-existing "$BUNDLE"
  exit
fi

# No entitlements: the Simulator's Keychain works without them, and an ad-hoc signature that claims
# keychain-access-groups stops the app from launching (Xcode 27.2, iOS 27.0 Simulator).
python3 scripts/apple_build.py info "$APP/Info.plist"
codesign --force --sign - "$EXT"
codesign --force --sign - "$CARD"
codesign --force --sign - "$APP"
python3 scripts/apple_build.py verify "$APP"
echo "Built $APP ($CONFIG)"

if [[ -n "$RUN" ]]; then
  xcrun simctl boot "$DEVICE" 2>/dev/null || true
  xcrun simctl install "$DEVICE" "$APP"
  # Only variables that are set reach the app: an empty one would read as a session URL of "".
  [[ -n "${COURIER_DEV_SESSION_URL:-}" ]] && export SIMCTL_CHILD_COURIER_DEV_SESSION_URL="$COURIER_DEV_SESSION_URL"
  [[ -n "${COURIER_DEV_TOKEN:-}" ]] && export SIMCTL_CHILD_COURIER_DEV_TOKEN="$COURIER_DEV_TOKEN"
  xcrun simctl launch --terminate-running-process "$DEVICE" "$BUNDLE"
fi
