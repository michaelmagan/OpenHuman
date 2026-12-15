import MailFeatures
import MailModel
import SwiftUI
import UIKit

private struct SharedFile: Identifiable {
    let url: URL
    var id: URL { url }
}

/// The Mac's feedback bundle (note and scrubbed diagnostics), handed to the system share sheet instead of Tailscale.
struct FeedbackSheet: View {
    let phone: PhoneMail
    @State private var model: SendFeedbackModel?
    @State private var shared: SharedFile?
    @Environment(\.touch) private var theme

    var body: some View {
        NavigationStack {
            Group {
                if let model { form(model) } else { Color.clear }
            }
            .background(theme.window.ignoresSafeArea())
            .navigationTitle("Send feedback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { phone.dismiss(.feedback) } }
            }
        }
        .task { if model == nil { model = makeModel() } }
        .onDisappear { model?.close() }
        .sheet(item: $shared) { file in
            FeedbackActivityView(url: file.url).presentationDetents([.medium, .large])
        }
    }

    private func form(_ model: SendFeedbackModel) -> some View {
        @Bindable var model = model
        return Form {
            Section {
                TextField("Add a note (optional)", text: $model.note, axis: .vertical)
                    .lineLimit(4...10)
                    .accessibilityLabel("Note")
            }
            Section {
                Toggle("Include diagnostics (scrubbed)", isOn: $model.includeDiagnostics)
            } footer: {
                Text("Makes a file you choose where to send. Nothing leaves this phone until you do.")
            }
            Section {
                Button {
                    Task { await model.share() }
                } label: {
                    Label("Share feedback file", systemImage: "square.and.arrow.up")
                }
                if case .failed(let message) = model.phase {
                    Text(message).font(theme.snippet).foregroundStyle(theme.textDanger)
                }
            }
            .disabled(model.isBusy)
        }
        .scrollContentBackground(.hidden)
    }

    private func makeModel() -> SendFeedbackModel {
        let io = SendFeedbackHostIO(runner: nil, share: { url in shared = SharedFile(url: url) })
        return phone.environment.system.makeSendFeedbackModel(io: io)
    }
}

private struct FeedbackActivityView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
