import AppKit
import Combine
import SwiftUI
import TildeOnboarding

/// TEMPORARY, to remove before the merge: a small window in which the owner edits the title
/// and text of each step of the walkthrough while the tour shows. A change shows at once and
/// is saved to `file`; the app starts with the saved texts. On only in the app, and only
/// where `file` is: no test and no other Mac gets it.
@MainActor
final class TourTextEditor: ObservableObject {
    struct Line: Codable, Equatable {
        var title: String
        var text: String
    }

    static let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/tilde/tour-texts.json")

    static var isOn: Bool {
        Bundle.main.bundlePath.hasSuffix(".app") && FileManager.default.fileExists(atPath: file.path)
    }

    /// The app's content, with the saved texts where the editor is on and they fit the steps.
    static var content: OnboardingContent? {
        guard isOn, let content = OnboardingContent.bundled, let welcome = content.welcome else {
            return .bundled
        }
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Line].self, from: $0) } ?? []
        guard saved.count == welcome.steps.count else {
            return content
        }
        let steps = zip(welcome.steps, saved).map { step, line in step.with(line) }
        return OnboardingContent(labels: content.labels, releases: content.releases, welcome: .init(steps: steps, page: welcome.page))
    }

    @Published var lines: [Line] {
        didSet {
            guard lines != oldValue else {
                return
            }
            apply(restarts: false)
            save()
        }
    }

    let onboarding: Onboarding
    private let steps: [TourStep]
    private let page: URL?
    private let panel = TourTextPanel()
    /// Starts the restarted tour.
    var onRestart: () -> Void = {}
    private var flowChanges: AnyCancellable?

    init(onboarding: Onboarding) {
        self.onboarding = onboarding
        let welcome = Self.content?.welcome
        steps = welcome?.steps ?? []
        page = welcome?.page
        lines = steps.map { Line(title: $0.title, text: $0.text) }
        panel.contentView = NSHostingView(rootView: TourTextEditorView(editor: self, onboarding: onboarding))
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.minX + 16, y: screen.minY + 16))
        }
        panel.orderFrontRegardless()
        // Always on screen while the app runs.
        flowChanges = onboarding.$flow.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.panel.orderFrontRegardless()
        }
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func restart() {
        apply(restarts: true)
        onRestart()
    }

    private func apply(restarts: Bool) {
        onboarding.setWelcome(zip(steps, lines).map { step, line in step.with(line) }, page: page, restarts: restarts)
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        try? encoder.encode(lines).write(to: Self.file, options: .atomic)
    }
}

private extension TourStep {
    func with(_ line: TourTextEditor.Line) -> TourStep {
        TourStep(anchor: anchor, title: line.title, text: line.text, advance: advance, waits: waits, isEnd: isEnd)
    }
}

private struct TourTextEditorView: View {
    @ObservedObject var editor: TourTextEditor
    @ObservedObject var onboarding: Onboarding

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(editor.lines.indices, id: \.self) { index in
                        row(index)
                    }
                }
            }
            HStack {
                Text("Saved to ~/.config/tilde/tour-texts.json")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Restart tour", action: editor.restart)
            }
        }
        .padding(12)
        .frame(width: 380, height: 560)
    }

    private func row(_ index: Int) -> some View {
        let isOnShow = onboarding.flow.step?.number == index + 1
        return VStack(alignment: .leading, spacing: 4) {
            TextField("Title", text: $editor.lines[index].title)
                .font(.system(size: 12, weight: .semibold))
            TextField("Text, or empty for one line", text: $editor.lines[index].text)
                .font(.system(size: 12))
        }
        .textFieldStyle(.roundedBorder)
        .padding(6)
        .background(isOnShow ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(index + 1)")
    }
}

/// Takes the keyboard for its fields without making Tilde the active app, as the HUD's panels.
private final class TourTextPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.titled, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: true)
        title = "Tour text"
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
}
