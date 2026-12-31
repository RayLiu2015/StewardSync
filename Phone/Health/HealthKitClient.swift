import Foundation
import HealthKit

struct AnchoredChangeSet {
    let added: [HKSample]
    let deleted: [HKDeletedObject]
    let newAnchor: HKQueryAnchor
}

final class HealthKitClient {
    static let shared = HealthKitClient()

    let store = HKHealthStore()

    var isAvailable: Bool {
#if targetEnvironment(simulator)
        false
#else
        HKHealthStore.isHealthDataAvailable()
#endif
    }

    func requestAuthorization(for metrics: Set<HealthMetric>) async throws {
        let readTypes = Set(metrics.flatMap(\.authorizationTypes))
        guard !readTypes.isEmpty else { return }
        try await store.requestAuthorization(toShare: [], read: readTypes)
    }

    func authorizationRequestStatus(for metrics: Set<HealthMetric>) async throws -> HKAuthorizationRequestStatus {
        let readTypes = Set(metrics.flatMap(\.authorizationTypes))
        return try await withCheckedThrowingContinuation { continuation in
            store.getRequestStatusForAuthorization(toShare: [], read: readTypes) { status, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: status) }
            }
        }
    }

    func anchoredChanges(for metric: HealthMetric, anchor: HKQueryAnchor?, from startDate: Date) async throws -> AnchoredChangeSet {
        guard let sampleType = metric.objectType else { throw BridgeSyncError.unsupportedMetric(metric.title) }
        let predicate = HKQuery.predicateForSamples(withStart: startDate, end: nil, options: .strictStartDate)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: sampleType,
                predicate: predicate,
                anchor: anchor,
                limit: HKObjectQueryNoLimit
            ) { _, samples, deleted, newAnchor, error in
                if let error { continuation.resume(throwing: error); return }
                guard let newAnchor else {
                    continuation.resume(throwing: BridgeSyncError.missingAnchor(metric.title))
                    return
                }
                continuation.resume(returning: AnchoredChangeSet(added: samples ?? [], deleted: deleted ?? [], newAnchor: newAnchor))
            }
            store.execute(query)
        }
    }

    func cumulativeValue(for metric: HealthMetric, start: Date, end: Date) async throws -> Double? {
        guard let type = metric.objectType as? HKQuantityType, let unit = metric.quantityUnit else {
            throw BridgeSyncError.unsupportedMetric(metric.title)
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate, .strictEndDate])
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: predicate, options: .cumulativeSum) { _, statistics, error in
                do {
                    try Self.validateCumulativeQueryError(error)
                    continuation.resume(returning: statistics?.sumQuantity()?.doubleValue(for: unit))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            store.execute(query)
        }
    }

    // HealthKit uses errorNoData for a valid statistics query with no matching samples.
    // Absence is not zero and does not establish whether read permission was granted.
    static func validateCumulativeQueryError(_ error: Error?) throws {
        guard let error else { return }
        let nsError = error as NSError
        if nsError.domain == HKErrorDomain && nsError.code == HKError.Code.errorNoData.rawValue { return }
        throw error
    }

    func sleepSamples(start: Date, end: Date) async throws -> [HKCategorySample] {
        guard let type = HealthMetric.sleep.objectType as? HKCategoryType else { return [] }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: [sort]) { _, samples, error in
                if let error { continuation.resume(throwing: error); return }
                continuation.resume(returning: samples as? [HKCategorySample] ?? [])
            }
            store.execute(query)
        }
    }

    func enableBackgroundDelivery(for metrics: Set<HealthMetric>) async {
        let types = Set(metrics.flatMap(\.backgroundDeliveryTypes))
        var failed = false
        for type in types {
            let enabled: Bool = await withCheckedContinuation { continuation in
                store.enableBackgroundDelivery(for: type, frequency: .hourly) { success, error in
                    continuation.resume(returning: success && error == nil)
                }
            }
            if !enabled { failed = true }
        }
        SyncSnapshotStore.shared.update { $0.backgroundRegistrationFailed = failed }
    }
}

enum BridgeSyncError: LocalizedError {
    case healthKitUnavailable
    case noMetricsSelected
    case unsupportedMetric(String)
    case missingAnchor(String)
    case invalidSample(String)
    case emptyExport

    var errorDescription: String? {
        switch self {
        case .healthKitUnavailable: "当前设备不支持 HealthKit。请在 iPhone 真机上使用。"
        case .noMetricsSelected: "请至少选择一项需要同步的指标。"
        case .unsupportedMetric(let name): "暂时无法处理指标：\(name)"
        case .missingAnchor(let name): "HealthKit 未返回 \(name) 的增量位置。"
        case .invalidSample(let name): "HealthKit 样本缺少 \(name) 所需的数据。"
        case .emptyExport: "没有新数据需要导出。"
        }
    }
}
