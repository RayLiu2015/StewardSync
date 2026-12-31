#if os(macOS)
import Foundation
import Security

public struct VoiceInfo: Codable, Equatable, Sendable {
    public let createdAt: Date
    public let speechMS: Int
    public let examples: Int
    public func applies(to session: Session) -> Bool { session.started >= createdAt }
}

// Only one self profile. No path, clip ID, audio, other speaker's vector,
// decoded text or source identifier is saved in the Keychain item.
struct VoiceProfile: Codable, Equatable, Sendable {
    let info: VoiceInfo
    let version: Int
    let center: [Float]
    var valid: Bool {
        version == 1 && center.count == 256 && center.allSatisfy(\.isFinite) &&
        abs(VoiceMath.similarity(center,center)-1) < 0.001 && info.examples >= 2 &&
        info.speechMS >= 6000 && info.createdAt.timeIntervalSinceReferenceDate.isFinite
    }

    init(_ batches: [[VoiceObservation]], now: Date = Date()) throws {
        let spoken = batches.flatMap { $0 }.filter { $0.channel > 0 }
        let overlap = batches.flatMap { $0 }.filter { $0.channel == -1 }.reduce(0) { $0+$1.duration }
        let samples = spoken.filter { $0.duration >= 1500 && $0.vector != nil }
        let total = samples.reduce(0) { $0+$1.duration }
        // The local segmentation channel numbers reset for each clip.
        for batch in batches.flatMap({ Dictionary(grouping:$0,by:\.window).values }) {
            let byChannel = Dictionary(grouping:batch.filter { $0.channel > 0 },by:\.channel)
            let strong = byChannel.values.filter { $0.reduce(0) { $0 + $1.duration } >= 620 }
            guard strong.count < 2 else { throw VoiceIssue.multipleVoices }
        }
        guard overlap < max(300,total/30) else { throw VoiceIssue.multipleVoices }
        guard total >= 6000, samples.count >= 2 else { throw VoiceIssue.tooShort }
        let vectors = samples.compactMap(\.vector)
        guard vectors.allSatisfy({ $0.count == 256 && $0.allSatisfy(\.isFinite) }) else { throw VoiceIssue.invalidSample }
        let sum = vectors.reduce([Float](repeating:0,count:256)) { a,b in zip(a,b).map(+) }
        // Compare each example against the remaining examples. Self-inclusion
        // would inflate the score of a second speaker in a short enrollment.
        for v in vectors {
            guard let others = VoiceMath.unit(zip(sum,v).map(-)),
                  VoiceMath.similarity(v,others) >= 0.36 else { throw VoiceIssue.multipleVoices }
        }
        guard let unit = VoiceMath.unit(sum) else { throw VoiceIssue.invalidSample }
        center = unit
        info = VoiceInfo(createdAt:now,speechMS:total,examples:vectors.count)
        version = 1
    }

    func label(_ observation: VoiceObservation) -> VoiceLabel {
        guard observation.channel > 0, observation.duration >= 1200,
              let v = observation.vector, v.count == 256,
              abs(VoiceMath.similarity(v,v)-1) < 0.001 else { return .unknown }
        let score = VoiceMath.similarity(center,v)
        let short = observation.duration < 2050
        if score >= (short ? 0.62 : 0.52) { return .me }
        if score <= (short ? 0.13 : 0.23) { return .other }
        return .unknown
    }

    func classify(_ observations: [VoiceObservation]) -> [VoiceSpan] {
        var labels = observations.map(label)
        // If two distinct channels both match, the local evidence is
        // inconsistent. Avoid attributing both sides of a conversation to me.
        let mySpans = observations.indices.filter { labels[$0] == .me }
        for group in Dictionary(grouping:mySpans,by:{ observations[$0].window }).values {
            if Set(group.map { observations[$0].channel }).count > 1 {
                for i in group { labels[i] = .unknown }
            }
        }
        return zip(observations,labels).map { VoiceSpan($0.startMS,$0.endMS,$1) }
    }
}

protocol VoiceVault: Sendable {
    func load() throws -> VoiceProfile?
    func save(_ value: VoiceProfile, replacing: Bool) throws
    func remove() throws
}

/// Use the signed app's own access group, never the shared phone container or
/// the legacy synchronizing keychain. No fallback to a plaintext file.
struct LocalVoiceVault: VoiceVault {
    let service: String
    init(service: String = "org.stewardsync.mac.voice.v1") { self.service = service }
    private var query: [String:Any] {
        [kSecUseDataProtectionKeychain as String:true,
         kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:service,
         kSecAttrAccount as String:"own-voice",
         kSecAttrSynchronizable as String:false]
    }
    func load() throws -> VoiceProfile? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary,&result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data,
              let value = try? JSONDecoder().decode(VoiceProfile.self,from:bytes), value.valid
        else { throw VoiceIssue.storage }
        return value
    }
    func save(_ value: VoiceProfile, replacing: Bool) throws {
        guard value.valid else { throw VoiceIssue.invalidSample }
        let bytes = try JSONEncoder().encode(value)
        var attrs = query
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attrs[kSecAttrLabel as String] = "归集 · 腕记 · 我的声音"
        attrs[kSecValueData as String] = bytes
        var status = SecItemAdd(attrs as CFDictionary,nil)
        if status == errSecDuplicateItem {
            guard replacing else { throw VoiceIssue.alreadyEnrolled }
            status = SecItemUpdate(query as CFDictionary,[kSecValueData as String:bytes] as CFDictionary)
        }
        guard status == errSecSuccess, try load() == value else { throw VoiceIssue.storage }
    }
    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound, try load() == nil else {
            throw VoiceIssue.storage
        }
    }
}

public actor VoiceMatcher {
    public static let shared = VoiceMatcher()
    private let directory: URL?
    private let vault: any VoiceVault
    private var model: VoiceModel?

    init(directory: URL? = Bundle.main.url(forResource:"VoiceModels",withExtension:nil),
         vault: any VoiceVault = LocalVoiceVault()) {
        self.directory = directory
        self.vault = vault
    }

    public func info() throws -> VoiceInfo? {
        guard directory != nil else { throw VoiceIssue.unavailable }
        return try vault.load()?.info
    }
    public func forget() throws {
        try vault.remove()
        model = nil
    }
    private func network() throws -> VoiceModel {
        if let model { return model }
        guard let directory else { throw VoiceIssue.unavailable }
        let loaded = try VoiceModel(directory:directory)
        model = loaded
        return loaded
    }

    @discardableResult
    public func enroll(store: Archive, session: Session, clips: [Clip], replacing: Bool) throws -> VoiceInfo {
        let id = session.id
        let all = store.clips(id)
        guard !store.retiring(id), !store.deleted(id), !store.flag(id,"synthetic"),
              store.session(id) == session, session.complete(all), session.stopped,
              !clips.isEmpty, clips.count <= 8, Set(clips.map(\.sequence)).count == clips.count,
              clips.allSatisfy({ all.indices.contains($0.sequence) && all[$0.sequence] == $0 })
        else { throw VoiceIssue.invalidSample }
        if !replacing, try vault.load() != nil { throw VoiceIssue.alreadyEnrolled }
        let engine = try network()
        var batches = [[VoiceObservation]]()
        for clip in clips {
            try Task.checkCancellation()
            batches.append(try autoreleasepool {
                try engine.observations(VoiceModel.decode(store.audio(clip),clip:clip))
            })
        }
        let profile = try VoiceProfile(batches)
        try Task.checkCancellation()
        guard !store.retiring(id), !store.deleted(id), store.session(id) == session else { throw VoiceIssue.stale }
        try vault.save(profile,replacing:replacing)
        return profile.info
    }

    // A raw match can never update the enrollment. This prevents a wrong label
    // from accumulating another speaker's speech into the owner's reference.
    public func turns(store: Archive, clip: Clip, text: String, timed: TimedTranscript?,
                      using expected: VoiceInfo) throws -> [SpeakerTurn]? {
        guard !text.isEmpty, !store.retiring(clip.session), !store.deleted(clip.session),
              !store.flag(clip.session,"synthetic") else { return nil }
        guard let profile = try vault.load(), profile.info == expected else { throw VoiceIssue.stale }
        let engine = try network()
        return try autoreleasepool {
            let frames = try VoiceModel.decode(store.audio(clip),clip:clip)
            let observations = try engine.observations(frames)
            let spans = profile.classify(observations)
            return SpeakerAlignment.align(text,clip:clip,words:timed?.words ?? [],spans:spans)
        }
    }
}
#endif
