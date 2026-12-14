"""Local app packaging shared by SwiftPM builds and Xcode archives. Never uploads."""
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RESOURCES = ROOT / "Resources"
ENV = os.environ
DEFAULT_BASE = "org.example.courier"
BASE = ENV.get("COURIER_BUNDLE_ID", DEFAULT_BASE)
TEAM = ENV.get("COURIER_TEAM_ID", "")
MODE = ENV.get("COURIER_PUSH_MODE", "direct")
REQUIRE = ENV.get("COURIER_REQUIRE_PUSH", "0") == "1"
SUFFIX = {"CourierNotifications": ".notifications", "CourierNotificationContent": ".notification-content"}
GROUP = "com.apple.security.application-groups"
KEYCHAIN = "keychain-access-groups"
SANDBOX = "com.apple.security.app-sandbox"
PUSH_MAC = "com.apple.developer.aps-environment"
PUSH_IOS = "aps-environment"


def require(ok, reason):
    if not ok:
        raise SystemExit(reason)


def setting(name):
    value = ENV.get("COURIER_" + name)
    require(value, "Set COURIER_" + name)
    return value


def validate():
    require(len(BASE) <= 130 and re.fullmatch(r"[a-z][a-z0-9-]*(?:\.[a-z0-9-]+)+", BASE),
            "Use COURIER_BUNDLE_ID=org.example.courier (lowercase, max 130 characters)")
    require(not TEAM or re.fullmatch("[A-Z0-9]{10}", TEAM), "Invalid COURIER_TEAM_ID")
    require(MODE in ("off", "direct", "relay"), "Invalid COURIER_PUSH_MODE")
    require(MODE != "relay" or BASE == "net.alexmiller.courier",
            "The publisher relay accepts only net.alexmiller.courier. Use direct for a custom app ID.")
    require(ENV.get("COURIER_REQUIRE_PUSH", "0") in ("0", "1"), "Invalid COURIER_REQUIRE_PUSH")
    require(not REQUIRE or MODE != "off", "COURIER_REQUIRE_PUSH conflicts with COURIER_PUSH_MODE=off")


def write(path, value):
    path.write_bytes(plistlib.dumps(value))


def info(source, dest, entitlement="", mac=False):
    props = plistlib.loads(source.read_bytes())
    name = props["CFBundleExecutable"]
    identifier = BASE + SUFFIX.get(name, "")
    props.update(CFBundleIdentifier=identifier, CourierBaseID=BASE,
                 CourierPushMode=MODE if entitlement else "off")
    if name not in SUFFIX:
        props["CFBundleURLTypes"] = [dict(CFBundleURLName=BASE + ".oauth", CFBundleURLSchemes=[BASE])]
        if entitlement and MODE != "off":
            require(entitlement in ("development", "production"), "Unexpected push entitlement")
            props["CourierPushEntitlement"] = entitlement
        else:
            props.pop("CourierPushEntitlement", None)
    if mac and name in SUFFIX:
        props.pop("MinimumOSVersion", None)
        props.pop("UIDeviceFamily", None)
        props["LSMinimumSystemVersion"] = "26.0"
        props["NSExtension"].pop("NSExtensionAttributes", None)
    for key, env in [("CFBundleVersion", "COURIER_BUILD_NUMBER"), ("CFBundleShortVersionString", "COURIER_VERSION")]:
        if env in ENV:
            require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", ENV[env]), "Invalid " + env)
            props[key] = ENV[env]
    write(dest, props)
    return props


def verify(app, release=False):
    """Inspect the final signed products, including extensions, before install or export."""
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    mac = (app / "Contents").is_dir()
    root = app / "Contents" if mac else app
    strict = REQUIRE or release
    required = ["CourierNotifications"] + ([] if mac else ["CourierNotificationContent"])
    bundles = [app] + [root / "PlugIns" / (name + ".appex") for name in required]
    require((root / ("Resources" if mac else "") / "PrivacyInfo.xcprivacy").is_file(), "Missing app privacy manifest")
    versions = set()
    push = False
    app_team = TEAM
    for index, bundle in enumerate(bundles):
        if not bundle.exists() and not strict and index > 0 and (not push or index > 1):
            continue
        require(bundle.is_dir(), f"Missing required bundle {bundle.name}")
        folder = bundle / "Contents" if mac else bundle
        props = plistlib.loads((folder / "Info.plist").read_bytes())
        name = props["CFBundleExecutable"]
        expected = required[index-1] if index else ("CourierMac" if mac else "CourieriOS")
        identifier = BASE + SUFFIX.get(expected, "")
        require(name == expected and props["CFBundleIdentifier"] == identifier and props["CourierBaseID"] == BASE,
                f"Inconsistent identifier for {name}")
        versions.add((props["CFBundleVersion"], props["CFBundleShortVersionString"]))
        if index == 0:
            require(props["CFBundleURLTypes"][0]["CFBundleURLSchemes"] == [BASE], "Wrong enrollment scheme")
            push = bool(props.get("CourierPushEntitlement"))
        if not strict and not push:
            continue
        data = subprocess.check_output(["codesign", "-d", "--entitlements", ":-", str(bundle)], stderr=subprocess.DEVNULL)
        grants = plistlib.loads(data) if data else {}
        team = grants.get("com.apple.developer.team-identifier")
        require(team and (not app_team or team == app_team), f"Wrong team on {name}")
        app_team = team
        require(grants.get("com.apple.application-identifier" if mac else "application-identifier") == f"{team}.{identifier}",
                f"Wrong signed app ID for {name}")
        if index == 0:
            aps = grants.get(PUSH_MAC if mac else PUSH_IOS)
            require(aps in ("development", "production") and props.get("CourierPushEntitlement") == aps and props["CourierPushMode"] == MODE,
                    "Expected push is missing from the signed app")
            if release:
                require(aps == "production", "Release requires production APNs")
                require(grants.get("com.apple.developer.usernotifications.time-sensitive"), "Missing Time Sensitive capability")
        if release and not mac and name != "CourierNotificationContent":
            require(grants.get("com.apple.developer.usernotifications.communication"), "Missing Communication Notifications")
        require(f"group.{BASE}" in grants.get(GROUP, []) and grants.get(KEYCHAIN, [])[:1] == [f"{team}.{BASE}"],
                f"Missing shared App Group or Keychain group in {name}")
        if release:
            require(not grants.get("get-task-allow") and not grants.get("com.apple.security.get-task-allow"),
                    f"{name} allows debugging")
            if mac:
                require(grants.get(SANDBOX) and grants.get("com.apple.security.network.client"),
                        f"{name} needs sandbox and outbound network access")
    require(len(versions) == 1, "App and extensions have different versions")


if __name__ == "__main__":
    validate()
    command, *args = sys.argv[1:]
    if command == "info":
        info(Path(args[0]), Path(args[0]), args[1] if len(args) > 1 else "")
    elif command == "verify":
        verify(Path(args[0]), "--release" in args)
    elif command == "validate":
        print(BASE)
    else:
        raise SystemExit("Use validate, info or verify")
