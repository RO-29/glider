import AppKit
import Foundation

@MainActor
public enum SoundFeedback {
    public enum Cue {
        case startListen
        case stopListen
        case confirm
        case complete
        case error
    }

    public static func play(_ cue: Cue) {
        guard RuntimeState.shared.config.soundCuesEnabled else { return }
        let name: NSSound.Name
        let volume: Float
        switch cue {
        case .startListen: name = NSSound.Name("Tink"); volume = 0.35
        case .stopListen: name = NSSound.Name("Pop"); volume = 0.30
        case .confirm: name = NSSound.Name("Glass"); volume = 0.45
        case .complete: name = NSSound.Name("Purr"); volume = 0.30
        case .error: name = NSSound.Name("Basso"); volume = 0.40
        }
        guard let sound = NSSound(named: name) else { return }
        sound.volume = volume
        sound.play()
    }
}
