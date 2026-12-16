import MailFeatures
import MailModel
import MailRender

/// Turns a snippet's stored HTML into the document the editor shows, and back, with the same serializer the compose
/// sheet and the Mac use.
enum SnippetRichBody {
    static func document(fromHTML html: String) -> RichTextDocument {
        ComposeSerializer.importHTML(html)
    }

    static func html(from document: RichTextDocument) -> String {
        ComposeSerializer.html(document, signature: nil)
    }

    static func plain(from document: RichTextDocument) -> String {
        ComposeSerializer.plainText(document, signature: nil)
    }

    /// The snippet to store for an edited draft. A body that was not touched keeps the HTML it came with, so opening
    /// and saving a snippet never rewrites it.
    @MainActor static func snippet(from draft: SnippetSettingsModel.Draft, document: RichTextDocument, originalHTML: String?,
                        edited: Bool, variables: [(name: String, isBuiltIn: Bool)]) -> SnippetInfo {
        let subject = draft.subject.trimmingCharacters(in: .whitespaces)
        let html = (edited || originalHTML == nil) ? Self.html(from: document) : (originalHTML ?? "")
        return SnippetInfo(
            id: draft.id, account: draft.account, name: draft.name.trimmingCharacters(in: .whitespaces),
            shortcut: SnippetSettingsModel.normalizedShortcut(draft.shortcut), subject: subject.isEmpty ? nil : subject,
            bodyHTML: html,
            variables: variables.filter { !$0.isBuiltIn }.map {
                SnippetVariableInfo(name: $0.name, defaultValue: draft.defaults[$0.name].flatMap { $0.isEmpty ? nil : $0 })
            },
            useCount: draft.useCount, to: SnippetSettingsModel.recipients(draft.to),
            cc: SnippetSettingsModel.recipients(draft.cc), bcc: SnippetSettingsModel.recipients(draft.bcc),
            attachments: draft.attachments)
    }
}
