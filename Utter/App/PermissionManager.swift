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
    private(set) var isRelaunching = false
    var onRefresh: (() -> Bool)?
    var onMicrophoneRequestCompleted: (() -> Void)?
    private let system: any PermissionSystem
    private let defaults: UserDefaults
    private var timer: Timer?

    init(system: (any PermissionSystem)? = nil, defaults: UserDefaults = .standard) {
        self.system = system ?? AppKitPermissionSystem()
        self.defaults = defaults
        accessibilityRequested = defaults.bool(forKey: "permissions.accessibilityRequested")
        inputMonitoringRequested = defaults.bool(forKey: "permissions.inputMonitoringRequested")
    }
    var ready: Bool { microphone && accessibility && inputMonitoring && tapAvailable }
    var needsRelaunch: Bool { inputMonitoring && !tapAvailable }
    var hasActiveTimer: Bool { timer?.isValid == true }

    func start() {
        timer?.invalidate()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] scheduled in
            guard let self else { scheduled.invalidate(); return }
            MainActor.assumeIsolated { self.refresh() }
        }
    }
    func stop() { timer?.invalidate(); timer = nil }
    func refresh() {
        microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        accessibility = system.accessibilityGranted()
        inputMonitoring = system.inputMonitoringGranted()
        tapAvailable = onRefresh?() ?? false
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
    func relaunch(setupStep: OnboardingState.Step) {
        guard !isRelaunching else { return }
        isRelaunching = true
        OnboardingState.saveRelaunchStep(setupStep, defaults: defaults)
        system.relaunch(setupStep: setupStep) { [weak self] succeeded in
            guard let self else { return }
            if !succeeded {
                OnboardingState.clearRelaunchStep(defaults: self.defaults)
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
    func relaunch(setupStep: OnboardingState.Step)
    func relaunch(setupStep: OnboardingState.Step, completion: @escaping @MainActor (Bool) -> Void)
}

extension PermissionSystem {
    func relaunch(setupStep: OnboardingState.Step, completion: @escaping @MainActor (Bool) -> Void) {
        relaunch(setupStep: setupStep)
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
    func relaunch(setupStep: OnboardingState.Step) {
        relaunch(setupStep: setupStep) { _ in }
    }
    func relaunch(setupStep: OnboardingState.Step, completion: @escaping @MainActor (Bool) -> Void) {
        Task { @MainActor in
            await (NSApp.delegate as? UtterAppDelegate)?.model.shutdown()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            OnboardingState.saveRelaunchStep(setupStep)
            let launchedApp = try? await NSWorkspace.shared.openApplication(
                at: Bundle.main.bundleURL,
                configuration: configuration
            )
            guard launchedApp != nil else {
                OnboardingState.clearRelaunchStep()
                (NSApp.delegate as? UtterAppDelegate)?.model.permissions.start()
                completion(false)
                return
            }
            completion(true)
            NSApp.terminate(nil)
        }
    }
}
