import SwiftUI

/// Shared download controls keep setup and Settings in sync.
struct SpeechAssetsView: View {
    let assets: SpeechAssetSettings
    let language: String
    var body: some View {
        let isReady: Bool = {
            if case .ready = assets.availability { return true }
            return false
        }()
        VStack(alignment: .leading, spacing: 12) {
            Text("Transcribes live on this Mac. Download speech assets once for your language. Optional OpenRouter fallback can be enabled in Settings.")
                .font(.callout).foregroundStyle(.secondary)
            switch assets.availability {
            case .ready(let locale):
                Label("Ready · \(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)", systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            case .needsDownload:
                Text("Speech assets need to be downloaded before on-device dictation can work.").font(.callout)
            case .unavailable(let reason):
                Text(reason + " Choose a supported language in Settings, or add a key and use OpenRouter.").font(.callout)
            }
            if case .needsDownload = assets.availability {
                Button("Download Speech Assets") { Task { await assets.download(language: language) } }
                    .disabled(assets.downloading)
            }
            if assets.downloading {
                if let progress = assets.progress { ProgressView(progress).accessibilityLabel("Speech asset download") }
                else { ProgressView("Preparing speech download…").controlSize(.small) }
            }
            if !isReady, let error = assets.errorMessage {
                Text("Download failed: \(error) Try Download Speech Assets again.")
                    .font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .task(id: language) { await assets.refresh(language: language) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await assets.refresh(language: language) }
        }
    }
}
