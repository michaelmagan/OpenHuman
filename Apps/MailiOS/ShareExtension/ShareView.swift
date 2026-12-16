import SwiftUI

/// The confirm sheet: To, Subject, and a line saying what is going into the draft.
struct ShareView: View {
    @Bindable var model: ShareModel
    @FocusState private var focus: Field?

    private enum Field { case to, subject }

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let message):
                    Text(message)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready:
                    form
                }
            }
            .navigationTitle("Send with OpenHuman Mail")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.cancel() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Next") { model.send() }
                        .fontWeight(.semibold)
                        .disabled(!model.isReady)
                }
            }
        }
    }

    private var form: some View {
        Form {
            Section {
                TextField("To", text: $model.to)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.emailAddress)
                    .focused($focus, equals: .to)
                    .accessibilityIdentifier("share.to")
                TextField("Subject", text: $model.subject)
                    .focused($focus, equals: .subject)
                    .accessibilityIdentifier("share.subject")
            }
            Section {
                Label(model.summary, systemImage: "paperclip")
                    .foregroundStyle(.secondary)
                if model.skipped > 0 {
                    Text(model.skipped == 1 ? "1 item was left out." : "\(model.skipped) items were left out.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { focus = .to }
    }
}
