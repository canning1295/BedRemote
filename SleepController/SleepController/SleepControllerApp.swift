import SwiftUI
import SwiftData
import CloudKit
import UIKit

@MainActor
final class CloudShareAcceptanceCenter: ObservableObject {
    static let shared = CloudShareAcceptanceCenter()

    @Published var pendingMetadata: CKShare.Metadata?

    private init() {}
}

final class SleepControllerAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SleepControllerSceneDelegate.self
        return configuration
    }

    func application(_ application: UIApplication, userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata) {
        Task { @MainActor in
            CloudShareAcceptanceCenter.shared.pendingMetadata = cloudKitShareMetadata
        }
    }
}

final class SleepControllerSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let metadata = connectionOptions.cloudKitShareMetadata {
            Task { @MainActor in
                CloudShareAcceptanceCenter.shared.pendingMetadata = metadata
            }
        }
    }

    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata) {
        Task { @MainActor in
            CloudShareAcceptanceCenter.shared.pendingMetadata = cloudKitShareMetadata
        }
    }
}

@main
struct SleepControllerApp: App {
    @UIApplicationDelegateAdaptor(SleepControllerAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var bleManager = BLEManager()
    @StateObject private var shareAcceptanceCenter = CloudShareAcceptanceCenter.shared

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([SleepSession.self])
        let config = ModelConfiguration(
            "SleepController",
            isStoredInMemoryOnly: false,
            cloudKitDatabase: .none
        )
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bleManager)
                .task {
                    await bleManager.handleAppDidBecomeActive()
                }
                .onOpenURL { url in
                    Task {
                        await bleManager.handleIncomingCloudShareURL(url)
                    }
                }
                .onReceive(shareAcceptanceCenter.$pendingMetadata.compactMap { $0 }) { metadata in
                    Task {
                        await bleManager.acceptCloudShare(metadata)
                        await MainActor.run {
                            shareAcceptanceCenter.pendingMetadata = nil
                        }
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        Task {
                            await bleManager.handleAppDidBecomeActive()
                        }
                    case .background:
                        bleManager.handleAppDidEnterBackground()
                    case .inactive:
                        break
                    @unknown default:
                        break
                    }
                }
        }
        .modelContainer(sharedModelContainer)
    }
}
