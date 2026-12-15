import MailFeatures

/// Where the shared intents reach the running app
@MainActor
enum IntentBridge {
    static var override: (any IntentPerforming)?

    static var current: any IntentPerforming {
        if let override { return override }
        return MailiOSApp.app.intents
    }
}
