import Foundation

/// A single, in-memory interruption of an existing recording. The audio
/// session can be returned before the writer has finished sealing the tail.
public struct CaptureInterruption: Sendable {
    public enum Event: Sendable {
        case sealed(success: Bool)
        case recommendation(resume: Bool)
        case timeout
    }
    public enum Decision: Equatable, Sendable { case wait, pause, resume, ignore }
    public static let limit = Duration.seconds(60)
    public let id = UUID()
    private let deadline: ContinuousClock.Instant
    private var sealed = false
    private var recommended = false
    private var finished = false

    public init(now: ContinuousClock.Instant = .now) {
        deadline = now + Self.limit
    }

    public mutating func receive(_ event: Event, for id: UUID,
                                 now: ContinuousClock.Instant = .now) -> Decision {
        guard self.id == id, !finished else { return .ignore }
        switch event {
        case .sealed(true): sealed = true
        case .recommendation(true): recommended = true
        case .timeout, .sealed(false), .recommendation(false):
            finished = true
            return .pause
        }
        guard now < deadline else {
            finished = true
            return .pause
        }
        guard sealed && recommended else { return .wait }
        finished = true
        return .resume
    }
}
