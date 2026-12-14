"""Generate shared or local Xcode targets. The local archive command never uploads."""
import os
import shutil
import subprocess
import sys

from apple_build import (BASE, ENV, GROUP, KEYCHAIN, MODE, PUSH_IOS, PUSH_MAC, RESOURCES,
                         ROOT, SANDBOX, SUFFIX, TEAM, info, require, setting, validate, verify, write)


def project(folder, mac, production, *, cloud=False):
    """Keep one source list. Xcode supplies NSExtensionMain for its native extension targets."""
    folder.mkdir(parents=True, exist_ok=True)
    project = folder / ("Courier.xcodeproj" if cloud else "CourierDistribution.xcodeproj")
    schemes = project / "xcshareddata/xcschemes"
    schemes.mkdir(parents=True, exist_ok=True)
    all_targets = []
    refs = {}
    objects = {}
    profiles = {}
    files = []
    products = []

    def obj(isa, **fields):
        if cloud and isa == "PBXNativeTarget":
            # Adding source files must not change the IDs in shared schemes.
            uid = "F" + f"{len(all_targets) + len(targets) + 1:023X}"
        else:
            uid = f"{len(objects) + 1:024X}"
        objects[uid] = dict(isa=isa, **fields)
        return uid

    def config(**settings):
        release = obj("XCBuildConfiguration", name="Release", buildSettings=settings)
        return obj("XCConfigurationList", buildConfigurations=[release], defaultConfigurationName="Release",
                   defaultConfigurationIsVisible="0")

    def file(path):
        if path not in refs:
            refs[path] = obj("PBXFileReference", sourceTree="SOURCE_ROOT" if cloud else "<absolute>",
                             path=str(path.relative_to(ROOT) if cloud else path))
            files.append(refs[path])
        return obj("PBXBuildFile", fileRef=refs[path])

    package = obj("XCLocalSwiftPackageReference", relativePath="." if cloud else os.path.relpath(ROOT, folder))
    for mac in ([False, True] if cloud else [mac]):
        platform = "macOS" if mac else "iOS"
        output = folder / "Distribution" / platform if cloud else folder
        output.mkdir(exist_ok=True, parents=True)
        app = "CourierMac" if mac else "CourieriOS"
        services = ["CourierNotifications"] + ([] if mac else ["CourierNotificationContent"])
        plists = {app: "Info.plist" if mac else "Info-iOS.plist", "CourierNotifications": "Info-Notifications.plist",
                  "CourierNotificationContent": "Info-NotificationContent.plist"}
        specs = {app: "MAC" if mac else "IOS", "CourierNotifications": "SERVICE", "CourierNotificationContent": "CONTENT"}
        targets = []
        embedded = []
        environment = "production" if production else "development"
        for name in services + [app]:
            main = name == app
            identifier = BASE + SUFFIX.get(name, "")
            if not cloud:
                profiles[identifier] = setting(specs[name] + "_PROFILE")
            plist = output / (name + ".plist")
            entitlements = output / (name + ".entitlements")
            props = info(RESOURCES / plists[name], plist, environment, mac)
            if not mac:
                props.pop("UIDeviceFamily", None)
            if cloud:
                props.update(CFBundleVersion="$(CURRENT_PROJECT_VERSION)",
                             CFBundleShortVersionString="$(MARKETING_VERSION)")
                if main:
                    props["ITSAppUsesNonExemptEncryption"] = False
            write(plist, props)
            grants = {GROUP: ["group." + BASE], KEYCHAIN: [TEAM + "." + BASE]}
            if main:
                grants[PUSH_MAC if mac else PUSH_IOS] = environment
                grants["com.apple.developer.usernotifications.time-sensitive"] = True
            if mac:
                grants.update({SANDBOX: True, "com.apple.security.network.client": True})
                if main:
                    grants["com.apple.security.files.user-selected.read-write"] = True
            elif name != "CourierNotificationContent":
                grants["com.apple.developer.usernotifications.communication"] = True
            write(entitlements, grants)
            sources = [file(path) for path in sorted((ROOT / "Sources" / name).glob("*.swift")) if path.name != "main.swift"]
            resources = [file(RESOURCES / "AppIcon.icon"), file(RESOURCES / "PrivacyInfo.xcprivacy"), file(ROOT / "THIRD_PARTY.md"),
                         *[file(path) for path in sorted((RESOURCES / "Sounds").glob("*.caf"))]] if main else []
            libraries = ["MailCore"]
            if main:
                libraries.append("MailUI")
            elif name == "CourierNotifications":
                libraries.append("PushCrypto")
            deps = [obj("XCSwiftPackageProductDependency", package=package, productName=lib) for lib in libraries]
            links = [obj("PBXBuildFile", productRef=dep) for dep in deps]
            phases = [obj("PBXSourcesBuildPhase", files=sources), obj("PBXFrameworksBuildPhase", files=links),
                      obj("PBXResourcesBuildPhase", files=resources)]
            target_deps = []
            settings = dict(PRODUCT_BUNDLE_IDENTIFIER=identifier, PRODUCT_NAME=name, DEVELOPMENT_TEAM=TEAM,
                            INFOPLIST_FILE=str(plist.relative_to(folder) if cloud else plist),
                            CODE_SIGN_ENTITLEMENTS=str(entitlements.relative_to(folder) if cloud else entitlements),
                            SKIP_INSTALL="NO" if main else "YES", ENABLE_HARDENED_RUNTIME="YES",
                            SDKROOT="macosx" if mac else "iphoneos")
            if cloud:
                settings.update(CODE_SIGN_STYLE="Automatic", MARKETING_VERSION=setting("VERSION"),
                                CURRENT_PROJECT_VERSION="1", SUPPORTED_PLATFORMS="macosx" if mac else "iphoneos iphonesimulator")
                if mac:
                    settings["REGISTER_APP_GROUPS"] = "YES"
            else:
                settings.update(CODE_SIGN_STYLE="Manual", PROVISIONING_PROFILE_SPECIFIER=profiles[identifier],
                                CODE_SIGN_IDENTITY="Apple Distribution" if production else "Apple Development")
            if main:
                settings["ASSETCATALOG_COMPILER_APPICON_NAME"] = "AppIcon"
                phases.append(obj("PBXCopyFilesBuildPhase", name="Embed App Extensions", dstPath="",
                                  dstSubfolderSpec="13", files=embedded))
                target_deps = [obj("PBXTargetDependency", target=target) for target in targets]
            else:
                settings["APPLICATION_EXTENSION_API_ONLY"] = "YES"
                if name == "CourierNotificationContent":
                    settings["OTHER_LDFLAGS"] = ["$(inherited)", "-framework", "UserNotificationsUI"]
            product = obj("PBXFileReference", sourceTree="BUILT_PRODUCTS_DIR",
                          explicitFileType="wrapper.application" if main else "wrapper.app-extension",
                          path=name + (".app" if main else ".appex"))
            if not main:
                embedded.append(obj("PBXBuildFile", fileRef=product, settings={"ATTRIBUTES": ["RemoveHeadersOnCopy"]}))
            products.append(product)
            target_name = "Bundle" + name + (platform if cloud and not main else "")
            targets.append(obj("PBXNativeTarget", name=target_name, productName=name, productReference=product,
                               productType="com.apple.product-type." + ("application" if main else "app-extension"),
                               buildConfigurationList=config(**settings), buildPhases=phases, buildRules=[],
                               packageProductDependencies=deps, dependencies=target_deps))
        all_targets.extend(targets)
        scheme = f"Courier {platform}" if cloud else "Courier"
        reference = f"""        <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{targets[-1]}"
          BuildableName="{app}.app" BlueprintName="Bundle{app}" ReferencedContainer="container:{project.name}"/>"""
        (schemes / (scheme + ".xcscheme")).write_text(f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries>
      <BuildActionEntry buildForRunning="YES" buildForArchiving="YES">
{reference}
      </BuildActionEntry>
    </BuildActionEntries>
  </BuildAction>
  <LaunchAction buildConfiguration="Release">
    <BuildableProductRunnable runnableDebuggingMode="0">
{reference}
    </BuildableProductRunnable>
  </LaunchAction>
  <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="NO"/>
</Scheme>
""")
    product_group = obj("PBXGroup", sourceTree="<group>", name="Products", children=products)
    main_group = obj("PBXGroup", sourceTree="<group>", children=[*files, product_group])
    defaults = config(ALWAYS_SEARCH_USER_PATHS="NO", SWIFT_VERSION="6.0",
                      SWIFT_OPTIMIZATION_LEVEL="-O", DEBUG_INFORMATION_FORMAT="dwarf-with-dsym",
                      TARGETED_DEVICE_FAMILY="1", MACOSX_DEPLOYMENT_TARGET="26.0", IPHONEOS_DEPLOYMENT_TARGET="26.0")
    root = obj("PBXProject", buildConfigurationList=defaults, mainGroup=main_group, packageReferences=[package],
               targets=all_targets, productRefGroup=product_group, developmentRegion="en", knownRegions=["en", "Base"],
               compatibilityVersion="Xcode 15.0", projectDirPath="", projectRoot="")
    write(project / "project.pbxproj", dict(archiveVersion="1", objectVersion="60", classes={}, objects=objects, rootObject=root))
    lock = project / "project.xcworkspace/xcshareddata/swiftpm"
    lock.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / "Package.resolved", lock / "Package.resolved")
    if cloud:
        return project
    options = folder / "ExportOptions.plist"
    write(options, dict(method="app-store-connect", destination="export", signingStyle="manual",
                        teamID=TEAM, provisioningProfiles=profiles, manageAppVersionAndBuildNumber=False))
    return project, app, options


def main():
    validate()
    require(sys.argv[1:] in (["mac"], ["ios"], ["mac", "--development"], ["ios", "--unsigned"], ["mac", "--unsigned"]),
            "Expected mac or ios")
    check_only = "--unsigned" in sys.argv
    mac = sys.argv[1] == "mac"
    production = "--development" not in sys.argv
    require(TEAM, "Set COURIER_TEAM_ID")
    require(MODE in ("direct", "relay"), "Choose a push provider for a signed distribution build")
    if production:
        setting("BUILD_NUMBER")
        setting("VERSION")
        setting("PUSH_MODE")
    folder = ROOT / "build" / ("archive-" + sys.argv[1] if production else "mac-development")
    project_file, app, options = project(folder, mac, production)
    destination = "platform=macOS" if mac else "generic/platform=iOS"
    build = ["xcodebuild", "-project", str(project_file), "-scheme", "Courier", "-destination", destination,
             "-configuration", "Release", "-derivedDataPath", str(folder / "dd"), "-onlyUsePackageVersionsFromResolvedFile"]
    if check_only:
        subprocess.run([*build, "CODE_SIGNING_ALLOWED=NO", "build", "-quiet"], check=True)
        return
    if not production:
        subprocess.run([*build, "build"], check=True)
        bundle = folder / "dd/Build/Products/Release" / (app + ".app")
        verify(bundle)
        print(bundle)
        return
    archive = folder / f"{app}-{ENV['COURIER_BUILD_NUMBER']}.xcarchive"
    export = folder / f"export-{ENV['COURIER_BUILD_NUMBER']}"
    require(not archive.exists() and not export.exists(), "Choose a new COURIER_BUILD_NUMBER or move the previous archive and export")
    subprocess.run([*build, "-archivePath", str(archive), "archive"], check=True)
    verify(archive / "Products/Applications" / (app + ".app"), release=True)
    subprocess.run(["xcodebuild", "-exportArchive", "-archivePath", str(archive), "-exportOptionsPlist", str(options),
                    "-exportPath", str(export)], check=True)
    require(any(export.glob("*.pkg" if mac else "*.ipa")), f"Missing exported package in {export}")
    print(export)


if __name__ == "__main__":
    main()
