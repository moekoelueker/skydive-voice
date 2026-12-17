import Foundation

/// Shared contract between the Setup Guide, automatic start and history.
/// Keys live here so separate features read and write the same values.
enum SetupState {
    /// True once the Setup Guide finished, or a user upgrading from 0.4 was migrated.
    static let completedKey = "setup.completed"
    /// The guide step to resume at after macOS relaunches the app (Screen Recording).
    static let stepKey = "setup.step"
    /// The launch (`launch` below) in which the guide asked macOS for Screen Recording. Another
    /// launch's value means the relaunch has happened since: if access is still off then, the
    /// switch the person sees is most likely an older copy's. Removed when setup completes.
    static let screenAskedKey = "setup.screenRecordingAsked"
    /// This run of the app, so the guide can tell a relaunch from the same run.
    static let launch = UUID().uuidString
    /// CoreAudio device UIDs (kAudioDevicePropertyDeviceUID) the user allowed for
    /// automatic speech. Device IDs change across reboots and reconnects; UIDs do not.
    static let approvedOutputsKey = "autoStart.approvedOutputUIDs"

    /// Save answers to the local History. On unless the user turned it off.
    /// The Setup Guide, Settings and the history writer all read this one key.
    static let historyEnabledKey = "history.enabled"
    /// Set only after a 0.4 user's migration steps succeeded (permission preflight
    /// passes and voice files verify). Never inferred from older keys.
    static let migratedFrom04Key = "setup.migratedFrom04"

    #if TESTING
    /// Test builds never use the standard preferences: every test passes its own suite.
    static var defaults: UserDefaults { fatalError("A test reached the standard preferences. Pass a scratch suite.") }
    #else
    static var defaults: UserDefaults { .standard }
    #endif

    static var historyEnabled: Bool {
        get { defaults.object(forKey: historyEnabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: historyEnabledKey) }
    }

    /// Automatic start, login-item registration and any Screen Recording request
    /// from a background event wait for this.
    static var completed: Bool {
        get { defaults.bool(forKey: completedKey) }
        set { defaults.set(newValue, forKey: completedKey) }
    }

    static var step: Int {
        get { defaults.integer(forKey: stepKey) }
        set { defaults.set(newValue, forKey: stepKey) }
    }

    static var approvedOutputUIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: approvedOutputsKey) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: approvedOutputsKey) }
    }
}
