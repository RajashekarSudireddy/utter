import SwiftUI

struct AboutView: View {
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown" }
    private var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown" }
    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 80, height: 80)
            Text("Utter").font(.title.weight(.semibold))
            Text("Version \(version) (\(build))").foregroundStyle(.secondary)
            if let url = URL(string: "https://github.com/RajashekarSudireddy/utter") {
                Link("Utter on GitHub", destination: url)
                Link("MIT License", destination: url.appendingPathComponent("blob/main/LICENSE"))
            }
            Text("Copyright © 2026 Rajashekar Sudireddy").font(.caption)
            Text("OpenRouter usage costs are billed to your own account.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(28).frame(width: 420, height: 360)
    }
}
