"""Run the native Finder menu and click callbacks with controlled host lifecycle and Undo."""

import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile


def instrument(source, dest, replacements):
    contents = source.read_text()
    for original, replacement in replacements:
        if contents.count(original) != 1:
            raise RuntimeError(f"Expected one insertion point for {original!r} in {source.name}")
        contents = contents.replace(original, replacement)
    dest.write_text(contents)
    return dest


def run(repo, scratch):
    core = repo / "Packages/RightClickEntriesCore"
    extension = repo / "Extension"
    module_cache = scratch / "module-cache"
    core_build = scratch / "core-build"
    env = dict(os.environ, SWIFTPM_MODULECACHE_OVERRIDE=str(module_cache), CLANG_MODULE_CACHE_PATH=str(module_cache))
    subprocess.run(
        ["xcrun", "swift", "build", "--disable-sandbox", "--jobs", "2", "--build-system", "native",
         "--package-path", core, "--scratch-path", core_build],
        env=env, check=True,
    )

    # Keep the real menu and click callbacks. Replace filesystem, Finder and host services.
    finder = instrument(extension / "FinderSync.swift", scratch / "FinderSync.swift", [
        ("        VolumeMonitor.start()\n", ""),
        ("FIFinderSyncController.default().targetedURL()", "Fixture.folder"),
        ("FIFinderSyncController.default().selectedItemURLs()", "Fixture.selection"),
    ])
    forwarder = instrument(extension / "Forwarder.swift", scratch / "Forwarder.swift", [
        ("        let configuration = NSWorkspace.OpenConfiguration()",
         """        if Fixture.headless {
            try! Fixture.capture(url)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()"""),
    ])
    builder_source = extension / "MenuBuilder.swift"
    builder_text = builder_source.read_text()
    host_services = [("DistributedNotificationCenter.default()", "FixtureAnnouncements.shared")]
    if "NSRunningApplication.runningApplications" in builder_text:
        host_services.append(("NSRunningApplication.runningApplications", "FixtureApplication.runningApplications"))
    if "NSWorkspace.shared" in builder_text:
        host_services.append(("NSWorkspace.shared", "Fixture.workspace"))
    if "[NSRunningApplication]" in builder_text:
        host_services.append(("[NSRunningApplication]", "[FixtureApplication]"))
    builder = instrument(builder_source, scratch / "MenuBuilder.swift", host_services)

    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    products = core_build / "debug"
    objects = sorted((products / "RightClickEntriesCore.build").glob("*.swift.o"))
    objects += sorted((products / "CMembership.build").glob("*.c.o"))
    fixture = scratch / "undo-host-cache"
    subprocess.run(
        ["xcrun", "swiftc", "-swift-version", "6", "-target", f"{platform.machine()}-apple-macosx27.0",
         "-sdk", sdk, "-module-cache-path", module_cache, "-j2",
         "-I", products / "Modules", "-I", products / "CMembership.build",
         "-I", core / "Sources/CMembership/include",
         finder, forwarder, builder, Path(__file__).with_name("UndoHostCache.swift"), *objects, "-o", fixture],
        env=env, check=True,
    )
    results = [subprocess.run([fixture, mode], env=env) for mode in ("running", "absent")]
    return 0 if all(result.returncode == 0 for result in results) else 1


if __name__ == "__main__":
    repo = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix="undo-host-cache-") as scratch:
        sys.exit(run(repo, Path(scratch)))
