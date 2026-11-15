import AppKit
import FinderToolsCore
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
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try Checksum.compute(url, algorithms: ChecksumAlgorithm.allCases,
                                                  progress: { progress.value = $0 },
                                                  isCancelled: { Task.isCancelled }) }
                }.value
                poll.cancel()
                switch result {
                case let .success(digests):
                    rows[index].digests = digests
                    rows[index].bytesRead = rows[index].size
                case let .failure(error):
                    rows[index].error = error is Checksum.Cancelled ? "Cancelled" : error.localizedDescription
                }
                if Task.isCancelled { break }
            }
        }
    }

    func cancel() { task?.cancel() }

    /// Which file and algorithm the pasted value matches, if any.
    var matchDescription: (matched: Bool, text: String)? {
        guard !Checksum.normalize(pasted).isEmpty else { return nil }
        for row in rows {
            if let algorithm = Checksum.matches(pasted, in: row.digests).first {
                return (true, "Matches the \(algorithm.title) of \(row.url.lastPathComponent)")
            }
        }
        let done = rows.allSatisfy { !$0.digests.isEmpty || $0.error != nil }
        return (false, done ? "Doesn't match any checksum" : "No match yet…")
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
            HStack(spacing: 14) {
                ForEach(ChecksumAlgorithm.allCases, id: \.self) { algorithm in
                    Toggle(algorithm.title, isOn: Binding(
                        get: { model.shown.contains(algorithm) },
                        set: { if $0 { model.shown.insert(algorithm) } else { model.shown.remove(algorithm) } }
                    ))
                }
            }
            .toggleStyle(.checkbox)
            .padding(12)
            Divider()
            List {
                ForEach(model.rows) { row in
                    Section(row.url.lastPathComponent) {
                        if let error = row.error {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                        } else if row.digests.isEmpty {
                            ProgressView(value: Double(row.bytesRead), total: Double(max(row.size, 1))) {
                                Text("Reading \(ByteCountFormatter.string(fromByteCount: row.bytesRead, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: row.size, countStyle: .file))")
                            }
                        } else {
                            ForEach(ChecksumAlgorithm.allCases.filter(model.shown.contains), id: \.self) { algorithm in
                                DigestRow(algorithm: algorithm, digest: row.digests[algorithm] ?? "")
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                TextField("Paste a checksum to compare", text: $model.pasted)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                if let match = model.matchDescription {
                    Label(match.text, systemImage: match.matched ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(match.matched ? .green : .red)
                }
            }
            .padding(12)
        }
        .frame(minWidth: 560, minHeight: 300)
        .onAppear { model.start() }
        .onDisappear { model.cancel() }
    }
}

private struct DigestRow: View {
    let algorithm: ChecksumAlgorithm
    let digest: String

    var body: some View {
        HStack {
            Text(algorithm.title)
                .frame(width: 70, alignment: .leading)
                .foregroundStyle(.secondary)
            Text(digest)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(digest, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Copy \(algorithm.title)")
            .accessibilityLabel("Copy \(algorithm.title)")
        }
    }
}
