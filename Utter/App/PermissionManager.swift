import AppKit
import AVFoundation
import Observation

@MainActor @Observable final class PermissionManager {
    private static let activePollInterval: TimeInterval = 1.0
    private static let activePollTolerance: TimeInterval = 0.25
    private static let readyPollInterval: TimeInterval = 60.0
    private static let readyPollTolerance: TimeInterval = 15.0

    private(set) var microphone = false
    private(set) var accessibility = false
    private(set) var inputMonitoring = false
    private(set) var tapAvailable = false
    private(set) var accessibilityRequested: Bool
    private(set) var inputMonitoringRequested: Bool
    private(set) var isRelaunching = false
    var onRefresh: (() -> Bool)?
    var onMicrophoneRequestCompleted: (() -> Void)?
    private let system: any PermissionSystem
    private let defaults: UserDefaults
    private var timer: Timer?
    private var isStarted = false
    private var currentPollInterval: TimeInterval = 0

    init(system: (any PermissionSystem)? = nil, defaults: UserDefaults = .standard) {
        self.system = system ?? AppKitPermissionSystem()
        self.defaults = defaults
        accessibilityRequested = defaults.bool(forKey: "permissions.accessibilityRequested")
        inputMonitoringRequested = defaults.bool(forKey: "permissions.inputMonitoringRequested")
    }
    var ready: Bool { microphone && accessibility && inputMonitoring && tapAvailable }
    var needsRelaunch: Bool { inputMonitoring && !tapAvailable }
    var hasActiveTimer: Bool { timer?.isValid == true }
    var pollIntervalForTesting: TimeInterval { currentPollInterval }

    func start() {
        isStarted = true
        timer?.invalidate()
        timer = nil
        currentPollInterval = 0
        refresh()
        scheduleTimerIfNeeded()
    }
    func stop() {
        isStarted = false
        timer?.invalidate()
        timer = nil
        currentPollInterval = 0
    }
    func refresh() {
        let newMicrophone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if microphone != newMicrophone { microphone = newMicrophone }
        let newAccessibility = system.accessibilityGranted()
        if accessibility != newAccessibility { accessibility = newAccessibility }
        let newInputMonitoring = system.inputMonitoringGranted()
        if inputMonitoring != newInputMonitoring { inputMonitoring = newInputMonitoring }
        let newTapAvailable = onRefresh?() ?? false
        if tapAvailable != newTapAvailable { tapAvailable = newTapAvailable }
        if isStarted {
            scheduleTimerIfNeeded()
        }
    }

    private func scheduleTimerIfNeeded() {
        let targetInterval = ready ? Self.readyPollInterval : Self.activePollInterval
        let targetTolerance = ready ? Self.readyPollTolerance : Self.activePollTolerance
        guard timer == nil || currentPollInterval != targetInterval else { return }
        timer?.invalidate()
        currentPollInterval = targetInterval
        let scheduledTimer = Timer.scheduledTimer(withTimeInterval: targetInterval, repeats: true) { [weak self] scheduled in
            guard let self else { scheduled.invalidate(); return }
            MainActor.assumeIsolated { self.refresh() }
        }
        scheduledTimer.tolerance = targetTolerance
        timer = scheduledTimer
    }

    func requestMicrophone() {
        Task { _ = await AVCaptureDevice.requestAccess(for: .audio); refresh(); onMicrophoneRequestCompleted?() }
    }
    func requestAccessibility() {
        guard !system.accessibilityGranted() else { return }
        if accessibilityRequested { openPane("Privacy_Accessibility"); return }
        accessibilityRequested = true
        defaults.set(true, forKey: "permissions.accessibilityRequested")
        system.requestAccessibility()
    }
    func requestInputMonitoring() {
        guard !system.inputMonitoringGranted() else { return }
        if inputMonitoringRequested { openPane("Privacy_ListenEvent"); return }
        inputMonitoringRequested = true
        defaults.set(true, forKey: "permissions.inputMonitoringRequested")
        system.requestInputMonitoring()
    }
    func openPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            system.open(url)
        }
    }
    func relaunchReopeningSettings() {
        guard !isRelaunching else { return }
        isRelaunching = true
        OnboardingState.saveRelaunchFlag(defaults: defaults)
        system.relaunch { [weak self] succeeded in
            guard let self else { return }
            if !succeeded {
                OnboardingState.clearRelaunchFlag(defaults: self.defaults)
                self.isRelaunching = false
            }
        }
    }
}

@MainActor protocol PermissionSystem {
    func accessibilityGranted() -> Bool
    func inputMonitoringGranted() -> Bool
    func requestAccessibility()
    func requestInputMonitoring()
    func open(_ url: URL)
    func relaunch()
    func relaunch(completion: @escaping @MainActor (Bool) -> Void)
}

extension PermissionSystem {
    func relaunch(completion: @escaping @MainActor (Bool) -> Void) {
        relaunch()
        completion(true)
    }
}

@MainActor private struct AppKitPermissionSystem: PermissionSystem {
    func accessibilityGranted() -> Bool { AXIsProcessTrusted() }
    func inputMonitoringGranted() -> Bool { CGPreflightListenEventAccess() }
    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
    func requestInputMonitoring() { _ = CGRequestListenEventAccess() }
    func open(_ url: URL) { NSWorkspace.shared.open(url) }
    func relaunch() {
        relaunch { _ in }
    }
    func relaunch(completion: @escaping @MainActor (Bool) -> Void) {
        Task { @MainActor in
            await (NSApp.delegate as? UtterAppDelegate)?.model.shutdown()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            OnboardingState.saveRelaunchFlag()
            let launchedApp = try? await NSWorkspace.shared.openApplication(
                at: Bundle.main.bundleURL,
                configuration: configuration
            )
            guard launchedApp != nil else {
                OnboardingState.clearRelaunchFlag()
                (NSApp.delegate as? UtterAppDelegate)?.model.permissions.start()
                completion(false)
                return
            }
            completion(true)
            NSApp.terminate(nil)
        }
    }
}
