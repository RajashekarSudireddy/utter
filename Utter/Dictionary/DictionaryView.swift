import SwiftUI

struct DictionaryView: View {
    let store: PersonalDataStore
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selectedID: UUID?
    @State private var term = ""
    @State private var replacement = ""
    @State private var message = ""

    private var filtered: [DictionaryEntry] {
        store.entries.filter {
            search.isEmpty || $0.term.localizedStandardContains(search) || ($0.replacement?.localizedStandardContains(search) == true)
        }
    }
    private var selected: DictionaryEntry? { store.entries.first { $0.id == selectedID } }

    var body: some View {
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
                ForEach(filtered) { entry in
                    HStack {
                        Text(entry.term)
                        Spacer()
                        if let replacement = entry.replacement { Text("→ " + replacement).foregroundStyle(.secondary) }
                    }
                    .tag(entry.id)
                }
            }
            .overlay {
                if filtered.isEmpty {
                    ContentUnavailableView(search.isEmpty ? "No dictionary entries" : "No matches", systemImage: "character.book.closed",
                                           description: Text("Add a term below, or change your search."))
                }
            }
            .onChange(of: selectedID) {
                term = selected?.term ?? ""; replacement = selected?.replacement ?? ""; message = ""
            }
            Form {
                TextField("Term / heard as", text: $term)
                TextField("Write as (optional)", text: $replacement)
            }
            HStack {
                Button(selected == nil ? "Add Entry" : "Save Changes") {
                    do {
                        if let selected { try store.editEntry(selected, term: term, replacement: replacement) }
                        else { try store.addEntry(term: term, replacement: replacement) }
                        reset()
                    } catch { message = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.available)
                Button("New Entry") { reset() }
                Spacer()
                Button("Delete", role: .destructive) {
                    guard let selected else { return }
                    do { try store.deleteEntry(selected); reset() } catch { message = error.localizedDescription }
                }.disabled(selected == nil)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(20).frame(minWidth: 520, idealWidth: 580, minHeight: 540, idealHeight: 620)
    }
    private func reset() { selectedID = nil; term = ""; replacement = ""; message = "" }
}
