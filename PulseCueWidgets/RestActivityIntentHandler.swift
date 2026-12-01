//
//  RestActivityIntentHandler.swift
//  PulseCueWidgets
//
//  The extension's side of the rest buttons. A `LiveActivityIntent` is
//  performed in the app's process (see the app's `RestActivityIntentHandler`),
//  so this is only here for the shared intents to compile, and does nothing.
//

enum RestActivityIntentHandler {
    static func perform(_ command: RestActivityCommand, on target: RestActivityTarget) async {}
}
