import SwiftUI

struct HistoryView: View {
    let store: PersonalDataStore
    @State private var search = ""
    @State private var selectedID: UUID?
    @State private var confirmingClear = false
    @State private var message = ""

    var body: some View {
        let filteredRecords = DictationRecord.matching(store.records, query: search)
        let sections = DictationRecord.groupedByDay(filteredRecords)
        let selectedRecord = selectedID.flatMap { id in filteredRecords.first { $0.id == id } }

        NavigationSplitView {
            List(selection: $selectedID) {
                ForEach(sections, id: \.day) { section in
                    Section(section.day.formatted(date: .abbreviated, time: .omitted)) {
                        ForEach(section.records) { record in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(record.appName).fontWeight(.medium)
                                    Spacer()
                                    Text(record.timestamp, style: .time).foregroundStyle(.secondary)
                                }
                                if let status = record.cleanupLabel {
                                    Text(status).font(.caption).foregroundStyle(.secondary)
                                }
                                Text(record.cleanedText).lineLimit(2).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4).tag(record.id)
                        }
                    }
                }
            }
            .overlay {
                if filteredRecords.isEmpty {
                    let isUnfiltered = search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ContentUnavailableView(isUnfiltered ? "No dictation history" : "No matches", systemImage: "clock",
                                           description: Text(isUnfiltered ? "Completed dictations appear here when history is enabled." : "Search raw or cleaned text."))
                }
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 320)
        } detail: {
            if let record = selectedRecord {
                VStack(alignment: .leading, spacing: 12) {
                    Text(record.appName).font(.title2).bold()
                    Text(record.timestamp.formatted(date: .complete, time: .shortened)).foregroundStyle(.secondary)
                    if let status = record.cleanupLabel { Text(status).font(.callout) }
                    if let timing = record.latencyLabel {
                        Text(timing).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                    HSplitView {
                        textPanel("Cleaned text", text: record.cleanedText)
                        textPanel("Raw text", text: record.rawText)
                    }
                }.padding(20)
            } else {
                ContentUnavailableView("Select a dictation", systemImage: "text.alignleft",
                                       description: Text("Compare cleaned and raw text, or copy it again."))
            }
        }
        .searchable(text: $search, prompt: "Search raw and cleaned text")
        .onChange(of: search) {
            if let selectedID,
               !DictationRecord.matching(store.records, query: search).contains(where: { $0.id == selectedID }) {
                self.selectedID = nil
            }
        }
        .toolbar {
            Button("Copy", systemImage: "doc.on.doc") {
                guard let selectedRecord else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(selectedRecord.cleanedText, forType: .string)
            }.disabled(selectedRecord == nil)
            Button("Delete", systemImage: "trash", role: .destructive) {
                guard let selectedRecord else { return }
                do {
                    try store.deleteRecord(selectedRecord)
                    selectedID = nil
                    message = ""
                } catch { message = error.localizedDescription }
            }.disabled(selectedRecord == nil)
            Button("Clear All…", role: .destructive) { confirmingClear = true }.disabled(store.records.isEmpty)
        }
        .confirmationDialog("Clear all dictation history?", isPresented: $confirmingClear) {
            Button("Clear All", role: .destructive) {
                do {
                    try store.clearHistory()
                    selectedID = nil
                    message = ""
                } catch { message = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) { }
        } message: { Text("This permanently deletes saved text. Your dictionary is kept.") }
        .safeAreaInset(edge: .bottom) {
            if let error = store.errorMessage ?? (message.isEmpty ? nil : message) {
                Text(error).foregroundStyle(.red).textSelection(.enabled).padding()
            }
        }
        .frame(minWidth: 900, minHeight: 500)
        .onAppear {
            if store.available {
                do {
                    try store.prune()
                    message = ""
                } catch {
                    message = error.localizedDescription
                }
            }
            NSApp.activate()
        }
    }

    private func textPanel(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            ScrollView { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }.padding(12).frame(minWidth: 230, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
