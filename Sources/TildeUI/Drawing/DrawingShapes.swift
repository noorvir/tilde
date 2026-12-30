import Foundation
import TildeCore

/// Shapes as data: what the report says, and what a restore draws again.
enum DrawingShapes {
    static func moved(_ shape: JSONObject, by offset: CGVector) -> JSONObject {
        var shape = shape
        func movePoint(_ value: JSONValue) -> JSONValue? {
            guard case .array(let items) = value, items.count >= 2,
                  let x = items[0].doubleValue, let y = items[1].doubleValue
            else {
                return nil
            }
            return .array([.double(x + offset.dx), .double(y + offset.dy)])
        }
        if case .array(let items) = shape["rect"], items.count == 4,
           let x = items[0].doubleValue, let y = items[1].doubleValue,
           let w = items[2].doubleValue, let h = items[3].doubleValue
        {
            shape["rect"] = .array([.double(x + offset.dx), .double(y + offset.dy), .double(w), .double(h)])
        }
        if let from = shape["from"], let moved = movePoint(from) {
            shape["from"] = moved
        }
        if let to = shape["to"], let moved = movePoint(to) {
            shape["to"] = moved
        }
        if case .array(let points) = shape["points"] {
            var movedPoints: [JSONValue] = []
            movedPoints.reserveCapacity(points.count)
            for point in points {
                if let moved = movePoint(point) {
                    movedPoints.append(moved)
                }
            }
            shape["points"] = .array(movedPoints)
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
        guard let object = JSONValue.decodeObject(Data(text.utf8)),
              let origin = object["origin"]?.doubles,
              origin.count == 2
        else {
            return .zero
        }
        return CGPoint(x: origin[0], y: origin[1])
    }

    private static func accumulateBounds(of shape: JSONObject, minX: inout Double, maxX: inout Double, minY: inout Double, maxY: inout Double, hasPoint: inout Bool) {
        func include(_ x: Double, _ y: Double) {
            if !hasPoint {
                minX = x; maxX = x; minY = y; maxY = y
                hasPoint = true
            } else {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        if case .array(let items) = shape["rect"], items.count == 4,
           let x = items[0].doubleValue, let y = items[1].doubleValue,
           let w = items[2].doubleValue, let h = items[3].doubleValue
        {
            include(x, y)
            include(x + w, y + h)
        }
        if case .array(let from) = shape["from"], from.count >= 2,
           let x = from[0].doubleValue, let y = from[1].doubleValue
        {
            include(x, y)
        }
        if case .array(let to) = shape["to"], to.count >= 2,
           let x = to[0].doubleValue, let y = to[1].doubleValue
        {
            include(x, y)
        }
        if case .array(let points) = shape["points"] {
            for point in points {
                if case .array(let pair) = point, pair.count >= 2,
                   let x = pair[0].doubleValue, let y = pair[1].doubleValue
                {
                    include(x, y)
                }
            }
        }
    }

    private static func bounds(of shape: JSONObject) -> CGRect {
        var minX = 0.0, maxX = 0.0, minY = 0.0, maxY = 0.0
        var hasPoint = false
        accumulateBounds(of: shape, minX: &minX, maxX: &maxX, minY: &minY, maxY: &maxY, hasPoint: &hasPoint)
        return hasPoint ? CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY) : .zero
    }

    static func bounds(of shapes: [JSONObject]) -> CGRect {
        var minX = 0.0, maxX = 0.0, minY = 0.0, maxY = 0.0
        var hasPoint = false
        for shape in shapes {
            accumulateBounds(of: shape, minX: &minX, maxX: &maxX, minY: &minY, maxY: &maxY, hasPoint: &hasPoint)
        }
        return hasPoint ? CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY) : .zero
    }

    /// A text this near a shape is the shape's label.
    static let labelReach: CGFloat = 24

    /// How many shapes these are as the user counts them: a text on or beside a shape is that
    /// shape's label and counts with it; a text that stands alone is one.
    static func count(of shapes: [JSONObject]) -> Int {
        var bodies: [CGRect] = []
        var texts: [JSONObject] = []
        bodies.reserveCapacity(shapes.count)
        for shape in shapes {
            if shape["type"]?.stringValue == "text" {
                texts.append(shape)
            } else {
                bodies.append(bounds(of: shape).insetBy(dx: -labelReach, dy: -labelReach))
            }
        }
        var lone = 0
        for text in texts {
            let box = bounds(of: text)
            if !bodies.contains(where: { $0.intersects(box) }) {
                lone += 1
            }
        }
        return bodies.count + lone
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
        if element == nil {
            let dict: [String: Any] = [
                "origin": [origin.x, origin.y],
                "shapes": relative.map { $0.mapValues(\.anyObject) },
            ]
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.withoutEscapingSlashes]) {
                return String(decoding: data, as: UTF8.self)
            }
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
