import SwiftUI

struct PermissionsView: View {
    let permissions: PermissionManager
    let relaunch: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Allow these permissions to dictate into the app you’re using. Status updates automatically.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            permission("Microphone", detail: "Capture your voice while recording.", granted: permissions.microphone,
                       request: permissions.requestMicrophone, pane: "Privacy_Microphone")
            Divider()
            permission("Accessibility", detail: "Paste the transcript into your original app.", granted: permissions.accessibility,
                       request: permissions.requestAccessibility, pane: "Privacy_Accessibility", requested: permissions.accessibilityRequested)
            Divider()
            permission("Input Monitoring", detail: "Observe the global dictation hotkey.", granted: permissions.inputMonitoring,
                       request: permissions.requestInputMonitoring, pane: "Privacy_ListenEvent", requested: permissions.inputMonitoringRequested)
            DisclosureGroup("Not working after an update?") {
                Text("Utter is distributed unsigned and uses an ad-hoc signature. After each update, open System Settings → Privacy & Security. In Accessibility and Input Monitoring, select the stale Utter entry and click ‘−’ to remove it. Add Utter from Applications again with ‘+’, enable it, then quit and reopen Utter. If macOS blocks launch, choose Open Anyway in Privacy & Security.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if permissions.ready {
                Label("All permissions are ready.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("After changing permissions, macOS may require you to quit and reopen Utter. Status updates automatically.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if permissions.finishingSetup {
                Text("Finishing setup — restarting Utter…").accessibilityAddTraits(.updatesFrequently)
            }
            if !permissions.inputMonitoring || permissions.needsRelaunch {
                HStack {
                    Text("Quit and reopen Utter").foregroundStyle(.orange)
                    Button("Quit and reopen Utter", action: relaunch)
                }
            }
        }

    }
    private func permission(_ name: String, detail: String, granted: Bool,
                            request: @escaping () -> Void, pane: String, requested: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(name, systemImage: granted ? "checkmark.circle.fill" : "circle")
                    .font(.headline).foregroundStyle(granted ? Color.green : Color.primary)
                Spacer()
                Text(granted ? "Allowed" : "Required").foregroundStyle(.secondary)
            }
            Text(detail).font(.callout).foregroundStyle(.secondary)
            if !granted && (pane == "Privacy_ListenEvent" || pane == "Privacy_Accessibility") {
                Text("Turn on Utter in the list. If Utter isn’t listed, click + and add /Applications/Utter.app")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !granted && !requested { Button("Request Access", action: request) }
                Button("Open System Settings") { permissions.openPane(pane) }
            }
        }
    }
}
