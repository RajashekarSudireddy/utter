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

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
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
    func relaunch(setupStep: OnboardingState.Step) { system.relaunch(setupStep: setupStep) }
}

@MainActor protocol PermissionSystem {
    func accessibilityGranted() -> Bool
    func inputMonitoringGranted() -> Bool
    func requestAccessibility()
    func requestInputMonitoring()
    func open(_ url: URL)
    func relaunch(setupStep: OnboardingState.Step)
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
    func relaunch(setupStep: OnboardingState.Step) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        OnboardingState.saveRelaunchStep(setupStep)
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { app, _ in
            DispatchQueue.main.async {
                guard app != nil else { OnboardingState.clearRelaunchStep(); return }
                NSApp.terminate(nil)
            }
        }
    }
}
