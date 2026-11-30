import Foundation

/// App-wide configuration resolved at access time.
///
/// The backend origin layers as: ``BackendURLStore`` override → bundled
/// ``Configuration.plist`` default. Everything downstream (the generated API
/// client, the SSE stream) reads ``serverURL`` so a backend change is picked up
/// on the next evaluation without rebuilding shared services.
enum AppConfig {

    /// Active hestia origin (scheme + host [+ port]). Always valid.
    static var serverURL: URL { BackendURLStore.shared.currentEffectiveURL() }

    /// Miesiąc (native Budget) is on in every configuration, including Release.
    /// `-vesta.nativeBudget` is ignored.
    static let nativeBudgetEnabled = true

    /// Receipt review is on in every configuration, including Release.
    /// `-vesta.receiptReview` is ignored.
    static let receiptReviewEnabled = true

    /// Same value in Debug and Release. There is no compile-time off switch.
    static var nativeBudgetEnabledForBuild: Bool { nativeBudgetEnabled }

    /// Same value in Debug and Release. There is no compile-time off switch.
    static var receiptReviewEnabledForBuild: Bool { receiptReviewEnabled }

    enum ContentType {
        static let json = "application/json"
        static let eventStream = "text/event-stream"
    }
}
