import SiloClient
import SwiftUI

/// The Silo app. Its views come with the features that need them; this one shows only where
/// the engine's data is.
@main
struct SiloAppMain: App {
    var body: some Scene {
        WindowGroup("Silo") {
            Text(SiloPaths.defaultDataDirectory())
                .padding()
        }
    }
}
