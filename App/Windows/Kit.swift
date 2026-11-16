import AppKit
import FinderToolsCore
import SwiftUI

// Small pieces shared by the main window and the command windows.

/// A white SF Symbol on a coloured rounded square, like System Settings' sidebar.
struct SymbolTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The round "?" button: opens the Command Guide at `command`.
struct CommandHelpButton: View {
    let command: BuiltIn

    var body: some View {
        HelpLink { AppModel.current?.showGuide(command) }
            .help("How \(command.plainTitle) works")
            .accessibilityLabel("Help for \(command.plainTitle)")
    }
}

/// A toggle drawn as a pill that fills in when on.
struct Chip: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(title, isOn: $isOn)
            .toggleStyle(.button)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(.accentColor)
    }
}

/// The bar at the bottom of a command window: help on the left, then a note, then buttons.
struct WindowFooter<Note: View, Buttons: View>: View {
    let command: BuiltIn
    @ViewBuilder var note: Note
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                CommandHelpButton(command: command)
                note.font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 8)
                buttons
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }
}

extension View {
    /// Keeps a form at a readable width, centred in a wide window.
    func readableWidth(_ width: CGFloat = 640) -> some View {
        frame(maxWidth: width).frame(maxWidth: .infinity)
    }
}

/// A file's Finder icon.
struct FileIcon: View {
    let url: URL
    var size: CGFloat = 16

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false)))
            .resizable()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension Script.Kind {
    var title: String {
        switch self {
        case .executable: "Executable"
        case .shell: "Shell script"
        case .python: "Python script"
        case .appleScript: "AppleScript"
        case .javaScript: "JavaScript"
        case .workflow: "Automator workflow"
        }
    }

    var tint: Color {
        switch self {
        case .shell, .executable: .green
        case .python: .blue
        case .appleScript, .javaScript: .indigo
        case .workflow: .orange
        }
    }
}

extension BuiltIn {
    var tint: Color {
        switch group {
        case .files: .blue
        case .change: .orange
        case .inspect: .teal
        case .archives: .brown
        case .transfer: self == .deletePermanently ? .red : .indigo
        case .scripts: .green
        }
    }
}
