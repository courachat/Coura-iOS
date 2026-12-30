import SwiftUI
import AVFoundation

// "Disguise my voice" (Android VoiceDisguise): a recorded voice message is changed on the phone,
// before it is encrypted, so the real voice never leaves it. Low and high move the pitch by about
// five semitones (factors 0.75 and 1.33) with the duration kept; whispered removes the note
// altogether (Android StreamingWhisper, ported as is). Honest limit, said in the page: it stops
// recognition by ear, not a specialized analysis.
enum VoiceDisguise {
    static let off = "off", low = "low", high = "high", whisper = "whisper"
    static let modes = [low, high, whisper]
    static let key = "coura.voiceDisguise"
    static func convKey(_ id: String) -> String { key + "." + id }

    static func label(_ mode: String) -> LocalizedStringKey {
        switch mode {
        case low: return "Low voice"
        case high: return "High voice"
        case whisper: return "Whispered voice"
        default: return "Off"
        }
    }

    static var global: String { AccountSpace.current.defaults.string(forKey: key) ?? off }
    // A conversation's own voice, else the general one.
    static func mode(for conv: String?) -> String {
        if let conv, let own = AccountSpace.current.defaults.string(forKey: convKey(conv)), own != "follow" { return own }
        return global
    }

    // The mask tapped off while recording: this message goes undisguised (Android
    // VoiceDisguiseRecording.override). Read once by the next voice sent.
    nonisolated(unsafe) static var skipNext = false
    static func sendMode(_ conv: String?) -> String {
        let m = mode(for: conv)
        if skipNext { skipNext = false; return off }
        return m
    }

    // The voice message changed for this mode; nil when it failed (then nothing is sent).
    static func apply(_ data: Data, mode: String) -> Data? {
        guard mode != off else { return data }
        let dir = FileManager.default.temporaryDirectory
        let inURL = dir.appendingPathComponent("disguise_in_\(UUID().uuidString).aac")
        let outURL = dir.appendingPathComponent("disguise_out_\(UUID().uuidString).aac")
        defer { try? FileManager.default.removeItem(at: inURL); try? FileManager.default.removeItem(at: outURL) }
        guard (try? data.write(to: inURL)) != nil, let file = try? AVAudioFile(forReading: inURL),
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: file.processingFormat.sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(file.length)) else { return nil }
        // Mono float samples.
        guard let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: src)) != nil, let ch = src.floatChannelData else { return nil }
        let n = Int(src.frameLength)
        var samples = [Float](repeating: 0, count: n)
        for i in 0..<n { samples[i] = ch[0][i] }
        let rate = Int(fmt.sampleRate)
        let out: [Float]
        if mode == whisper {
            let w = Whisper(rate: rate)
            out = w.push(samples) + w.finish()
        } else {
            guard let shifted = pitchShift(samples, rate: rate, cents: mode == low ? -498 : 494) else { return nil }
            out = shifted
        }
        buffer.frameLength = AVAudioFrameCount(min(out.count, Int(buffer.frameCapacity)))
        if let dst = buffer.floatChannelData { for i in 0..<Int(buffer.frameLength) { dst[0][i] = max(-1, min(1, out[i])) } }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: fmt.sampleRate,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96000]
        do {
            let w = try AVAudioFile(forWriting: outURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try w.write(from: buffer)
        } catch { return nil }
        return try? Data(contentsOf: outURL)
    }

    // Pitch moved, duration kept: AVAudioUnitTimePitch rendered offline.
    private static func pitchShift(_ samples: [Float], rate: Int, cents: Float) -> [Float]? {
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let input = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        input.frameLength = AVAudioFrameCount(samples.count)
        for i in 0..<samples.count { input.floatChannelData![0][i] = samples[i] }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        pitch.pitch = cents
        engine.attach(player); engine.attach(pitch)
        engine.connect(player, to: pitch, format: fmt)
        engine.connect(pitch, to: engine.mainMixerNode, format: fmt)
        do { try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 4096); try engine.start() } catch { return nil }
        player.scheduleBuffer(input, completionHandler: nil)
        player.play()
        guard let chunk = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096) else { return nil }
        var out: [Float] = []
        out.reserveCapacity(samples.count)
        while out.count < samples.count {
            let want = AVAudioFrameCount(min(4096, samples.count - out.count))
            guard (try? engine.renderOffline(want, to: chunk)) == .success, let d = chunk.floatChannelData else { break }
            for i in 0..<Int(chunk.frameLength) { out.append(d[0][i]) }
        }
        engine.stop()
        return out.count >= samples.count / 2 ? out : nil
    }
}

// Android StreamingWhisper, line for line: each short slice loses its note (random phases over a
// smoothed spectrum), its resonances moved up by FORMANT_WARP, pauses turned to silence.
final class Whisper {
    private static let formantWarp: Float = 1.2
    private static let silenceRms: Float = 0.003
    private static let rolloffHz: Float = 5000
    private let n: Int, hop: Int, binHz: Float, smooth: Int
    private let window: [Float]
    private let olaGain: Float = 1 / 1.5
    private var buf: [Float] = []
    private var acc: [Float]
    private var re: [Float], im: [Float], mag: [Float], env: [Float], prevMag: [Float]
    private var prefix: [Double]
    private var noiseFloor: Float = Whisper.silenceRms
    private var gate: Float = 1

    init(rate: Int) {
        let size = rate >= 32000 ? 1024 : 512
        let bin = Float(rate) / Float(size)
        n = size
        hop = size / 4
        binHz = bin
        smooth = max(2, Int(150 / bin))
        window = (0..<size).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(size))) }
        acc = [Float](repeating: 0, count: size)
        re = [Float](repeating: 0, count: size)
        im = [Float](repeating: 0, count: size)
        mag = [Float](repeating: 0, count: size / 2 + 1)
        env = [Float](repeating: 0, count: size / 2 + 1)
        prevMag = [Float](repeating: 0, count: size / 2 + 1)
        prefix = [Double](repeating: 0, count: size / 2 + 2)
    }

    func push(_ input: [Float]) -> [Float] { buf += input; return drain() }

    func finish() -> [Float] {
        buf += [Float](repeating: 0, count: n)
        return drain() + Array(acc[0..<(n - hop)])
    }

    private func drain() -> [Float] {
        guard buf.count >= n else { return [] }
        let frames = (buf.count - n) / hop + 1
        var out = [Float](); out.reserveCapacity(frames * hop)
        for f in 0..<frames {
            frame(f * hop)
            out += acc[0..<hop]
            for i in 0..<(n - hop) { acc[i] = acc[i + hop] }
            for i in (n - hop)..<n { acc[i] = 0 }
        }
        buf.removeFirst(frames * hop)
        return out
    }

    private func frame(_ start: Int) {
        var sq = 0.0
        for i in 0..<n { re[i] = buf[start + i] * window[i]; im[i] = 0; sq += Double(re[i]) * Double(re[i]) }
        let rms = Float((sq / Double(n)).squareRoot())
        noiseFloor = rms < noiseFloor ? 0.9 * noiseFloor + 0.1 * rms : min(Whisper.silenceRms, noiseFloor * 1.01)
        let target = min(1, max(0.03, (rms / max(noiseFloor, 1e-6) - 2) / 4))
        gate = 0.6 * gate + 0.4 * target
        fft(inverse: false)
        let half = n / 2
        var energyIn = 0.0
        for k in 0...half {
            let m = (Double(re[k]) * Double(re[k]) + Double(im[k]) * Double(im[k])).squareRoot()
            mag[k] = Float(m); energyIn += m * m
        }
        prefix[0] = 0
        for k in 0...half { prefix[k + 1] = prefix[k] + Double(mag[k]) }
        for k in 0...half {
            let lo = max(0, k - smooth), hi = min(half, k + smooth)
            env[k] = Float((prefix[hi + 1] - prefix[lo]) / Double(hi - lo + 1))
        }
        var energyOut = 0.0
        for k in 0...half {
            let src = Float(k) / Whisper.formantWarp
            let i0 = Int(src)
            var e: Float = i0 >= half ? 0 : env[i0] * (1 - (src - Float(i0))) + env[i0 + 1] * (src - Float(i0))
            let hz = Float(k) * binHz
            if hz < 250 { e *= hz / 250 }
            e = 0.55 * e + 0.45 * prevMag[k]
            prevMag[k] = e
            mag[k] = e; energyOut += Double(e) * Double(e)
        }
        let g = (energyOut > 1e-12 ? Float((energyIn / energyOut).squareRoot()) : 0) * gate
        for k in 0...half {
            let hz = Float(k) * binHz
            let rolloff: Float = hz <= Whisper.rolloffHz ? 1 : { let x = (hz - Whisper.rolloffHz) / 2500; return 1 / (1 + x * x) }()
            let a = mag[k] * g * rolloff
            if k == 0 || k == half { re[k] = a; im[k] = 0; continue }
            let phase = Double.random(in: 0..<(2 * Double.pi))
            re[k] = a * Float(cos(phase)); im[k] = a * Float(sin(phase))
            re[n - k] = re[k]; im[n - k] = -im[k]
        }
        fft(inverse: true)
        for i in 0..<n { acc[i] += max(-1, min(1, re[i] / Float(n) * window[i] * olaGain)) }
    }

    // In-place radix-2 FFT, as Android's.
    private func fft(inverse: Bool) {
        let size = n
        var j = 0
        for i in 1..<size {
            var bit = size >> 1
            while j & bit != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
            if i < j { re.swapAt(i, j); im.swapAt(i, j) }
        }
        var length = 2
        while length <= size {
            let ang = 2 * Double.pi / Double(length) * (inverse ? 1 : -1)
            let wr = cos(ang), wi = sin(ang)
            var i = 0
            while i < size {
                var cr = 1.0, ci = 0.0
                for k in 0..<(length / 2) {
                    let a = i + k, b = a + length / 2
                    let tr = Float(Double(re[b]) * cr - Double(im[b]) * ci)
                    let ti = Float(Double(re[b]) * ci + Double(im[b]) * cr)
                    re[b] = re[a] - tr; im[b] = im[a] - ti
                    re[a] += tr; im[a] += ti
                    let ncr = cr * wr - ci * wi; ci = cr * wi + ci * wr; cr = ncr
                }
                i += length
            }
            length <<= 1
        }
    }
}

// "Disguise my voice" page (Android VoiceDisguisePage): the honest explanation, the four choices
// (saved at once), and Try → Stop → Listen to hear the chosen voice on one's own sentence.
struct VoiceDisguiseView: View {
    var convId: String? = nil
    @State private var selected = VoiceDisguise.off
    @StateObject private var recorder = VoiceRecorder()
    @State private var state = "idle"           // idle / recording / waiting / playing
    @State private var sample: Data?
    @State private var player: AVAudioPlayer?

    var body: some View {
        VStack(spacing: 0) {
            SubPageHeader(title: "Disguise my voice")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Change how your voice sounds in the voice messages you send. The whispered voice protects the most: it erases the note of your voice and changes its timbre. It stops people recognizing you by ear; a specialized analysis might sometimes manage it.")
                        .font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(5).padding(.vertical, 16)
                    ForEach([VoiceDisguise.off] + VoiceDisguise.modes, id: \.self) { mode in
                        HStack(spacing: 16) {
                            ZStack {
                                if selected == mode { Circle().fill(Palette.appAccent); Circle().fill(.white).frame(width: 10, height: 10) }
                                else { Circle().stroke(Color(hex: 0x8b949e), lineWidth: 2) }
                            }
                            .frame(width: 22, height: 22)
                            Text(VoiceDisguise.label(mode)).font(roboto(15)).foregroundStyle(Palette.textWhite)
                            Spacer()
                        }
                        .padding(.vertical, 14).contentShape(Rectangle())
                        .onTapGesture {
                            guard selected != mode else { return }
                            selected = mode
                            AccountSpace.current.defaults.set(mode, forKey: convId.map(VoiceDisguise.convKey) ?? VoiceDisguise.key)
                        }
                        .accessibilityIdentifier("disguise-" + mode)
                    }
                    Button(action: main) {
                        HStack(spacing: 8) {
                            Image(systemName: state == "recording" || state == "playing" ? "stop.fill" : sample != nil ? "play.fill" : "mic.fill")
                            Text(mainLabel).font(roboto(14, .semibold))
                        }
                        .foregroundStyle(state == "recording" ? Palette.danger : Palette.appAccent)
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
                    }
                    .disabled(state == "waiting")
                    .padding(.top, 16)
                    if sample != nil && state != "recording" {
                        Button { startRecording() } label: {
                            HStack(spacing: 8) { Image(systemName: "mic.fill"); Text("New try").font(roboto(14, .semibold)) }
                                .foregroundStyle(Palette.appAccent).frame(maxWidth: .infinity).frame(height: 40)
                        }
                        .disabled(state != "idle")
                        .padding(.top, 8)
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 24)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            selected = convId.flatMap { AccountSpace.current.defaults.string(forKey: VoiceDisguise.convKey($0)) } ?? VoiceDisguise.global
        }
        .onDisappear { recorder.cancel(); player?.stop() }
        .onChange(of: recorder.seconds) { _, s in if state == "recording" && s >= 30 { stopRecording() } }
    }

    private var mainLabel: String {
        switch state {
        case "recording": return String(format: String(localized: "Stop (%@)", bundle: AppLanguage.bundle), "\(recorder.seconds / 60):" + String(format: "%02d", recorder.seconds % 60))
        case "waiting": return String(localized: "Preparing…", bundle: AppLanguage.bundle)
        case "playing": return String(localized: "Playing…", bundle: AppLanguage.bundle)
        default: return String(localized: sample != nil ? "Listen" : "Try", bundle: AppLanguage.bundle)
        }
    }

    private func main() {
        switch state {
        case "recording": stopRecording()
        case "playing": player?.stop(); state = "idle"
        default: if sample != nil { listen() } else { startRecording() }
        }
    }

    private func startRecording() {
        player?.stop()
        sample = nil
        Task {
            guard await VoiceRecorder.permission(), recorder.start() else { return }
            state = "recording"
        }
    }

    private func stopRecording() {
        state = "idle"
        sample = recorder.stop().map { $0.0 }
    }

    private func listen() {
        guard let sample else { return }
        let mode = selected
        state = "waiting"
        Task.detached {
            let out = VoiceDisguise.apply(sample, mode: mode)
            await MainActor.run {
                guard let out, let p = try? AVAudioPlayer(data: out) else {
                    Toast.shared.show(String(localized: "Couldn't disguise the voice: the message was not sent.", bundle: AppLanguage.bundle))
                    state = "idle"; return
                }
                try? AVAudioSession.sharedInstance().setCategory(.playback)
                player = p; p.play(); state = "playing"
                DispatchQueue.main.asyncAfter(deadline: .now() + p.duration + 0.1) { if state == "playing" { state = "idle" } }
            }
        }
    }
}
