import AVFoundation
import AudioToolbox
import UIKit

// An incoming call rings (Android CallManager ringtone + vibration, RingingForegroundService): a
// ring tone in a loop unless Settings → Notifications → Ringtone is "None", and the vibration
// every two seconds unless it is off; never more than 30 s. The screen stays on for the whole call
// (Android FLAG_KEEP_SCREEN_ON).
@MainActor
final class Ringer {
    static let shared = Ringer()
    private var player: AVAudioPlayer?
    private var task: Task<Void, Never>?

    func start() {
        // Disguised and not in use: no ringing at all (Android CouraInitializer, CallPhase.INCOMING).
        guard task == nil, !Disguise.shared.silencesAlerts else { return }
        let d = AccountSpace.current.defaults
        if (d.string(forKey: "coura.pref.ringtone") ?? "default") != "none" {
            // The ringer switch is respected, as a phone's ring is (soloAmbient goes silent).
            try? AVAudioSession.sharedInstance().setCategory(.soloAmbient)
            try? AVAudioSession.sharedInstance().setActive(true)
            player = try? AVAudioPlayer(data: Self.tone)
            player?.numberOfLoops = -1
            player?.play()
        }
        let vibrate = d.object(forKey: "coura.pref.callVibrate") as? Bool ?? true
        task = Task { [weak self] in
            for _ in 0..<15 {
                if Task.isCancelled { return }
                if vibrate { AudioServicesPlaySystemSound(kSystemSoundID_Vibrate) }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            self?.stop()
        }
    }

    func stop() {
        task?.cancel(); task = nil
        if player != nil {
            player?.stop(); player = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // The screen stays on while a call goes on.
    static func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = CallSession.shared.active || GroupCallEngine.shared.active
    }

    // A classic phone ring, made here (no system ringtone is open to apps): 440 + 480 Hz, two short
    // rings then a pause, three seconds in all.
    private static let tone: Data = {
        let rate = 22_050, seconds = 3
        var samples = [Int16](repeating: 0, count: rate * seconds)
        for i in 0..<samples.count {
            let t = Double(i) / Double(rate)
            let on = (t < 0.4) || (t >= 0.6 && t < 1.0)
            guard on else { continue }
            // A short fade at each edge, so the ring does not click.
            let pos = t < 0.4 ? t : t - 0.6
            let fade = min(1, min(pos, 0.4 - pos) / 0.01)
            let v = (sin(2 * .pi * 440 * t) + sin(2 * .pi * 480 * t)) * 0.25 * fade
            samples[i] = Int16(v * Double(Int16.max))
        }
        var data = Data()
        func put32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func put16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        let body = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); put32(36 + body)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); put32(16); put16(1); put16(1)
        put32(UInt32(rate)); put32(UInt32(rate * 2)); put16(2); put16(16)
        data.append(contentsOf: Array("data".utf8)); put32(body)
        samples.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        return data
    }()
}
