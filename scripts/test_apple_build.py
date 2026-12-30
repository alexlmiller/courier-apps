"""Validate both native distribution projects with synthetic settings, no SDK or signing."""
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from datetime import datetime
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
    import archive


def read(path):
    return plistlib.loads(path.read_bytes())


class Build(unittest.TestCase):
    def test_make_keeps_worktree_scratch_with_custom_test_command(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            (root / "scripts").mkdir()
            (root / ".git").write_text("gitdir: elsewhere")
            for path in ("Makefile", "scripts/apple-storage.py"):
                shutil.copyfile(apple.ROOT / path, root / path)
            storage = root / "build volume"
            env = dict(PATH=os.environ.get("PATH", os.defpath), DEV_BUILD_ROOT=str(storage))
            args = ["make", "-s", "test", "SWIFT_TEST=printf '%s\\n' --no-parallel"]
            result = subprocess.check_output(args, cwd=root, env=env, text=True)
            option, flag, path = result.splitlines()
            self.assertEqual((option, flag), ("--no-parallel", "--scratch-path"))
            self.assertIn(storage, Path(path).parents)
            self.assertTrue(Path(path).is_dir())
            subprocess.run(["make", "-s", "cleanup-storage"], cwd=root, env=env, check=True)
            self.assertFalse(Path(path).exists())

    def test_device_mail_requires_explicit_app_grant_even_with_push_off(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            plist, ent = folder / "Info.plist", folder / "courier.entitlements"
            apple.write(plist, read(apple.RESOURCES / "Info-iOS.plist"))
            app_id = apple.TEAM + "." + apple.BASE
            apple.write(ent, {"application-identifier": app_id})
            for identifier, grant, enabled in [(app_id, True, True), (app_id, False, False), (app_id, "true", False),
                                               (apple.TEAM + ".*", True, False), (app_id + ".notifications", True, False),
                                               ("OTHER12345." + apple.BASE, True, False)]:
                with self.subTest(identifier=identifier, grant=grant):
                    apple.ios_device_info(plist, ent, {"application-identifier": identifier, apple.MAIL_CLIENT: grant})
                    self.assertIs(read(plist)["CourierDefaultMailEnabled"], enabled)
                    self.assertEqual(read(plist)["CourierPushMode"], "off")
                    self.assertEqual(apple.MAIL_CLIENT in read(ent), enabled)
                    apple.verify_default_mail(read(plist), read(ent))
            with patch.object(apple, "REQUIRE_MAIL", True), self.assertRaisesRegex(SystemExit, "device app profile"):
                apple.ios_device_info(plist, ent, {})

    def test_distribution_mail_matches_only_selected_profile(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(Path, "home", return_value=Path(directory)):
            folder = Path(directory) / "Library/MobileDevice/Provisioning Profiles"
            folder.mkdir(parents=True)
            (folder / "example.mobileprovision").touch()
            profile = dict(Name="phone", Platform=["iOS"], ExpirationDate=datetime(2099, 1, 1),
                           Entitlements={"application-identifier": apple.TEAM + "." + apple.BASE, apple.MAIL_CLIENT: True})
            for change, enabled in [({}, True), (dict(Name="other"), False), (dict(Platform=["OSX"]), False),
                                    (dict(ExpirationDate=datetime(2020, 1, 1)), False), (dict(Entitlements={}), False)]:
                with self.subTest(change=change), patch.object(apple.subprocess, "check_output",
                                                               return_value=plistlib.dumps({**profile, **change})):
                    self.assertIs(archive.distribution_default_mail(), enabled)

    def test_export_checks_final_signature(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "app.ipa"
            with zipfile.ZipFile(path, "w") as ipa:
                ipa.writestr("Payload/CourieriOS.app/Info.plist", plistlib.dumps({"CourierDefaultMailEnabled": True}))
                ipa.writestr("Payload/CourieriOS.app/CourieriOS", b"example")
            with patch.object(apple.subprocess, "check_output", return_value=plistlib.dumps({apple.MAIL_CLIENT: True})) as signed:
                archive.verify_ipa(path, "CourieriOS")
                signed.return_value = plistlib.dumps({})
                with self.assertRaisesRegex(SystemExit, "Default mail"):
                    archive.verify_ipa(path, "CourieriOS")

    def test_automatic_signing_requires_explicit_opt_in(self):
        for enabled in [True, False]:
            with tempfile.TemporaryDirectory() as directory, patch.object(archive, "REQUIRE_MAIL", enabled):
                folder = Path(directory)
                archive.project(folder, False, True, cloud=True)
                plists = folder / "Distribution"
                self.assertIs(read(plists / "iOS/CourieriOS.plist")["CourierDefaultMailEnabled"], enabled)
                for path in plists.glob("*/*.entitlements"):
                    self.assertEqual(apple.MAIL_CLIENT in read(path), enabled and path.stem == "CourieriOS")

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
        for mac, mail in [(True, False), (False, False), (False, True)]:
            with self.subTest(mac=mac, mail=mail), tempfile.TemporaryDirectory() as directory:
                folder = Path(directory)
                wrapper, app, export = archive.project(folder, mac, True, default_mail=mail)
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
                        schemes = {s for route in props["CFBundleURLTypes"] for s in route["CFBundleURLSchemes"]}
                        self.assertEqual(schemes, {apple.BASE, "mailto", "webcal", "webcals"})
                        self.assertIn("com.apple.ical.ics", props["CFBundleDocumentTypes"][0]["LSItemContentTypes"])
                        self.assertIn("INSendMessageIntent", props.get("NSUserActivityTypes", []))
                        if not mac:
                            self.assertIs(props["CourierDefaultMailEnabled"], mail)
                        resources = root / ("Resources" if mac else "")
                        resources.mkdir(exist_ok=True)
                        (resources / "PrivacyInfo.xcprivacy").write_bytes((apple.RESOURCES / "PrivacyInfo.xcprivacy").read_bytes())
                    else:
                        self.assertNotIn("CFBundleURLTypes", props)
                        self.assertNotIn("CourierDefaultMailEnabled", props)
                        if name == "CourierNotifications":
                            self.assertEqual(props["NSExtension"]["NSExtensionAttributes"]["IntentsSupported"],
                                             ["INSendMessageIntent"])
                    ent = read(folder / (name + ".entitlements"))
                    self.assertEqual(apple.MAIL_CLIENT in ent, mail and name == app)
                    self.assertEqual(ent.get("com.apple.developer.usernotifications.communication") is True,
                                     name != "CourierNotificationContent")
                    ent["com.apple.developer.team-identifier"] = apple.TEAM
                    ent["com.apple.application-identifier" if mac else "application-identifier"] = apple.TEAM + "." + props["CFBundleIdentifier"]
                    grants[str(product)] = ent
                with patch.object(apple.subprocess, "run"), patch.object(apple.subprocess, "check_output",
                         side_effect=lambda cmd, **kw: plistlib.dumps(grants[cmd[-1]])):
                    apple.verify(bundle, release=True)
                    apple.verify(bundle)
                    service = bundle / ("Contents" if mac else "") / "PlugIns/CourierNotifications.appex"
                    grants[str(service)][apple.MAIL_CLIENT] = True
                    with self.assertRaisesRegex(SystemExit, "Unexpected default mail"):
                        apple.verify(bundle, release=True)
                    del grants[str(service)][apple.MAIL_CLIENT]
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
                    grants[str(bundle)][apple.PUSH_MAC if mac else apple.PUSH_IOS] = "production"
                    del grants[str(service)]["com.apple.developer.usernotifications.communication"]
                    with self.assertRaisesRegex(SystemExit, "Communication Notifications"):
                        apple.verify(bundle, release=True)
                    grants[str(service)]["com.apple.developer.usernotifications.communication"] = True


if __name__ == "__main__":
    unittest.main()
