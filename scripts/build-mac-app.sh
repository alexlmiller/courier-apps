#!/bin/zsh
# Builds build/courier.app from the CourierMac product.
#   scripts/build-mac-app.sh            release build
#   scripts/build-mac-app.sh --debug    debug build
#   scripts/build-mac-app.sh --bench    optimized build with the debug-only test modes (--profile, --bench),
#                                       as build/courier-bench.app
#   scripts/build-mac-app.sh --archive  local signed Mac App Store archive and export
set -euo pipefail
cd "${0:A:h}/.."
BUNDLE=$(python3 scripts/apple_build.py validate)
CONFIG=release
FLAGS=()
APP="$PWD/build/courier.app"
BENCH_SCRATCH=".build/bench"
if [[ -n "${DEV_BUILD_ROOT:-}" && -d "${DEV_BUILD_ROOT}" ]]; then
  BENCH_SCRATCH="${DEV_BUILD_ROOT}/courier-apps/bench"
fi
case "${1:-}" in
  --archive) exec python3 -B scripts/archive.py mac ;;
  --debug) CONFIG=debug ;;
  --bench) FLAGS=(-Xswiftc -DDEBUG --scratch-path "$BENCH_SCRATCH"); APP="$PWD/build/courier-bench.app" ;;
  "") ;;
  *) echo "Expected --archive, --debug or --bench" >&2; exit 1 ;;
esac
if [[ ${COURIER_PUSH_MODE:-direct} == relay ]]; then
  echo "Relay delivery needs a production --archive build. Use direct or off for development." >&2
  exit 1
fi
if [[ ${COURIER_REQUIRE_PUSH:-0} == 1 ]]; then
  [[ $# == 0 ]] || { echo "Use the default Mac configuration for a signed development build with the service extension." >&2; exit 1; }
  export COURIER_REQUIRE_PUSH=1
  exec python3 -B scripts/archive.py mac --development
fi
swift build -c "$CONFIG" "${FLAGS[@]}" --product CourierMac
BIN="$(swift build -c "$CONFIG" "${FLAGS[@]}" --show-bin-path)/CourierMac"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS"
tmutil addexclusion .build build 2>/dev/null || true
cp Resources/Info.plist "$APP/Contents/"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git rev-list --count HEAD 2>/dev/null || echo 1)" "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/CourierMac"
# The app icon (an Icon Composer document) compiles to Assets.car and AppIcon.icns, plus the Info.plist keys naming it.
# actool exits 0 even when it builds nothing, so the check is that Assets.car exists. Its paths are absolute because
# actool's daemon can resolve relative paths against another checkout's folder.
mkdir -p "$APP/Contents/Resources"
xcrun actool "$PWD/Resources/AppIcon.icon" --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 26.0 \
  --app-icon AppIcon --output-partial-info-plist "$PWD/.build/AppIcon-mac.plist" --errors --warnings \
  --output-format human-readable-text | grep -iE 'error|warning' >&2 || true
[[ -f "$APP/Contents/Resources/Assets.car" ]] || { echo "actool built no icon from Resources/AppIcon.icon" >&2; exit 1; }
# The alert sounds the server names (mail.caf, calendar.caf).
cp Resources/Sounds/*.caf Resources/PrivacyInfo.xcprivacy THIRD_PARTY.md "$APP/Contents/Resources/"
/usr/libexec/PlistBuddy -c "Merge .build/AppIcon-mac.plist" "$APP/Contents/Info.plist"
# A development profile for the app that lists this Mac and whose certificate is in the Keychain, the latest to expire.
PROFILE="" IDENTITY="" TEAM="" BEST="" PROFILE_ENT=""
if [[ ${COURIER_AD_HOC:-0} != 1 ]]; then
  MAC_UDID=$(system_profiler SPHardwareDataType | awk '/Provisioning UDID/{print $3}')
  IDENTITIES=$(security find-identity -v -p codesigning)
  NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  for f in ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/*.provisionprofile(N); do
    p=$(security cms -D -i "$f" 2>/dev/null) || continue
    appid=$(plutil -extract Entitlements.com\\.apple\\.application-identifier raw -o - - <<<"$p" 2>/dev/null) || continue
    [[ -z ${COURIER_TEAM_ID:-} || ${appid%%.*} == "$COURIER_TEAM_ID" ]] || continue
    [[ "$appid" == "${appid%%.*}.$BUNDLE" ]] || continue
    plutil -extract ProvisionedDevices xml1 -o - - <<<"$p" 2>/dev/null | grep -q "<string>$MAC_UDID</string>" || continue
    exp=$(plutil -extract ExpirationDate raw -o - - <<<"$p" 2>/dev/null) || continue
    [[ "$exp" > "$NOW" && "$exp" > "$BEST" ]] || continue
    i=0
    while der=$(plutil -extract "DeveloperCertificates.$i" raw -o - - <<<"$p" 2>/dev/null); do
      sha=$(base64 -D <<<"$der" | shasum -a 1 | cut -c1-40 | tr a-f A-F)
      if [[ "$IDENTITIES" == *"$sha"* ]]; then
        PROFILE=$f IDENTITY=$sha TEAM=${appid%%.*} BEST=$exp
        PROFILE_ENT=$(plutil -extract Entitlements xml1 -o - - <<<"$p")
        break
      fi
      (( i += 1 ))
    done
  done
fi
# The SwiftPM-only Mac app has no notification service to decrypt remote alerts.
python3 scripts/apple_build.py info "$APP/Contents/Info.plist"
if [[ -n "$PROFILE" ]]; then
  cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
  ENT=.build/courier-mac.entitlements
  # A debug build can be attached to (lldb), as Xcode's development signing allows.
  EXTRA=""
  [[ $CONFIG == debug ]] && EXTRA+="<key>com.apple.security.get-task-allow</key><true/>"
  if plutil -extract 'com\.apple\.developer\.usernotifications\.communication' raw -o - - <<<"$PROFILE_ENT" 2>/dev/null | grep -q true; then
    EXTRA+="<key>com.apple.developer.usernotifications.communication</key><true/>"
  fi
  print -r -- '<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' > "$ENT"
  print -r -- "<plist version=\"1.0\"><dict><key>com.apple.application-identifier</key><string>$TEAM.$BUNDLE</string><key>com.apple.developer.team-identifier</key><string>$TEAM</string>$EXTRA</dict></plist>" >> "$ENT"
  codesign --force --options runtime --sign "$IDENTITY" --entitlements "$ENT" "$APP"
  echo "Built $APP (${CONFIG}, signed for team $TEAM with ${PROFILE:t})"
else
  IDENTITY=${COURIER_LOCAL_IDENTITY:--}
  codesign --force --options runtime --sign "$IDENTITY" "$APP"
  echo "Built $APP ($CONFIG, local signature)"
fi
python3 scripts/apple_build.py verify "$APP"
