// The send-off's sounds (docs/design/postmark.md): paper folding, the
// die landing, the letter unfolding, the envelope leaving. They are
// played as user interface sounds, so the system's own "Play user
// interface sound effects" setting silences them, and they repeat
// nothing the screen doesn't already show.

import AudioToolbox
import Foundation

@MainActor
final class SendOffSound {
    enum Cue: String, CaseIterable {
        case fold, strike, unfold, depart

        /// The bundled file's name, without its extension.
        var resource: String { "send-off-\(rawValue)" }
    }

    static let shared = SendOffSound()

    /// `-sendOffSounds NO` turns them off for this app alone.
    static let enabledKey = "sendOffSounds"

    private var loaded: [Cue: SystemSoundID] = [:]
    private var missing: Set<Cue> = []

    func play(_ cue: Cue) {
        guard UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true,
            let sound = sound(for: cue)
        else { return }
        AudioServicesPlaySystemSound(sound)
    }

    /// A sound that isn't in the bundle plays nothing; the send-off
    /// never waits for or depends on audio.
    private func sound(for cue: Cue) -> SystemSoundID? {
        if let sound = loaded[cue] { return sound }
        guard !missing.contains(cue),
            let url = Bundle.main.url(forResource: cue.resource, withExtension: "caf")
        else {
            missing.insert(cue)
            return nil
        }
        var sound: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &sound) == kAudioServicesNoError else {
            missing.insert(cue)
            return nil
        }
        // Follow the user's setting for interface sounds.
        var isInterfaceSound: UInt32 = 1
        AudioServicesSetProperty(
            kAudioServicesPropertyIsUISound, UInt32(MemoryLayout<SystemSoundID>.size), &sound,
            UInt32(MemoryLayout<UInt32>.size), &isInterfaceSound)
        loaded[cue] = sound
        return sound
    }
}
