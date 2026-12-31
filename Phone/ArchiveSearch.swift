import SwiftUI

/// One set of controls per navigation level. A result can only be shown for
/// the exact request (including record version) that created it.
struct ArchiveRequest: Equatable {
    enum Scope: Equatable {
        case all
        case collection(ArchiveCollection)
        case records(ArchiveCollection?, ArchiveCategory?, ArchiveMeasurement?)
    }

    let version: Int
    let filter: ArchiveBrowseFilter
    let scope: Scope

    struct Result {
        let request: ArchiveRequest
        let records: [ArchiveRecord]
        var folders: [ArchiveCollection: ArchiveFolderCount] = [:]
        var collections: [ArchiveCollection: [ArchiveRecord]] = [:]
        var groups: [ArchiveBrowseGroup] = []
    }

    func immediate(_ index: PhoneArchiveIndex) -> Result? {
        guard filter.isEmpty else { return nil }
        switch scope {
        case .all:
            return Result(request: self, records: index.sorted, folders: index.folders)
        case .records(nil, nil, nil):
            return Result(request: self, records: index.sorted)
        default:
            return nil
        }
    }

    func evaluate(_ index: PhoneArchiveIndex) throws -> Result {
        let folder: ArchiveCollection?
        switch scope {
        case .all: folder = nil
        case let .collection(collection): folder = collection
        case let .records(collection, _, _): folder = collection
        }
        var records = [ArchiveRecord]()
        let query = filter.query
        for (offset, record) in index.sorted.enumerated() {
            if offset.isMultiple(of: 64) { try Task.checkCancellation() }
            if let folder, record.browseCollection != folder { continue }
            if case let .records(_, category, measurement) = scope {
                if let category, category != record.browseCategory { continue }
                if let measurement, measurement != record.browseMeasurement { continue }
            }
            if filter.matches(record, query: query) { records.append(record) }
        }
        var result = Result(request: self, records: records)
        switch scope {
        case .all where query.isEmpty: result.folders = ArchiveFolderCount.totals(records)
        case .all: result.collections = Dictionary(grouping: records, by: \.browseCollection)
        case let .collection(collection) where query.isEmpty:
            result.groups = ArchiveBrowseGroup.make(collection: collection, records: records)
        default: break
        }
        return result
    }
}

@MainActor struct ArchiveSearch: DynamicProperty {
    @State private var match: ArchiveRequest.Result?

    func page(_ request: ArchiveRequest, index: PhoneArchiveIndex) -> ArchiveRequest.Result? {
        if match?.request == request { return match }
        return request.immediate(index)
    }

    func update(_ request: ArchiveRequest, index: PhoneArchiveIndex) async {
        guard !Task.isCancelled else { return }
        if request.immediate(index) != nil {
            if match != nil { match = nil }
            return
        }
        guard request != match?.request else { return }
        do {
            if !request.filter.query.isEmpty { try await Task.sleep(for: .milliseconds(80)) }
            let work = Task.detached(priority: .userInitiated) { try request.evaluate(index) }
            let result = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            try Task.checkCancellation()
            match = result
        } catch is CancellationError {
            // A new query or leaving this page superseded the work.
        } catch {
            assertionFailure("Unexpected archive search failure")
        }
    }
}
