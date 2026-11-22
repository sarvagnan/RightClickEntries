import AppKit
import RightClickEntriesCore
import Observation
import SwiftUI

@MainActor @Observable
final class ChecksumModel {
    struct Row: Identifiable {
        let id = UUID()
        let url: URL
        var size: Int64 = 0
        var bytesRead: Int64 = 0
        var digests: [ChecksumAlgorithm: String] = [:]
        var error: String?
    }

    static let shownKey = "checksumAlgorithms"

    var rows: [Row]
    var pasted = ""
    var shown: Set<ChecksumAlgorithm> {
        didSet { UserDefaults.standard.set(shown.map(\.rawValue), forKey: Self.shownKey) }
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    /// The hashing of the current file, which runs detached and is cancelled with the window.
    @ObservationIgnored private var hashing: Task<Result<[ChecksumAlgorithm: String], any Error>, Never>?
    private(set) var stopped = false

    init(files: [URL]) {
        rows = files.map { Row(url: $0) }
        let saved = UserDefaults.standard.stringArray(forKey: Self.shownKey)?.compactMap(ChecksumAlgorithm.init(rawValue:))
        shown = Set(saved ?? [.md5, .sha1, .sha256])
    }

    /// Hashes every algorithm in one pass per file, so toggling which ones show is instant.
    func start() {
        guard task == nil else { return }
        task = Task {
            for index in rows.indices {
                let url = rows[index].url
                rows[index].size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                let progress = ProgressBox()
                let poll = Task {
                    while !Task.isCancelled {
                        rows[index].bytesRead = progress.value
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
                let hashing = Task.detached(priority: .userInitiated) {
                    Result { try Checksum.compute(url, algorithms: ChecksumAlgorithm.allCases,
                                                  progress: { progress.value = $0 },
                                                  isCancelled: { Task.isCancelled }) }
                }
                self.hashing = hashing
                let result = await withTaskCancellationHandler {
                    await hashing.value
                } onCancel: {
                    hashing.cancel()
                }
                self.hashing = nil
                poll.cancel()
                switch result {
                case let .success(digests):
                    rows[index].digests = digests
                    rows[index].bytesRead = rows[index].size
                case let .failure(error):
                    if error is Checksum.Cancelled {
                        rows[index].error = "Stopped before it finished."
                    } else {
                        let problem = Problem(error)
                        rows[index].error = "\(problem.message) \(problem.advice)"
                    }
                }
                if Task.isCancelled { break }
            }
        }
    }

    /// Stops hashing, including the file in progress (closing the window does this too).
    func cancel() {
        task?.cancel()
        hashing?.cancel()
        guard isHashing else { return }
        stopped = true
        // Files it never reached say so, rather than keeping a progress bar that won't move.
        for index in rows.indices where rows[index].digests.isEmpty && rows[index].error == nil && rows[index].bytesRead == 0 {
            rows[index].error = "Not checked: stopped before this file."
        }
    }

    var isHashing: Bool {
        !stopped && rows.contains { $0.digests.isEmpty && $0.error == nil }
    }

    enum MatchState { case matched, mismatch, invalid, pending }

    /// Which file and algorithm the pasted value matches; or that it doesn't; or that it isn't
    /// a checksum at all (told apart, so a typo never reads as a failed integrity check).
    var matchDescription: (state: MatchState, text: String)? {
        switch Checksum.parse(pasted) {
        case .empty:
            return nil
        case .notHex:
            return (.invalid, "Not a checksum: checksums use only the digits 0–9 and the letters a–f")
        case let .wrongLength(count):
            return (.invalid, "\(count) characters so far; MD5 has 32, SHA-1 40, SHA-256 64")
        case .digest:
            for row in rows {
                if let algorithm = Checksum.matches(pasted, in: row.digests).first {
                    return (.matched, "Matches the \(algorithm.title) of \(row.url.lastPathComponent)")
                }
            }
            let done = rows.allSatisfy { !$0.digests.isEmpty || $0.error != nil }
            guard done else { return (.pending, "No match yet…") }
            // Only a check of every file can say it matches none of them.
            let unread = rows.filter { $0.digests.isEmpty }.count
            if unread > 0 {
                return (.invalid, "No match in the checksums read; \(unread == 1 ? "1 file wasn’t" : "\(unread) files weren’t") checked")
            }
            return (.mismatch, "Doesn’t match any checksum: check the value and which algorithm it’s for, or download the file again")
        }
    }
}

/// Bytes read so far, written by the hashing thread and read by the UI poll.
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Int64 = 0
    var value: Int64 {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

struct ChecksumView: View {
    @State var model: ChecksumModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Expected checksum").font(.callout.weight(.medium))
                HStack(spacing: 8) {
                    Image(systemName: matchSymbol).foregroundStyle(matchColor)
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
                .background(RoundedRectangle(cornerRadius: 8).strokeBorder(matchColor.opacity(model.matchDescription == nil ? 0.3 : 0.8)))
                // The result has a line of its own, kept even when empty, so the field never
                // changes size when a result arrives.
                Text(model.matchDescription?.text ?? " ")
                    .font(.callout)
                    .foregroundStyle(matchColor)
                    .accessibilityHidden(model.matchDescription == nil)
            }
            .padding([.horizontal, .top], 16)
            Form {
                ForEach(model.rows) { row in
                    Section {
                        if let error = row.error {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Color.dangerText)
                        } else if row.digests.isEmpty {
                            ProgressView(value: Double(row.bytesRead), total: Double(max(row.size, 1))) {
                                Text("Reading \(ByteCountFormatter.string(fromByteCount: row.bytesRead, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: row.size, countStyle: .file))")
                            }
                        } else {
                            let matched = Set(Checksum.matches(model.pasted, in: row.digests))
                            ForEach(ChecksumAlgorithm.allCases.filter(model.shown.contains), id: \.self) { algorithm in
                                DigestRow(algorithm: algorithm, digest: row.digests[algorithm] ?? "", file: row.url.lastPathComponent)
                                    .listRowBackground(matched.contains(algorithm) ? Color.green.opacity(0.15) : nil)
                            }
                        }
                    } header: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(row.url.lastPathComponent)
                            Text(ByteCountFormatter.string(fromByteCount: row.size, countStyle: .file))
                                .font(.callout).foregroundStyle(Color.secondaryText)
                        }
                    }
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
            let ready = model.shown.contains(algorithm) ? model.rows.filter { $0.digests[algorithm] != nil } : []
            func copy(_ text: String) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            if model.rows.count == 1 {
                return .button("Copy \(algorithm.title)", enabled: !ready.isEmpty) { ready.first?.digests[algorithm].map(copy) }
            }
            return .menu("Copy \(algorithm.title)", enabled: !ready.isEmpty, [
                .button("All Files") {
                    copy(ready.compactMap { row in row.digests[algorithm].map { "\($0)  \(row.url.lastPathComponent)" } }.joined(separator: "\n"))
                },
                .divider("files-\(algorithm.title)"),
            ] + ready.map { row in
                .button(row.url.lastPathComponent) { row.digests[algorithm].map(copy) }
            })
        }
    }

    private var matchColor: Color {
        switch model.matchDescription?.state {
        case nil, .pending: .secondaryText
        case .matched: .successText
        case .mismatch: .dangerText
        case .invalid: .warningText
        }
    }

    private var matchSymbol: String {
        switch model.matchDescription?.state {
        case nil: "doc.on.clipboard"
        case .pending: "hourglass"
        case .matched: "checkmark.circle.fill"
        case .mismatch: "xmark.circle.fill"
        case .invalid: "exclamationmark.triangle.fill"
        }
    }
}

private struct DigestRow: View {
    let algorithm: ChecksumAlgorithm
    let digest: String
    /// Which file's checksum, so each Copy button says whose it copies.
    var file = ""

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
