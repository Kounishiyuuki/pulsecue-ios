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
    /// The bundled rest-end chime (0.84 s, three rising bell tones generated for this app). The rest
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

    /// A natural rest end: the chime and a vibration, each only when its
    /// Settings switch is on. Both are system sounds handed to `play`, so a
    /// test can see exactly what would play.
    ///
    /// The vibration is `kSystemSoundID_Vibrate`, not a feedback generator:
    /// the `.success` tap was reported as not felt at all, and a generator does
    /// nothing at all while iOS's System Haptics switch is off. The vibration
    /// still follows iOS's own Vibration and silent-mode haptics settings, and
    /// in silent mode the chime is silenced while the vibration can still run.
    static func playRestEndFeedback(
        soundEnabled: Bool,
        hapticsEnabled: Bool,
        play: (SystemSoundID) -> Void = { AudioServicesPlaySystemSound($0) }
    ) {
        // 1104 (the keyboard click) only if the chime could not be loaded.
        if soundEnabled { play(restEndSoundID ?? 1104) }
        if hapticsEnabled { play(kSystemSoundID_Vibrate) }
    }

    /// The chime's id when it loaded, for tests.
    static var loadedRestEndSoundID: SystemSoundID? { restEndSoundID }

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
