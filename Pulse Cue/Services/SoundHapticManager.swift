//
//  SoundHapticManager.swift
//  Pulse Cue
//
//  Created by Codex.
//

import Foundation
import AudioToolbox
import UIKit
import UserNotifications

struct SoundHapticManager {
    /// The bundled rest-end chime (0.6 s, generated for this app). The rest
    /// notification plays the same file, so the end sounds alike in and out
    /// of the app.
    static let restEndSoundFileName = "RestEnd.caf"

    /// Played as a system sound, not through AVAudioSession: it mixes with
    /// music the user is playing, follows the silent switch, uses the
    /// current output route and holds no session after it ends.
    private static let restEndSoundID: SystemSoundID? = {
        guard let url = Bundle.main.url(forResource: "RestEnd", withExtension: "caf") else { return nil }
        var id: SystemSoundID = 0
        return AudioServicesCreateSystemSoundID(url as CFURL, &id) == kAudioServicesNoError ? id : nil
    }()

    static func playBeep() {
        // 1104 (the keyboard click) only if the chime could not be loaded.
        AudioServicesPlaySystemSound(restEndSoundID ?? 1104)
    }

    static func playHaptic() {
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(.success)
    }

    /// The rest notification's sound: the same chime when the end sound is
    /// on, none when the user turned it off in Settings.
    static func restNotificationSound(soundEnabled: Bool) -> UNNotificationSound? {
        soundEnabled ? UNNotificationSound(named: UNNotificationSoundName(restEndSoundFileName)) : nil
    }
}
