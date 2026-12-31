import Foundation

struct AreaProgress: Codable, Equatable {
    var sampledAt: Date?
    var receivedAt: Date?
    var confirmedSample: Date?
    var pending = 0
    var issue = ""

    // Counts and transient network errors are recomputed, never used for recovery.
    private enum CodingKeys: CodingKey { case sampledAt, receivedAt, confirmedSample }
}

/// All calls are serialized by the phone's courier. Only encrypted pending files
/// and times are stored. A queue is independent of both HealthKit and the share group.
struct AreaQueue {
    let folder: URL
    let recipient: Parcel.Public
    private var state: URL { folder.appendingPathComponent("progress.json") }

    private func files() throws -> [URL] {
        try Storage.fm.contentsOfDirectory(atPath: Storage.directory(folder).path)
            .filter { !$0.hasPrefix(".") && $0.hasSuffix(".pending") }
            .sorted().map { folder.appendingPathComponent($0) }
    }

    private func load(_ url: URL) throws -> AreaWire.Pending {
        let packet = try AreaWire.decode(AreaWire.Pending.self, from: AreaWire.read(url))
        guard url.lastPathComponent == filename(packet), packet.receiptKey.count == 32 else { throw ParcelIssue.invalid }
        return packet
    }

    private func filename(_ packet: AreaWire.Pending) -> String {
        "\(Int64(packet.sampledAt.timeIntervalSince1970))-\(packet.id).pending"
    }

    func progress() throws -> AreaProgress {
        try progress(files())
    }

    private func progress(_ queue: [URL]) throws -> AreaProgress {
        var result = Storage.fm.fileExists(atPath: state.path)
            ? try AreaWire.decode(AreaProgress.self, from: AreaWire.read(state)) : AreaProgress()
        // If the process stopped just after committing a packet, it still counts.
        for last in queue.reversed() {
            guard let packet = try? load(last) else {
                result.issue = "有待传密文需要核对，已保留原件"
                continue
            }
            result.sampledAt = max(result.sampledAt ?? packet.sampledAt, packet.sampledAt)
            break
        }
        result.pending = queue.count
        return result
    }

    private func save(_ progress: AreaProgress) throws {
        try Storage.write(AreaWire.encode(progress), state)
    }

    func enqueue(_ fix: AreaFix) throws -> AreaProgress {
        var current = try progress()
        guard AreaFix.due(now: fix.sampledAt, previous: current.sampledAt) else { return current }
        let packet = try AreaWire.seal(fix, to: recipient)
        let url = folder.appendingPathComponent(filename(packet))
        try Task.checkCancellation()
        try Storage.write(AreaWire.encode(packet), url)
        current.sampledAt = fix.sampledAt
        current.pending += 1
        try save(current)
        return current
    }

    // A missing receipt, an offline Mac or a delayed download never drops a sample.
    // Rotate the starting point so that a broken delivery cannot starve newer ones.
    func deliver(to cloud: URL, cursor: inout Int, limit: Int = 48) throws -> AreaProgress {
        let queue = try files()
        var current = try progress(queue)
        guard !queue.isEmpty else { return current }
        _ = try Storage.directory(cloud)
        let first = cursor % queue.count
        var failed = 0
        for offset in 0..<min(limit, queue.count) {
            try Task.checkCancellation()
            let index = (first + offset) % queue.count
            let url = queue[index]
            cursor = index + 1
            do {
                let packet = try load(url)
                let id = packet.id
                let receipt = cloud.appendingPathComponent(id + ".ack")
                let target = cloud.appendingPathComponent(id + ".area")
                let fm = Storage.fm
                var retry = false
                if fm.fileExists(atPath: receipt.path) {
                    #if os(iOS)
                    if (try? receipt.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?
                        .ubiquitousItemDownloadingStatus == .notDownloaded {
                        try? fm.startDownloadingUbiquitousItem(at: receipt)
                        continue
                    }
                    #endif
                    if let ack = try? AreaWire.decode(AreaWire.Ack.self, from: AreaWire.read(receipt)),
                       ack.matches(id: id, key: packet.receiptKey) {
                        if current.confirmedSample == nil || current.confirmedSample! < packet.sampledAt {
                            current.receivedAt = ack.receivedAt
                            current.confirmedSample = packet.sampledAt
                        }
                        try save(current)
                        try fm.removeItem(at: url)
                        current.pending -= 1
                        try? fm.removeItem(at: receipt)
                        continue
                    }
                    // Preserve the invalid receipt, but replay the same encrypted packet
                    // so the Mac can recheck the original and issue a valid receipt.
                    retry = true
                    failed += 1
                }
                #if os(iOS)
                if fm.fileExists(atPath: cloud.appendingPathComponent("." + id + ".ack.icloud").path) {
                    try? fm.startDownloadingUbiquitousItem(at: receipt)
                    continue
                }
                #endif
                guard !fm.fileExists(atPath: target.path) else { continue }
                var coordination: NSError?
                var failure: Error?
                NSFileCoordinator().coordinate(writingItemAt: target, options: [], error: &coordination) { path in
                    do {
                        try Task.checkCancellation()
                        if !fm.fileExists(atPath: path.path) && (retry || !fm.fileExists(atPath: receipt.path)) {
                            try Storage.write(packet.sealed, path)
                        }
                    } catch { failure = error }
                }
                if let coordination { throw coordination }
                if let failure { throw failure }
            } catch { failed += 1 }
        }
        try Task.checkCancellation()
        if failed > 0 { current.issue = "\(failed) 条传输或回执待核对，密文已保留" }
        return current
    }
}
