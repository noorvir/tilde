import AppKit
import SwiftUI

/// A toast that offers the session that was left unfinished, such as by a crash or a quit:
/// a regular pill alone at the top centre of the screen with the pointer. It never takes focus and
/// stays until Restore or Discard.
@MainActor
final class RestoreToast {
    private let state = RestoreToastState()
    private let host: ToastHost

    private static let size = NSSize(width: 560, height: PillMetrics.height + 32)

    init(onRestore: @escaping (SessionRecord) -> Void, onDiscard: @escaping (SessionRecord) -> Void) {
        host = ToastHost(size: Self.size) { [state] isShown in
            state.isShown = isShown
        }
        let view = RestoreToastView(state: state) { [weak self] record in
            self?.hide()
            onRestore(record)
        } onDiscard: { [weak self] record in
            self?.hide()
            onDiscard(record)
        }
        host.setContent(view)
    }

    func show(_ record: SessionRecord) {
        state.record = record
        host.show()
    }

    func hide() {
        host.hide()
    }
}

@MainActor
final class RestoreToastState: ObservableObject {
    @Published var record: SessionRecord?
    @Published var isShown = false
}

struct RestoreToastView: View {
    @ObservedObject var state: RestoreToastState
    var onRestore: (SessionRecord) -> Void = { _ in }
    var onDiscard: (SessionRecord) -> Void = { _ in }

    var body: some View {
        VStack {
            if let record = state.record {
                pill(record)
            }
        }
        .padding(16)
        .fixedSize()
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    private func pill(_ record: SessionRecord) -> some View {
        HStack(spacing: 12) {
            ToastLabel(symbol: "clock.arrow.circlepath", tint: .tildeBlue, title: "Restore unfinished session?", subtitle: Self.subtitle(record, now: Date()))
                .padding(.trailing, 8)

            PillTextButton(title: "Discard", isDestructive: false) {
                onDiscard(record)
            }
            PillTextButton(title: "Restore", isDestructive: false) {
                onRestore(record)
            }
        }
        .pillInsets(leading: .text)
        .pill()
        .scaleEffect(state.isShown ? 1 : 0.5)
        .opacity(state.isShown ? 1 : 0)
    }

    /// "3 notes · for Codex · 12 min ago".
    static func subtitle(_ record: SessionRecord, now: Date) -> String {
        let count = record.notes.count
        let notes = "\(count) \(count == 1 ? "note" : "notes")"
        let age = RelativeDateTimeFormatter().localizedString(for: record.updated, relativeTo: now)
        if record.isLocal {
            return "\(notes) · \(age)"
        }
        return "\(notes) · for \(record.client) · \(age)"
    }
}
