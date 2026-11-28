"""Build and run native Finder extension menu callbacks against disposable config roots."""

import os
from pathlib import Path
import platform
import plistlib
import subprocess
import tempfile


REPO = Path(__file__).resolve().parents[2]
CORE = REPO / "Packages/RightClickEntriesCore"
EXTENSION = REPO / "Extension"
APP_GROUP = "KWC2STWM87.com.sarvagnan.RightClickEntries"


def instrument(scratch, path, replacements):
    source = path.read_text()
    for original, replacement in replacements:
        if source.count(original) != 1:
            raise RuntimeError(f"Expected one insertion point for {original!r} in {path.name}")
        source = source.replace(original, replacement)
    dest = scratch / path.name
    dest.write_text(source)
    return dest


def extension_sources(scratch):
    # Keep the real menu and click callbacks. Replace only their external side effects.
    finder = instrument(scratch, EXTENSION / "FinderSync.swift", [
        ("        VolumeMonitor.start()\n        UndoCache.shared.start()\n", ""),
        ("FIFinderSyncController.default().targetedURL()", "Fixture.folder"),
        ("FIFinderSyncController.default().selectedItemURLs()", "Fixture.selection"),
    ])
    forwarder = instrument(scratch, EXTENSION / "Forwarder.swift", [
        ("        NSWorkspace.shared.open(url, configuration:",
         """        if Fixture.headless {
            try! Fixture.capture(url)
            return
        }
        NSWorkspace.shared.open(url, configuration:"""),
    ])
    cache = instrument(scratch, EXTENSION / "ConfigCache.swift", [
        ("        guard fstat(fd, &info)", "        Fixture.stating()\n        guard fstat(fd, &info)"),
        ("        guard stat(url.path(percentEncoded: false), &info)", "        Fixture.stating()\n        guard stat(url.path(percentEncoded: false), &info)"),
    ])
    # Shadow the imported store with an instrumented copy so its actual path
    # selection, decoding, and atomic save logic run against the fixture roots.
    store = instrument(scratch, CORE / "Sources/RightClickEntriesCore/MenuConfigStore.swift", [
        ("import Foundation", "import Foundation\nimport RightClickEntriesCore"),
        ("public static var configURL: URL { directory", "public static var configURL: URL { Fixture.resolved(); return directory"),
        ("FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)", "Fixture.container(group)"),
        ("if let entry = getpwuid(getuid())", "if Fixture.headless { return Fixture.home }; if let entry = getpwuid(getuid())"),
        ("        let config = try JSONDecoder()", "        try Fixture.reading()\n        let config = try JSONDecoder()"),
        ("        return config", "        Fixture.didRead()\n        return config"),
    ])
    return [finder, forwarder, cache, store, EXTENSION / "MenuBuilder.swift"]


def run(scratch):
    module_cache = scratch / "module-cache"
    core_build = scratch / "core-build"
    env = dict(os.environ, SWIFTPM_MODULECACHE_OVERRIDE=str(module_cache), CLANG_MODULE_CACHE_PATH=str(module_cache))
    subprocess.run(
        ["xcrun", "swift", "build", "--disable-sandbox", "--jobs", "2", "--build-system", "native",
         "--package-path", CORE, "--scratch-path", core_build],
        env=env, check=True,
    )

    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    products = core_build / "debug"
    objects = sorted((products / "RightClickEntriesCore.build").glob("*.swift.o"))
    objects += sorted((products / "CMembership.build").glob("*.c.o"))
    fixture = scratch / "extension-config-cache"
    subprocess.run(
        ["xcrun", "swiftc", "-swift-version", "6", "-target", f"{platform.machine()}-apple-macosx27.0",
         "-sdk", sdk, "-module-cache-path", module_cache, "-j2",
         "-I", products / "Modules", "-I", products / "CMembership.build",
         "-I", CORE / "Sources/CMembership/include", *extension_sources(scratch),
         Path(__file__).with_name("ExtensionConfigCache.swift"), *objects, "-o", fixture],
        env=env, check=True,
    )

    for edition, group in (("developer-id", ""), ("app-store", APP_GROUP)):
        data = scratch / edition
        bundle = data / "ConfigCacheFixture.app" / "Contents"
        executable = bundle / "MacOS/ConfigCacheFixture"
        executable.parent.mkdir(parents=True)
        executable.hardlink_to(fixture)
        (data / "Home").mkdir()
        (bundle / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleExecutable": executable.name,
            "CFBundleIdentifier": "com.sarvagnan.ConfigCacheFixture",
            "CFBundlePackageType": "APPL",
            "RightClickEntriesAppGroup": group,
        }))
        subprocess.run(
            [executable, data, edition], env=dict(env, CFFIXED_USER_HOME=str(data / "Home")), check=True,
        )


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="extension-config-cache-") as scratch:
        run(Path(scratch))
