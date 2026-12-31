import SwiftUI
import AVFoundation
import WatchKit
import AppIntents
import WristCore
import OSLog

// A short, bounded assertion covers sealing and CloudKit handoff after the
// microphone is released. Never block the main actor or the audio queue.
private final class SealWindow {
    private let done = DispatchSemaphore(value:0)
    init() {
        let signal = done
        ProcessInfo.processInfo.performExpiringActivity(withReason:"保存腕记并提交待传片段") { expired in
            if expired { signal.signal(); return }
            _ = signal.wait(timeout:.now() + 20)
        }
    }
    deinit { done.signal() }
}

@MainActor final class Recorder: ObservableObject {
    static let shared = Recorder()
    enum Phase: String { case idle="准备就绪", asking="准备麦克风", recording="录音中", interrupted="系统音频中断", paused="已暂停", closing="正在保存", ended="已停止" }
    @Published var phase: Phase = .idle
    @Published private(set) var waitingForFrame = false
    @Published var stats = Stats()
    @Published var status = ""
    @Published var input = "等待手表输入"
    @Published var delivery = "仅保存在手表"
    @Published var stopRequested = false
    @Published private(set) var quickCapture = QuickCapture()
    @Published private(set) var quickDiagnostics = QuickCaptureDiagnostic.load()
    private var quickStartAwaitingFrame: Double?
    @Published private(set) var homeID = UUID()
    static let quickKey = "allowQuickCapture"
    private let engine = AVAudioEngine()
    private let audio = AVAudioSession.sharedInstance()
    private var changedRecordingHaptics = false
    private var hapticReset: Task<Void, Never>?
    private var pipe: Pipe?
    private var tapInstalled = false
    private var store: Archive?
    @Published var queueCount = 0
    @Published var batteryNotice = ""
    @Published var records = [Session]()
    @Published var inflight = false
    private var syncing = false, again = false
    private var retry:Task<Void,Never>?
    private var attempts = 0
    private var nextRefresh: Date?
    private var sealWindow: SealWindow?
    private let transferLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "org.example.stewardsync.watch", category: "transfer")
    private var observers = [NSObjectProtocol]()
    private var stall: Task<Void,Never>?
    private var interruption: CaptureInterruption?
    private var interruptionTimeout: Task<Void,Never>?
    private var routeCheck: Task<Void,Never>?
    private var inputUID: String?
    private var cloud: PrivateSync?
    var idle: Bool { phase == .idle || phase == .ended }
    private var automaticRoute: String? { UserDefaults.standard.string(forKey:"automaticRoute") }
    var mode: String {
        CaptureDestination.mode(cloud:PrivateSync.configured, pinned:automaticRoute != nil,
                                previous:UserDefaults.standard.string(forKey:"destination"))
    }
    var interval: Double {
        !PrivateSync.configured && automaticRoute == nil && UserDefaults.standard.bool(forKey:"economy") ? 180 : 60
    }
    private var previousUploads: Task<Void,Never>?
    private var enrollment: Task<Void,Never>?

    private init() {
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        do {
            let archive = try Archive(Archive.base)
            store = archive
            let n = archive.recover()
            if n > 0 { status = "发现 \(n) 处待检查片段" }
            else if archive.sessions().contains(where:{ !$0.stopped }) { status = "上次未正常结束，已保留封口片段" }
            if PrivateSync.configured {
                let service = PrivateSync(store:archive)
                cloud = service
                delivery = "私人 iCloud · 每分钟同步"
                // A cold launch can render the home screen while the watch
                // is still inactive, without ever producing an active scene.
                // Replay sealed data only. No capture or pairing from here.
                Task {
                    guard await service.hasPendingUpload() else { return }
                    requestBackfill()
                    guard !syncing, idle else { return }
                    sealWindow = SealWindow()
                    sync()
                }
            } else if automaticRoute != nil { delivery = "自动同步到 Mac" }
            if !PrivateSync.configured, !acceptEnrollment(), CommandLine.arguments.contains("--enroll-mac") {
                try WatchEnrollment.prepare()
                delivery = "正在连接这台 Mac"
                enrollment = Task { [weak self] in
                    for _ in 0..<120 {
                        try? await Task.sleep(for:.seconds(1))
                        guard let self, !Task.isCancelled else { return }
                        if self.acceptEnrollment() { self.sync(); return }
                    }
                }
            }
        } catch { status = store == nil ? "本地存储不可用，请解锁或检查空间" : "配对未完成，请解锁后重试" }
        refresh()
        let center = NotificationCenter.default
        var names = [AVAudioSession.routeChangeNotification, AVAudioSession.mediaServicesWereResetNotification]
        if #available(watchOS 27, *) {
            names += [AVAudioSession.didBecomeInactiveNotification, AVAudioSession.resumptionRecommendationNotification]
        } else {
            names.append(AVAudioSession.interruptionNotification)
        }
        for name in names {
            observers.append(center.addObserver(forName:name,object:nil,queue:.main) { [weak self] event in
                MainActor.assumeIsolated { self?.audioEvent(event) }
            })
        }
        // A shortcut can arrive before the SwiftUI window mounts. Losing
        // focus invalidates that request even if its view never appeared.
        for name in [WKApplication.willResignActiveNotification, WKApplication.didEnterBackgroundNotification] {
            observers.append(center.addObserver(forName:name,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelQuickCapture(reason: .left) }
            })
        }
    }

    private func audioEvent(_ event: Notification) {
        guard phase == .recording || phase == .interrupted else { return }
        let info = event.userInfo
        if event.name == AVAudioSession.routeChangeNotification {
            guard let code = info?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue:code) else { return }
            switch reason {
            case .newDeviceAvailable, .oldDeviceUnavailable: break
            case .noSuitableRouteForCategory, .routeConfigurationChange:
                // Route notifications can precede the interruption, or follow
                // reactivation after the original microphone has returned.
                guard phase == .recording else { return }
                routeCheck?.cancel()
                routeCheck = Task { [weak self] in
                    do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
                    guard let self, self.phase == .recording else { return }
                    if self.inputUID == nil || self.inputUID != self.audio.currentRoute.inputs.first?.uid || !self.engine.isRunning {
                        self.end(false, reason:"音频输入已变化，请检查后点继续")
                    }
                }
                return
            default: return
            }
            end(false, reason:"音频设备变化，请检查后点继续")
        } else if event.name == AVAudioSession.mediaServicesWereResetNotification {
            end(false, reason:"音频服务已重置，请点继续")
        } else if #available(watchOS 27, *) {
            if event.name == AVAudioSession.didBecomeInactiveNotification {
                guard let context = info?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
                      context.source == .system else { return }
                systemInterrupted(eligible:context.interruptionContext?.reason == .default)
            } else if let id = interruption?.id {
                let context = info?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                resolve(.recommendation(resume:context?.recommendation == .shouldResume), id:id)
            }
        } else {
            guard let type = info?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            if type == AVAudioSession.InterruptionType.began.rawValue {
                let reason = info?[AVAudioSessionInterruptionReasonKey] as? UInt
                systemInterrupted(eligible:reason == nil || reason == AVAudioSession.InterruptionReason.default.rawValue)
            } else if type == AVAudioSession.InterruptionType.ended.rawValue, let id = interruption?.id {
                let options = AVAudioSession.InterruptionOptions(rawValue:info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                resolve(.recommendation(resume:options.contains(.shouldResume)), id:id)
            }
        }
    }

    private func systemInterrupted(eligible: Bool) {
        guard eligible, phase == .recording, let pipe else {
            end(false, reason:"系统已中断录音，请点继续")
            return
        }
        let pending = CaptureInterruption()
        interruption = pending
        phase = .interrupted
        status = "等待系统释放麦克风，允许后自动续录"
        // The OS has already deactivated the session. Don't opt out of its end notification.
        protectSeal()
        releaseMic(deactivate:false)
        pipe.close(final:false, interruption:true) { [weak self] success in
            if !success { self?.sealWindow = nil }
            self?.resolve(.sealed(success:success), id:pending.id)
        }
        interruptionTimeout = Task { [weak self] in
            do { try await Task.sleep(for:CaptureInterruption.limit) } catch { return }
            self?.resolve(.timeout, id:pending.id)
        }
    }

    private func cancelRecovery() {
        interruptionTimeout?.cancel()
        interruptionTimeout = nil
        interruption = nil
    }

    private func resolve(_ event: CaptureInterruption.Event, id: UUID) {
        guard phase == .interrupted, let decision = interruption?.receive(event, for:id),
              decision != .wait, decision != .ignore else { return }
        cancelRecovery()
        // A pending stop keeps its foreground confirmation. Canceling it
        // never suffices to start the microphone again.
        if quickCapture.pending?.action == .stop || stopRequested {
            status = "续录已取消"
            return
        }
        guard decision == .resume,
              stats.issue == nil, pipe != nil, let store,
              AVAudioApplication.shared.recordPermission == .granted else {
            end(false, reason:stats.issue ?? "系统中断后未续录，请点继续")
            return
        }
        // Only this notification path can resume an existing live session.
        // Never request permission, create a session or retry on foreground.
        phase = .asking
        status = ""
        activate(store:store, resume:true, pressed:Pipe.now, recovering:true)
    }

    @discardableResult
    private func acceptEnrollment() -> Bool {
        guard !PrivateSync.configured, idle, let store else { return false }
        do {
            guard try WatchEnrollment.accept(in:store) else { return false }
            enrollment?.cancel()
            delivery = "自动同步到 Mac"
            refresh()
            return true
        } catch {
            status = "配对未完成，请解锁后重试"
            return false
        }
    }
    func foreground() {
        acceptEnrollment()
        if idle || phase == .paused { sync() }
    }

    func refresh() {
        guard let store else { return }
        Task {
            let summary = await Task.detached(priority:.utility) {
                let sessions = store.sessions()
                let n = sessions.reduce(0) { count,s in
                    let route = (try? String(contentsOf:store.folder(s.id).appendingPathComponent("route"),encoding:.utf8)) ?? "local"
                    guard route != "local", !store.retiring(s.id) else { return count }
                    return count + store.clips(s.id).filter { !store.has($0,route == "cloud" ? "cloud":"direct") }.count
                }
                return (sessions,n)
            }.value
            records = summary.0; queueCount = summary.1
        }
    }
    func audioExpired(_ s:Session) -> Bool { store?.audioExpired(s.id) == true }
    func erase(_ s:Session) {
        guard idle,!syncing,previousUploads == nil,let store else { return }
        do { try store.remove(s.id); refresh(); status = "已删除本表记录" }
        catch { status = "删除未完成" }
    }
    private var quickConditions: QuickCapture.Conditions {
        let state: QuickCapture.State
        switch phase {
        case .idle, .ended: state = store == nil ? .busy : .idle
        case .recording, .interrupted: state = .recording
        case .asking, .closing, .paused: state = .busy
        }
        let application: QuickCapture.Activation
        switch WKApplication.shared().applicationState {
        case .active: application = .active
        case .inactive: application = .inactive
        default: application = .background
        }
        return .init(state: state,
                     enabled: UserDefaults.standard.bool(forKey: Self.quickKey),
                     authorized: AVAudioApplication.shared.recordPermission == .granted,
                     application: application)
    }

    private func noteQuick(_ stage: QuickCaptureDiagnostic.Stage, since pressed: Double = Pipe.now) {
        let entry = QuickCaptureDiagnostic(stage: stage, elapsedMS: max(0, Int((Pipe.now - pressed) * 1000)))
        quickDiagnostics = [entry] + quickDiagnostics.prefix(QuickCaptureDiagnostic.limit - 1)
        QuickCaptureDiagnostic.save(quickDiagnostics)
    }

    func openCapture(quick: Bool) {
        if quick {
            if let old = quickCapture.pending, ContinuousClock.now >= old.deadline {
                cancelQuickCapture(reason: .expired)
            }
            let conditions = quickConditions
            switch quickCapture.request(conditions, pressed: Pipe.now) {
            case .ignore:
                noteQuick(conditions.state == .busy ? .busy : .repeated)
                return
            case .manual:
                if !conditions.enabled {
                    noteQuick(.disabled)
                    status = "快捷开录未开启"
                } else if !conditions.authorized && idle {
                    noteQuick(.denied)
                    status = "请先在手表上授权麦克风"
                } else {
                    noteQuick(.left)
                    status = "请在前台手动开始"
                }
                if conditions.state == .recording { status = "仍在录音，请点停止" }
                if idle { WKInterfaceDevice.current().play(.failure) }
            case .present:
                guard let ticket = quickCapture.pending else { return }
                // Bound the request even if the window never appears.
                // An old timer cannot cancel a new press.
                Task { [weak self] in
                    do { try await Task.sleep(until: ticket.deadline, clock: .continuous) }
                    catch { return }
                    self?.cancelQuickCapture(ticket, reason: .expired)
                }
            }
        } else {
            cancelQuickCapture()
        }
        // A shortcut can arrive while settings or history is on top.
        homeID = UUID()
    }

    func updateQuickCapture(_ ticket: QuickCapture.Ticket, scene: ScenePhase, dimmed: Bool) {
        let screen: QuickCapture.Activation
        switch scene {
        case .active: screen = .active
        case .inactive: screen = .inactive
        default: screen = .background
        }
        let conditions = quickConditions
        switch quickCapture.consume(ticket, conditions: conditions, screen: screen, dimmed: dimmed) {
        case .stale: break
        case .wait: noteQuick(.waiting, since: ticket.pressed)
        case .cancelled:
            let reason: QuickCaptureDiagnostic.Stage
            if dimmed { reason = .dimmed }
            else if screen == .background || conditions.application == .background { reason = .left }
            else if !conditions.enabled { reason = .disabled }
            else if ticket.action == .start && !conditions.authorized { reason = .denied }
            else { reason = .changed }
            quickCancelled(ticket, reason: reason)
        case .expired: quickCancelled(ticket, reason: .expired)
        case .perform(.start):
            // The gate just checked foreground, opt-in and existing permission.
            // Don't cross an async boundary between that decision and activation.
            guard let store, idle else {
                quickCancelled(ticket, reason: .changed)
                return
            }
            prepareStart(resume: false)
            quickStartAwaitingFrame = ticket.pressed
            activate(store: store, resume: false, pressed: ticket.pressed)
        case .perform(.stop):
            noteQuick(.stop, since: ticket.pressed)
            end(true)
        }
    }

    func cancelQuickCapture(_ expected: QuickCapture.Ticket? = nil,
                            reason: QuickCaptureDiagnostic.Stage = .cancelled) {
        guard let ticket = quickCapture.pending, expected == nil || ticket == expected else { return }
        quickCapture.cancel()
        quickCancelled(ticket, reason: reason)
    }

    private func quickCancelled(_ ticket: QuickCapture.Ticket, reason: QuickCaptureDiagnostic.Stage) {
        noteQuick(reason, since: ticket.pressed)
        if idle && ticket.action == .start {
            status = reason == .cancelled ? "已取消开录" : "未开录 · " + reason.rawValue
            if reason != .cancelled { WKInterfaceDevice.current().play(.failure) }
        }
        if phase == .recording { status = "仍在录音，请点停止" }
        if phase == .interrupted { end(false, reason:"已暂停，请点继续或停止") }
    }

    private func prepareStart(resume: Bool) {
        phase = .asking; status = ""
        if !resume { stats = Stats() }
    }

    func start() async {
        guard (idle || phase == .paused), let store, quickCapture.pending == nil else { return }
        let pressed = Pipe.now
        let resume = phase == .paused
        prepareStart(resume: resume)
        guard await AVAudioApplication.requestRecordPermission() else {
            status = "未授权，请在设置中允许腕记使用麦克风"
            phase = resume ? .paused : .idle; return
        }
        activate(store:store, resume:resume, pressed:pressed)
    }

    // This audio-session setting also lets system sounds through. Limit it
    // to startup, and never make recording depend on haptic support.
    private func prepareStartHaptic() {
        guard WKApplication.shared().applicationState == .active,
              !audio.allowHapticsAndSystemSoundsDuringRecording else { return }
        do {
            try audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
            changedRecordingHaptics = true
        } catch { /* Still start the microphone. */ }
    }

    private func playStartHaptic() {
        guard WKApplication.shared().applicationState == .active else {
            restoreRecordingHaptics()
            return
        }
        WKInterfaceDevice.current().play(.start)
        guard changedRecordingHaptics else { return }
        hapticReset = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            self?.restoreRecordingHaptics()
        }
    }

    private func restoreRecordingHaptics() {
        hapticReset?.cancel()
        hapticReset = nil
        guard changedRecordingHaptics else { return }
        do {
            try audio.setAllowHapticsAndSystemSoundsDuringRecording(false)
            changedRecordingHaptics = false
        } catch { /* Retry on microphone release if the session was busy. */ }
    }

    private func activate(store:Archive, resume:Bool, pressed:Double, recovering:Bool = false) {
        do {
            if recovering {
                guard resume, pipe != nil, inputUID != nil else { throw Failure.unavailable }
            } else {
                guard WKApplication.shared().applicationState == .active else { throw Failure.unavailable }
            }
            try audio.setCategory(.record,mode:.default)
            prepareStartHaptic()
            try audio.setActive(true)
            let port = audio.currentRoute.inputs.first
            guard !recovering || port?.uid == inputUID else { throw Failure.unavailable }
            inputUID = port?.uid
            let mic = engine.inputNode
            let format = mic.outputFormat(forBus:0)
            guard format.sampleRate >= 8000, format.channelCount > 0, !format.isInterleaved,
                  format.commonFormat == .pcmFormatFloat32 else { throw Failure.invalid }
            input = "\(audio.currentRoute.inputs.first?.portType.rawValue ?? "输入") · \(Int(format.sampleRate)) Hz"
            if !resume {
                let defaults = UserDefaults.standard
                let id = UUID(uuidString:defaults.string(forKey:"source") ?? "") ?? UUID()
                defaults.set(id.uuidString,forKey:"source")
                let p = try Pipe(store:store,source:id,pressed:pressed,interval:interval)
                pipe = p
                var route = mode
                if mode == "direct" {
                    guard let pinned = automaticRoute ?? Pair.read()?.route else { throw Failure.unavailable }
                    route = pinned
                }
                try Data(route.utf8).write(to:store.folder(p.slicer.session.id).appendingPathComponent("route"),options:.atomic)
                p.output = { [weak self,weak p] next,flush in
                    DispatchQueue.main.async {
                        guard let self, self.pipe === p else { return }
                        if self.waitingForFrame && next.frames > self.stats.frames && next.issue == nil {
                            self.waitingForFrame = false
                            if let pressed = self.quickStartAwaitingFrame {
                                self.quickStartAwaitingFrame = nil
                                self.noteQuick(.started, since: pressed)
                            }
                            self.playStartHaptic()
                        }
                        if self.stats.count != next.count { self.refresh() }
                        let level = WKInterfaceDevice.current().batteryLevel
                        self.batteryNotice = (level >= 0 && level <= 0.15) ? "电量不足 15%，建议停止保存" : ""
                        self.stats = next
                        if let issue = next.issue {
                            self.status = issue
                            if self.phase == .recording || self.phase == .interrupted { self.end(false,reason:issue) }
                        }
                        if flush { self.sync() }
                    }
                }
            }
            guard let pipe else { throw Failure.invalid }
            let inputID = pipe.openInput()
            mic.installTap(onBus:0,bufferSize:2048,format:format) { [weak pipe] in pipe?.tap($0,$1,input:inputID) }
            tapInstalled = true
            engine.prepare(); try engine.start()
            waitingForFrame = true
            phase = .recording
            if !recovering { quickCapture.didTransition(.start) }
            delivery = mode == "cloud" ? "私人 iCloud · 每分钟同步" :
                       mode == "local" ? "仅手表 · 不上传" : "每 \(Int(interval/60)) 分钟同步"
            stall = Task { [weak self] in
                while let self, self.phase == .recording {
                    let frames = self.stats.frames
                    try? await Task.sleep(for:.seconds(6))
                    guard !Task.isCancelled else { break }
                    if self.phase == .recording && self.stats.frames == frames {
                        self.end(false,reason:"未收到新音频，请检查输入"); break
                    }
                }
            }
        } catch {
            releaseMic(failure: .failed)
            phase = pipe == nil ? .idle : .paused
            status = recovering ? "未能恢复原麦克风，请点继续" : "请解锁并打开腕记，检查麦克风和存储后重试"
        }
    }
    private func releaseMic(deactivate:Bool = true, failure: QuickCaptureDiagnostic.Stage = .noFrames) {
        waitingForFrame = false
        routeCheck?.cancel()
        stall?.cancel(); engine.stop()
        if tapInstalled { engine.inputNode.removeTap(onBus:0); tapInstalled = false }
        if deactivate { try? audio.setActive(false) }
        restoreRecordingHaptics()
        if let pressed = quickStartAwaitingFrame {
            quickStartAwaitingFrame = nil
            noteQuick(failure, since: pressed)
            WKInterfaceDevice.current().play(.failure)
        }
    }
    func mark() { if phase == .recording { pipe?.mark() } }
    func end(_ final:Bool,reason:String = "") {
        guard phase == .recording || phase == .interrupted || (phase == .paused && final),let pipe else { return }
        cancelRecovery()
        quickCapture.cancel()
        stopRequested = false
        protectSeal()
        phase = .closing; releaseMic(); status = reason
        pipe.close(final:final) { [weak self] success in
            guard let self else { return }
            if !success { self.sealWindow = nil }
            if final && success {
                self.quickCapture.didTransition(.stop)
                self.phase = .ended; self.pipe = nil
                WKInterfaceDevice.current().play(.stop)
            } else { self.phase = .paused }
        }
    }
    private func protectSeal() {
        if mode == "cloud" {
            sealWindow = SealWindow()
            transferLog.info("seal requested")
        }
        requestBackfill()
    }
    private func requestBackfill() {
        guard PrivateSync.configured || automaticRoute != nil, nextRefresh.map({ $0 > Date() }) != true else { return }
        let when = Date().addingTimeInterval(15 * 60)
        nextRefresh = when
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate:when,
            userInfo:"WristNote.retry" as NSString) { error in
            if error != nil { Task { @MainActor in
                if self.nextRefresh == when { self.nextRefresh = nil }
                self.transferLog.notice("background request declined")
            } }
        }
    }

    func backfill() async {
        nextRefresh = nil
        guard PrivateSync.configured || automaticRoute != nil else { return }
        // Install the fallback before awaiting I/O: watchOS may suspend this
        // refresh without ever returning to the bottom of the loop.
        if let cloud, await cloud.hasPendingUpload() { requestBackfill() }
        sync()
        // Keep the refresh alive until the current bounded batch completes.
        while syncing && !Task.isCancelled {
            try? await Task.sleep(for:.milliseconds(150))
        }
        if syncing || attempts > 0 { requestBackfill() }
    }
    // Old sessions have a pinned destination. Never delay the new iCloud
    // queue on an unreachable LAN, or send new cloud sessions to the LAN.
    private func finishPreviousUploads(_ store: Archive) {
        guard previousUploads == nil, let pair = Pair.read(),
              automaticRoute == nil || pair.route == automaticRoute else { return }
        previousUploads = Task {
            defer { previousUploads = nil; refresh() }
            do {
                if try await Direct(store:store,pair:pair).upload() > 0 { requestBackfill() }
            } catch { requestBackfill() }
        }
    }
    func sync() {
        guard let store, mode != "local" else { return }
        guard !syncing else { again = true; return }
        syncing = true; inflight = true; retry?.cancel()
        // Each pass owns only the window for the audio already sealed when
        // that pass began. A stop during another upload queues a separate pass.
        let window = sealWindow
        sealWindow = nil
        let target = mode
        delivery = "正在同步"
        Task {
            defer { withExtendedLifetime(window) {} }
            if target == "cloud", let cloud {
                transferLog.info("checking upload queue")
                let result = await cloud.upload()
                if result.retryAfter != nil {
                    transferLog.notice("upload deferred")
                } else {
                    transferLog.info("upload pass returned")
                }
                delivery = result.message
                if result.more { again = true }
                if let wait = result.retryAfter {
                    requestBackfill()
                    retry = Task {
                        do { try await Task.sleep(for:.seconds(wait)) } catch { return }
                        if mode == target { sync() }
                    }
                }
                if idle && !result.more && result.retryAfter == nil {
                    await cloud.pruneConfirmedWatchCopies()
                    finishPreviousUploads(store)
                }
            } else if target == "direct", let pair = Pair.read(),
                      automaticRoute == nil || pair.route == automaticRoute {
                do {
                    let pending = try await Direct(store:store,pair:pair).upload()
                    attempts = 0
                    delivery = pending == 0 ? "Mac 自动同步 · 无积压" : "Mac 同步中 · 待传 \(pending) 段"
                    if pending > 0 { again = true }
                    else if idle {
                        await Task.detached(priority:.background) { store.pruneDirectWatchCopies() }.value
                    }
                } catch {
                    delivery = "直连未确认 · 本地排队"
                    requestBackfill()
                    attempts = min(attempts + 1,6)
                    let wait = pow(2,Double(attempts)) + Double.random(in:0...3)
                    retry = Task {
                        try? await Task.sleep(for:.seconds(wait))
                        if !Task.isCancelled && mode == target { sync() }
                    }
                }
            } else { delivery = "已保留，解锁后补传"; requestBackfill() }
            syncing = false; inflight = false; refresh()
            if again { again = false; sync() }
        }
    }
}

@main struct WatchMain: App {
    @StateObject var recorder = Recorder.shared
    @AppStorage("destination") var destination = "local"
    @AppStorage("automaticRoute") var automaticRoute = ""
    @State var code = ""
    @State var pairing = ""
    @State private var deletion:Session?
    @AppStorage("economy") var economy = false
    @Environment(\.scenePhase) var scene
    @Environment(\.isLuminanceReduced) var dimmed
    var body: some Scene {
        WindowGroup {
            Group {
                if let ticket = recorder.quickCapture.pending {
                    QuickCaptureScreen(recorder: recorder, ticket: ticket)
                        .id(ticket)
                } else {
                    home.id(recorder.homeID)
                }
            }
            .background(Color.black.ignoresSafeArea())
            .onChange(of: scene) { old, new in
                if new == .background || (old == .active && new != .active) {
                    recorder.cancelQuickCapture(reason: .left)
                }
                if new == .active { recorder.foreground() }
            }
            .onAppear { if scene == .active { recorder.foreground() } }
            .onChange(of: dimmed) { _, reduced in
                if reduced { recorder.cancelQuickCapture(reason: .dimmed) }
                else if scene == .active && recorder.idle && !recorder.inflight &&
                            recorder.queueCount > 0 && PrivateSync.configured {
                    recorder.sync()
                }
            }
        }
        .backgroundTask(.appRefresh("WristNote.retry")) {
            await Recorder.shared.backfill()
        }
    }

    private var home: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing:6) {
                    let s = recorder.stats
                    let active = recorder.phase == .recording
                    RecordingHeader(phase: active && recorder.waitingForFrame ? "等候音频" : recorder.phase.rawValue,
                                    idle: recorder.idle, active: active, elapsedMS: s.ms,
                                    delivery: recorder.delivery + (recorder.queueCount > 0 ? " · 待传 \(recorder.queueCount)" : ""),
                                    dimmed: dimmed)
                    if !recorder.batteryNotice.isEmpty { Text(recorder.batteryNotice).font(.caption2).foregroundStyle(WatchStyle.amber) }
                    if !recorder.status.isEmpty { Text(recorder.status).font(.caption).foregroundStyle(WatchStyle.amber) }
                    if recorder.idle {
                        Button("开始记录") { Task { await recorder.start() } }.tint(WatchStyle.coral)
                            .handGestureShortcut(.primaryAction, isEnabled: scene == .active && !dimmed)
                        Text("手表麦克风 · 点停止结束").font(.caption2)
                            .foregroundStyle(WatchStyle.muted).multilineTextAlignment(.center)
                        NavigationLink("快捷录音") { QuickSettings() }
                        if !PrivateSync.configured && automaticRoute.isEmpty {
                            NavigationLink("同步方式") {
                                List {
                                    Button("仅存手表") { destination = "local"; recorder.delivery = "仅保存在手表" }
                                    Section("指定 Mac 直连") {
                                        Text("仅在可信网络使用。配对后新录音、标记发往该 Mac。")
                                        SecureField("配对码",text:$code)
                                        Button("配对并启用") {
                                            defer { code = "" }
                                            do {
                                                let receiver = try Pair(code:code)
                                                try receiver.save()
                                                pairing = "已选择 " + receiver.host
                                                destination = "direct"; recorder.delivery = pairing
                                            } catch { pairing = "配对码错误或钥匙串不可用" }
                                        }
                                        Text(pairing)
                                    }
                                    Toggle("省电 · 每 3 分钟",isOn:$economy)
                                }
                            }
                        }
                        if PrivateSync.configured || (destination != "local" && automaticRoute.isEmpty) {
                            Button("重试待传") { recorder.sync() }
                        }
                        NavigationLink("本地记录 · \(recorder.records.count)") {
                            List {
                                Text("原声保留一个月，未确认送达的录音继续保留。").font(.footnote).foregroundStyle(.secondary)
                                ForEach(recorder.records,id:\.id) { item in
                                    VStack(alignment:.leading) {
                                        Text(item.started.formatted())
                                        if recorder.audioExpired(item) {
                                            Text("原声已到期").foregroundStyle(.secondary)
                                        } else {
                                            Text(item.stopped ? "已停止 · \((item.lastSequence ?? -1)+1) 段" : "清单未封口")
                                        }
                                        Button("删除本表副本",role:.destructive) { deletion = item }.disabled(recorder.inflight)
                                    }
                                }
                            }.alert("包括未同步音频。确定删除这场本表记录？",isPresented:Binding(get:{deletion != nil},set:{if !$0 { deletion = nil }})) {
                                Button("取消",role:.cancel) {}
                                Button("删除",role:.destructive) { if let deletion { recorder.erase(deletion) } }
                            }
                        }
                    } else if recorder.phase == .interrupted {
                        Button("保持暂停") { recorder.end(false) }
                        Button("停止") { recorder.end(true) }.tint(WatchStyle.coral)
                    } else if active || recorder.phase == .paused {
                        HStack {
                            Button("标记 \(s.marks)") { recorder.mark() }.tint(WatchStyle.mint).disabled(!active)
                            Button(active ? "暂停":"继续") {
                                if active { recorder.end(false) } else { Task { await recorder.start() } }
                            }
                        }
                        Button("停止") { recorder.end(true) }.tint(WatchStyle.coral)
                    }
                    NavigationLink("诊断") {
                        List {
                            Text(recorder.input); Text("首帧 \(s.firstMS) ms")
                            Text("实收 \(s.frames) 帧"); Text("已存 \(s.saved) ms · \(s.count) 段")
                            Text("最大缺口 \(s.gap) ms"); Text(recorder.delivery); Text(recorder.status)
                            Text("电量 \(Int(WKInterfaceDevice.current().batteryLevel*100))%")
                            if !recorder.quickDiagnostics.isEmpty {
                                Section("快捷录音 · 最近在前") {
                                    ForEach(recorder.quickDiagnostics.indices, id: \.self) { index in
                                        let entry = recorder.quickDiagnostics[index]
                                        Text("\(entry.stage.rawValue) · \(entry.elapsedMS) ms")
                                    }
                                }
                            }
                        }
                    }
                }
            }.alert("停止本次记录？",isPresented:$recorder.stopRequested) {
                Button("停止") { recorder.end(true) }
                Button("取消",role:.cancel) {
                    if recorder.phase == .interrupted { recorder.end(false, reason:"已暂停，请点继续") }
                }
            }
        }
    }
}
struct OpenCapture: AppIntent {
    static var title: LocalizedStringResource = "打开腕记开始页"
    static var openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult {
        Recorder.shared.openCapture(quick: false)
        return .result()
    }
}
struct OpenStop: AppIntent {
    static var title: LocalizedStringResource = "打开腕记停止确认"
    static var openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult {
        Recorder.shared.cancelQuickCapture()
        if !Recorder.shared.idle { Recorder.shared.stopRequested = true }
        return .result()
    }
}
struct MarkMoment: AppIntent {
    static var title: LocalizedStringResource = "腕记标记重点"
    @MainActor func perform() async throws -> some IntentResult {
        Recorder.shared.mark(); return .result()
    }
}
struct WristShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent:OpenQuickCapture(),phrases:["用\(.applicationName)快速录音"],shortTitle:"腕记快速录音",systemImageName:"mic.circle.fill")
        AppShortcut(intent:OpenCapture(),phrases:["打开\(.applicationName)录音页"],shortTitle:"打开开始页",systemImageName:"mic")
        AppShortcut(intent:OpenStop(),phrases:["打开\(.applicationName)停止确认"],shortTitle:"停止确认",systemImageName:"stop.circle")
        AppShortcut(intent:MarkMoment(),phrases:["在\(.applicationName)标记重点"],shortTitle:"标记重点",systemImageName:"bookmark")
    }
}
