"""Validate both native distribution projects with synthetic settings, no SDK or signing."""
import os
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

# Build settings are captured at import. Keep this self-build separate from the Cloud publisher.
SETTINGS = dict(COURIER_BUNDLE_ID="org.example.mail", COURIER_TEAM_ID="EXAMPLE123",
                COURIER_VERSION="2.1", COURIER_BUILD_NUMBER="17", COURIER_PUSH_MODE="direct",
                COURIER_MAC_PROFILE="mac", COURIER_IOS_PROFILE="phone",
                COURIER_SERVICE_PROFILE="service", COURIER_CONTENT_PROFILE="content")
with patch.object(os, "environ", SETTINGS), patch.dict(sys.modules):
    sys.modules.pop("apple_build", None)
    sys.modules.pop("archive", None)
    import apple_build as apple
    from archive import project


def read(path):
    return plistlib.loads(path.read_bytes())


class Build(unittest.TestCase):
    def test_ad_hoc(self):
        with tempfile.TemporaryDirectory() as directory:
            props = apple.info(apple.RESOURCES / "Info.plist", Path(directory) / "Info.plist")
            self.assertEqual(props["CourierPushMode"], "off")
            self.assertNotIn("CourierPushEntitlement", props)

    def test_publisher_topic(self):
        with patch.object(apple, "MODE", "relay"):
            with self.assertRaisesRegex(SystemExit, "custom app ID"):
                apple.validate()
            with patch.object(apple, "BASE", "net.alexmiller.courier"):
                apple.validate()

    def test_native(self):
        apple.validate()
        for mac in [True, False]:
            with self.subTest(mac=mac), tempfile.TemporaryDirectory() as directory:
                folder = Path(directory)
                wrapper, app, export = project(folder, mac, True)
                self.assertEqual(read(export)["destination"], "export")
                profiles = read(export)["provisioningProfiles"]
                self.assertEqual(len(profiles), 2 if mac else 3)
                self.assertEqual(profiles[apple.BASE], "mac" if mac else "phone")
                objects = read(wrapper / "project.pbxproj")["objects"]
                targets = [obj for obj in objects.values() if obj["isa"] == "PBXNativeTarget"]
                self.assertEqual(len(targets), len(profiles))
                bundle = folder / (app + ".app")
                grants = {}
                for target in targets:
                    name = target["productName"]
                    product = bundle if name == app else bundle / ("Contents" if mac else "") / "PlugIns" / (name + ".appex")
                    props = read(folder / (name + ".plist"))
                    root = product / ("Contents" if mac else "")
                    root.mkdir(parents=True, exist_ok=True)
                    apple.write(root / "Info.plist", props)
                    self.assertEqual(props["CourierBaseID"], apple.BASE)
                    self.assertEqual(props["CFBundleVersion"], "17")
                    self.assertEqual(props["CFBundleShortVersionString"], "2.1")
                    self.assertIn(props["CFBundleIdentifier"], profiles)
                    if name == app:
                        self.assertEqual(props["CFBundleURLTypes"][0]["CFBundleURLSchemes"], [apple.BASE])
                        resources = root / ("Resources" if mac else "")
                        resources.mkdir(exist_ok=True)
                        (resources / "PrivacyInfo.xcprivacy").write_bytes((apple.RESOURCES / "PrivacyInfo.xcprivacy").read_bytes())
                    ent = read(folder / (name + ".entitlements"))
                    ent["com.apple.developer.team-identifier"] = apple.TEAM
                    ent["com.apple.application-identifier" if mac else "application-identifier"] = apple.TEAM + "." + props["CFBundleIdentifier"]
                    grants[str(product)] = ent
                with patch.object(apple.subprocess, "run"), patch.object(apple.subprocess, "check_output",
                         side_effect=lambda cmd, **kw: plistlib.dumps(grants[cmd[-1]])):
                    apple.verify(bundle, release=True)
                    apple.verify(bundle)
                    service = bundle / ("Contents" if mac else "") / "PlugIns/CourierNotifications.appex"
                    hidden = service.rename(service.with_suffix(".excluded"))
                    with self.assertRaisesRegex(SystemExit, "Missing required bundle"):
                        apple.verify(bundle)
                    hidden.rename(service)
                    shared = grants[str(service)].pop(apple.GROUP)
                    with self.assertRaisesRegex(SystemExit, "shared App Group"):
                        apple.verify(bundle)
                    grants[str(service)][apple.GROUP] = shared
                    grants[str(bundle)][apple.KEYCHAIN].insert(0, "wrong.default")
                    with self.assertRaisesRegex(SystemExit, "Keychain"):
                        apple.verify(bundle, release=True)
                    grants[str(bundle)][apple.KEYCHAIN].pop(0)
                    grants[str(bundle)][apple.PUSH_MAC if mac else apple.PUSH_IOS] = "development"
                    with self.assertRaisesRegex(SystemExit, "push"):
                        apple.verify(bundle, release=True)


if __name__ == "__main__":
    unittest.main()
