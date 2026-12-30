import AppKit

/// The preview card of the session: the note it shows, and its panel. The session's flow
/// says when it opens and closes.
@MainActor
final class PreviewCard: ObservableObject {
    /// The note in the card; nil while it is closed. Annotate clicks wait while it is open.
    @Published private(set) var id: Draft.ID?
    /// The screenshot that fills the card's image area, if any.
    @Published var expandedImage: PreviewImage?
    /// A clip's menu of backgrounds shows.
    @Published var showsBackgrounds = false

    private let makePanel: () -> PreviewPanel
    private lazy var panel = makePanel()
    private var predecodeTask: Task<Void, Never>?

    init(makePanel: @escaping () -> PreviewPanel) {
        self.makePanel = makePanel
    }

    func open(_ id: Draft.ID, in drafts: [Draft] = []) {
        self.id = id
        expandedImage = nil
        showsBackgrounds = false
        panel.show()
        predecodeAdjacent(around: id, in: drafts)
    }

    /// Shows the note `step` places on in `drafts`, wrapping around at either end. An enlarged
    /// screenshot stays enlarged, so ← and → compare the same kind of image.
    func step(_ step: Int, in drafts: [Draft]) {
        guard let id, let index = drafts.firstIndex(where: { $0.id == id }) else {
            return
        }
        let next = (index + step + drafts.count) % drafts.count
        let nextID = drafts[next].id
        self.id = nextID
        showsBackgrounds = false
        predecodeAdjacent(around: nextID, in: drafts)
    }

    /// Pre-decodes adjacent notes off the main thread so stepping with ← / → hits the shared cache.
    func predecodeAdjacent(around id: Draft.ID, in drafts: [Draft]) {
        predecodeTask?.cancel()
        predecodeTask = nil
        guard drafts.count > 1, let index = drafts.firstIndex(where: { $0.id == id }) else {
            return
        }
        let nextIndex = (index + 1) % drafts.count
        let prevIndex = (index - 1 + drafts.count) % drafts.count
        var indices = [nextIndex]
        if prevIndex != nextIndex {
            indices.append(prevIndex)
        }
        let neighbors: [(Data?, Data?)] = indices.map {
            let annotation = drafts[$0].annotation
            return (annotation.image, annotation.contextImage)
        }
        let expanded = expandedImage
        predecodeTask = Task.detached(priority: .userInitiated) {
            for (image, contextImage) in neighbors {
                if Task.isCancelled {
                    return
                }
                DecodedImage.predecode(data: image, maxPixelSize: PreviewView.closeUpMaxPixelSize)
                if Task.isCancelled {
                    return
                }
                DecodedImage.predecode(data: contextImage, maxPixelSize: PreviewView.contextMaxPixelSize)
                if let expanded {
                    if Task.isCancelled {
                        return
                    }
                    switch expanded {
                    case .closeUp:
                        DecodedImage.predecode(data: image, maxPixelSize: nil)
                    case .context:
                        DecodedImage.predecode(data: contextImage, maxPixelSize: nil)
                    }
                }
            }
        }
    }

    func close() {
        predecodeTask?.cancel()
        predecodeTask = nil
        expandedImage = nil
        showsBackgrounds = false
        guard id != nil else {
            return
        }
        id = nil
        panel.close()
    }

    /// The open card takes the keyboard back, for Esc and the arrows.
    func focus() {
        guard id != nil else {
            return
        }
        panel.window.makeKey()
    }

    /// Whether an AppKit screen point is over the card.
    func contains(_ point: NSPoint) -> Bool {
        id != nil && panel.window.isVisible && panel.window.frame.contains(point)
    }
}

#if DEBUG
extension PreviewCard {
    /// Sets the note in the card without opening its panel.
    func setStateForTesting(id: Draft.ID?) {
        self.id = id
    }
}
#endif
