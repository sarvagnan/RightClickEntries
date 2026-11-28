"""Run the Finder extension's native startup, notification and menu callbacks headlessly."""

import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile


def run(repo, scratch):
    core = repo / "Packages/RightClickEntriesCore"
    extension = repo / "Extension"
    cache = scratch / "cache"
    core_build = scratch / "core-build"
    env = dict(os.environ, SWIFTPM_MODULECACHE_OVERRIDE=str(cache), CLANG_MODULE_CACHE_PATH=str(cache))
    subprocess.run(
        ["xcrun", "swift", "build", "--disable-sandbox", "--jobs", "2", "--build-system", "native",
         "--package-path", core, "--scratch-path", core_build],
        env=env, check=True,
    )

    # Substitute framework boundaries without bypassing the extension's lifecycle code.
    finder = (extension / "FinderSync.swift").read_text()
    for original, replacement in (
        ("FileManager.default.mountedVolumeURLs", "Fixture.mountedVolumeURLs"),
        ("FIFinderSyncController.default()", "Fixture.controller"),
        ("NSWorkspace.shared.notificationCenter", "Fixture.notifications"),
    ):
        if original not in finder:
            raise RuntimeError(f"Missing FinderSync substitution: {original}")
        finder = finder.replace(original, replacement)
    finder_source = scratch / "FinderSync.swift"
    finder_source.write_text(finder)
    builder_source = scratch / "MenuBuilder.swift"
    builder, marker, _ = (extension / "MenuBuilder.swift").read_text().partition("final class UndoCache:")
    if not marker:
        raise RuntimeError("Missing UndoCache boundary")
    builder_source.write_text(builder)

    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    products = core_build / "debug"
    objects = sorted((products / "RightClickEntriesCore.build").glob("*.swift.o"))
    objects += sorted((products / "CMembership.build").glob("*.c.o"))
    fixture = scratch / "finder-volume-monitor"
    subprocess.run(
        ["xcrun", "swiftc", "-swift-version", "6", "-j2",
         "-target", f"{platform.machine()}-apple-macosx27.0", "-sdk", sdk, "-module-cache-path", cache,
         "-I", products / "Modules", "-I", products / "CMembership.build",
         "-I", core / "Sources/CMembership/include", finder_source, builder_source,
         Path(__file__).with_name("FinderVolumeMonitor.swift"), *objects, "-o", fixture],
        env=env, check=True,
    )
    return subprocess.run([fixture], env=env).returncode


if __name__ == "__main__":
    repo = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix="finder-volume-monitor-") as scratch:
        sys.exit(run(repo, Path(scratch)))
