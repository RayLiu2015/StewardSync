import Foundation
import HealthKit

enum HealthMetric: String, CaseIterable, Codable, Identifiable {
    case steps
    case activeEnergy
    case exerciseMinutes
    case sleep
    case workouts
    case restingHeartRate
    case heartRateVariability
    case vo2Max
    case bodyMass
    case bloodPressure

    var id: String { rawValue }

    var title: String {
        switch self {
        case .steps: "步数"
        case .activeEnergy: "活动能量"
        case .exerciseMinutes: "锻炼分钟"
        case .sleep: "睡眠"
        case .workouts: "训练"
        case .restingHeartRate: "静息心率"
        case .heartRateVariability: "心率变异性"
        case .vo2Max: "VO₂ max"
        case .bodyMass: "体重"
        case .bloodPressure: "血压"
        }
    }

    var explanation: String {
        switch self {
        case .steps, .activeEnergy, .exerciseMinutes: "按上海自然日汇总，延后一天等待数据稳定"
        case .sleep: "按起床日汇总睡眠时长和阶段，延后一天导出"
        case .workouts: "每次训练作为一条记录"
        case .restingHeartRate, .heartRateVariability, .vo2Max, .bodyMass: "保留每个 HealthKit 样本的时间与来源"
        case .bloodPressure: "保留同次收缩压与舒张压"
        }
    }

    var objectType: HKSampleType? {
        switch self {
        case .steps: HKQuantityType(.stepCount)
        case .activeEnergy: HKQuantityType(.activeEnergyBurned)
        case .exerciseMinutes: HKQuantityType(.appleExerciseTime)
        case .sleep: HKCategoryType(.sleepAnalysis)
        case .workouts: HKWorkoutType.workoutType()
        case .restingHeartRate: HKQuantityType(.restingHeartRate)
        case .heartRateVariability: HKQuantityType(.heartRateVariabilitySDNN)
        case .vo2Max: HKQuantityType(.vo2Max)
        case .bodyMass: HKQuantityType(.bodyMass)
        case .bloodPressure: HKCorrelationType(.bloodPressure)
        }
    }

    var authorizationTypes: Set<HKObjectType> {
        switch self {
        case .bloodPressure:
            return [
                HKQuantityType(.bloodPressureSystolic),
                HKQuantityType(.bloodPressureDiastolic),
            ]
        case .workouts:
            return [HKWorkoutType.workoutType(), HKQuantityType(.activeEnergyBurned)]
        default:
            return objectType.map { [$0] } ?? []
        }
    }

    var backgroundDeliveryTypes: Set<HKSampleType> {
        switch self {
        case .bloodPressure:
            return [
                HKQuantityType(.bloodPressureSystolic),
                HKQuantityType(.bloodPressureDiastolic),
            ]
        default:
            return objectType.map { [$0] } ?? []
        }
    }

    var sourceReference: String {
        objectType?.identifier ?? rawValue
    }

    var isDailyAggregate: Bool {
        switch self {
        case .steps, .activeEnergy, .exerciseMinutes, .sleep: true
        default: false
        }
    }

    var quantityUnit: HKUnit? {
        switch self {
        case .steps: .count()
        case .activeEnergy: .kilocalorie()
        case .exerciseMinutes: .minute()
        case .restingHeartRate: HKUnit.count().unitDivided(by: .minute())
        case .heartRateVariability: .secondUnit(with: .milli)
        case .vo2Max: HKUnit(from: "ml/kg*min")
        case .bodyMass: .gramUnit(with: .kilo)
        default: nil
        }
    }

    var vitaUnit: String? {
        switch self {
        case .steps: "步"
        case .activeEnergy: "千卡"
        case .exerciseMinutes: "分钟"
        case .restingHeartRate: "次/分钟"
        case .heartRateVariability: "毫秒"
        case .vo2Max: "mL/(kg·min)"
        case .bodyMass: "kg"
        case .sleep, .workouts, .bloodPressure: nil
        }
    }

    var factName: String {
        switch self {
        case .steps: "步数"
        case .activeEnergy: "活动能量"
        case .exerciseMinutes: "锻炼时长"
        case .restingHeartRate: "静息心率"
        case .heartRateVariability: "心率变异性 SDNN"
        case .vo2Max: "VO₂ max"
        case .bodyMass: "体重"
        case .sleep: "睡眠时长"
        case .workouts: "训练类型"
        case .bloodPressure: "血压"
        }
    }

    var metricID: String? {
        switch self {
        case .steps: "daily_steps"
        case .activeEnergy: "active_energy"
        case .exerciseMinutes: "exercise_minutes"
        case .restingHeartRate: "resting_heart_rate"
        case .heartRateVariability: "heart_rate_variability_sdnn"
        case .vo2Max: "vo2_max"
        case .bodyMass: "body_weight"
        case .sleep: "sleep_duration"
        case .workouts, .bloodPressure: nil
        }
    }

    var defaultSelected: Bool {
        switch self {
        case .steps, .sleep, .workouts, .restingHeartRate, .heartRateVariability, .vo2Max: true
        case .activeEnergy, .exerciseMinutes, .bodyMass, .bloodPressure: false
        }
    }
}

enum HistoryWindow: Int, CaseIterable, Codable, Identifiable {
    case thirtyDays = 30
    case ninetyDays = 90
    case oneYear = 365

    var id: Int { rawValue }
    var title: String { rawValue == 365 ? "近 1 年" : "近 \(rawValue) 天" }
}

extension HKWorkoutActivityType {
    var vitaTitle: String {
        switch self {
        case .walking: "步行"
        case .running: "跑步"
        case .cycling: "骑行"
        case .hiking: "徒步"
        case .swimming: "游泳"
        case .traditionalStrengthTraining: "传统力量训练"
        case .functionalStrengthTraining: "功能性力量训练"
        case .highIntensityIntervalTraining: "高强度间歇训练"
        case .yoga: "瑜伽"
        case .coreTraining: "核心训练"
        case .rowing: "划船"
        case .elliptical: "椭圆机"
        case .stairClimbing: "爬楼"
        case .dance: "舞蹈"
        default: "其他训练"
        }
    }
}
