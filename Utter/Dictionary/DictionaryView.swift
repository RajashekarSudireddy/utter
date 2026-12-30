import SwiftUI

struct DictionaryView: View {
    let store: PersonalDataStore
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selectedID: UUID?
    @State private var term = ""
    @State private var replacement = ""
    @State private var message = ""
    @State private var filteredEntries: [DictionaryEntry] = []
    @State private var entriesByID: [UUID: DictionaryEntry] = [:]

    static func matching(_ entries: [DictionaryEntry], query: String) -> [DictionaryEntry] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter {
            $0.term.localizedStandardContains(query) || ($0.replacement?.localizedStandardContains(query) == true)
        }
    }

    static func resolvedSelection(selectedID: UUID?, in filtered: [DictionaryEntry]) -> DictionaryEntry? {
        guard let selectedID else { return nil }
        return filtered.first { $0.id == selectedID }
    }

    var body: some View {
        let selectedEntry = selectedID.flatMap { entriesByID[$0] }
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Dictionary").font(.title2).bold()
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Add names and vocabulary to help transcription. Set “Write as” to replace a whole word or phrase after cleanup.")
                .foregroundStyle(.secondary)
            TextField("Search dictionary", text: $search)
                .accessibilityLabel("Search dictionary")
            List(selection: $selectedID) {
                ForEach(filteredEntries) { entry in
                    HStack {
                        Text(entry.term)
                        Spacer()
                        if let replacement = entry.replacement { Text("→ " + replacement).foregroundStyle(.secondary) }
                    }
                    .tag(entry.id)
                }
            }
            .overlay {
                if filteredEntries.isEmpty {
                    ContentUnavailableView(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "No dictionary entries" : "No matches",
                                           systemImage: "character.book.closed",
                                           description: Text("Add a term below, or change your search."))
                }
            }
            .onChange(of: search) { recomputeFilteredEntries() }
            .onChange(of: store.entriesVersion) { recomputeFilteredEntries() }
            .onChange(of: selectedID) {
                let current = selectedID.flatMap { entriesByID[$0] }
                term = current?.term ?? ""
                replacement = current?.replacement ?? ""
                message = ""
            }
            Form {
                TextField("Term / heard as", text: $term)
                TextField("Write as (optional)", text: $replacement)
            }
            HStack {
                Button(selectedEntry == nil ? "Add Entry" : "Save Changes") {
                    do {
                        if let selectedEntry { try store.editEntry(selectedEntry, term: term, replacement: replacement) }
                        else { try store.addEntry(term: term, replacement: replacement) }
                        reset()
                    } catch { message = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.available)
                Button("New Entry") { reset() }
                Spacer()
                Button("Delete", role: .destructive) {
                    guard let selectedEntry else { return }
                    do { try store.deleteEntry(selectedEntry); reset() } catch { message = error.localizedDescription }
                }.disabled(selectedEntry == nil)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(20).frame(minWidth: 520, idealWidth: 580, minHeight: 540, idealHeight: 620)
        .onAppear { recomputeFilteredEntries() }
    }

    private func recomputeFilteredEntries() {
        let matched = Self.matching(store.entries, query: search)
        filteredEntries = matched
        var lookup: [UUID: DictionaryEntry] = [:]
        lookup.reserveCapacity(matched.count)
        for entry in matched { lookup[entry.id] = entry }
        entriesByID = lookup
        if let selectedID, lookup[selectedID] == nil {
            self.selectedID = nil
        }
    }

    private func reset() { selectedID = nil; term = ""; replacement = ""; message = "" }
}
