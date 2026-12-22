import MailActions
import MailModel

/// Snooze is part of "Remind me" now (`RemindersModule`): its picker, key and list are the reminder ones. This module
/// keeps only the scheduler kind that brings older snoozes back.
public struct SnoozeModule: FeatureModule {
    public static let id = FeatureModuleID.snooze
    public static let defaultEnabled = true
    public init() {}
    public func register(in registry: inout ModuleRegistry, env: AppEnvironment) {
        registry.scheduleKind(.snooze)
    }
}
