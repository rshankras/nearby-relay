import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Start here, not in a view: iOS can launch the app in the background, with no window,
        // to finish an upload or for a Bluetooth event.
        Task { await AppModel.shared.startIfReady() }
        return true
    }

    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundUploader.shared.setBackgroundCompletion(completionHandler)
    }
}

@main
struct NearbyRelayApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(model: AppModel.shared)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await AppModel.shared.flush() } }
        }
    }
}
