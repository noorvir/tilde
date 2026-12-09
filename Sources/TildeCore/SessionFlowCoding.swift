import Foundation

/// The flow as the contract rows write it: one flat object, such as
/// `{"mode": "recording", "clip": "paused", "notes": 2}`. A key left out has its default: a
/// session annotating. `drawing` is the open canvas, in Draw mode and, with `wireframe`, in
/// Wireframe mode. `sending` keeps the session it goes back to in `returnTo`. The same
/// object holds the row's facts, which `SessionFlow.Facts` reads.
/// An unknown key or value is an error, so a typo cannot test another state.
extension SessionFlow: Codable {
    private enum Key: String, CodingKey, CaseIterable {
        case mode, pauses, drawing, wireframe, panel, question, clip, operation, then, pickerOpen, returnTo
        case choosesInPicker, lastOperation, resumesOnStart, isInactive
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            nil
        }
    }

    private static func unknown(_ value: String, _ decoder: Decoder) -> DecodingError {
        .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown \(value)"))
    }

    public init(from decoder: Decoder) throws {
        let known = Set(Key.allCases.map(\.rawValue)).union(Facts.Key.allCases.map(\.rawValue))
        if let key = try decoder.container(keyedBy: AnyKey.self).allKeys.first(where: { !known.contains($0.stringValue) }) {
            throw Self.unknown("key \(key.stringValue)", decoder)
        }
        let values = try decoder.container(keyedBy: Key.self)
        choosesInPicker = try values.decodeIfPresent(Bool.self, forKey: .choosesInPicker) ?? false
        lastOperation = try values.decodeIfPresent(Int.self, forKey: .lastOperation) ?? 0
        let operation = try values.decodeIfPresent(Int.self, forKey: .operation) ?? 0

        switch try values.decodeIfPresent(String.self, forKey: .mode) ?? "annotating" {
        case "idle":
            mode = .idle
        case "sent":
            mode = .sent(operation: operation)
        case "sending":
            let returnTo = try values.decodeIfPresent(SessionFlow.self, forKey: .returnTo)
            mode = .sending(operation: operation, returnTo: returnTo?.session ?? Open())
        case "annotating", "recording", "picking":
            mode = .open(try Self.open(from: values, operation: operation, decoder: decoder))
        case let other:
            throw Self.unknown("mode \(other)", decoder)
        }
    }

    private static func open(from values: KeyedDecodingContainer<Key>, operation: Int, decoder: Decoder) throws -> Open {
        var open = Open()
        open.pauses = Set(try values.decodeIfPresent([PauseReason].self, forKey: .pauses) ?? [])
        if try values.decodeIfPresent(Bool.self, forKey: .wireframe) ?? false {
            open.canvas = .wireframe
        } else if try values.decodeIfPresent(Bool.self, forKey: .drawing) ?? false {
            open.canvas = .draw
        }
        open.panel = try values.decodeIfPresent(Panel.self, forKey: .panel)
        open.question = try values.decodeIfPresent(Question.self, forKey: .question)
        open.resumesOnStart = try values.decodeIfPresent(Bool.self, forKey: .resumesOnStart) ?? false
        open.isInactive = try values.decodeIfPresent(Bool.self, forKey: .isInactive) ?? false

        switch try values.decodeIfPresent(String.self, forKey: .mode) ?? "annotating" {
        case "recording":
            let clip: Clip = switch try values.decodeIfPresent(String.self, forKey: .clip) ?? "ready" {
            case "ready": .ready
            case "starting": .starting(operation: operation)
            case "recording": .recording
            case "paused": .paused
            case "finishing": .finishing(operation: operation, then: try afterClip(try values.decodeIfPresent(String.self, forKey: .then) ?? "stay", decoder))
            case let other: throw unknown("clip \(other)", decoder)
            }
            open.activity = .recording(clip)
        case "picking":
            open.activity = .picking(isPickerOpen: try values.decodeIfPresent(Bool.self, forKey: .pickerOpen) ?? false)
        default:
            open.activity = .annotating
        }
        return open
    }

    /// `then` of a clip being saved: "stay", "send", or the mode to leave for, such as "draw".
    private static func afterClip(_ name: String, _ decoder: Decoder) throws -> AfterClip {
        switch name {
        case "stay": return .stay
        case "send": return .send
        default:
            guard let other = OtherMode(rawValue: name) else {
                throw unknown("then \(name)", decoder)
            }
            return .switchTo(other)
        }
    }

    private static func name(_ then: AfterClip) -> String {
        switch then {
        case .stay: "stay"
        case .send: "send"
        case .switchTo(let other): other.rawValue
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(choosesInPicker, forKey: .choosesInPicker)
        try values.encode(lastOperation, forKey: .lastOperation)

        switch mode {
        case .idle:
            try values.encode("idle", forKey: .mode)
        case .sent(let operation):
            try values.encode("sent", forKey: .mode)
            try values.encode(operation, forKey: .operation)
        case .sending(let operation, let returnTo):
            try values.encode("sending", forKey: .mode)
            try values.encode(operation, forKey: .operation)
            try values.encode(SessionFlow(mode: .open(returnTo)), forKey: .returnTo)
        case .open(let open):
            try Self.encode(open, to: &values)
        }
    }

    private static func encode(_ open: Open, to values: inout KeyedEncodingContainer<Key>) throws {
        try values.encode(open.pauses.sorted(), forKey: .pauses)
        try values.encode(open.isDrawing, forKey: .drawing)
        try values.encode(open.canvas == .wireframe, forKey: .wireframe)
        try values.encodeIfPresent(open.panel, forKey: .panel)
        try values.encodeIfPresent(open.question, forKey: .question)
        if open.resumesOnStart {
            try values.encode(true, forKey: .resumesOnStart)
        }
        if open.isInactive {
            try values.encode(true, forKey: .isInactive)
        }

        switch open.activity {
        case .annotating:
            try values.encode("annotating", forKey: .mode)
        case .picking(let isPickerOpen):
            try values.encode("picking", forKey: .mode)
            try values.encode(isPickerOpen, forKey: .pickerOpen)
        case .recording(let clip):
            try values.encode("recording", forKey: .mode)
            switch clip {
            case .ready:
                try values.encode("ready", forKey: .clip)
            case .starting(let operation):
                try values.encode("starting", forKey: .clip)
                try values.encode(operation, forKey: .operation)
            case .recording:
                try values.encode("recording", forKey: .clip)
            case .paused:
                try values.encode("paused", forKey: .clip)
            case .finishing(let operation, let then):
                try values.encode("finishing", forKey: .clip)
                try values.encode(operation, forKey: .operation)
                try values.encode(name(then), forKey: .then)
            }
        }
    }
}

/// The facts as the contract rows write them, in the object of the flow: `notes` (0 when left
/// out), `commentHasText` and `commentIsOnDrawing` (false when left out).
extension SessionFlow.Facts: Codable {
    enum Key: String, CodingKey, CaseIterable {
        case notes, commentHasText, commentIsOnDrawing, wireframesOn, toolIsDown, hasShapes, hasKeyboard, inBrowser
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        notes = try values.decodeIfPresent(Int.self, forKey: .notes) ?? 0
        commentHasText = try values.decodeIfPresent(Bool.self, forKey: .commentHasText) ?? false
        commentIsOnDrawing = try values.decodeIfPresent(Bool.self, forKey: .commentIsOnDrawing) ?? false
        wireframesOn = try values.decodeIfPresent(Bool.self, forKey: .wireframesOn) ?? true
        toolIsDown = try values.decodeIfPresent(Bool.self, forKey: .toolIsDown) ?? false
        hasShapes = try values.decodeIfPresent(Bool.self, forKey: .hasShapes) ?? false
        hasKeyboard = try values.decodeIfPresent(Bool.self, forKey: .hasKeyboard) ?? true
        inBrowser = try values.decodeIfPresent(Bool.self, forKey: .inBrowser) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(notes, forKey: .notes)
        try values.encode(commentHasText, forKey: .commentHasText)
        try values.encode(commentIsOnDrawing, forKey: .commentIsOnDrawing)
        try values.encode(wireframesOn, forKey: .wireframesOn)
        try values.encode(toolIsDown, forKey: .toolIsDown)
        try values.encode(hasShapes, forKey: .hasShapes)
        try values.encode(hasKeyboard, forKey: .hasKeyboard)
        try values.encode(inBrowser, forKey: .inBrowser)
    }
}

/// An event as the contract rows write it: its name, and after a colon what it carries, such
/// as `"clipStarted:1"`.
extension SessionFlow.Event: Codable {
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
        let value = parts.count == 2 ? parts[1] : ""
        let operation = Int(value) ?? 0
        let events: [String: SessionFlow.Event] = [
            "begin": .begin, "ended": .ended, "escape": .escape, "togglePause": .togglePause, "toggleAnnotating": .toggleAnnotating, "resume": .resume,
            "startShortcut": .startShortcut, "requestClearAll": .requestClearAll, "requestCancel": .requestCancel, "requestDeleteNote": .requestDeleteNote, "restore": .restore, "openBrowser": .openBrowser, "deleteNote": .deleteNote, "editNote": .editNote,
            "confirm": .confirm, "dismissConfirmation": .dismissConfirmation, "holdBegan": .holdBegan, "holdEnded": .holdEnded,
            "otherAppInFront": .otherAppInFront, "scopeAppInFront": .scopeAppInFront, "keyboardLeft": .keyboardLeft, "activate": .activate, "openComment": .openComment, "clickAway": .clickAway,
            "submitComment": .submitComment, "openPreview": .openPreview, "closePreview": .closePreview,
            "toggleList": .toggleList, "startDrawing": .startDrawing, "finishDrawing": .finishDrawing, "undoDrawing": .undoDrawing,
            "redoDrawing": .redoDrawing, "shapeFinished": .shapeFinished, "startWireframe": .startWireframe, "wireframeTaken": .wireframeTaken, "toggleRecordingMode": .toggleRecordingMode, "record": .record,
            "stop": .stop, "clipStarted": .clipStarted(operation), "clipStartFailed": .clipStartFailed(operation),
            "clipFinished": .clipFinished(operation), "clipFailed": .clipFailed(operation), "captureStopped": .captureStopped, "windowClosed": .windowClosed,
            "pickSource": .pickSource, "openPicker": .openPicker, "choose": .choose,
            "send": .send, "sendFinished": .sendFinished(operation), "sendFailed": .sendFailed(operation), "sentShown": .sentShown(operation),
            "pushFailed": .pushFailed,
        ]
        guard let event = events[parts[0]] else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "No event \(text)"))
        }
        self = event
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(describing: self))
    }
}
