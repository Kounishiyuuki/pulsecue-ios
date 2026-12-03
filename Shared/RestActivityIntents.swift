//
//  RestActivityIntents.swift
//  Shared by the app and PulseCueWidgets.
//
//  The rest Live Activity's buttons: −15, +15 and 休憩終了. A
//  `LiveActivityIntent` runs in the app's process, never in the widget
//  extension: `perform()` hands the button to `RestActivityIntentHandler`,
//  which in the app checks it against the rest shown now and changes that
//  rest through the same timer the app's own buttons use. The extension's
//  copy of the handler is never called.
//
//  The values carried here only name what the button was drawn for; none of
//  them is trusted. Nothing names the owner or the account.
//

import AppIntents
import Foundation

/// What a button was drawn for: one rest, on one Activity.
nonisolated struct RestActivityTarget: Equatable, Sendable {
    var kind: RestActivityAttributes.Kind
    var sessionId: UUID
    var restId: UUID
    var presentationId: UUID

    init(kind: RestActivityAttributes.Kind, sessionId: UUID, restId: UUID, presentationId: UUID) {
        self.kind = kind
        self.sessionId = sessionId
        self.restId = restId
        self.presentationId = presentationId
    }

    init(_ attributes: RestActivityAttributes) {
        self.init(kind: attributes.kind, sessionId: attributes.sessionId, restId: attributes.restId,
                  presentationId: attributes.presentationId)
    }

    /// Nil when any value is not one the app could have written.
    init?(kind: String, sessionId: String, restId: String, presentationId: String) {
        guard let kind = RestActivityAttributes.Kind(rawValue: kind),
              let sessionId = UUID(uuidString: sessionId),
              let restId = UUID(uuidString: restId),
              let presentationId = UUID(uuidString: presentationId)
        else { return nil }
        self.init(kind: kind, sessionId: sessionId, restId: restId, presentationId: presentationId)
    }
}

nonisolated enum RestActivityCommand: Equatable, Sendable {
    /// ±15 seconds; no other amount is accepted.
    case adjust(seconds: Int)
    case end

    static let adjustmentSeconds = 15
}

struct AdjustRestIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "休憩時間を調整"
    static let isDiscoverable = false

    @Parameter(title: "Kind") var kind: String
    @Parameter(title: "Session") var sessionId: String
    @Parameter(title: "Rest") var restId: String
    @Parameter(title: "Activity") var presentationId: String
    @Parameter(title: "Seconds") var seconds: Int

    init() {}

    init(target: RestActivityTarget, seconds: Int) {
        kind = target.kind.rawValue
        sessionId = target.sessionId.uuidString
        restId = target.restId.uuidString
        presentationId = target.presentationId.uuidString
        self.seconds = seconds
    }

    func perform() async throws -> some IntentResult {
        if let target = RestActivityTarget(kind: kind, sessionId: sessionId, restId: restId,
                                           presentationId: presentationId) {
            await RestActivityIntentHandler.perform(.adjust(seconds: seconds), on: target)
        }
        return .result()
    }
}

struct EndRestIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "休憩を終了"
    static let isDiscoverable = false

    @Parameter(title: "Kind") var kind: String
    @Parameter(title: "Session") var sessionId: String
    @Parameter(title: "Rest") var restId: String
    @Parameter(title: "Activity") var presentationId: String

    init() {}

    init(target: RestActivityTarget) {
        kind = target.kind.rawValue
        sessionId = target.sessionId.uuidString
        restId = target.restId.uuidString
        presentationId = target.presentationId.uuidString
    }

    func perform() async throws -> some IntentResult {
        if let target = RestActivityTarget(kind: kind, sessionId: sessionId, restId: restId,
                                           presentationId: presentationId) {
            await RestActivityIntentHandler.perform(.end, on: target)
        }
        return .result()
    }
}
