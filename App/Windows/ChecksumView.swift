import AppKit
import Observation
import RightClickEntriesCore
import SwiftUI

@MainActor @Observable
final class ChecksumModel {
    @MainActor @Observable
    final class Row: Identifiable {
        let id = UUID()
        let url: URL
        fileprivate(set) var size: Int64 = 0
        fileprivate(set) var bytesRead: Int64 = 0
        fileprivate(set) var digests: [ChecksumAlgorithm: String] = [:]
        fileprivate(set) var error: String?

        init(url: URL) { self.url = url }
    }

    static let shownKey = "checksumAlgorithms"

    let rows: [Row]
    private(set) var completedRows: [Row] = []
    private var remainingCount: Int
    private var matches: [String: (algorithm: ChecksumAlgorithm, filename: String)] = [:]
    private var parsed: Checksum.Pasted = .empty
    /// Published only when `pasted` becomes or ceases to be a complete digest, so incomplete
    /// typing never invalidates the file rows.
    private(set) var matchedDigest: String?
    var pasted = "" {
        didSet {
            let next = Checksum.parse(pasted)
            parsed = next
            let digest: String? = if case let .digest(value) = next { value } else { nil }
            if matchedDigest != digest { matchedDigest = digest }
        }
    }
    var expectedDigest: String? { matchedDigest }
    var shown: Set<ChecksumAlgorithm> {
        didSet { UserDefaults.standard.set(shown.map(\.rawValue), forKey: Self.shownKey) }
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var activeRowIndex: Int?
    private(set) var stopped = false

    init(files: [URL]) {
        rows = files.map { Row(url: $0) }
        remainingCount = files.count
        let saved = UserDefaults.standard.stringArray(forKey: Self.shownKey)?.compactMap(ChecksumAlgorithm.init(rawValue:))
        shown = Set(saved ?? [.md5, .sha1, .sha256])
    }

    /// Hashes every algorithm in one pass per file, so toggling which ones show is instant.
    func start() {
        guard task == nil, !stopped else { return }
        task = Task {
            for (index, row) in rows.enumerated() {
                guard !Task.isCancelled else { break }
                activeRowIndex = index
                let url = row.url
                let progress = ProgressBox()
                let poll = Task {
                    while !Task.isCancelled {
                        let snapshot = progress.snapshot
                        if let size = snapshot.size, row.size != size { row.size = size }
                        if row.bytesRead != snapshot.bytesRead { row.bytesRead = snapshot.bytesRead }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
                let hashing = Task.detached(priority: .userInitiated) {
                    progress.setSize(Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
                    return Result { try Checksum.compute(url, algorithms: ChecksumAlgorithm.allCases,
                                                         progress: { progress.value = $0 },
                                                         isCancelled: { Task.isCancelled }) }
                }
                let result = await withTaskCancellationHandler {
                    await hashing.value
                } onCancel: {
                    hashing.cancel()
                }
                poll.cancel()
                if let size = progress.snapshot.size, row.size != size { row.size = size }
                switch result {
                case let .success(digests):
                    row.digests = digests
                    row.bytesRead = row.size
                    completedRows.append(row)
                    let filename = url.lastPathComponent
                    for algorithm in ChecksumAlgorithm.allCases {
                        if let digest = digests[algorithm], matches[digest] == nil {
                            matches[digest] = (algorithm, filename)
                        }
                    }
                case let .failure(error):
                    if error is Checksum.Cancelled {
                        row.error = "Stopped before it finished."
                    } else {
                        let problem = Problem(error)
                        row.error = "\(problem.message) \(problem.advice)"
                    }
                }
                remainingCount -= 1
                activeRowIndex = nil
            }
        }
    }

    /// Stops hashing, including the file in progress (closing the window does this too).
    func cancel() {
        task?.cancel()
        guard isHashing else { return }
        stopped = true
        // The active row can still receive a completed result after Stop.
        for row in rows.dropFirst(activeRowIndex.map { $0 + 1 } ?? 0) {
            row.error = "Not checked: stopped before this file."
            remainingCount -= 1
        }
    }

    var isHashing: Bool { !stopped && remainingCount > 0 }

    enum MatchState { case matched, mismatch, invalid, pending }

    /// Which file and algorithm the pasted value matches; or that it doesn't; or that it isn't
    /// a checksum at all (told apart, so a typo never reads as a failed integrity check).
    var matchDescription: (state: MatchState, text: String)? {
        switch parsed {
        case .empty:
            return nil
        case .notHex:
            return (.invalid, "Not a checksum: checksums use only the digits 0–9 and the letters a–f")
        case let .wrongLength(count):
            return (.invalid, "\(count) characters so far; MD5 has 32, SHA-1 40, SHA-256 64")
        case let .digest(value):
            if let match = matches[value] {
                return (.matched, "Matches the \(match.algorithm.title) of \(match.filename)")
            }
            guard remainingCount == 0 else { return (.pending, "No match yet…") }
            // Only a check of every file can say it matches none of them.
            let unread = rows.count - completedRows.count
            if unread > 0 {
                return (.invalid, "No match in the checksums read; \(unread == 1 ? "1 file wasn’t" : "\(unread) files weren’t") checked")
            }
            return (.mismatch, "Doesn’t match any checksum: check the value and which algorithm it’s for, or download the file again")
        }
    }

    /// The result for a complete checksum once it's known; nil while one is still being typed
    /// or the files are still being read, so VoiceOver doesn't announce every keystroke.
    var settledResult: String? {
        guard matchedDigest != nil, let match = matchDescription, match.state != .pending else { return nil }
        return match.text
    }
}

/// File size and bytes read, written by the hashing thread and read by the UI poll.
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (size: Int64?, bytesRead: Int64) = (nil, 0)
    var snapshot: (size: Int64?, bytesRead: Int64) { lock.withLock { current } }
    var value: Int64 {
        get { snapshot.bytesRead }
        set { lock.withLock { current.bytesRead = newValue } }
    }
    func setSize(_ size: Int64) { lock.withLock { current.size = size } }
}

struct ChecksumView: View {
    @State var model: ChecksumModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ChecksumPasteHeader(model: model)
            Form {
                ForEach(model.rows) { row in
                    ChecksumFileSection(row: row, model: model)
                }
            }
            .formStyle(.grouped)
            WindowFooter(command: .checksums) {
                Text("MD5 and SHA-1 catch corruption; use SHA-256 to check a file hasn’t been tampered with.")
            } buttons: {
                // Status only: the window stays open, so Stop is in the toolbar.
                EmptyView()
            }
        }
        .frame(minWidth: 600, minHeight: 320)
        .windowMenu("Checksums", [
            .menu("Show", ChecksumAlgorithm.allCases.map { algorithm in
                .toggle(algorithm.title, isOn: model.shown.contains(algorithm)) {
                    if model.shown.contains(algorithm) { model.shown.remove(algorithm) } else { model.shown.insert(algorithm) }
                }
            }),
            .divider("copy"),
        ] + copyItems + [
            .divider("stop"),
            .button("Stop", key: ".", enabled: model.isHashing) { model.cancel() },
        ])
        .toolbar {
            ToolbarItem {
                Menu {
                    ForEach(ChecksumAlgorithm.allCases, id: \.self) { algorithm in
                        Toggle(algorithm.title, isOn: Binding(
                            get: { model.shown.contains(algorithm) },
                            set: { if $0 { model.shown.insert(algorithm) } else { model.shown.remove(algorithm) } }
                        ))
                    }
                } label: {
                    Text(ChecksumAlgorithm.allCases.filter(model.shown.contains).map(\.title).joined(separator: " · "))
                }
                .help("Choose which checksums to show")
                .accessibilityLabel("Checksums to show")
                .accessibilityValue(ChecksumAlgorithm.allCases.filter(model.shown.contains).map(\.title).joined(separator: ", "))
            }
            // Always present (dimmed when idle) so the toolbar doesn't shift when hashing ends.
            ToolbarItem(placement: .primaryAction) {
                Button { model.cancel() } label: { Label("Stop", systemImage: "stop.circle") }
                    .keyboardShortcut(.cancelAction)
                    .disabled(!model.isHashing)
                    .help("Stop reading the files")
                    .accessibilityIdentifier("checksums-stop")
            }
        }
        .onAppear { model.start() }
        .onDisappear { model.cancel() }
    }

    /// Copy <algorithm> for each shown checksum: with one file, the digest; with several, a
    /// submenu of All Files (one "digest  name" line each) and each file on its own. Hidden
    /// checksums stay in the menu, dimmed, so the menu keeps its shape.
    private var copyItems: [WindowMenu.Item] {
        ChecksumAlgorithm.allCases.map { algorithm in
            let enabled = model.shown.contains(algorithm) && !model.completedRows.isEmpty
            if model.rows.count == 1 {
                return .button("Copy \(algorithm.title)", enabled: enabled) {
                    model.completedRows.first?.digests[algorithm].map(Self.copy)
                }
            }
            return .deferredMenu("Copy \(algorithm.title)", enabled: enabled, state: model.completedRows.count) {
                [
                    .button("All Files") {
                        Self.copy(model.completedRows.compactMap { row in
                            row.digests[algorithm].map { "\($0)  \(row.url.lastPathComponent)" }
                        }.joined(separator: "\n"))
                    },
                    .divider("files-\(algorithm.title)"),
                ] + model.completedRows.map { row in
                    WindowMenu.Item(id: row.id.uuidString, title: row.url.lastPathComponent,
                                    action: { row.digests[algorithm].map(Self.copy) })
                }
            }
        }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Isolated from the file list and toolbar so typing or pasting a checksum never invalidates
/// unrelated rows or window menus.
private struct ChecksumPasteHeader: View {
    @Bindable var model: ChecksumModel

    var body: some View {
        let match = model.matchDescription
        let color = matchColor(match?.state)
        VStack(alignment: .leading, spacing: 6) {
            Text("Expected checksum").font(.callout.weight(.medium))
            HStack(spacing: 8) {
                Image(systemName: matchSymbol(match?.state)).foregroundStyle(color)
                    .accessibilityHidden(true)  // the text beside the field says the same
                TextField("Paste a checksum to check it", text: $model.pasted, prompt: .hint("Paste a checksum to check it"))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(.body.monospaced())
                    .accessibilityLabel("Expected checksum")
                    .accessibilityIdentifier("checksum-paste")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).strokeBorder(match == nil ? Color.controlOutline : color.opacity(0.8)))
            // The result has a line of its own, kept even when empty, so the field never
            // changes size when a result arrives.
            Text(match?.text ?? " ")
                .font(.callout)
                .foregroundStyle(color)
                .accessibilityHidden(match == nil)
        }
        .padding([.horizontal, .top], 16)
        // The cursor stays in the field, so VoiceOver is told the result.
        .onChange(of: model.settledResult) { _, result in
            if let result { Self.announce(result) }
        }
    }

    private static func announce(_ result: String) {
        var speech = AttributedString(result)
        // High, so the echo of what was just pasted doesn't cut it off.
        speech.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(speech).post()
    }

    private func matchColor(_ state: ChecksumModel.MatchState?) -> Color {
        switch state {
        case nil, .pending: .secondaryText
        case .matched: .successText
        case .mismatch: .dangerText
        case .invalid: .warningText
        }
    }

    private func matchSymbol(_ state: ChecksumModel.MatchState?) -> String {
        switch state {
        case nil: "doc.on.clipboard"
        case .pending: "hourglass"
        case .matched: "checkmark.circle.fill"
        case .mismatch: "xmark.circle.fill"
        case .invalid: "exclamationmark.triangle.fill"
        }
    }
}

@MainActor
private enum ChecksumByteFormat {
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func string(from bytes: Int64) -> String {
        formatter.string(fromByteCount: bytes)
    }
}

private struct ChecksumFileSection: View {
    let row: ChecksumModel.Row
    let model: ChecksumModel

    var body: some View {
        Section {
            if let error = row.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Color.dangerText)
            } else if row.digests.isEmpty {
                ProgressView(value: Double(row.bytesRead), total: Double(max(row.size, 1))) {
                    Text("Reading \(ChecksumByteFormat.string(from: row.bytesRead)) of \(ChecksumByteFormat.string(from: row.size))")
                }
            } else {
                let expected = model.matchedDigest
                ForEach(ChecksumAlgorithm.allCases.filter(model.shown.contains), id: \.self) { algorithm in
                    let digest = row.digests[algorithm] ?? ""
                    DigestRow(algorithm: algorithm, digest: digest, file: row.url.lastPathComponent, matches: digest == expected)
                        .listRowBackground(digest == expected ? Color.green.opacity(0.15) : nil)
                }
            }
        } header: {
            HStack(alignment: .firstTextBaseline) {
                Text(row.url.lastPathComponent).accessibilityAddTraits(.isHeader)
                Text(ChecksumByteFormat.string(from: row.size))
                    .font(.callout).foregroundStyle(Color.secondaryText)
            }
        }
    }
}

private struct DigestRow: View {
    let algorithm: ChecksumAlgorithm
    let digest: String
    /// Which file's checksum, so each Copy button says whose it copies.
    var file = ""
    /// It's the pasted checksum, shown by the row's tint; VoiceOver says so in words.
    var matches = false

    var body: some View {
        HStack {
            Text(algorithm.title)
                .frame(width: 70, alignment: .leading)
                .foregroundStyle(Color.secondaryText)
            Text(digest)
                .font(.content(monospaced: true))
                .textSelection(.enabled)
                // At larger text sizes the whole digest wraps rather than losing characters.
                .lineLimit((AppModel.current?.textScaleStep ?? 0) > 1 ? 3 : 1)
                .truncationMode(.middle)
                .accessibilityValue(matches ? "Matches the expected checksum" : "")
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(digest, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Copy the \(algorithm.title) checksum")
            .accessibilityLabel("Copy \(algorithm.title) of \(file)")
        }
    }
}
