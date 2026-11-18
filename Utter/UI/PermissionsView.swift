import ApplicationServices
import SwiftUI

struct PermissionsView: View {
    let permissions: PermissionManager
    let relaunch: () -> Void
    @State private var relaunching = false

    static func requestButtonTitle(granted: Bool, requested: Bool) -> String? {
        guard !granted else { return nil }
        return requested ? "Request Again" : "Request Access"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Allow these permissions so Utter can listen for your shortcut, record speech, and paste into the active app. Status updates automatically.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            permission("Microphone", detail: "Capture your voice while recording.", granted: permissions.microphone,
                       request: permissions.requestMicrophone, pane: "Privacy_Microphone")
            Divider()
            permission("Accessibility", detail: "Paste the transcript into your original app.", granted: permissions.accessibility,
                       request: permissions.requestAccessibility, pane: "Privacy_Accessibility", requested: permissions.accessibilityRequested)
            Divider()
            permission("Input Monitoring", detail: "Observe the global dictation hotkey.", granted: permissions.inputMonitoring,
                       request: permissions.requestInputMonitoring, pane: "Privacy_ListenEvent", requested: permissions.inputMonitoringRequested)
            if permissions.needsRelaunch {
                Divider()
                HStack(spacing: 12) {
                    Label("Reopen Utter to finish activating Input Monitoring.", systemImage: "arrow.clockwise.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Quit and Reopen Utter") {
                        guard !relaunching else { return }
                        relaunching = true
                        relaunch()
                    }
                    .disabled(relaunching)
                }
            } else if !permissions.ready {
                Text("After changing permissions in System Settings, macOS may ask you to quit and reopen Utter.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("Not working after an update?") {
                Text("Utter is distributed unsigned and uses an ad-hoc signature. After each update, open System Settings → Privacy & Security. In Accessibility and Input Monitoring, select the stale Utter entry and click ‘−’ to remove it. Add Utter from Applications again with ‘+’, enable it, then quit and reopen Utter. If macOS blocks launch, choose Open Anyway in Privacy & Security.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            .font(.callout)
        }
        .onChange(of: permissions.needsRelaunch) { _, needsRelaunch in
            if !needsRelaunch { relaunching = false }
        }
    }

    private func permission(_ name: String, detail: String, granted: Bool,
                            request: @escaping () -> Void, pane: String, requested: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(name, systemImage: granted ? "checkmark.circle.fill" : "circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(granted ? Color.green : Color.primary)
                Spacer()
                Text(granted ? "Allowed" : "Required")
                    .font(.caption)
                    .foregroundStyle(granted ? Color.green : Color.secondary)
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
            if !granted && (pane == "Privacy_ListenEvent" || pane == "Privacy_Accessibility") {
                Text("Turn on Utter in the list. If Utter isn’t listed, click + and add /Applications/Utter.app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if let buttonTitle = Self.requestButtonTitle(granted: granted, requested: requested) {
                    Button(buttonTitle) {
                        if requested { retriggerTCCRegistration(for: pane) }
                        request()
                    }
                    .controlSize(.small)
                }
                Button("Open System Settings") { permissions.openPane(pane) }
                    .controlSize(.small)
            }
        }
    }

    private func retriggerTCCRegistration(for pane: String) {
        guard NSClassFromString("XCTestCase") == nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        switch pane {
        case "Privacy_Accessibility":
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case "Privacy_ListenEvent":
            _ = CGRequestListenEventAccess()
        default:
            break
        }
    }
}
