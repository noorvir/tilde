import Foundation
import TildeCore

/// Shapes as data: what the report says, and what a restore draws again.
enum DrawingShapes {
    static func moved(_ shape: JSONObject, by offset: CGVector) -> JSONObject {
        var shape = shape
        func point(_ value: JSONValue?) -> JSONValue? {
            guard let values = value?.doubles, values.count >= 2 else {
                return nil
            }
            return .array([.double(values[0] + offset.dx), .double(values[1] + offset.dy)])
        }
        if let rect = shape["rect"]?.doubles, rect.count == 4 {
            shape["rect"] = .array([
                .double(rect[0] + offset.dx), .double(rect[1] + offset.dy), .double(rect[2]), .double(rect[3]),
            ])
        }
        for key in ["from", "to"] {
            if let moved = point(shape[key]) {
                shape[key] = moved
            }
        }
        if let points = shape["points"]?.arrayValue {
            shape["points"] = .array(points.compactMap(point))
        }
        return shape
    }

    /// Where an arrow's tip is, or else the centre of the shapes: what they are linked to is there.
    static func linkPoint(of shapes: [JSONObject]) -> CGPoint {
        if shapes.count == 1, let tip = shapes[0]["to"]?.doubles, tip.count == 2, let tail = shapes[0]["from"]?.doubles, tail.count == 2 {
            // A little back along the arrow: a tip snapped to an edge is on the element's border.
            let length = max(hypot(tip[0] - tail[0], tip[1] - tail[1]), 1)
            let back = min(2, length)
            return CGPoint(x: tip[0] + (tail[0] - tip[0]) / length * back, y: tip[1] + (tail[1] - tip[1]) / length * back)
        }
        let bounds = bounds(of: shapes)
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }

    /// The origin of `encode`.
    static func origin(of text: String) -> CGPoint {
        guard let report = try? JSONDecoder().decode(ReportPayload.self, from: Data(text.utf8)),
              report.origin.count == 2
        else {
            return .zero
        }
        return CGPoint(x: report.origin[0], y: report.origin[1])
    }

    static func bounds(of shapes: [JSONObject]) -> CGRect {
        var points: [[Double]] = []
        for shape in shapes {
            if let rect = shape["rect"]?.doubles, rect.count == 4 {
                points += [[rect[0], rect[1]], [rect[0] + rect[2], rect[1] + rect[3]]]
            }
            for key in ["from", "to"] {
                if let point = shape[key]?.doubles, point.count >= 2 {
                    points.append(point)
                }
            }
            for point in shape["points"]?.arrayValue ?? [] {
                if let values = point.doubles, values.count >= 2 {
                    points.append(values)
                }
            }
        }
        guard let minX = points.map({ $0[0] }).min(), let maxX = points.map({ $0[0] }).max(),
              let minY = points.map({ $0[1] }).min(), let maxY = points.map({ $0[1] }).max()
        else {
            return .zero
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// A text this near a shape is the shape's label.
    static let labelReach: CGFloat = 24

    /// How many shapes these are as the user counts them: a text on or beside a shape is that
    /// shape's label and counts with it; a text that stands alone is one.
    static func count(of shapes: [JSONObject]) -> Int {
        let texts = shapes.filter { $0["type"]?.stringValue == "text" }
        let bodies = shapes.filter { $0["type"]?.stringValue != "text" }.map { bounds(of: [$0]).insetBy(dx: -labelReach, dy: -labelReach) }
        let lone = texts.filter { text in
            let box = bounds(of: [text])
            return !bodies.contains { $0.intersects(box) }
        }
        return bodies.count + lone.count
    }

    /// Wireframe component types (serialized without a Draw stroke `color`).
    static let wireframeKinds: Set<String> = ["section", "card", "ellipse", "button", "table", "list", "dropdown", "rectangle"]

    /// True when at least one shape is a wireframe component or wireframe text.
    static func containsWireframe(_ shapes: [JSONObject]) -> Bool {
        shapes.contains { shape in
            guard shape["color"] == nil, let type = shape["type"]?.stringValue else {
                return false
            }
            return wireframeKinds.contains(type) || type == "text"
        }
    }

    /// For the report: the shapes relative to `origin`, which is the top left of their window,
    /// or of the screen, and the element they are linked to.
    static func encode(_ shapes: [JSONObject], origin: CGPoint, element: Element?) -> String {
        let relative = shapes.map { shape -> JSONObject in
            var moved = Self.moved(shape, by: CGVector(dx: -origin.x, dy: -origin.y))
            moved["id"] = nil
            return moved
        }
        return DrawingPanel.json(ReportPayload(origin: [origin.x, origin.y], shapes: relative, element: element))
    }

    struct ReportPayload: Codable, Sendable {
        let origin: [Double]
        let shapes: [JSONObject]
        var element: Element?
        var wireframe: String?
        var originIs: String?
    }
}
