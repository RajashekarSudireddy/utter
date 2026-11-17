import AppKit
import SwiftUI

struct SetupView: View {
    let model: AppModel
    let close: () -> Void
    @State private var trialText = ""
    @State private var keyDraft = ""
    @State private var keySaveError: String?
    @FocusState private var trialFocused: Bool
    private var flow: OnboardingState { model.onboarding }

    @MainActor
    static func commitKeyDraft(_ draft: inout String, to store: APIKeyStore) throws {
        let normalized = APIKeyStore.normalize(draft)
        guard !normalized.isEmpty else { return }
        try store.save(normalized)
        draft = ""
    }

    private var hasDraftKey: Bool {
        !APIKeyStore.normalize(keyDraft).isEmpty
    }

    var body: some View {
        let hasSavedKey = model.apiKeyStore.hasKey
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Image(systemName: "waveform").font(.title).foregroundStyle(.tint)
                Text(flow.step.title).font(.title2.weight(.semibold))
                Spacer()
                Text("\(flow.step.rawValue + 1) of \(OnboardingState.Step.allCases.count)")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) { content }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            }
            Divider()
            HStack {
                if flow.step != .welcome {
                    Button("Back") {
                        keySaveError = nil
                        flow.back()
                    }.disabled(model.speechAssets.downloading)
                }
                Spacer()
                if flow.step == .tryIt {
                    Button(flow.didDictate && !trialText.isEmpty ? "Finish Setup" : "Finish for Now") {
                        if model.pipeline.hasCancelableWork { model.pipeline.cancel() }
                        flow.complete()
                        close()
                    }
                    .buttonStyle(.borderedProminent)
                } else if flow.step == .key {
                    if !hasSavedKey && !hasDraftKey {
                        Button("Skip for Now") {
                            keySaveError = nil
                            flow.next()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        if hasDraftKey {
                            Button("Skip for Now") {
                                keyDraft = ""
                                keySaveError = nil
                                flow.next()
                            }
                        }
                        Button("Continue") {
                            do {
                                try Self.commitKeyDraft(&keyDraft, to: model.apiKeyStore)
                                keySaveError = nil
                                flow.next()
                            } catch {
                                keySaveError = error.localizedDescription
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    Button("Continue") { flow.next() }
                        .buttonStyle(.borderedProminent).disabled(model.speechAssets.downloading)
                }
            }
        }
        .padding(28).frame(width: 580, height: 640)
        .onChange(of: flow.step, initial: true) { oldStep, step in
            if oldStep == .tryIt, step != .tryIt, model.pipeline.hasCancelableWork {
                model.pipeline.cancel()
            }
            trialFocused = step == .tryIt
            if step == .tryIt {
                trialText = ""
                Task { @MainActor in
                    if flow.step == .tryIt { trialFocused = true }
                }
            } else {
                keySaveError = nil
            }
        }
        .onChange(of: keyDraft) { _, _ in
            keySaveError = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard flow.step == .tryIt,
                  let window = notification.object as? NSWindow,
                  window.title == "Utter Setup" else { return }
            trialFocused = true
        }
    }

    @ViewBuilder private var content: some View {
        switch flow.step {
        case .welcome:
            Text("Your voice, wherever you type.").font(.title3.weight(.medium))
            Text("Hold Right Option, speak, then release to paste your words into the app you’re using. This setup helps you grant access, choose transcription, and try your first dictation.")
            Text("Privacy at a glance").font(.headline)
            Text("On-device speech and Apple Intelligence cleanup process your words on this Mac. OpenRouter is optional: cloud transcription sends audio, and cloud cleanup sends transcript text to OpenRouter and its model providers.")
            Text("Recordings are temporary and deleted after processing. Transcript history and dictionary entries are stored locally; manage or turn off history in Settings.")
            Text("Utter is a free, unsigned app. macOS may require System Settings → Privacy & Security → Open Anyway on first launch. After updates, re-grant Accessibility and Input Monitoring in the next step.")
                .font(.callout).foregroundStyle(.secondary)
        case .permissions:
            PermissionsView(permissions: model.permissions, relaunch: { model.permissions.relaunch(setupStep: flow.step) })
        case .transcription:
            transcriptionPicker
            if model.settings.sttEngine == .onDevice {
                SpeechAssetsView(assets: model.speechAssets, language: model.settings.sttLanguage)
            } else {
                Text("Cloud transcription needs your own OpenRouter key. You can add and test it in the next step. Usage is billed to your OpenRouter account.")
            }
        case .key:
            Text("Skip this step to use on-device dictation. Add a key for cloud transcription, optional fallback, or AI cleanup in Settings.")
            OpenRouterKeyView(store: model.apiKeyStore, draft: $keyDraft, externalError: keySaveError)
        case .tryIt:
            Text("Hold Right Option and say something").font(.headline)
            if model.settings.hotkey != .rightOption {
                Text("Your current shortcut is \(model.settings.hotkey.title). Use it here, or switch back to Right Option in Settings.").font(.callout)
            }
            Text("Click the field below, hold the shortcut while speaking, then release. Your words will appear after transcription finishes.")
            TextField("Dictate here…", text: $trialText, axis: .vertical)
                .lineLimit(3...5).textFieldStyle(.roundedBorder).focused($trialFocused)
                .accessibilityLabel("Try dictation")
                .onAppear {
                    Task { @MainActor in
                        if flow.step == .tryIt { trialFocused = true }
                    }
                }
            if flow.didDictate && !trialText.isEmpty {
                Label("It worked. You’re ready to dictate in other apps.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).accessibilityAddTraits(.updatesFrequently)
            } else {
                Text(model.pipeline.state.label).font(.callout).foregroundStyle(.secondary)
            }
            if !model.permissions.ready {
                Text("Grant all permissions in the previous steps, then quit and reopen Utter if needed.").font(.callout).foregroundStyle(.secondary)
            }
            Text("Utter stays in the menu bar. Reopen this flow anytime from Setup…").font(.callout).foregroundStyle(.secondary)
        }
    }

    private var transcriptionPicker: some View {
        @Bindable var settings = model.settings
        return Picker("Transcription", selection: $settings.sttEngine) {
            ForEach(TranscriptionSelection.allCases) { Text($0.title).tag($0) }
        }.pickerStyle(.radioGroup)
    }
}
