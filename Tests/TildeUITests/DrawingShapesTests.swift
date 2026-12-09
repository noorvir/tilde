@testable import TildeUI
import Testing
import TildeCore

/// How many shapes a drawing is as the user counts them, which decides if Esc asks first.
struct DrawingShapesTests {
    private func shape(_ type: String, _ rect: [Double]) -> JSONObject {
        ["type": .string(type), "rect": .array(rect.map { .double($0) })]
    }

    private func arrow(from: [Double], to: [Double]) -> JSONObject {
        ["type": .string("arrow"), "from": .array(from.map { .double($0) }), "to": .array(to.map { .double($0) })]
    }

    @Test func aShapeCountsAsOneWithItsLabel() {
        let rectangle = shape("rectangle", [200, 150, 240, 120])
        let inside = shape("text", [260, 200, 60, 20])
        let beside = shape("text", [450, 160, 60, 20])
        #expect(DrawingShapes.count(of: [rectangle]) == 1)
        #expect(DrawingShapes.count(of: [rectangle, inside]) == 1)
        #expect(DrawingShapes.count(of: [rectangle, beside]) == 1)
    }

    @Test func anArrowCountsAsOneWithTheLabelAtItsEnd() {
        let pointer = arrow(from: [200, 150], to: [440, 270])
        let label = shape("text", [445, 275, 80, 20])
        #expect(DrawingShapes.count(of: [pointer, label]) == 1)
    }

    @Test func aTextThatStandsAloneAndASecondShapeEachCount() {
        let rectangle = shape("rectangle", [200, 150, 240, 120])
        let far = shape("text", [700, 500, 60, 20])
        let second = shape("ellipse", [200, 400, 100, 60])
        #expect(DrawingShapes.count(of: [far]) == 1)
        #expect(DrawingShapes.count(of: [rectangle, far]) == 2)
        #expect(DrawingShapes.count(of: [rectangle, second]) == 2)
        #expect(DrawingShapes.count(of: []) == 0)
    }
}
