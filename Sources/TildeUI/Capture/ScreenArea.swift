import AppKit
import CoreGraphics
import Foundation

/// An active display and its frame in Quartz global points.
struct DisplayBounds: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let frame: CGRect

    @MainActor
    static var active: [DisplayBounds] {
        NSScreen.screens.compactMap { screen in
            guard let id = screen.displayID else {
                return nil
            }
            return DisplayBounds(displayID: id, frame: screen.frame.flipped)
        }
    }
}

/// A rectangular screen region to record, in Quartz global points on one display.
struct ScreenArea: Equatable, Sendable {
    static let minSize = CGSize(width: 64, height: 64)
    static let storageKey = "RecordedScreenArea"
    static let usesSavedKey = "UsesSavedScreenArea"

    let displayID: CGDirectDisplayID
    let rect: CGRect

    /// Clamps and standardizes `rect` to integral points inside `displayFrame`, keeping at least
    /// `minSize`. Returns nil when `displayFrame` is smaller than `minSize` or `rect` is non-finite.
    static func clamped(_ rect: CGRect, to displayFrame: CGRect) -> CGRect? {
        let standardized = rect.standardized
        guard standardized.origin.x.isFinite, standardized.origin.y.isFinite,
              standardized.width.isFinite, standardized.height.isFinite
        else {
            return nil
        }
        let minX = ceil(displayFrame.minX)
        let minY = ceil(displayFrame.minY)
        let maxWidth = floor(displayFrame.maxX) - minX
        let maxHeight = floor(displayFrame.maxY) - minY
        guard maxWidth >= minSize.width, maxHeight >= minSize.height else {
            return nil
        }

        let width = min(max(standardized.width.rounded(), minSize.width), maxWidth)
        let height = min(max(standardized.height.rounded(), minSize.height), maxHeight)
        let maxX = max(minX, floor(displayFrame.maxX) - width)
        let maxY = max(minY, floor(displayFrame.maxY) - height)
        let x = min(max(standardized.minX.rounded(), minX), maxX)
        let y = min(max(standardized.minY.rounded(), minY), maxY)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Validates `area` against `displays`, clamping to the display's current bounds.
    /// Returns nil when its display is not connected.
    static func resolve(_ area: ScreenArea, in displays: [DisplayBounds]) -> ScreenArea? {
        resolve(area, from: [], to: displays)
    }

    /// Validates `area` after a display layout change, preserving its display-local position on
    /// the same display before clamping to the display's new bounds.
    static func resolve(_ area: ScreenArea, from previousDisplays: [DisplayBounds], to displays: [DisplayBounds]) -> ScreenArea? {
        guard let next = displays.first(where: { $0.displayID == area.displayID }) else {
            return nil
        }
        let mapped: CGRect
        if let previous = previousDisplays.first(where: { $0.displayID == area.displayID }) {
            mapped = CGRect(
                x: next.frame.minX + (area.rect.minX - previous.frame.minX),
                y: next.frame.minY + (area.rect.minY - previous.frame.minY),
                width: area.rect.width,
                height: area.rect.height
            )
        } else {
            mapped = area.rect
        }
        guard let clamped = clamped(mapped, to: next.frame) else {
            return nil
        }
        return ScreenArea(displayID: area.displayID, rect: clamped)
    }

    @MainActor
    static func resolve(_ area: ScreenArea) -> ScreenArea? {
        resolve(area, in: DisplayBounds.active)
    }

    /// Saves `area` in display-local Quartz points so display rearrangements preserve its position.
    static func save(_ area: ScreenArea, to defaults: UserDefaults, displays: [DisplayBounds]) {
        guard let display = displays.first(where: { $0.displayID == area.displayID }),
              let clamped = clamped(area.rect, to: display.frame)
        else {
            return
        }
        let saved = SavedScreenArea(
            displayID: area.displayID,
            x: clamped.minX - display.frame.minX,
            y: clamped.minY - display.frame.minY,
            width: clamped.width,
            height: clamped.height
        )
        guard let data = try? JSONEncoder().encode(saved) else {
            return
        }
        defaults.set(data, forKey: storageKey)
    }

    @MainActor
    static func save(_ area: ScreenArea, to defaults: UserDefaults) {
        save(area, to: defaults, displays: DisplayBounds.active)
    }

    /// Restores the saved area mapped onto `displays`, clamping to the display's current bounds.
    /// Returns nil without clearing stored data when the saved display is disconnected.
    static func load(from defaults: UserDefaults, displays: [DisplayBounds]) -> ScreenArea? {
        guard let data = defaults.data(forKey: storageKey),
              let saved = try? JSONDecoder().decode(SavedScreenArea.self, from: data),
              let display = displays.first(where: { $0.displayID == saved.displayID })
        else {
            return nil
        }
        let global = CGRect(
            x: display.frame.minX + saved.x,
            y: display.frame.minY + saved.y,
            width: saved.width,
            height: saved.height
        )
        guard let clamped = clamped(global, to: display.frame) else {
            return nil
        }
        return ScreenArea(displayID: saved.displayID, rect: clamped)
    }

    @MainActor
    static func load(from defaults: UserDefaults) -> ScreenArea? {
        load(from: defaults, displays: DisplayBounds.active)
    }
}

private struct SavedScreenArea: Codable {
    let displayID: UInt32
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}
