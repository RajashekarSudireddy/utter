import SwiftUI

struct PersonalDataSettingsView: View {
    @Environment(PersonalDataStore.self) private var store
    @State private var showingDictionary = false

    var body: some View {
        @Bindable var settings = store.settings
        Section("Dictionary & History") {
            Button("Dictionary…") { showingDictionary = true }.disabled(!store.available)
                .sheet(isPresented: $showingDictionary) { DictionaryView(store: store) }
            Picker("Keep history", selection: $settings.retention) {
                ForEach(HistoryRetention.allCases) { Text($0.title).tag($0) }
            }
            .disabled(!store.available)
            .onChange(of: settings.retention) {
                do { try store.prune() } catch { store.errorMessage = error.localizedDescription }
            }
            Text("History stores text only. Shorter retention removes older entries immediately; Off clears history and stops saving. Your last transcript remains available in the menu.")
                .font(.caption).foregroundStyle(.secondary)
            if let error = store.errorMessage { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        }
    }
}
