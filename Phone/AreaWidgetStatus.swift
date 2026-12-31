import Foundation

/// The widget gets only a display state and the last verified Mac receipt time.
/// It has no access to the private queue, sample timestamps, or location cells.
struct AreaWidgetStatus: Codable, Equatable {
    enum Phase: String, Codable { case unknown, off, waiting, pending, confirmed, issue }
    let phase: Phase
    let receivedAt: Date?

    init(_ phase: Phase, receivedAt: Date? = nil) {
        self.phase = phase
        switch phase {
        case .unknown, .off, .waiting: self.receivedAt = nil
        case .pending, .confirmed, .issue: self.receivedAt = receivedAt
        }
    }

    private static let key = "steward.area.widget.v1"

    static func read(from defaults: UserDefaults? = UserDefaults(suiteName: SyncSnapshotStore.groupID)) -> Self {
        guard let data = defaults?.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self(.unknown) }
        return value
    }

    // Rechecking the same pending packet must not consume widget refreshes.
    func save(to defaults: UserDefaults? = UserDefaults(suiteName: SyncSnapshotStore.groupID)) -> Bool {
        guard let defaults, Self.read(from: defaults) != self,
              let data = try? JSONEncoder().encode(self) else { return false }
        defaults.set(data, forKey: Self.key)
        return true
    }
}
