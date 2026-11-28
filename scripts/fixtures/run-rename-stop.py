"""Build and run the Batch Rename Stop and step menu fixtures without opening windows."""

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


def copy_app(scratch):
    # Instrument disposable copies at the presentation, notification, and worker boundaries.
    sources = []
    for path in sorted((REPO / "App").rglob("*.swift")):
        source = path.read_text()
        if path.name == "RightClickEntriesApp.swift":
            source = replace(source, "@main\n", "")
        elif path.name == "WindowManager.swift":
            show = "                             @ViewBuilder content: () -> Content) {\n"
            source = replace(source, show, show + """
        if RenameStopFixture.headless {
            precondition(id.hasPrefix("rename-"), "Unexpected window in rename fixture")
            RenameStopFixture.windows[id] = (title, content() as! RenameView)
            return
        }
""")
            close = "    func close(_ id: String) {\n"
            source = replace(source, close, close + """
        if RenameStopFixture.headless {
            RenameStopFixture.windows.removeValue(forKey: id)
            return
        }
""")
        elif path.name == "JobCenter.swift":
            source = replace(source, "forName: UndoAnnouncement.request", 'forName: Notification.Name("RenameStopFixture.request")')
            source = replace(source, "postNotificationName(UndoAnnouncement.changed", 'postNotificationName(Notification.Name("RenameStopFixture.changed")')
        elif path.name == "CommandRouter.swift":
            source = replace(source, "try Renamer.apply(plan, isCancelled: { cancel.isCancelled })", """var checks = 0
                        return try Renamer.apply(plan, isCancelled: {
                            checks += 1
                            // Stage both sources and publish the first destination before yielding to Stop.
                            if checks == 4 { RenameStopFixture.gates.wait(for: plan.changes[0].source) }
                            return cancel.isCancelled
                        })""")
        elif path.name == "RenameWindow.swift":
            for title in ("Rename", "Stop"):
                button = f'Button("{title}", action:'
                source = replace(source, button, "RenameStopFixture." + button.replace("Button", "button", 1))
        elif path.name == "Kit.swift":
            # Keep the real registrar's equality check and replace only native window lookup.
            register = "if AppModel.current?.windowMenus[id] != menu { AppModel.current?.windowMenus[id] = menu }"
            source = replace(source, register, "Self.register(menu, for: id)")
            registrar = "private struct WindowMenuRegistrar: NSViewRepresentable {\n"
            source = replace(source, registrar, registrar + f"""
    static func register(_ menu: WindowMenu, for id: String) {{
        {register}
    }}
""")
            menu = "background(WindowMenuRegistrar(menu: WindowMenu(title: title, items: items)))"
            source = replace(source, menu, """let menu = WindowMenu(title: title, items: items)
        if title == "Rename" {
            RenameStopFixture.menu = items
            if let id = AppModel.current?.keyWindowID {
                WindowMenuRegistrar.register(menu, for: id)
            }
        }
        return background(WindowMenuRegistrar(menu: menu))""")

        destination = scratch / path.relative_to(REPO)
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(source)
        sources.append(destination)
    return sources


def run(scratch):
    sources = copy_app(scratch)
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
    core_objects = sorted((products / "RightClickEntriesCore.build").glob("*.swift.o"))
    member_objects = sorted((products / "CMembership.build").glob("*.c.o"))
    fixture = scratch / "rename-stop"
    subprocess.run(
        ["xcrun", "swiftc", "-swift-version", "6", "-target", f"{platform.machine()}-apple-macosx27.0",
         "-sdk", sdk, "-module-cache-path", cache, "-module-name", "RenameStopFixtureApp",
         "-Xfrontend", "-disable-sandbox", "-whole-module-optimization", "-Onone", "-j2",
         "-I", products / "Modules", "-I", products / "CMembership.build",
         "-I", CORE / "Sources/CMembership/include",
         *sources, Path(__file__).with_name("RenameStop.swift"), Path(__file__).with_name("RenameStepMenu.swift"),
         *core_objects, *member_objects, "-o", fixture],
        env=env, check=True,
    )

    data = scratch / "data"
    fixture_home = scratch / "home"
    data.mkdir()
    fixture_home.mkdir()
    subprocess.run([fixture, data], env=dict(env, CFFIXED_USER_HOME=str(fixture_home)), check=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="rename-stop-") as scratch:
        run(Path(scratch))
