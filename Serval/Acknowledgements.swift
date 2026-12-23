import AppKit
import SwiftUI

struct Acknowledgements: View {
    private struct Document: Identifiable {
        let title: String
        let file: String
        var id: String { file }
    }

    @State private var document: Document?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                SettingsCard(title: "Serval") {
                    if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                       let url = URL(string: "https://github.com/RootBloader/Serval/releases/tag/v\(version)") {
                        SettingsRow(icon: "chevron.left.forwardslash.chevron.right", title: "Source code",
                                    subtitle: "Serval \(version) and its dependencies") {
                            Link("View on GitHub", destination: url)
                        }
                    }
                    license("Serval and Moonlight", "GNU General Public License, version 3", "LICENSE", last: true)
                }
                SettingsCard(title: "Caracal") {
                    SettingsRow(icon: "pc", title: "Host source code",
                                subtitle: "Choose the release that matches the version on the PC.",
                                showsDivider: false) {
                        Link("View releases", destination: URL(string: "https://github.com/RootBloader/Caracal/releases")!)
                    }
                }
                SettingsCard(title: "Third-party software") {
                    license("Credits and notices", "Contributors and Chromium license", "NOTICE")
                    license("Opus, ENet and nanors", "BSD and MIT licenses", "MediaLicenses.txt")
                    license("Swift packages and BoringSSL", "Apache License 2.0 and third-party notices",
                            "SwiftLicenses.txt", last: true)
                }
            }
            .padding(.vertical, 16)
        }
        .sheet(item: $document) { item in
            VStack(spacing: 16) {
                HStack {
                    Text(item.title).font(.headline)
                    Spacer()
                    Button("Done") { document = nil }
                        .keyboardShortcut(.defaultAction)
                }
                LicenseText(file: item.file)
            }
            .padding(20)
            .frame(width: 640, height: 460)
        }
    }

    private func license(_ title: String, _ subtitle: String, _ file: String, last: Bool = false) -> some View {
        SettingsRow(icon: "doc.plaintext", title: title, subtitle: subtitle, showsDivider: !last) {
            Button("View") { document = Document(title: title, file: file) }
                .accessibilityLabel("View \(title)")
        }
    }
}

private struct LicenseText: NSViewRepresentable {
    let file: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.isSelectable = true
            text.font = .systemFont(ofSize: 13)
            text.textContainerInset = NSSize(width: 12, height: 12)
            text.string = Bundle.main.url(forResource: file, withExtension: nil)
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "Couldn’t open \(file)."
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
