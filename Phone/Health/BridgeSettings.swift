import Foundation
import HealthKit

final class BridgeSettings {
    static let shared = BridgeSettings()

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var selectedMetrics: Set<HealthMetric> {
        get {
            guard let data = defaults.data(forKey: Keys.selectedMetrics),
                  let values = try? decoder.decode([HealthMetric].self, from: data) else {
                return Set(HealthMetric.allCases.filter(\.defaultSelected))
            }
            return Set(values)
        }
        set {
            defaults.set(try? encoder.encode(newValue.sorted { $0.rawValue < $1.rawValue }), forKey: Keys.selectedMetrics)
        }
    }

    var historyWindow: HistoryWindow {
        get { HistoryWindow(rawValue: defaults.integer(forKey: Keys.historyWindow)) ?? .ninetyDays }
        set { defaults.set(newValue.rawValue, forKey: Keys.historyWindow) }
    }

    var initialHistoryStart: Date? {
        get { defaults.object(forKey: Keys.initialHistoryStart) as? Date }
        set { defaults.set(newValue, forKey: Keys.initialHistoryStart) }
    }

    var lastSuccessfulSyncAt: Date? {
        get { defaults.object(forKey: Keys.lastSuccessfulSyncAt) as? Date }
        set { defaults.set(newValue, forKey: Keys.lastSuccessfulSyncAt) }
    }

    var permissionRequested: Bool {
        get { defaults.bool(forKey: Keys.permissionRequested) }
        set { defaults.set(newValue, forKey: Keys.permissionRequested) }
    }

    func dailyCursor(for metric: HealthMetric) -> Date? {
        defaults.object(forKey: Keys.dailyCursorPrefix + metric.rawValue) as? Date
    }

    func setDailyCursor(_ date: Date, for metric: HealthMetric) {
        defaults.set(date, forKey: Keys.dailyCursorPrefix + metric.rawValue)
    }

    func anchor(for metric: HealthMetric) -> HKQueryAnchor? {
        guard let data = defaults.data(forKey: Keys.anchorPrefix + metric.rawValue) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    func setAnchor(_ anchor: HKQueryAnchor, for metric: HealthMetric) throws {
        let data = try NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
        defaults.set(data, forKey: Keys.anchorPrefix + metric.rawValue)
    }

    func exportedEventIDs(for metric: HealthMetric) -> Set<String> {
        Set(defaults.stringArray(forKey: Keys.exportedIDsPrefix + metric.rawValue) ?? [])
    }

    func setExportedEventIDs(_ ids: Set<String>, for metric: HealthMetric) {
        defaults.set(ids.sorted(), forKey: Keys.exportedIDsPrefix + metric.rawValue)
    }

    func resetIncrementalState() {
        for metric in HealthMetric.allCases {
            defaults.removeObject(forKey: Keys.dailyCursorPrefix + metric.rawValue)
            defaults.removeObject(forKey: Keys.anchorPrefix + metric.rawValue)
            defaults.removeObject(forKey: Keys.exportedIDsPrefix + metric.rawValue)
        }
        initialHistoryStart = nil
        lastSuccessfulSyncAt = nil
    }

    private enum Keys {
        static let selectedMetrics = "bridge.selectedMetrics"
        static let historyWindow = "bridge.historyWindow"
        static let initialHistoryStart = "bridge.initialHistoryStart"
        static let lastSuccessfulSyncAt = "bridge.lastSuccessfulSyncAt"
        static let permissionRequested = "bridge.permissionRequested"
        static let dailyCursorPrefix = "bridge.dailyCursor."
        static let anchorPrefix = "bridge.anchor."
        static let exportedIDsPrefix = "bridge.exportedEventIDs."
    }
}
