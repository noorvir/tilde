import Foundation

/// Every release that has a tour, in any order. A step's anchor names a control of the app.
public enum Releases {
    public static let all: [Release] = [
        Release(
            version: ReleaseVersion("0.3.11")!,
            changelog: URL(string: "https://github.com/noorvir/tilde/releases/tag/v0.3.11"),
            steps: [
                TourStep(
                    anchor: "hud",
                    title: "Double Control switches the session",
                    text: "Press Control twice to make the session inactive and give the keyboard to your app, and twice again to go on."
                ),
                TourStep(
                    anchor: "status",
                    title: "The HUD shows an inactive session",
                    text: "It turns grey and names the shortcut that makes the session active again; a click on the HUD does the same."
                ),
                TourStep(
                    anchor: "modes",
                    title: "Your keys stay in your app",
                    text: "The keys of the modes work only while the session is active, so they never take a key that you type in another app."
                ),
            ]
        ),
    ]
}
