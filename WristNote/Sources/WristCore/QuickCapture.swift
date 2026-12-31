import Foundation

/// One in-memory request for a visible Watch screen. No request survives a relaunch.
public struct QuickCapture: Sendable {
    public enum State: Sendable { case idle, recording, busy }
    public enum Action: Sendable { case start, stop }
    public enum Activation: Sendable { case background, inactive, active }
    public struct Ticket: Hashable, Sendable {
        fileprivate let id = UUID()
        fileprivate let created: ContinuousClock.Instant
        public let action: Action
        public let pressed: Double
        public var deadline: ContinuousClock.Instant { created + .seconds(3) }
    }
    public enum Decision: Equatable { case ignore, manual, present }
    public private(set) var pending: Ticket?
    private var ignoreUntil: ContinuousClock.Instant?
    public init() {}

    public struct Conditions: Sendable {
        public let state: State
        public let enabled: Bool
        public let authorized: Bool
        public let application: Activation

        public init(state: State, enabled: Bool, authorized: Bool, application: Activation) {
            self.state = state
            self.enabled = enabled
            self.authorized = authorized
            self.application = application
        }
        fileprivate var action: Action? {
            // A foreground intent may arrive while the app is still inactive.
            // Only presentation is allowed then. Never queue a background action.
            guard enabled, application != .background else { return nil }
            switch state {
            case .idle: return authorized ? .start : nil
            case .recording: return .stop
            case .busy: return nil
            }
        }
    }

    public mutating func request(_ conditions: Conditions, pressed: Double,
                                 now: ContinuousClock.Instant = .now) -> Decision {
        guard conditions.state != .busy, pending == nil else { return .ignore }
        if let ignoreUntil, now < ignoreUntil { return .ignore }
        guard let action = conditions.action else { return .manual }
        pending = Ticket(created: now, action: action, pressed: pressed)
        return .present
    }

    public mutating func cancel() { pending = nil }

    /// Suppress a repeated delivery across a recording transition, including manual stops.
    public mutating func didTransition(_ action: Action, now: ContinuousClock.Instant = .now) {
        cancel()
        ignoreUntil = now + (action == .start ? .seconds(1) : .seconds(2))
    }

    public enum Outcome: Equatable { case wait, perform(Action), expired, cancelled, stale }

    /// Consume synchronously on the first active, bright presentation. An
    /// initial inactive state can wait, but no callback may reverse the action.
    public mutating func consume(_ ticket: Ticket, conditions: Conditions,
                                 screen: Activation, dimmed: Bool,
                                 now: ContinuousClock.Instant = .now) -> Outcome {
        guard ticket == pending else { return .stale }
        guard now >= ticket.created, now < ticket.deadline else {
            cancel()
            return .expired
        }
        guard !dimmed, screen != .background, conditions.action == ticket.action else {
            cancel()
            return .cancelled
        }
        guard screen == .active, conditions.application == .active else { return .wait }
        cancel()
        return .perform(ticket.action)
    }
}
