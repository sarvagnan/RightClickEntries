"""Run deterministic ChecksumModel cancellation scenarios without opening windows."""

import os
from pathlib import Path
import platform
import subprocess
import tempfile


REPO = Path(__file__).resolve().parents[2]
CORE = REPO / "Packages/RightClickEntriesCore"


def replace(source, old, new):
    if source.count(old) != 1:
        raise RuntimeError(f"Expected one fixture insertion point for {old!r}")
    return source.replace(old, new)


def copy_model(scratch):
    model, _ = (REPO / "App/Windows/ChecksumView.swift").read_text().split("\nstruct ChecksumView: View {", 1)
    # Gate the detached worker and result delivery in a disposable copy of the model.
    model = replace(model, "                poll.cancel()\n",
                    "                await ChecksumStopFixture.beforeDelivery(url, result)\n"
                    "                poll.cancel()\n")
    model = replace(model, "isCancelled: { Task.isCancelled })", """isCancelled: {
                                                      ChecksumStopFixture.duringHash(url, progress.value)
                                                      return Task.isCancelled
                                                  })""")
    model = replace(model, "        task = Task {\n",
                    "        task = Task {\n"
                    "            defer { ChecksumStopFixture.finishedTasks += 1 }\n")
    path = scratch / "ChecksumModel.swift"
    path.write_text(model)
    return path


def copy_problem(scratch):
    declaration = "struct Problem: Equatable {"
    kit = (REPO / "App/Windows/Kit.swift").read_text()
    _, body = kit.split(declaration, 1)
    body, _ = body.split("\n/// A problem in place", 1)
    path = scratch / "Problem.swift"
    path.write_text("import AppKit\n\n" + declaration + body)
    return path


def run(scratch):
    cache = scratch / "module-cache"
    core_build = scratch / "core-build"
    env = dict(os.environ, SWIFTPM_MODULECACHE_OVERRIDE=str(cache), CLANG_MODULE_CACHE_PATH=str(cache))
    subprocess.run(
        ["xcrun", "swift", "build", "--disable-sandbox", "--jobs", "2", "--build-system", "native",
         "--package-path", CORE, "--scratch-path", core_build],
        env=env, check=True,
    )
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    products = core_build / "debug"
    fixture = scratch / "checksum-stop"
    subprocess.run(
        ["xcrun", "swiftc", "-swift-version", "6", "-target", f"{platform.machine()}-apple-macosx27.0",
         "-sdk", sdk, "-module-cache-path", cache, "-module-name", "ChecksumStopFixtureApp",
         "-Xfrontend", "-disable-sandbox", "-whole-module-optimization", "-Onone", "-j2",
         "-I", products / "Modules", "-I", products / "CMembership.build",
         "-I", CORE / "Sources/CMembership/include",
         copy_model(scratch), copy_problem(scratch), Path(__file__).with_name("ChecksumStop.swift"),
         *sorted((products / "RightClickEntriesCore.build").glob("*.swift.o")),
         *sorted((products / "CMembership.build").glob("*.c.o")), "-o", fixture],
        env=env, check=True,
    )
    data = scratch / "data"
    fixture_home = scratch / "home"
    data.mkdir()
    fixture_home.mkdir()
    subprocess.run([fixture, data], env=dict(env, CFFIXED_USER_HOME=str(fixture_home)), check=True, timeout=30)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="checksum-stop-") as scratch:
        run(Path(scratch))
