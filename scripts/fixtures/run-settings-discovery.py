"""Run the Settings discovery regression without AppKit windows or host discovery."""

from pathlib import Path
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]


def section(source, first, end):
    return first + source.split(first, 1)[1].split(end, 1)[0]


def settings_source():
    app = (REPO / "App/AppModel.swift").read_text()
    windows = (REPO / "App/WindowManager.swift").read_text()
    pane = (REPO / "App/Windows/SettingsPanes.swift").read_text().split("struct GeneralSettings: View", 1)[1]
    publisher = (REPO / "App/ConfigPublisher.swift").read_text()

    # Compile the real open/focus entry points, discovery, and SwiftUI lifecycle callbacks.
    # Headless hosting presents a tab and runs its modifiers without creating an NSApplication.
    app_entry = section(app, "    enum SettingsTab: Int {", "    /// The command the Command Guide shows")
    window_entry = section(windows, "    func showSettings(", "    /// Each kind of window")
    fields = section(pane, "    @AppStorage(ConfigPublisher.terminalPathKey)", "    var body:")
    lifecycle = section(pane, "        .onAppear {", "    private func setOpensAtLogin")
    # The synthetic pane is a reference type so it can mount without SwiftUI's state storage.
    lifecycle = lifecycle.replace("{ _ in", "{ [self] _ in").replace("{ [activationRevision] in", "{ [self, activationRevision] in")
    ids = section(publisher, "    nonisolated static let terminalPathKey", "    @ObservationIgnored private let log")
    lookup = section(publisher, "    nonisolated static func installedApps(", "    private nonisolated static func selectedCompareTool")
    return f"""
import Foundation
import CoreGraphics

@MainActor final class AppModel {{
    let windows = WindowManager()
    static let verifyCopiesKey = "verifyCopies"
{app_entry}
}}

@MainActor final class WindowManager {{
    var windows: [String: NSWindow] = [:]
    func updateActivationPolicy() {{}}
    func restoreFrame(of window: NSWindow, kind: String) {{}}
{window_entry}
}}

@MainActor final class GeneralSettings: HostedTab {{
    let app: AppModel
    let hosting = TabLifecycle()
{fields}
    var choices: [String]? {{
        installed.map {{ inventory in
            inventory.terminals.map(\\.name) + inventory.editors.map(\\.name)
                + inventory.compareTools.map(\\.rawValue) + [inventory.sevenZip ?? "-"]
        }}
    }}

    init(app: AppModel) {{
        self.app = app
        SettingsDiscovery.generalConstructions += 1
    }}

    func mount() {{
        hosting.mount {{ [weak self] in self?.render() }}
    }}

    func unmount() {{ hosting.unmount() }}

    func render() {{
        self
{lifecycle}
}}

enum ConfigPublisher {{
{ids}
{lookup}
}}
"""


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="settings-discovery-") as directory:
        scratch = Path(directory)
        source = scratch / "Settings.swift"
        source.write_text(settings_source())
        fixture = scratch / "settings-discovery"
        subprocess.run(
            ["xcrun", "swiftc", "-swift-version", "6", "-j2", "-module-cache-path", scratch / "cache",
             source, HERE / "SettingsDiscovery.swift", "-o", fixture],
            check=True,
        )
        subprocess.run([fixture], check=True, timeout=20)
