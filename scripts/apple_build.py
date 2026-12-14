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
MAIL_CLIENT = "com.apple.developer.mail-client"
REQUIRE_MAIL = ENV.get("COURIER_REQUIRE_DEFAULT_MAIL", "0") == "1"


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
    require(ENV.get("COURIER_REQUIRE_DEFAULT_MAIL", "0") in ("0", "1"), "Invalid COURIER_REQUIRE_DEFAULT_MAIL")
    require(not REQUIRE or MODE != "off", "COURIER_REQUIRE_PUSH conflicts with COURIER_PUSH_MODE=off")


def write(path, value):
    path.write_bytes(plistlib.dumps(value))


def allows_default_mail(grants):
    team, _, identifier = grants.get("application-identifier", "").partition(".")
    return bool(team and (not TEAM or TEAM == team) and identifier == BASE and grants.get(MAIL_CLIENT) is True)


def info(source, dest, entitlement="", mac=False, *, default_mail=False):
    props = plistlib.loads(source.read_bytes())
    name = props["CFBundleExecutable"]
    identifier = BASE + SUFFIX.get(name, "")
    source_id = props["CFBundleIdentifier"]
    props.update(CFBundleIdentifier=identifier, CourierBaseID=BASE,
                 CourierPushMode=MODE if entitlement else "off")
    if name not in SUFFIX:
        # Rebase the private callback without replacing the system mail and calendar handlers.
        for route in props["CFBundleURLTypes"]:
            key = route["CFBundleURLName"]
            if key.startswith(source_id + "."):
                route["CFBundleURLName"] = BASE + key[len(source_id):]
            if key == source_id + ".oauth":
                route["CFBundleURLSchemes"] = [BASE]
        if name == "CourieriOS":
            require(default_mail or not REQUIRE_MAIL, "Default mail requires a device app profile granting " + MAIL_CLIENT)
            props["CourierDefaultMailEnabled"] = default_mail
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


def ios_device_info(plist, entitlements, profile_grants):
    grants = plistlib.loads(entitlements.read_bytes())
    enabled = (allows_default_mail(profile_grants)
               and grants.get("application-identifier") == profile_grants["application-identifier"])
    if enabled:
        grants[MAIL_CLIENT] = True
    else:
        grants.pop(MAIL_CLIENT, None)
    write(entitlements, grants)
    info(plist, plist, grants.get(PUSH_IOS, ""), default_mail=enabled)


def signed_entitlements(bundle):
    data = subprocess.check_output(["codesign", "-d", "--entitlements", ":-", str(bundle)], stderr=subprocess.DEVNULL)
    return plistlib.loads(data) if data else {}


def verify_default_mail(props, grants):
    enabled = grants.get(MAIL_CLIENT) is True
    require(props.get("CourierDefaultMailEnabled") is enabled and (enabled or not REQUIRE_MAIL),
            "Default mail setting does not match the signed iOS app")


def verify(app, release=False):
    """Inspect the final signed products, including extensions, before install or export."""
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    mac = (app / "Contents").is_dir()
    root = app / "Contents" if mac else app
    device = not mac and (root / "embedded.mobileprovision").is_file()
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
            routes = {r["CFBundleURLName"]: r["CFBundleURLSchemes"] for r in props["CFBundleURLTypes"]}
            require(routes.get(BASE + ".oauth") == [BASE], "Wrong enrollment scheme")
            require("mailto" in routes.get(BASE + ".mail", []), "Missing mail handler")
            require({"webcal", "webcals"}.issubset(routes.get(BASE + ".calendar", []))
                    and any("com.apple.ical.ics" in t.get("LSItemContentTypes", []) for t in props.get("CFBundleDocumentTypes", [])),
                    "Missing calendar handlers")
            push = bool(props.get("CourierPushEntitlement"))
        grants = signed_entitlements(bundle) if strict or push or device else {}
        if not mac and index == 0:
            verify_default_mail(props, grants)
        else:
            require(MAIL_CLIENT not in grants, f"Unexpected default mail entitlement on {name}")
        if not strict and not push:
            continue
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
    elif command == "ios-device-info":
        ios_device_info(Path(args[0]), Path(args[1]), plistlib.loads(sys.stdin.buffer.read()))
    elif command == "verify":
        verify(Path(args[0]), "--release" in args)
    elif command == "validate":
        print(BASE)
    else:
        raise SystemExit("Use validate, info, ios-device-info or verify")
