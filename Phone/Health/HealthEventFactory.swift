import Foundation
import HealthKit

enum HealthEventFactory {
    static func dailyQuantity(metric: HealthMetric, value: Double, start: Date, end: Date, recordedAt: Date, publish: Bool) -> VitaHealthEvent {
        let dateKey = VitaDate.dateKey(start)
        return VitaHealthEvent(
            id: VitaIdentifier.dailyEvent(metric: metric.rawValue, dateKey: dateKey),
            eventType: "measurement",
            occurredAt: VitaDate.string(end.addingTimeInterval(-1)),
            occurredAtPrecision: "day",
            recordedAt: VitaDate.string(end),
            source: VitaSource(title: "Apple Health \(metric.title)", sourceRef: metric.sourceReference),
            deviceContext: VitaDeviceContext(
                sourceDevice: "Apple Health（聚合）",
                sourceApp: "健康",
                startTime: VitaDate.string(start),
                endTime: VitaDate.string(end.addingTimeInterval(-1)),
                aggregationMethod: "sum",
                sampleCount: nil
            ),
            facts: [VitaFact(domain: "body", name: metric.factName, metricID: metric.metricID, value: .number(round(value, places: metric == .steps ? 0 : 2)), unit: metric.vitaUnit, publish: publish)],
            publicSummary: VitaPublicSummary(title: metric.title, summary: "Apple Health 按日汇总记录。")
        )
    }

    static func quantitySample(metric: HealthMetric, sample: HKQuantitySample, recordedAt: Date, publish: Bool) throws -> VitaHealthEvent {
        guard let unit = metric.quantityUnit else { throw BridgeSyncError.invalidSample(metric.title) }
        let value = sample.quantity.doubleValue(for: unit)
        return VitaHealthEvent(
            id: VitaIdentifier.sampleEvent(metric: metric.rawValue, uuid: sample.uuid),
            eventType: "measurement",
            occurredAt: VitaDate.string(sample.startDate),
            occurredAtPrecision: "exact",
            recordedAt: VitaDate.string(sample.endDate),
            source: VitaSource(title: "Apple Health \(metric.title)", sourceRef: metric.sourceReference),
            deviceContext: sample.deviceContext(aggregationMethod: "raw"),
            facts: [VitaFact(domain: "body", name: metric.factName, metricID: metric.metricID, value: .number(round(value, places: 3)), unit: metric.vitaUnit, publish: publish)],
            publicSummary: VitaPublicSummary(title: metric.title, summary: "保留了一条 Apple Health 原始样本。")
        )
    }

    static func bloodPressure(_ sample: HKCorrelation, recordedAt: Date, publish: Bool) throws -> VitaHealthEvent {
        let systolicType = HKQuantityType(.bloodPressureSystolic)
        let diastolicType = HKQuantityType(.bloodPressureDiastolic)
        let unit = HKUnit.millimeterOfMercury()
        guard let systolic = sample.objects(for: systolicType).compactMap({ $0 as? HKQuantitySample }).first,
              let diastolic = sample.objects(for: diastolicType).compactMap({ $0 as? HKQuantitySample }).first else {
            throw BridgeSyncError.invalidSample(HealthMetric.bloodPressure.title)
        }
        return VitaHealthEvent(
            id: VitaIdentifier.sampleEvent(metric: HealthMetric.bloodPressure.rawValue, uuid: sample.uuid),
            eventType: "measurement",
            occurredAt: VitaDate.string(sample.startDate),
            occurredAtPrecision: "exact",
            recordedAt: VitaDate.string(sample.endDate),
            source: VitaSource(title: "Apple Health 血压", sourceRef: HealthMetric.bloodPressure.sourceReference),
            deviceContext: sample.deviceContext(aggregationMethod: "raw"),
            facts: [
                VitaFact(domain: "body", name: "收缩压", metricID: "blood_pressure_systolic", value: .number(round(systolic.quantity.doubleValue(for: unit), places: 1)), unit: "mmHg", publish: publish),
                VitaFact(domain: "body", name: "舒张压", metricID: "blood_pressure_diastolic", value: .number(round(diastolic.quantity.doubleValue(for: unit), places: 1)), unit: "mmHg", publish: publish),
            ],
            publicSummary: VitaPublicSummary(title: "血压记录", summary: "保留了同次收缩压与舒张压。")
        )
    }

    static func workout(_ workout: HKWorkout, recordedAt: Date, publish: Bool) -> VitaHealthEvent {
        var facts = [
            VitaFact(domain: "exercise", name: "训练类型", value: .text(workout.workoutActivityType.vitaTitle), publish: publish),
            VitaFact(domain: "exercise", name: "训练时长", metricID: "workout_duration", value: .number(round(workout.duration / 60, places: 1)), unit: "分钟", publish: publish),
        ]
        let energyType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned)
        if let energy = energyType.flatMap({ workout.statistics(for: $0)?.sumQuantity()?.doubleValue(for: .kilocalorie()) }) {
            facts.append(VitaFact(domain: "exercise", name: "训练活动能量", metricID: "workout_active_energy", value: .number(round(energy, places: 1)), unit: "千卡", publish: publish))
        }
        return VitaHealthEvent(
            id: VitaIdentifier.sampleEvent(metric: HealthMetric.workouts.rawValue, uuid: workout.uuid),
            eventType: "exercise",
            occurredAt: VitaDate.string(workout.startDate),
            occurredAtPrecision: "exact",
            recordedAt: VitaDate.string(workout.endDate),
            source: VitaSource(title: "Apple Health 训练", sourceRef: HealthMetric.workouts.sourceReference),
            deviceContext: workout.deviceContext(aggregationMethod: "workout_summary"),
            facts: facts,
            publicSummary: VitaPublicSummary(title: workout.workoutActivityType.vitaTitle, summary: "保留了训练时段与时长。")
        )
    }

    static func sleep(dateKey: String, samples: [HKCategorySample], recordedAt: Date, publish: Bool) -> VitaHealthEvent? {
        guard let start = samples.map(\.startDate).min(), let end = samples.map(\.endDate).max() else { return nil }
        var minutes: [String: Double] = [:]
        for sample in samples {
            let duration = sample.endDate.timeIntervalSince(sample.startDate) / 60
            guard duration > 0 else { continue }
            switch HKCategoryValueSleepAnalysis(rawValue: sample.value) {
            case .asleepCore: minutes["核心睡眠时长", default: 0] += duration
            case .asleepDeep: minutes["深度睡眠时长", default: 0] += duration
            case .asleepREM: minutes["快速眼动睡眠时长", default: 0] += duration
            case .asleepUnspecified: minutes["未分期睡眠时长", default: 0] += duration
            case .awake: minutes["清醒时长", default: 0] += duration
            case .inBed: minutes["在床时长", default: 0] += duration
            default: break
            }
        }
        let asleepNames = ["核心睡眠时长", "深度睡眠时长", "快速眼动睡眠时长", "未分期睡眠时长"]
        let asleep = asleepNames.reduce(0) { $0 + (minutes[$1] ?? 0) }
        guard asleep > 0 else { return nil }

        var facts = [VitaFact(domain: "sleep", name: "睡眠时长", metricID: "sleep_duration", value: .number(round(asleep / 60, places: 2)), unit: "小时", publish: publish)]
        for name in asleepNames + ["清醒时长", "在床时长"] {
            if let value = minutes[name], value > 0 {
                facts.append(VitaFact(domain: "sleep", name: name, value: .number(round(value / 60, places: 2)), unit: "小时", publish: publish))
            }
        }
        return VitaHealthEvent(
            id: VitaIdentifier.dailyEvent(metric: HealthMetric.sleep.rawValue, dateKey: dateKey),
            eventType: "sleep",
            occurredAt: VitaDate.string(end),
            occurredAtPrecision: "exact",
            sleepDateBasis: "wake_date",
            recordedAt: VitaDate.string(end),
            source: VitaSource(title: "Apple Health 睡眠汇总", sourceRef: HealthMetric.sleep.sourceReference),
            deviceContext: VitaDeviceContext(
                sourceDevice: "Apple Health（睡眠聚合）",
                sourceApp: "健康",
                startTime: VitaDate.string(start),
                endTime: VitaDate.string(end),
                aggregationMethod: "duration",
                sampleCount: samples.count
            ),
            facts: facts,
            publicSummary: VitaPublicSummary(title: "睡眠记录", summary: "按起床日汇总 Apple Health 睡眠样本。")
        )
    }

    static func deletion(metric: HealthMetric, uuid: UUID, recordedAt: Date, targetFacts: [VitaFactCorrection]) -> VitaHealthEvent {
        let now = VitaDate.string(recordedAt)
        return VitaHealthEvent(
            id: VitaIdentifier.deletionEvent(metric: metric.rawValue, uuid: uuid),
            eventType: "user_correction",
            occurredAt: now,
            recordedAt: now,
            source: VitaSource(title: "Apple Health 删除同步", sourceRef: metric.sourceReference),
            deviceContext: VitaDeviceContext(sourceDevice: "Apple Health", sourceApp: "健康", startTime: now, endTime: now, aggregationMethod: "raw", sampleCount: 1),
            facts: [],
            publicSummary: VitaPublicSummary(title: "Apple Health 记录已删除", summary: "已撤回 Vita 中对应的设备事实。"),
            factCorrections: targetFacts
        )
    }

    static func targetCorrections(metric: HealthMetric, targetEventID: String) -> [VitaFactCorrection] {
        switch metric {
        case .bloodPressure:
            return ["收缩压", "舒张压"].map { VitaFactCorrection(targetEventID: targetEventID, domain: "body", name: $0) }
        case .workouts:
            return ["训练类型", "训练时长", "训练活动能量"].map { VitaFactCorrection(targetEventID: targetEventID, domain: "exercise", name: $0) }
        default:
            return [VitaFactCorrection(targetEventID: targetEventID, domain: "body", name: metric.factName)]
        }
    }

    private static func round(_ value: Double, places: Int) -> Double {
        let scale = pow(10, Double(places))
        return Foundation.round(value * scale) / scale
    }
}

private extension HKSample {
    func deviceContext(aggregationMethod: String) -> VitaDeviceContext {
        let deviceName = device?.name ?? sourceRevision.productType ?? "Apple Health"
        return VitaDeviceContext(
            sourceDevice: deviceName,
            sourceApp: sourceRevision.source.name,
            startTime: VitaDate.string(startDate),
            endTime: VitaDate.string(endDate),
            aggregationMethod: aggregationMethod,
            sampleCount: 1
        )
    }
}
