import Foundation
import HealthKit
import UIKit

final class BackgroundHealthMonitor {
    static let shared = BackgroundHealthMonitor()

    private var queries: [HKObserverQuery] = []
    private let health = HealthKitClient.shared

    func start() {
        guard BridgeSettings.shared.permissionRequested, health.isAvailable, queries.isEmpty else { return }
        let types = Set(BridgeSettings.shared.selectedMetrics.flatMap(\.backgroundDeliveryTypes))
        for type in types {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { _, completion, error in
                if let error {
                    HealthSyncEngine.recordFailure(error)
                    completion()
                    return
                }
                Task {
                    defer { completion() }
                    do { try await NativeHealthImporter.shared.sync() }
                    catch { /* Local archive retries when the device is available again. */ }
                    do { _ = try await HealthSyncEngine.shared.sync(reason: .background) }
                    catch { /* The engine saves a privacy-safe failure for the widget. */ }
                }
            }
            queries.append(query)
            health.store.execute(query)
        }
    }

    func restart() {
        for query in queries { health.store.stop(query) }
        queries.removeAll()
        start()
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundHealthMonitor.shared.start()
        return true
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        guard BridgeSettings.shared.permissionRequested,
              SyncSnapshotStore.shared.read().failure == .locked else { return }
        Task {
            try? await NativeHealthImporter.shared.sync()
            do { _ = try await HealthSyncEngine.shared.sync(reason: .background) }
            catch { /* Retain the engine's failure state for the next attempt. */ }
        }
    }
}
