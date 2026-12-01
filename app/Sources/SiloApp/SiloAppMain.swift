import SiloAppUI
import SwiftUI

/// The program: it holds the app's delegate and shows the scenes of `SiloAppUI`, where every
/// view lives so tests can reach them.
@main
struct SiloApp: App {
    @NSApplicationDelegateAdaptor(SiloAppDelegate.self) private var appDelegate

    var body: some Scene {
        SiloAppScenes(delegate: appDelegate)
    }
}
