import Foundation

func verifyAreas(_ base: URL) throws {
    let fm = Storage.fm
    let now = Date(timeIntervalSince1970: 1_766_949_000)
    let zone = TimeZone(secondsFromGMT: 8 * 3600)!
    let start = now.addingTimeInterval(-1200)
    func sample(_ dt: Double, _ prev: Date? = nil, _ accuracy: Double = 503.5) -> AreaFix? {
        let date = now.addingTimeInterval(dt)
        return AreaFix(latitude: 0.00001234, longitude: 0.00012345, accuracy: accuracy,
                       at: date, now: date, enabledSince: start, previous: prev, zone: zone)
    }
    let fix = sample(0)!
    check(sample(599, now) == nil && sample(600, now) != nil && sample(8700, now) != nil,
          "间隔满十分钟才记录，错过的时段不补点")
    check(sample(-1201) == nil && sample(0, nil, -1) == nil && sample(0, nil, .nan) == nil &&
          sample(0, nil, 8000)?.uncertainty == .km10, "忽略授权前与无效读数，保留系统误差分档")
    for delta: Double in [-181, 6] {
        check(AreaFix(latitude: 0, longitude: 0, accuracy: 5, at: now.addingTimeInterval(delta),
                      now: now, enabledSince: start, previous: nil) == nil, "拒收过期或未来的缓存位置")
    }
    check(AreaCell(latitude: .nan, longitude: 1) == nil && AreaCell(latitude: 91, longitude: 0) == nil &&
          AreaCell(latitude: 90, longitude: 180) == AreaCell(latitude: 90, longitude: -180) &&
          AreaCell(latitude: -90, longitude: -180)!.valid(in: .current), "网格涵盖两极、经度换日线与非法输入")
    check(fix.schema == .hundredMeters && fix.schema.rawValue == 3 && fix.schema.meters == 100 &&
          AreaFix.interval == 600 && fix.cell == AreaCell(latitude: 0.0006, longitude: 0.0007) &&
          fix.cell != AreaCell(latitude: 0.0006, longitude: 0.0012) &&
          AreaCell(latitude: 0.0006, longitude: 0.0007, grid: .halfKilometer) ==
          AreaCell(latitude: 0.0006, longitude: 0.0012, grid: .halfKilometer),
          "新记录使用 100 米网格，能区分同一旧网格中的相邻两格")
    for grid in [AreaGrid.kilometer, .halfKilometer, .hundredMeters] {
        let height = 20_015_000.0 / Double(grid.rows)
        let sizes = [-85.0, -60, -23, 0, 25, 60, 85].map { latitude in
            let cell = AreaCell(latitude: latitude, longitude: -180, grid: grid)!
            let angle = ((Double(cell.row) + 0.5) / Double(grid.rows) - 0.5) * .pi
            let width = 40_030_000.0 * cos(angle) / Double(grid.columns(cell.row))
            return cell.valid(in: grid) && abs(width - Double(grid.meters)) < 1 && height == Double(grid.meters)
        }
        check(sizes.allSatisfy { $0 }, "从赤道到高纬度核对网格边长约 \(grid.label)")
    }
    check(sample(0, nil, 0)?.uncertainty == .m100 && sample(0, nil, 100)?.uncertainty == .m100 &&
          sample(0, nil, 100.01)?.uncertainty == .m500 && sample(0, nil, 500)?.uncertainty == .m500 &&
          sample(0, nil, 500.01)?.uncertainty == .km1 && sample(0, nil, 1000)?.uncertainty == .km1 &&
          sample(0, nil, 1000.01)?.uncertainty == .km3 && sample(0, nil, 10001)?.uncertainty == .wider,
          "新记录最细误差档为 100 米，保留更大误差的实际分档")
    let nearby = AreaFix(latitude: 0.0008, longitude: 0.0007, accuracy: 4, at: now, now: now,
                         enabledSince: start, previous: nil, zone: zone)
    check(nearby == sample(0, nil, 99), "同格同时刻的 4 米与 99 米读数保存为同一条信息")
    let centres = (0..<20).map { i in
        AreaCell(latitude: (Double(i) + 0.5) * 180 / Double(AreaGrid.current.rows), longitude: 0)!
            .center(in: .current)
    }
    check(Set(centres).count == centres.count, "100 米邻格不会因中心坐标取整而重合")
    let utc = ISO8601DateFormatter().date(from: "2024-02-29T16:35:10Z")!
    let leap = AreaFix(latitude: 1, longitude: 2, accuracy: 200, at: utc, now: utc, enabledSince: utc,
                       previous: nil, zone: zone)!
    let west = AreaFix(latitude: 1, longitude: 2, accuracy: 200, at: utc, now: utc, enabledSince: utc,
                       previous: nil, zone: TimeZone(secondsFromGMT: -10*3600)!)!
    check(leap.localDay == "2024-03-01" && west.localDay == "2024-02-29", "闰日和跨时区按采集地日期归档")
    let json = String(decoding: try AreaWire.encode(fix), as: UTF8.self)
    check(!json.contains("latitude") && !json.contains("longitude") && !json.contains("12345") && !json.contains("503.5"),
          "仅编码网格、时间、时区和误差档，不保留原坐标")
    let extra = Data((String(json.dropLast()) + ",\"latitude\":0}").utf8)
    check(fails { _ = try AreaWire.decode(AreaFix.self, from: extra) }, "拒绝携带额外原始位置字段")
    let future = Data(json.replacingOccurrences(of: #""schema":3"#, with: #""schema":4"#).utf8)
    let mismatched = Data(json.replacingOccurrences(of: #""schema":3"#, with: #""schema":2"#).utf8)
    let invalid = try AreaWire.decode(AreaFix.self, from: mismatched)
    check(fails { _ = try AreaWire.decode(AreaFix.self, from: future) } && !invalid.valid(now: now),
          "拒绝未知版本或与版本不符的网格索引")
    try verifyAreaUpgrade(base: base, tooSoon: sample(599)!, newFix: sample(600, now, 340)!)
    let key = Parcel.RecipientIdentity()
    let receiver = AreaReceiver(Receiver(base: base, cloud: base.appendingPathComponent("StewardInbox"), secret: key))
    let archive = receiver.archive
    let cloud = try Storage.directory(receiver.cloud, create: true)
    let phone = try Storage.directory(base.appendingPathComponent("phone-areas"), create: true)
    let queue = AreaQueue(folder: phone, recipient: key.publicKey)
    let empty = try archive.days()
    check(empty.isEmpty && !fm.fileExists(atPath: base.appendingPathComponent("Archive/locations").path),
          "空目录检查不生成位置档案")
    _ = try queue.enqueue(fix)
    let queued = try queue.enqueue(fix)
    var cursor = 0
    check(queued.pending == 1 && (fails { _ = try queue.deliver(to: base.appendingPathComponent("missing"), cursor: &cursor) }),
          "重复采样合并，离线保留手机队列")
    try fm.removeItem(at: phone.appendingPathComponent("progress.json"))
    let restarted = AreaQueue(folder: phone, recipient: key.publicKey)
    let rebuilt = try restarted.progress()
    check(rebuilt.pending == 1 && rebuilt.sampledAt == fix.sampledAt, "手机在写入密文后中断也能从待传记录恢复采集时刻")
    let waiting = try restarted.deliver(to: cloud, cursor: &cursor)
    let path = try fm.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil).first!
    let id = path.deletingPathExtension().lastPathComponent
    let sealed = try Data(contentsOf: path)
    let receipt = cloud.appendingPathComponent(id + ".ack")
    check(waiting.pending == 1 && sealed.range(of: Data("sampledAt".utf8)) == nil &&
          fails { _ = try AreaWire.open(sealed, id: id, secret: Parcel.RecipientIdentity(), now: now) },
          "离线恢复只投递密文，其他密钥无法解密")
    let fake = AreaWire.Ack(id: id, at: now, key: Data(repeating: 0, count: 32))
    try Storage.write(AreaWire.encode(fake), receipt)
    let refused = try queue.deliver(to: cloud, cursor: &cursor)
    check(refused.pending == 1 && refused.receivedAt == nil && !refused.issue.isEmpty, "伪造回执不能清空待发送记录")
    try fm.removeItem(at: receipt)
    var damaged = sealed
    damaged[damaged.endIndex - 2] ^= 1
    try damaged.write(to: path)
    let bad = try receiver.receive()
    check(bad.failed == 1 && !fm.fileExists(atPath: receipt.path) && fm.fileExists(atPath: path.path),
          "损坏包原地保留，不归档不回执")
    try sealed.write(to: path)
    let first = try receiver.receive()
    let local = try archive.latest()!
    check(first.latest == local && local.fix == fix && local.fix.localDay == fix.localDay &&
          !fm.fileExists(atPath: path.path), "按采集地日期归档，回读核验后清理中转包")
    let file = base.appendingPathComponent("Archive/locations/\(fix.localDay)/\(id).json")
    let original = try Data(contentsOf: file)
    try fm.removeItem(at: receipt)
    _ = try queue.deliver(to: cloud, cursor: &cursor)
    try Storage.write(AreaWire.encode(fake), receipt)
    try fm.removeItem(at: path)
    let invalidProof = try queue.deliver(to: cloud, cursor: &cursor)
    check(invalidProof.pending == 1 && fm.fileExists(atPath: path.path), "回执损坏时重送同一份密文，等待 Mac 再次核验")
    let duplicate = try receiver.receive()
    let unchanged = try Data(contentsOf: file)
    check(duplicate.latest == local && unchanged == original, "遗失回执可重发，保留第一次接收时间和原件")
    try fm.removeItem(at: receipt)
    try Data("conflict".utf8).write(to: file)
    _ = try queue.deliver(to: cloud, cursor: &cursor)
    let conflict = try receiver.receive()
    check(conflict.failed == 1 && !fm.fileExists(atPath: receipt.path) &&
          fails { _ = try archive.records(on: "../") }, "冲突保留双方，拒绝目录越界")
    try original.write(to: file)
    _ = try receiver.receive()
    let confirmed = try queue.deliver(to: cloud, cursor: &cursor)
    check(confirmed.pending == 0 && confirmed.receivedAt == local.receivedAt && confirmed.confirmedSample == fix.sampledAt &&
          !fm.fileExists(atPath: receipt.path), "手机验证回执时间后清理队列，未留下坐标历史")
    for i in 1...144 { _ = try queue.enqueue(sample(Double(i * 600))!) }
    for _ in 0..<12 {
        _ = try queue.deliver(to: cloud, cursor: &cursor)
        _ = try receiver.receive()
    }
    let final = try queue.progress()
    let count = try archive.days().reduce(0) { try $0 + archive.records(on: $1).count }
    let latest = try archive.latest()
    check(final.pending == 0 && count == 145 && latest?.fix == sample(86400) && final.confirmedSample == latest?.fix.sampledAt,
          "一天 144 次跨日合成积压分批送达，乱序回执不倒退")
    let restored = try Storage.directory(base.appendingPathComponent("recovery"), create: true)
    let restoredRoot = try Storage.directory(restored.appendingPathComponent("Archive"), create: true)
    try fm.copyItem(at: archive.directory()!, to: restoredRoot.appendingPathComponent("locations"))
    let restoredArchive = AreaArchive(base: restored)
    let restoredCount = try restoredArchive.days().reduce(0) { try $0 + restoredArchive.records(on: $1).count }
    let restoredLatest = try restoredArchive.latest()
    check(restoredCount == count && restoredLatest == latest, "隔离副本恢复复核所有编号、网格、采集与回执时间")
    let corrupt = phone.appendingPathComponent("9999999999-unreadable.pending")
    try Storage.write(Data("damaged".utf8), corrupt)
    _ = try queue.enqueue(sample(87000)!)
    let partiallyValid = try queue.deliver(to: cloud, cursor: &cursor)
    let newResult = try receiver.receive()
    let partial = try queue.deliver(to: cloud, cursor: &cursor)
    check(!partiallyValid.issue.isEmpty && partial.pending == 1 && newResult.latest?.fix == sample(87000)
          && fm.fileExists(atPath: corrupt.path), "手机端单个损坏包不影响后续合成定位及回执")
    let block = try Storage.directory(base.appendingPathComponent("block"), create: true)
    let group = try Storage.directory(block.appendingPathComponent("Archive"), create: true)
    let exposed = try Storage.directory(group.appendingPathComponent("locations"), create: true)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exposed.path)
    check(fails { _ = try AreaArchive(base: block).store(id: id, fix: fix, now: now) }, "向其他本机用户开放的目录禁止写入位置")
    try fm.removeItem(at: exposed)
    try fm.createSymbolicLink(at: group.appendingPathComponent("locations"), withDestinationURL: phone)
    check(fails { _ = try AreaArchive(base: block).store(id: id, fix: fix, now: now) }, "拒绝符号链接替换归档目录")
}

private func verifyAreaUpgrade(base: URL, tooSoon: AreaFix, newFix: AreaFix) throws {
    // Canonical bytes and checksum generated with the unmodified build 107 on synthetic input.
    let bytes = Data(#"{"entry":{"fix":{"cell":{"column":20015,"row":10007},"sampledAt":"2025-12-28T19:10:00Z","schema":1,"uncertainty":"km1","utcOffsetMinutes":480},"gridCenterWGS84":"0.000°, 0.004°","receivedAt":"2025-12-28T19:12:00Z","source":"StewardSync.iPhone.grid-km.v1","transportSHA256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"sha256":"85a02e5266eb5668a058274ff6b40eae1d912f76ca2d2a7ebca2c3d226ba9a32"}"#.utf8)
    let old = try AreaWire.decode(AreaRecord.self, from: bytes)
    let mixed = try Storage.directory(base.appendingPathComponent("mixed"), create: true)
    _ = try Storage.directory(mixed.appendingPathComponent("Archive"), create: true)
    let history = AreaArchive(base: mixed)
    let legacy = try history.store(id: old.id, fix: old.fix, now: old.receivedAt)
    let oldPath = mixed.appendingPathComponent("Archive/locations/\(old.fix.localDay)/\(old.id).json")
    let preserved = try Data(contentsOf: oldPath)
    let invalidQuality = try AreaWire.decode(AreaFix.self, from: Data(String(decoding: AreaWire.encode(old.fix), as: UTF8.self)
        .replacingOccurrences(of: #""km1""#, with: #""m500""#).utf8))
    check(old == legacy && old.fix.schema == .kilometer && old.entry.gridMeters == nil && preserved == bytes &&
          old.fix.uncertainty.label(for: old.fix.schema) == "约 1 公里内" && !invalidQuality.valid(now: newFix.sampledAt),
          "旧版 1 公里记录原件、网格中心、误差和校验值全部保留")
    // Build 114, synthetic point and time identical to the v1 fixture above.
    let halfBytes = Data(#"{"entry":{"fix":{"cell":{"column":40030,"row":20015},"sampledAt":"2025-12-28T19:10:00Z","schema":2,"uncertainty":"m500","utcOffsetMinutes":480},"gridCenterWGS84":"0.002°, 0.002°","gridMeters":500,"receivedAt":"2025-12-28T19:12:00Z","source":"StewardSync.iPhone.grid-500m.v2","transportSHA256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},"sha256":"a8c02db69cff0173630549bfd1200ab2ac022cd46cb66879735abffde1e2bc95"}"#.utf8)
    let half = try AreaWire.decode(AreaRecord.self, from: halfBytes)
    let savedHalf = try history.store(id: half.id, fix: half.fix, now: half.receivedAt)
    let halfPath = oldPath.deletingLastPathComponent().appendingPathComponent(half.id + ".json")
    let current = try history.store(id: String(repeating: "c", count: 64), fix: newFix, now: newFix.sampledAt)
    let records = try history.records(on: old.fix.localDay, now: newFix.sampledAt)
    let originalHalf = try Data(contentsOf: halfPath)
    check(savedHalf == half && originalHalf == halfBytes && half.fix.schema == .halfKilometer &&
          half.entry.gridMeters == 500 && half.fix.uncertainty == .m500 &&
          half.fix.uncertainty.label(for: half.fix.schema) == "约 500 米内",
          "旧版 500 米记录的原件、中心、误差档和校验值不变")
    check(records.count == 3 && records.first == current && records.contains(old) && records.contains(half) &&
          current.fix.schema == .hundredMeters && current.entry.gridMeters == 100 &&
          current.entry.source == "StewardSync.iPhone.grid-100m.v3" &&
          current.entry.gridCenterWGS84 == "0.0004°, 0.0004°" &&
          current.fix.uncertainty.label(for: current.fix.schema) == "100–500 米",
          "同日混合读取三种网格，新记录保留独立的边长、中心和系统误差")
    for previous in [old.fix, half.fix] {
        let finer = String(decoding: try AreaWire.encode(previous), as: UTF8.self)
            .replacingOccurrences(of: previous.uncertainty.rawValue, with: "m100")
        let impossible = try AreaWire.decode(AreaFix.self, from: Data(finer.utf8))
        check(!impossible.valid(now: newFix.sampledAt), "旧网格不接受新版的 100 米误差档")
    }

    // Even a recomputed checksum cannot change a version's declared resolution.
    let wrongGrid = AreaRecord.Entry(source: half.entry.source, transportSHA256: half.id, fix: half.fix,
                                     gridCenterWGS84: half.entry.gridCenterWGS84, gridMeters: 1000,
                                     receivedAt: half.receivedAt)
    let altered = String(decoding: halfBytes, as: UTF8.self)
        .replacingOccurrences(of: #""gridMeters":500"#, with: #""gridMeters":1000"#)
        .replacingOccurrences(of: half.sha256, with: AreaWire.digest(try AreaWire.encode(wrongGrid)))
    try Data(altered.utf8).write(to: halfPath)
    check(fails { _ = try history.records(on: old.fix.localDay) }, "拒绝校验值重算但网格边长与版本冲突的记录")

    for previous in [old.fix, half.fix] {
        try verifyPendingUpgrade(base: base, previous: previous, tooSoon: tooSoon, newFix: newFix)
    }
}

private func verifyPendingUpgrade(base: URL, previous: AreaFix, tooSoon: AreaFix, newFix: AreaFix) throws {
    let root = try Storage.directory(base.appendingPathComponent("upgrade-\(previous.schema.rawValue)"), create: true)
    _ = try Storage.directory(root.appendingPathComponent("Archive"), create: true)
    let key = Parcel.RecipientIdentity()
    let receiver = AreaReceiver(Receiver(base: root, cloud: root.appendingPathComponent("StewardInbox"), secret: key))
    let cloud = try Storage.directory(receiver.cloud, create: true)
    let folder = try Storage.directory(root.appendingPathComponent("phone"), create: true)
    let queue = AreaQueue(folder: folder, recipient: key.publicKey)
    _ = try queue.enqueue(previous)
    let restarted = AreaQueue(folder: folder, recipient: key.publicKey)
    let early = try restarted.enqueue(tooSoon)
    let due = try restarted.enqueue(newFix)
    var cursor = 0
    _ = try restarted.deliver(to: cloud, cursor: &cursor)
    let delivery = try receiver.receive()
    let confirmed = try restarted.deliver(to: cloud, cursor: &cursor)
    let saved = try receiver.archive.records(on: previous.localDay)
    let remaining = try Storage.fm.contentsOfDirectory(atPath: cloud.path)
    check(early.pending == 1 && due.pending == 2 && delivery.failed == 0 && saved.map(\.fix) == [newFix, previous] &&
          confirmed.pending == 0 && confirmed.confirmedSample == newFix.sampledAt && remaining.isEmpty,
          "升级时沿用十分钟间隔，\(previous.schema.label)待传包和新 100 米密文共用队列，两条回执均核验成功")
}
