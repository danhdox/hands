import SwiftUI

/// The host app the runner needs. It does nothing itself: Hands works through the test runner.
@main struct HandsPhoneApp: App {
    var body: some Scene { WindowGroup { Text("Hands is connected to this iPhone.").padding() } }
}
