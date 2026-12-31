import Foundation
import CoreLocation
import UIKit

@MainActor final class AreaTracker: ObservableObject {
    nonisolated static let preference = "steward.area.enabledSince"
    static let shared = AreaTracker(defaults: .standard, courier: AreaCourier(),
                                    scheduler: AreaBackground(), makeSource: { PhoneAreaSource() })

    @Published private(set) var enabledSince: Date?
    @Published private(set) var permission: CLAuthorizationStatus = .notDetermined
    @Published private(set) var reduced = false
    @Published private(set) var progress = AreaProgress() {
        didSet { if permitted { onProgress?(progress) } }
    }
    // A nil update clears the visible receipt on pause or revocation.
    var onProgress: ((AreaProgress?) -> Void)?
    private func reportQueueIssue() {
        var status = progress
        status.issue = notice
        onProgress?(status)
    }
    @Published private(set) var reading = false
    @Published private(set) var sending = false
    @Published private(set) var notice = ""
    @Published private(set) var refreshUnavailable = false

    private let defaults: UserDefaults
    private let courier: AreaCourier
    private let scheduler: AreaScheduling
    private let makeSource: () -> AreaSource
    private var source: AreaSource?
    private var activeSince: Date?
    private var active: Bool { activeSince != nil }
    private var loaded = false
    private var readTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var transfer: Task<Void, Never>?
    private var lastTry: Date?
    // While the one-shot request is pending, retain only an already gridded fallback.
    private var candidate: AreaFix?
    private var backgroundID: UIBackgroundTaskIdentifier = .invalid

    init(defaults: UserDefaults, courier: AreaCourier, scheduler: AreaScheduling,
         makeSource: @escaping () -> AreaSource) {
        self.defaults = defaults
        self.courier = courier
        self.scheduler = scheduler
        self.makeSource = makeSource
    }

    var enabled: Bool { enabledSince != nil }
    var always: Bool { permission == .authorizedAlways }
    var permitted: Bool { enabled && (always || permission == .authorizedWhenInUse) }
    private var canSample: Bool { permitted && (active || always) }

    private var savedStart: Date? {
        let value = defaults.double(forKey: Self.preference)
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }

    func launch() {
        scheduler.register(self)
        if let since = savedStart {
            start(since: since, ask: false)
        } else {
            onProgress?(nil)
        }
    }

    func unlocked() {
        if enabled { permissionsChanged() }
        else if let since = savedStart { start(since: since, ask: false) }
    }

    func foreground(_ value: Bool) {
        if value != active { activeSince = value ? Date() : nil }
        guard enabled else { return }
        if value {
            permissionsChanged()
            flush()
        } else if !always {
            timer?.cancel()
            if reading { lastTry = nil }
            cancelRequest()
        }
    }

    func enable() {
        guard !enabled else { return }
        start(since: Date(), ask: true)
    }

    private func start(since: Date, ask: Bool) {
        enabledSince = since
        notice = ""
        let source = makeSource()
        self.source = source
        source.connect(to: self)
        if !ask && source.status == .notDetermined {
            pause()
            notice = "上次临时授权已结束，需要重新开启。"
            return
        }
        permissionsChanged()
        if ask && source.status == .notDetermined { source.askForAccess() }
    }

    func inspectPaused() async {
        guard !enabled else { return }
        do {
            if let saved = try await courier.pausedProgress(), !enabled { progress = saved }
        } catch {
            if !enabled { notice = "本机待传队列需要核对，未尝试发送。" }
        }
    }

    func askForBackground() {
        guard active, enabled, permission == .authorizedWhenInUse else { return }
        source?.askForAlways()
    }

    func permissionsChanged() {
        guard enabled, let source else { return }
        let previous = permission
        permission = source.status
        let nowReduced = source.reduced
        if !reduced && nowReduced {
            // Reject any outstanding one-shot result requested under the old precision.
            cancelRequest()
        } else if previous != permission {
            candidate = nil
        }
        reduced = nowReduced
        if permission == .denied || permission == .restricted {
            pause()
            notice = "定位权限不可用，记录和待传补送已暂停。"
            return
        }
        guard permitted else {
            if previous == .authorizedWhenInUse || previous == .authorizedAlways { pause() }
            return
        }
        if savedStart != enabledSince { defaults.set(enabledSince?.timeIntervalSince1970, forKey: Self.preference) }
        source.observeMovement(always)
        if always {
            if previous != permission || !loaded { schedule() }
        } else {
            scheduler.cancel()
            refreshUnavailable = false
            if !active { timer?.cancel(); cancelRequest() }
        }
        if !loaded { load() }
        else if canSample { pulse() }
    }

    func pause() {
        defaults.removeObject(forKey: Self.preference)
        enabledSince = nil
        onProgress?(nil)
        source?.stop()
        source = nil
        timer?.cancel()
        scheduler.cancel()
        cancelRequest()
        readTask?.cancel()
        readTask = nil
        saveTask?.cancel()
        saveTask = nil
        transfer?.cancel()
        transfer = nil
        endBackgroundWork()
        loaded = false
        lastTry = nil
        sending = false
        refreshUnavailable = false
        notice = ""
    }

    private func load() {
        guard permitted, readTask == nil else { return }
        readTask = Task {
            do {
                let value = try await courier.progress()
                guard !Task.isCancelled else { return }
                readTask = nil
                loaded = true
                progress = value
                notice = ""
                pulse()
                flush()
            } catch {
                guard !Task.isCancelled else { return }
                readTask = nil
                notice = "暂时无法读取手机队列，请解锁后重试。"
                reportQueueIssue()
                if canSample { wake(in: 60) }
            }
        }
    }

    func retry() {
        guard permitted else { return }
        if !loaded { load(); return }
        lastTry = nil
        pulse()
        flush()
    }

    private func schedule() {
        guard permitted, always else { return }
        let next = (progress.sampledAt ?? Date()).addingTimeInterval(AreaFix.interval)
        let target = next > Date() ? next : Date().addingTimeInterval(AreaFix.interval)
        refreshUnavailable = !scheduler.schedule(target)
    }

    private func wake(in seconds: TimeInterval) {
        timer?.cancel()
        guard canSample else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(1, min(seconds, AreaFix.interval)))) }
            catch { return }
            self?.pulse()
        }
    }

    // Foreground and permitted background execution both use the same clock.
    // Timers may be suspended by iOS. Resuming checks one current sample only.
    private func pulse() {
        guard canSample else { return }
        guard loaded else { load(); return }
        let now = Date()
        let due = progress.sampledAt?.addingTimeInterval(AreaFix.interval) ?? now
        let next = max(due, lastTry?.addingTimeInterval(60) ?? due)
        if next > now { wake(in: next.timeIntervalSince(now)); return }
        guard !reading, saveTask == nil else { return }
        lastTry = now
        reading = true
        source?.request()
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.requestFailed()
        }
        flush()
    }

    private func cancelRequest() {
        timeout?.cancel()
        candidate = nil
        if reading { source?.cancelRequest() }
        reading = false
    }

    private func freshCandidate(at now: Date) -> AreaFix? {
        guard let candidate, (-5...180).contains(now.timeIntervalSince(candidate.sampledAt)) else { return nil }
        return candidate
    }

    func requestFailed() {
        guard reading else { return }
        if canSample, source?.status == permission, source?.reduced == reduced,
           let fallback = freshCandidate(at: Date()) {
            commit(fallback)
            return
        }
        cancelRequest()
        notice = "暂时没有新定位。下次可用时再记录。"
        wake(in: 60)
    }

    func accept(_ location: CLLocation, oneShot: Bool) {
        guard canSample, loaded, var since = enabledSince, saveTask == nil,
              !oneShot || reading else { return }
        // A cached fix from before this foreground session must not fill in time away.
        if !always {
            guard oneShot, let activeSince else { return }
            since = max(since, activeSince)
        }
        // For frequent movement callbacks do not even read the coordinates
        // until the next time slot opens. AreaFix also checks the source time.
        if !oneShot, !AreaFix.due(now: location.timestamp, previous: progress.sampledAt) { return }
        guard source?.status == permission, source?.reduced == reduced else { return }
        let now = Date()
        guard let fix = AreaFix(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                                accuracy: location.horizontalAccuracy, at: location.timestamp, now: now,
                                enabledSince: since, previous: progress.sampledAt) else {
            if oneShot { requestFailed() }
            return
        }
        // A coarse movement notification may arrive before the requested fix.
        // Give the one-shot request a chance, keeping the better error range.
        let best: AreaFix
        if let previous = freshCandidate(at: now), previous.uncertainty.upperBound < fix.uncertainty.upperBound {
            best = previous
        } else {
            best = fix
        }
        if !oneShot, !reduced, best.uncertainty.upperBound > Double(AreaGrid.current.meters) {
            if !reading { pulse() }
            if reading {
                candidate = best
                return
            }
        }
        commit(best)
    }

    private func commit(_ fix: AreaFix) {
        cancelRequest()
        beginBackgroundWork()
        saveTask = Task {
            do {
                let value = try await courier.enqueue(fix)
                guard !Task.isCancelled else { return }
                saveTask = nil
                progress = value
                notice = ""
                lastTry = nil
                schedule()
                wake(in: value.sampledAt?.addingTimeInterval(AreaFix.interval).timeIntervalSinceNow ?? AreaFix.interval)
                flush()
            } catch {
                guard !Task.isCancelled else { return }
                saveTask = nil
                notice = "手机队列写入未完成，将在下次定位时重试。"
                reportQueueIssue()
                wake(in: 60)
            }
            finishIfIdle()
        }
    }

    func flush() {
        guard permitted, loaded, !sending, saveTask == nil, progress.pending > 0 else { return }
        sending = true
        transfer = Task {
            do {
                let value = try await courier.flush()
                guard !Task.isCancelled else { return }
                progress = value
            } catch {
                guard !Task.isCancelled else { return }
                notice = "手机队列需要核对，已保留待传数据。"
                reportQueueIssue()
            }
            sending = false
            transfer = nil
            finishIfIdle()
        }
    }

    private func beginBackgroundWork() {
        guard backgroundID == .invalid else { return }
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "保存大概位置") { [weak self] in
            self?.endBackgroundWork()
        }
    }

    private func finishIfIdle() {
        if !sending && saveTask == nil { endBackgroundWork() }
    }

    private func endBackgroundWork() {
        if backgroundID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundID)
            backgroundID = .invalid
        }
    }

    func refreshInBackground() async -> Bool {
        guard permitted, always else { return true }
        schedule()
        pulse()
        flush()
        for _ in 0..<76 {
            if Task.isCancelled || !permitted || !always { return false }
            if readTask == nil && !reading && saveTask == nil && !sending {
                return loaded && progress.issue.isEmpty && notice.isEmpty
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
        }
        return false
    }
}
