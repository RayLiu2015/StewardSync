import UIKit
import CoreLocation
import BackgroundTasks

actor AreaCourier {
    private var cursor = 0
    private let setup: () throws -> AreaQueue
    private let destination: () throws -> URL
    private let hasQueue: () -> Bool

    init(setup: @escaping () throws -> AreaQueue = AreaCourier.phone,
         destination: @escaping () throws -> URL = AreaCourier.cloud,
         hasQueue: @escaping () -> Bool = {
             Storage.fm.fileExists(atPath: URL.applicationSupportDirectory.appendingPathComponent(AreaWire.channel).path)
         }) {
        self.setup = setup
        self.destination = destination
        self.hasQueue = hasQueue
    }

    static func phone() throws -> AreaQueue {
        guard let key = Parcel.recipient else { throw ParcelIssue.key }
        let support = try Storage.directory(URL.applicationSupportDirectory, create: true)
        var folder = try Storage.directory(support.appendingPathComponent(AreaWire.channel), create: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        try Storage.fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                     ofItemAtPath: folder.path)
        return AreaQueue(folder: folder, recipient: key)
    }

    static func cloud() throws -> URL {
        guard let container = StewardConfiguration.documents()
        else { throw ParcelIssue.unavailable }
        return try Storage.directory(container.appendingPathComponent(AreaWire.channel), create: true)
    }

    func pausedProgress() throws -> AreaProgress? {
        guard hasQueue() else { return nil }
        return try progress()
    }

    func progress() throws -> AreaProgress {
        try Task.checkCancellation()
        return try setup().progress()
    }

    func enqueue(_ fix: AreaFix) throws -> AreaProgress {
        try Task.checkCancellation()
        return try setup().enqueue(fix)
    }

    func flush() throws -> AreaProgress {
        let queue = try setup()
        try Task.checkCancellation()
        var progress = try queue.progress()
        guard progress.pending > 0 else { return progress }
        do {
            let cloud = try destination()
            try Task.checkCancellation()
            return try queue.deliver(to: cloud, cursor: &cursor)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            progress.issue = "iCloud 暂不可用，待传记录已加密保存在手机"
            return progress
        }
    }
}

@MainActor protocol AreaSource: AnyObject {
    var status: CLAuthorizationStatus { get }
    var reduced: Bool { get }
    func connect(to tracker: AreaTracker)
    func askForAccess()
    func askForAlways()
    func observeMovement(_ on: Bool)
    func request()
    func cancelRequest()
    func stop()
}

@MainActor final class PhoneAreaSource: NSObject, AreaSource, @MainActor CLLocationManagerDelegate {
    // A single request on a manager already running continuous updates is a no-op.
    private let movement = CLLocationManager()
    private let single = CLLocationManager()
    private weak var tracker: AreaTracker?
    private var monitoring = false
    private var systemPaused = false
    var status: CLAuthorizationStatus { movement.authorizationStatus }
    var reduced: Bool { movement.accuracyAuthorization == .reducedAccuracy }

    func connect(to tracker: AreaTracker) {
        self.tracker = tracker
        // The OS can supply a finer reading. AreaFix always quantizes it before storage.
        movement.desiredAccuracy = kCLLocationAccuracyKilometer
        single.desiredAccuracy = kCLLocationAccuracyHundredMeters
        movement.delegate = self
        single.delegate = self
        movement.activityType = .other
        // Time is the sampling gate. A distance gate would discard a fresh
        // reading from someone who has stayed in the same neighbourhood.
        movement.distanceFilter = kCLDistanceFilterNone
        movement.pausesLocationUpdatesAutomatically = true
        movement.showsBackgroundLocationIndicator = true
    }

    func askForAccess() { movement.requestWhenInUseAuthorization() }
    func askForAlways() { movement.requestAlwaysAuthorization() }

    func observeMovement(_ on: Bool) {
        if monitoring == on {
            if on, systemPaused, UIApplication.shared.applicationState == .active { resumeMovement() }
            return
        }
        monitoring = on
        systemPaused = false
        if on {
            movement.allowsBackgroundLocationUpdates = true
            if CLLocationManager.significantLocationChangeMonitoringAvailable() {
                movement.startMonitoringSignificantLocationChanges()
            }
            movement.startUpdatingLocation()
        } else {
            movement.stopUpdatingLocation()
            movement.stopMonitoringSignificantLocationChanges()
            movement.allowsBackgroundLocationUpdates = false
        }
    }

    func request() { single.requestLocation() }
    func cancelRequest() { single.stopUpdatingLocation() }
    func stop() {
        observeMovement(false)
        cancelRequest()
        movement.delegate = nil
        single.delegate = nil
        tracker = nil
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager === movement { tracker?.permissionsChanged() }
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        if manager === movement { systemPaused = true }
    }

    func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
        if manager === movement { systemPaused = false }
    }

    private func resumeMovement() {
        guard monitoring, systemPaused, status == .authorizedAlways else { return }
        systemPaused = false
        movement.startUpdatingLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // A significant-change event can resume normal monitoring after a long stop.
        if manager === movement { resumeMovement() }
        if let location = locations.last { tracker?.accept(location, oneShot: manager === single) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code == .denied { tracker?.permissionsChanged() }
        if manager === single { tracker?.requestFailed() }
    }
}

@MainActor protocol AreaScheduling: AnyObject {
    func register(_ tracker: AreaTracker)
    func schedule(_ due: Date) -> Bool
    func cancel()
}

@MainActor final class AreaBackground: AreaScheduling {
    private let identifier = (Bundle.main.bundleIdentifier ?? "org.stewardsync.phone") + ".areas"
    private var registered = false

    func register(_ tracker: AreaTracker) {
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak tracker] task in
            MainActor.assumeIsolated {
                guard let tracker else { task.setTaskCompleted(success: false); return }
                let wait = Task { @MainActor in
                    let complete = await tracker.refreshInBackground()
                    task.expirationHandler = nil
                    task.setTaskCompleted(success: complete)
                }
                task.expirationHandler = { wait.cancel() }
            }
        }
    }

    func schedule(_ due: Date) -> Bool {
        guard registered else { return false }
        let job = BGAppRefreshTaskRequest(identifier: identifier)
        job.earliestBeginDate = due
        do { try BGTaskScheduler.shared.submit(job); return true }
        catch { return false }
    }

    func cancel() {
        if registered { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
    }
}
