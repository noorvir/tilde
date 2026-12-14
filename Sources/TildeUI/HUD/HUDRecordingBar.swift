import AppKit
import SwiftUI

/// Record's accessory bar under the HUD, while recording mode is on: what the next clip
/// records, which starts choosing it, then Play or Pause, the camera bubble and Stop. The source button has
/// a fixed width, so the bar keeps its width in every state of the clip.
struct HUDRecordingBar: View {
    /// The source button's width, which the source dropdown's rows share.
    static let sourceWidth: CGFloat = 200

    @ObservedObject var controller: AnnotationController
    /// The name of what Record records, such as "Studio Display".
    let sourceName: String
    let source: RecordingSource
    /// A window's app icon, in place of the window symbol; nil for a screen or a phone.
    let appIcon: NSImage?
    /// The in-app key that records, pauses and resumes, for the tooltip of Play and Pause.
    let recordKeys: [String]

    var body: some View {
        let size = HUDAccessory.size
        HStack(spacing: size.scaled(4)) {
            // A clip keeps its source until Stop. No tooltip: it would cover the dropdown or the picker.
            HUDButton(
                image: sourceImage(size), title: sourceName, opensBelow: true, width: Self.sourceWidth, isActive: controller.isPickingWindow,
                showsTooltip: false, help: "Choose source"
            ) {
                controller.dispatch(.pickSource)
            }
            .disabled(!controller.accepts(.pickSource))

            HUDBarDivider()

            HUDButton(image: Image(systemName: recordSymbol), keys: recordKeys, help: recordHelp) {
                controller.dispatch(.record)
            }
            .disabled(!controller.accepts(.record))
            .onboardingAnchor(.recordStart)

            CameraButton(camera: controller.camera)

            HUDButton(image: Image(systemName: "stop.fill"), help: "Stop recording") {
                controller.dispatch(.stop)
            }
            .disabled(!controller.accepts(.stop))
        }
    }

    private var recordSymbol: String {
        switch controller.recording {
        case .recording: "pause.fill"
        case .paused: "play.fill"
        default: "record.circle"
        }
    }

    /// Record starts a clip; while it records the same button pauses it, and resumes it.
    private var recordHelp: String {
        switch controller.recording {
        case .recording: "Pause"
        case .paused: "Resume"
        default: "Record"
        }
    }

    /// The window's app icon, at the size of the symbols beside it; else the symbol of the
    /// source.
    private func sourceImage(_ size: PillSize) -> Image {
        if let appIcon {
            let side = size.scaled(18)
            let sized = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
                appIcon.draw(in: rect)
                return true
            }
            return Image(nsImage: sized)
        }
        switch source {
        case .screen: return Image(systemName: "display")
        case .area: return Image(systemName: "rectangle.dashed")
        case .window: return Image(systemName: "macwindow")
        case .phone: return Image(systemName: "iphone")
        }
    }
}

/// Shows and hides the camera bubble; on while it shows.
private struct CameraButton: View {
    @ObservedObject var camera: CameraBubble

    var body: some View {
        HUDButton(image: Image(systemName: camera.isOn ? "video.fill" : "video"), isOn: camera.isOn, help: camera.isOn ? "Turn camera off" : "Turn camera on") {
            camera.toggle()
        }
    }
}

/// While a click on screen chooses the source: a dropdown under the source button with the
/// ways to choose. The checkmark follows the active source kind ("Select screen area" when an
/// area is active, else "Select on screen").
struct HUDSourceDropdown: View {
    /// From the recording bar's leading end to the dropdown, so its rows line up with the
    /// source button above them.
    static let leadingInset = HUDAccessory.size.endInset - MenuCard<EmptyView>.padding

    let isAreaSelected: Bool
    let onSelectArea: () -> Void
    let onUsePicker: () -> Void

    var body: some View {
        let width = HUDRecordingBar.sourceWidth
        MenuCard(width: width) {
            // Clicking on screen picks a window or screen while this dropdown is open.
            MenuRow(symbol: "cursorarrow", title: "Select on screen", isOn: !isAreaSelected, width: width) {}
            MenuRow(symbol: "rectangle.dashed", title: "Select screen area", isOn: isAreaSelected, width: width, action: onSelectArea)
                .onboardingAnchor(.screenArea)
                .tildeTooltip("Drag to record part of a screen")
                .accessibilityHint("Drag to record part of a screen")
            MenuRow(symbol: "square.grid.2x2", title: "Use window picker", width: width, action: onUsePicker)
                .tildeTooltip("Show screens and windows")
                .accessibilityHint("Show screens and windows")
        }
        .environment(\.colorScheme, .dark)
    }
}
