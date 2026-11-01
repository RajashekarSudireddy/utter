import AppKit
import AVFoundation
import Observation

@MainActor @Observable final class PermissionManager {
    private(set) var microphone = false
    private(set) var accessibility = false
    private(set) var inputMonitoring = false
    private(set) var tapAvailable = false
    private(set) var accessibilityRequested: Bool
    private(set) var inputMonitoringRequested: Bool
    var onRefresh: (() -> Bool)?
    var onMicrophoneRequestCompleted: (() -> Void)?
    var canAutoRelaunch: (() -> Bool)?
    var onAutoRelaunch: (() -> Void)?
    var onWillRelaunch: (() -> Void)?
    var onRelaunchOpened: (() -> Void)?
    var onRelaunchFailed: (() -> Void)?
    private var relaunchInProgress = false
    private var automaticRelaunchFailed = false
    private(set) var finishingSetup = false
    private(set) var relaunchError: String?
    private var failedTapChecks = 0
    private var firstTapFailureAt: TimeInterval?
    private var finishingSince: TimeInterval?
    private let now: () -> TimeInterval
    private let autoRelaunchKey = "permissions.inputMonitoringAutoRelaunched"
    private let system: any PermissionSystem
    private let defaults: UserDefaults
    private var timer: Timer?

    init(system: (any PermissionSystem)? = nil, defaults: UserDefaults = .standard,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.system = system ?? AppKitPermissionSystem()
        self.defaults = defaults
        self.now = now
        accessibilityRequested = defaults.bool(forKey: "permissions.accessibilityRequested")
        inputMonitoringRequested = defaults.bool(forKey: "permissions.inputMonitoringRequested")
    }
    var ready: Bool { microphone && accessibility && inputMonitoring && tapAvailable }
    var needsRelaunch: Bool { inputMonitoring && !tapAvailable }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }
    func stop() { timer?.invalidate(); timer = nil }
    func refresh() {
        guard !relaunchInProgress else { return }
        microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        accessibility = system.accessibilityGranted()
        let wasGranted = inputMonitoring
        inputMonitoring = system.inputMonitoringGranted()
        tapAvailable = onRefresh?() ?? false
        if tapAvailable || (wasGranted && !inputMonitoring) {
            defaults.removeObject(forKey: autoRelaunchKey)
        }
        guard inputMonitoring, !tapAvailable, canAutoRelaunch?() == true,
              !automaticRelaunchFailed, !defaults.bool(forKey: autoRelaunchKey) else {
            failedTapChecks = 0; firstTapFailureAt = nil; finishingSince = nil; finishingSetup = false
            return
        }
        failedTapChecks += 1
        if firstTapFailureAt == nil { firstTapFailureAt = now() }
        if failedTapChecks >= 3, let firstTapFailureAt, now() - firstTapFailureAt >= 2, finishingSince == nil {
            finishingSince = now(); finishingSetup = true
        }
        if let finishingSince, now() - finishingSince >= 1.5 {
            defaults.set(true, forKey: autoRelaunchKey)
            onAutoRelaunch?()
        }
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
        defaults.removeObject(forKey: autoRelaunchKey)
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
    func relaunch(setupStep: OnboardingState.Step) { relaunch(destination: .setup(setupStep)) }
    func relaunchHome() { relaunch(destination: .home) }
    private func relaunch(destination: OnboardingState.RelaunchDestination) {
        guard !relaunchInProgress else { return }
        relaunchInProgress = true
        relaunchError = nil
        onWillRelaunch?()
        system.relaunch(destination: destination, onSuccess: { [weak self] in
            self?.onRelaunchOpened?()
        }, onFailure: { [weak self] in
            guard let self else { return }
            self.relaunchInProgress = false
            self.failedTapChecks = 0
            self.firstTapFailureAt = nil
            self.finishingSince = nil
            self.finishingSetup = false
            self.automaticRelaunchFailed = true
            self.defaults.removeObject(forKey: self.autoRelaunchKey)
            self.relaunchError = "Couldn’t restart Utter automatically. Quit and reopen Utter to finish enabling the hotkey."
            self.onRelaunchFailed?()
        })
    }
}

@MainActor protocol PermissionSystem {
    func accessibilityGranted() -> Bool
    func inputMonitoringGranted() -> Bool
    func requestAccessibility()
    func requestInputMonitoring()
    func open(_ url: URL)
    func relaunch(destination: OnboardingState.RelaunchDestination, onSuccess: @escaping @MainActor () -> Void, onFailure: @escaping @MainActor () -> Void)
}

@MainActor private struct AppKitPermissionSystem: PermissionSystem {
    func accessibilityGranted() -> Bool { AXIsProcessTrusted() }
    func inputMonitoringGranted() -> Bool { CGPreflightListenEventAccess() }
    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
    func requestInputMonitoring() { _ = CGRequestListenEventAccess() }
    func open(_ url: URL) { NSWorkspace.shared.open(url) }
    func relaunch(destination: OnboardingState.RelaunchDestination, onSuccess: @escaping @MainActor () -> Void, onFailure: @escaping @MainActor () -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        switch destination {
        case .setup(let step): OnboardingState.saveRelaunchStep(step)
        case .home: OnboardingState.saveRelaunchHome()
        }
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { app, _ in
            DispatchQueue.main.async {
                guard app != nil else { OnboardingState.clearRelaunchStep(); onFailure(); return }
                onSuccess()
            }
        }
    }
}
