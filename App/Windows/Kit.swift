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
/// One of several independent choices: a checkbox, as Mac apps use for multiple selection.
struct Chip: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(title, isOn: $isOn)
            .toggleStyle(.checkbox)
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
                note.font(.callout).foregroundStyle(Color.secondaryText).lineLimit(2)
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

/// A file’s Finder icon.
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
        case .transfer: .indigo
        case .scripts: .green
        }
    }
}

// MARK: Problems

/// An error said plainly, with what to do about it. Used where a window can’t show its result.
struct Problem: Equatable {
    enum Recovery: Equatable {
        /// Something transient: trying again may work.
        case retry
        /// macOS kept Finder Tools out: Full Disk Access fixes it.
        case permission
        /// The item isn’t where it was.
        case missing
        /// The person stopped it.
        case stopped
    }

    var message: String
    var recovery: Recovery

    init(_ error: Error) {
        let ns = error as NSError
        let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0.code : nil }
            ?? (ns.domain == NSPOSIXErrorDomain ? ns.code : nil)
        if error is CancellationError {
            recovery = .stopped
        } else if [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(ns.code) || [Int(EACCES), Int(EPERM)].contains(posix) {
            recovery = .permission
        } else if [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(ns.code) || posix == Int(ENOENT) {
            recovery = .missing
        } else {
            recovery = .retry
        }
        message = ns.localizedDescription
    }

    /// The next step, in a sentence.
    var advice: String {
        switch recovery {
        case .retry: "Try again. If it keeps happening, check that the disk is still connected."
        case .permission: "macOS didn’t let Finder Tools read it. Turn on Full Disk Access for Finder Tools in System Settings ▸ Privacy & Security, then try again."
        case .missing: "It may have been moved, renamed or deleted. Choose it again in Finder."
        case .stopped: "Nothing was changed."
        }
    }
}

/// A problem in place of a window’s result, with buttons for the next step.
struct ProblemView: View {
    let title: String
    let problem: Problem
    let retryTitle: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: problem.recovery == .stopped ? "stop.circle" : "exclamationmark.triangle")
        } description: {
            Text(problem.recovery == .stopped ? problem.advice : "\(problem.message) \(problem.advice)")
        } actions: {
            if problem.recovery == .permission {
                Button("Open Privacy Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                }
            }
            if problem.recovery != .missing {
                Button(retryTitle, action: retry)
            }
        }
    }
}

// MARK: Progress

/// Every operation still running, with its progress and a Cancel button. Closes itself when
/// the last one finishes.
struct ProgressWindow: View {
    let jobs: JobCenter
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(jobs.jobs) { job in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(job.title).lineLimit(1).truncationMode(.middle)
                        if let fraction = job.fraction {
                            ProgressView(value: fraction)
                            Text("\(Int(fraction * 100))% done").font(.caption).foregroundStyle(Color.secondaryText)
                        } else {
                            ProgressView().progressViewStyle(.linear)
                        }
                    }
                    Button { job.cancel.cancel() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Stop \(job.title)")
                        .accessibilityLabel("Stop \(job.title)")
                }
            }
        }
        .padding(18)
        .frame(minWidth: 400, alignment: .topLeading)
        .onChange(of: jobs.jobs.isEmpty) { if jobs.jobs.isEmpty { close() } }
    }
}

// MARK: Readable colours and scalable content text

extension Color {
    /// Secondary text that stays at 4.5:1 or better on window, form and list backgrounds in
    /// both appearances (the system’s secondary label is about 4:1 on white).
    static let secondaryText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.66) : NSColor(white: 0, alpha: 0.6)
    })
    /// Green for success text, readable on white (the system green is about 2.2:1).
    static let successText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1) : NSColor(srgbRed: 0.10, green: 0.47, blue: 0.20, alpha: 1)
    })
    /// Orange for caution text, readable on white (the system orange is about 2.2:1).
    static let warningText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0.70, blue: 0.25, alpha: 1) : NSColor(srgbRed: 0.62, green: 0.33, blue: 0.0, alpha: 1)
    })
    /// Red for problem text, readable on white (the system red is about 3.6:1).
    static let dangerText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0.42, blue: 0.40, alpha: 1) : NSColor(srgbRed: 0.75, green: 0.11, blue: 0.11, alpha: 1)
    })
}

/// View ▸ Make Text Bigger / Smaller: how much the content text in every window is enlarged.
enum TextScale {
    static let steps: [CGFloat] = [1, 1.15, 1.3, 1.5, 1.75, 2]
    static let key = "textScaleStep"
}

extension Font {
    /// A text style for content people read (the Guide, previews, tables, output), enlarged by
    /// View ▸ Make Text Bigger. Interface labels keep the system size.
    @MainActor static func content(_ style: NSFont.TextStyle = .body, weight: Font.Weight = .regular,
                                   monospaced: Bool = false) -> Font {
        let scale = AppModel.current?.textScale ?? 1
        let size = NSFont.preferredFont(forTextStyle: style).pointSize * scale
        return .system(size: size, weight: weight, design: monospaced ? .monospaced : .default)
    }
}
