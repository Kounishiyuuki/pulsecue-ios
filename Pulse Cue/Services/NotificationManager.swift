//
//  NotificationManager.swift
//  Pulse Cue
//
//  Created by Codex.
//

import Foundation
import UserNotifications
import os

extension Notification.Name {
    /// Posted, on the main actor, each time the rest-notification setting
    /// actually changes — from any path: the Settings toggle, or an
    /// authorization check turning it off. The object is the `SettingsStore`.
    /// Delivered synchronously, so an OFF → ON → OFF in one run loop arrives
    /// as three posts, none coalesced away.
    static let restNotificationPreferenceDidChange = Notification.Name("PulseCue.restNotificationPreferenceDidChange")
}

@MainActor
protocol RunnerNotificationManaging: AnyObject {
    func getAuthorizationStatus(completion: @escaping (UNAuthorizationStatus) -> Void)
    func scheduleRestNotification(
        deadline: Date,
        identifier: String,
        completion: @escaping () -> Void
    )
    /// The same, with how the add ended: nil when the center took it, the
    /// error when it did not. Called only for the latest request for
    /// `identifier`; a superseded add's answer is never reported.
    func scheduleRestNotification(
        deadline: Date,
        identifier: String,
        result: @escaping (Error?) -> Void
    )
    func removeNotification(identifier: String)
    /// The center's pending requests, as of some moment after the call. Nil
    /// when they cannot be read, so nothing may be concluded from them.
    func fetchPendingRequests(completion: @escaping ([UNNotificationRequest]?) -> Void)
    /// Whether an add for `identifier` has been handed to the center and not
    /// answered yet: it may still land, whatever a pending list says.
    func hasAddInFlight(identifier: String) -> Bool
}

extension RunnerNotificationManaging {
    /// A manager that cannot report add errors: every answered add is a success.
    func scheduleRestNotification(deadline: Date, identifier: String, result: @escaping (Error?) -> Void) {
        scheduleRestNotification(deadline: deadline, identifier: identifier) { result(nil) }
    }
    /// A manager that cannot list pending requests: callers reconcile nothing.
    func fetchPendingRequests(completion: @escaping ([UNNotificationRequest]?) -> Void) { completion(nil) }
    func hasAddInFlight(identifier: String) -> Bool { false }
}

/// The few `UNUserNotificationCenter` calls `NotificationManager` makes.
/// Every completion arrives on the main queue. Tests substitute a center
/// whose answers they release in any order, so the manager's own
/// generation / reconcile logic is what they exercise.
@MainActor
protocol RestNotificationCenter: AnyObject {
    func requestAuthorization(completion: @escaping (Bool) -> Void)
    func authorizationStatus(completion: @escaping (UNAuthorizationStatus) -> Void)
    func add(_ request: UNNotificationRequest, completion: @escaping (Error?) -> Void)
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeAllPendingNotificationRequests()
    func pendingNotificationRequests(completion: @escaping ([UNNotificationRequest]) -> Void)
}

/// The real center, hopping each answer back to the main queue.
@MainActor
final class SystemRestNotificationCenter: RestNotificationCenter {
    private let center = UNUserNotificationCenter.current()

    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    func authorizationStatus(completion: @escaping (UNAuthorizationStatus) -> Void) {
        center.getNotificationSettings { settings in
            DispatchQueue.main.async { completion(settings.authorizationStatus) }
        }
    }

    func add(_ request: UNNotificationRequest, completion: @escaping (Error?) -> Void) {
        center.add(request) { error in
            DispatchQueue.main.async { completion(error) }
        }
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func removeAllPendingNotificationRequests() {
        center.removeAllPendingNotificationRequests()
    }

    func pendingNotificationRequests(completion: @escaping ([UNNotificationRequest]) -> Void) {
        center.getPendingNotificationRequests { requests in
            DispatchQueue.main.async { completion(requests) }
        }
    }
}

@MainActor
final class NotificationManager {
    static let shared = NotificationManager()
    private let center: any RestNotificationCenter
    private var requestGenerations: [String: Int] = [:]
    private var desiredRestRequests: [String: UNNotificationRequest] = [:]
    /// Adds handed to the center and not answered yet, per identifier. A
    /// desired request is only what should be pending; this is what may
    /// still land. Counted, so an older add's answer never clears a newer one.
    private var addsInFlight: [String: Int] = [:]
    private static let log = Logger(subsystem: "com.kounishiyuuki.pulsecue", category: "Notifications")

    init(center: (any RestNotificationCenter)? = nil) {
        self.center = center ?? SystemRestNotificationCenter()
    }

    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        center.requestAuthorization(completion: completion)
    }

    func getAuthorizationStatus(completion: @escaping (UNAuthorizationStatus) -> Void) {
        center.authorizationStatus(completion: completion)
    }

    func scheduleRestNotification(deadline: Date, identifier: String) {
        scheduleRestNotification(deadline: deadline, identifier: identifier, completion: {})
    }

    func scheduleRestNotification(
        deadline: Date,
        identifier: String,
        completion: @escaping () -> Void
    ) {
        scheduleRestNotification(deadline: deadline, identifier: identifier, result: { _ in completion() })
    }

    func scheduleRestNotification(
        deadline: Date,
        identifier: String,
        result: @escaping (Error?) -> Void
    ) {
        let content = UNMutableNotificationContent()
        content.title = "休憩終了"
        content.body = "次のセットを開始しましょう。"
        content.sound = SoundHapticManager.restNotificationSound(
            soundEnabled: UserDefaults.standard.object(forKey: "settings.soundEnabled") as? Bool ?? true
        )

        let trigger = UNCalendarNotificationTrigger(
            dateMatching: Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute, .second],
                from: deadline
            ),
            repeats: false
        )

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        let generation = nextGeneration(for: identifier)
        desiredRestRequests[identifier] = request
        submit(request, generation: generation, completion: result)
    }

    func removeNotification(identifier: String) {
        _ = nextGeneration(for: identifier)
        desiredRestRequests[identifier] = nil
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    func removeAllPending() {
        for identifier in desiredRestRequests.keys {
            _ = nextGeneration(for: identifier)
        }
        desiredRestRequests.removeAll()
        center.removeAllPendingNotificationRequests()
    }

    private func nextGeneration(for identifier: String) -> Int {
        let generation = (requestGenerations[identifier] ?? 0) &+ 1
        requestGenerations[identifier] = generation
        return generation
    }

    private func submit(
        _ request: UNNotificationRequest,
        generation: Int,
        completion: @escaping (Error?) -> Void
    ) {
        let identifier = request.identifier
        addsInFlight[identifier, default: 0] += 1
        center.add(request) { [weak self] error in
            guard let self else { return }
            let left = (self.addsInFlight[identifier] ?? 1) - 1
            self.addsInFlight[identifier] = left > 0 ? left : nil
            if let error {
                // The error's type only: never the identifier's session, or content.
                Self.log.error("Adding a notification failed: \(String(describing: type(of: error)), privacy: .public) \((error as NSError).code, privacy: .public)")
            }
            guard self.requestGenerations[identifier] == generation,
                  self.desiredRestRequests[identifier] != nil
            else {
                self.reconcile(identifier: identifier)
                return
            }
            completion(error)
        }
    }

    private func reconcile(identifier: String) {
        guard let request = desiredRestRequests[identifier] else {
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            return
        }
        let generation = requestGenerations[identifier] ?? 0
        submit(request, generation: generation, completion: { _ in })
    }
}

extension NotificationManager: RunnerNotificationManaging {
    func fetchPendingRequests(completion: @escaping ([UNNotificationRequest]?) -> Void) {
        center.pendingNotificationRequests { completion($0) }
    }

    func hasAddInFlight(identifier: String) -> Bool {
        (addsInFlight[identifier] ?? 0) > 0
    }
}

/// The parts of iOS's notification settings that decide whether an allowed
/// rest notification is seen on the Lock Screen and heard. Read for display
/// only: the app never changes them.
struct RestNotificationDelivery: Equatable {
    var lockScreen = true
    var alert = true
    var sound = true

    init(lockScreen: Bool = true, alert: Bool = true, sound: Bool = true) {
        self.lockScreen = lockScreen
        self.alert = alert
        self.sound = sound
    }

    init(_ settings: UNNotificationSettings) {
        // .notSupported is not something the user turned off.
        lockScreen = settings.lockScreenSetting != .disabled
        alert = settings.alertSetting != .disabled
        sound = settings.soundSetting != .disabled
    }

    static func statusText(status: UNAuthorizationStatus, delivery: RestNotificationDelivery) -> String {
        switch status {
        case .authorized, .provisional, .ephemeral:
            var off: [String] = []
            if !delivery.lockScreen { off.append("ロック画面") }
            if !delivery.alert { off.append("バナー") }
            if !delivery.sound { off.append("サウンド") }
            guard !off.isEmpty else { return "許可されています。休憩終了をローカル通知で知らせます。" }
            return "許可されていますが、iOS の設定で\(off.joined(separator: "・"))がオフです。設定アプリ > 通知 > Pulse Cue で確認してください。"
        case .denied:
            return "iOS の設定アプリで通知を許可してください。"
        case .notDetermined:
            return "オンにすると通知の許可をリクエストします。"
        @unknown default:
            return ""
        }
    }
}

/// The one-time Home card that offers the rest-end notification. It asks
/// only while iOS has not been asked yet and the user has never touched the
/// in-app switch, so an explicit OFF, an earlier answer or a dismissed card
/// is never asked about again.
enum RestNotificationPrimer {
    static let dismissedKey = "settings.restNotificationPrimerDismissed"
    /// UI tests see the card only when they ask for it, so other tests'
    /// layouts do not change under them.
    static let uiTestArgument = "-pulsecue-ui-test-notification-primer"

    static func shouldOffer(
        status: UNAuthorizationStatus,
        defaults: UserDefaults,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        let isOtherUITest = arguments.contains { $0.hasPrefix("-pulsecue-ui-test") } && !arguments.contains(uiTestArgument)
        return status == .notDetermined
            && defaults.object(forKey: "settings.notificationsEnabled") == nil
            && !defaults.bool(forKey: dismissedKey)
            && !isOtherUITest
    }

    /// 通知を有効にする: iOS's own prompt, then the in-app switch follows
    /// the answer. The card is done either way.
    @MainActor
    static func enable(
        settings: SettingsStore,
        defaults: UserDefaults,
        request: ((@escaping (Bool) -> Void) -> Void)? = nil,
        done: @escaping () -> Void = {}
    ) {
        let ask = request ?? { NotificationManager.shared.requestAuthorization(completion: $0) }
        ask { granted in
            defaults.set(true, forKey: dismissedKey)
            settings.notificationsEnabled = granted
            done()
        }
    }

    /// あとで: the app goes on as it is; Settings still has the switch.
    static func later(defaults: UserDefaults) {
        defaults.set(true, forKey: dismissedKey)
    }
}
