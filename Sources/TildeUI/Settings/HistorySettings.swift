import AppKit
import SwiftUI
import TildeCore

/// Saved sessions for the History page, newest first.
@MainActor
final class HistoryModel: ObservableObject {
    @Published private(set) var records: [SessionRecord] = []
    /// The sessions were read at least once; until then, an empty list says nothing.
    @Published private(set) var hasRead = false
    @Published var expanded: Set<String> = []
    /// Whether Restore does anything now: always without a session on screen, else as the
    /// rule for choosing a source allows.
    @Published var takesRestore = true
    /// The copy in progress; only the latest one writes the clipboard.
    private var copying: Task<Void, Never>?
    /// The read in progress; only the latest one gives the sessions.
    private var reading: Task<Void, Never>?
    let archive: SessionArchive
    /// The session on screen, which cannot be restored.
    let currentID: () -> String?
    let onRestore: (SessionRecord) -> Void
    let icon: (SessionRecord) -> NSImage?

    init(
        archive: SessionArchive, currentID: @escaping () -> String? = { nil },
        onRestore: @escaping (SessionRecord) -> Void = { _ in }, icon: @escaping (SessionRecord) -> NSImage? = { _ in nil }
    ) {
        self.archive = archive
        self.currentID = currentID
        self.onRestore = onRestore
        self.icon = icon
    }

    /// Reads the saved sessions away from the main thread, after the archive's writes in
    /// progress: the first read decodes every session.
    func reload() {
        let archive = self.archive
        reading?.cancel()
        reading = Task {
            let records = await Task.detached { archive.all() }.value
            if !Task.isCancelled {
                self.records = records
                hasRead = true
            }
        }
    }

    func restore(_ record: SessionRecord) {
        onRestore(record)
        reload()
    }

    func delete(_ record: SessionRecord) {
        archive.delete(record.id)
        reload()
    }

    /// Every session but the one on screen, whose notes and recordings are still in use.
    func clear() {
        archive.deleteAll(except: currentID())
        reload()
    }

    /// The report as an agent or the clipboard gets it. Made off the main thread: an unsent
    /// session's report is saved first, which can copy its videos.
    func copyReport(_ record: SessionRecord) {
        let archive = self.archive
        copying?.cancel()
        copying = Task {
            let text = await Task.detached { Self.report(of: record, archive: archive) }.value
            guard !Task.isCancelled, let text else {
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    /// The report saved with the session's report folder, whose file names it has. An unsent
    /// session, or one whose report the inbox has pruned, gets a new report folder, as Send makes.
    nonisolated static func report(of record: SessionRecord, archive: SessionArchive) -> String? {
        let saved = record.reportFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let kept = saved.flatMap { FileManager.default.fileExists(atPath: $0.appendingPathComponent("feedback.md").path) ? $0 : nil }
        guard let folder = kept ?? (try? saveToInbox(feedback(of: record, archive: archive), sessionID: record.id, node: record.node)) else {
            return nil
        }
        return try? String(contentsOf: folder.appendingPathComponent("feedback.md"), encoding: .utf8)
    }

    private nonisolated static func feedback(of record: SessionRecord, archive: SessionArchive) -> Feedback {
        let annotations = record.notes.map { note in
            let images = archive.images(of: note, in: record.id)
            return Annotation(id: note.id, comment: note.comment, target: note.target, frame: note.frame, image: images.image, contextImage: images.contextImage)
        }
        return Feedback(annotations: annotations)
    }

    func canRestore(_ record: SessionRecord) -> Bool {
        record.id != currentID() && !record.notes.isEmpty
    }
}

struct HistorySettings: View {
    @ObservedObject var history: HistoryModel
    @State private var confirmsClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            SettingsSection("Sessions") {
                if history.hasRead, history.records.isEmpty {
                    SettingsRow(title: "No sessions yet", subtitle: "Sessions are saved while you annotate") {
                        EmptyView()
                    }
                }
                ForEach(Array(history.records.enumerated()), id: \.element.id) { index, record in
                    if index > 0 {
                        SettingsDivider()
                    }
                    HistoryRow(history: history, record: record, isExpanded: $history.expanded.contains(record.id))
                }
            }

            SettingsSection("Keeping") {
                SettingsRow(title: "Kept for \(SessionArchive.keptDays) days", subtitle: "And always the last \(SessionArchive.keptCount) sessions") {
                    Button("Clear History") {
                        confirmsClear = true
                    }
                    .disabled(history.records.isEmpty)
                }
            }
        }
        .onAppear(perform: history.reload)
        .confirmationDialog("Delete all saved sessions?", isPresented: $confirmsClear) {
            Button("Clear History", role: .destructive, action: history.clear)
        } message: {
            Text("Their notes and images are deleted. Sent reports stay in the inbox.")
        }
    }
}

/// A session: when, for whom, where, how many notes and how it ended, with Restore; open,
/// its notes and the other actions.
private struct HistoryRow: View {
    @ObservedObject var history: HistoryModel
    let record: SessionRecord
    @Binding var isExpanded: Bool
    @State private var confirmsDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12)
                icon
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Text(record.title)
                            .font(.system(size: 14))
                        StateBadge(state: record.id == history.currentID() ? nil : record.state)
                    }
                    Text(Self.subtitle(record))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                if history.canRestore(record) {
                    Button("Restore") {
                        history.restore(record)
                    }
                    .disabled(!history.takesRestore)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            }
            .accessibilityElement(children: .contain)

            if isExpanded {
                details
                    .padding(.leading, 16 + 12 + 10 + 24 + 10)
                    .padding(.trailing, 16)
                    .padding(.bottom, 14)
            }
        }
        .contextMenu {
            actions
        }
        .confirmationDialog("Delete this session?", isPresented: $confirmsDelete) {
            Button("Delete", role: .destructive) {
                history.delete(record)
            }
        } message: {
            Text("Its notes, images and recordings are deleted. A sent report stays in the inbox.")
        }
    }

    @ViewBuilder
    private var icon: some View {
        if let image = history.icon(record) {
            Image(nsImage: image)
                .resizable()
        } else {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(record.notes.enumerated()), id: \.element.id) { index, note in
                HStack(alignment: .top, spacing: 10) {
                    NoteThumbnail(archive: history.archive, note: note, session: record.id)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(index + 1). \(note.chip)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(note.comment.isEmpty ? "(no comment)" : note.comment)
                            .font(.system(size: 12))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack(spacing: 8) {
                actions
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private var actions: some View {
        Button("Copy Report") {
            history.copyReport(record)
        }
        .disabled(record.notes.isEmpty)
        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([history.archive.folder(record.id)])
        }
        Button("Delete", role: .destructive) {
            confirmsDelete = true
        }
        .disabled(record.id == history.currentID())
    }

    /// "29 Oct 2026, 14:02 · Codex · 3 notes".
    static func subtitle(_ record: SessionRecord) -> String {
        let date = record.created.formatted(date: .abbreviated, time: .shortened)
        let count = record.notes.count
        let notes = "\(count) \(count == 1 ? "note" : "notes")"
        if record.isLocal {
            return "\(date) · \(notes)"
        }
        return "\(date) · \(record.client) · \(notes)"
    }
}

private struct StateBadge: View {
    /// Nil for the session on screen.
    let state: SessionRecord.State?

    var body: some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .frame(height: 17)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.13)))
    }

    private var title: String {
        switch state {
        case nil: "In progress"
        case .active: "Unfinished"
        case .sent: "Sent"
        case .cancelled: "Cancelled"
        case .restored: "Restored"
        }
    }

    private var color: Color {
        switch state {
        case nil: .tildeBlue
        case .active: .orange
        case .sent: .green
        case .cancelled, .restored: .secondary
        }
    }
}

/// A saved note's close-up, small. It reads the picture once, away from the main thread, when
/// the note shows.
private struct NoteThumbnail: View {
    let archive: SessionArchive
    let note: SessionRecord.Note
    let session: String
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color.primary.opacity(0.06)
            }
        }
        .frame(width: 44, height: 30)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.1)))
        .task(id: note.id) {
            let archive = self.archive
            let note = self.note
            let session = self.session
            let (cg, raw) = await Task.detached { () -> (CGImage?, Data?) in
                guard let data = archive.closeUp(of: note, in: session) else {
                    return (nil, nil)
                }
                if let thumb = DecodedImage.thumbnailCGImage(of: data, maxPixelSize: 100) {
                    return (thumb, nil)
                }
                return (nil, data)
            }.value
            if let cg {
                image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            } else {
                image = raw.flatMap { NSImage(data: $0) }
            }
        }
    }
}
