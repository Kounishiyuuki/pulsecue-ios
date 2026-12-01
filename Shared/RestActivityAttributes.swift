//
//  RestActivityAttributes.swift
//  Shared by the app and PulseCueWidgets.
//
//  What a rest Live Activity shows. One Activity is one rest: the rest's
//  identity is in the attributes, so a new rest is always a new Activity and
//  an operation on an old one can never reach the new one. Nothing here names
//  the owner or the account; the session id is only an opaque match key.
//

import ActivityKit
import Foundation

nonisolated struct RestActivityAttributes: ActivityAttributes {
    enum Kind: String, Codable, Hashable, Sendable {
        case runner
        case freeWorkout
    }

    nonisolated struct ContentState: Codable, Hashable, Sendable {
        /// The start of the countdown, for the progress ring.
        var startedAt: Date
        /// The time the rest ends. The system counts down to it by itself.
        var deadline: Date
        var exerciseTitle: String
        /// The rest ran out. Shown briefly before the Activity goes away.
        var isEnded: Bool
    }

    var kind: Kind
    var sessionId: UUID
    /// New for every rest; the same across ±15 and notification changes.
    var restId: UUID
    /// New for every Activity the app requests, even for the same rest (a
    /// relaunch, a scope change): a button on an Activity that was replaced
    /// names this one and is refused.
    var presentationId: UUID
}
