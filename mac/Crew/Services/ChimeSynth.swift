import AVFoundation
import Foundation

/// Original notification chimes, synthesised from scratch (no bundled audio).
/// Each agent picks a preset; the app renders it to ~/Library/Sounds/Crew-<agent>.caf so
/// UserNotifications can play it, and plays it live through AVAudioEngine for previews.
@MainActor
final class ChimeSynth {
    static let shared = ChimeSynth()

    static let presets = ["sparkle", "lullaby", "boing", "glass", "pluck", "bubble", "bell", "marimba", "ping", "whistle", "droplet", "chirp"]
    static let sampleRate = 44_100.0

    enum Wave { case sine, triangle, soft }

    struct Note {
        var freq: Double
        var start: Double
        var dur: Double
        var gain: Double = 1
        var endFreq: Double? = nil // pitch glide
    }

    struct Preset {
        var notes: [Note]
        var wave: Wave = .sine
        var attack = 0.004
        var decay = 9.0 // exponential decay rate
        var partials: [(mult: Double, amp: Double)] = [(1, 1)]
        var vibrato: (rate: Double, depth: Double) = (0, 0)
    }

    static func preset(_ name: String) -> Preset {
        switch name {
        case "sparkle": // rising four-note twinkle
            return Preset(notes: [1318.5, 1568.0, 1975.5, 2637.0].enumerated().map { Note(freq: $1, start: Double($0) * 0.055, dur: 0.42, gain: 0.8) },
                          decay: 11, partials: [(1, 1), (2.76, 0.18), (5.4, 0.06)])
        case "lullaby": // soft falling fifth, night-time
            return Preset(notes: [Note(freq: 659.3, start: 0, dur: 0.5), Note(freq: 440.0, start: 0.17, dur: 0.6)],
                          wave: .triangle, attack: 0.02, decay: 5.5, partials: [(1, 1), (2, 0.12)])
        case "boing": // springy glide + plink
            return Preset(notes: [Note(freq: 280, start: 0, dur: 0.24, endFreq: 760), Note(freq: 1046.5, start: 0.2, dur: 0.3, gain: 0.6)],
                          wave: .soft, decay: 7, vibrato: (28, 0.035))
        case "glass":
            return Preset(notes: [Note(freq: 2093, start: 0, dur: 0.8)], decay: 6, partials: [(1, 1), (2.32, 0.35), (4.25, 0.15), (6.8, 0.05)])
        case "pluck":
            return Preset(notes: [Note(freq: 659.3, start: 0, dur: 0.25), Note(freq: 987.8, start: 0.09, dur: 0.3)], wave: .triangle, attack: 0.002, decay: 16)
        case "bubble":
            return Preset(notes: [Note(freq: 420, start: 0, dur: 0.12, endFreq: 1250), Note(freq: 520, start: 0.13, dur: 0.12, endFreq: 1500)], attack: 0.003, decay: 14)
        case "bell":
            return Preset(notes: [Note(freq: 880, start: 0, dur: 0.9)], decay: 4.5, partials: [(1, 1), (2.0, 0.5), (3.0, 0.25), (4.2, 0.12)])
        case "marimba":
            return Preset(notes: [Note(freq: 523.3, start: 0, dur: 0.3), Note(freq: 784.0, start: 0.11, dur: 0.35)], attack: 0.002, decay: 13, partials: [(1, 1), (4.0, 0.25), (9.9, 0.05)])
        case "whistle":
            return Preset(notes: [Note(freq: 1480, start: 0, dur: 0.18, endFreq: 1760), Note(freq: 1760, start: 0.2, dur: 0.22, endFreq: 1480)], attack: 0.02, decay: 7, vibrato: (7, 0.01))
        case "droplet":
            return Preset(notes: [Note(freq: 1600, start: 0, dur: 0.16, endFreq: 640)], attack: 0.002, decay: 18)
        case "chirp":
            return Preset(notes: [Note(freq: 2200, start: 0, dur: 0.07, endFreq: 3200), Note(freq: 2400, start: 0.1, dur: 0.08, endFreq: 3500)], attack: 0.002, decay: 20)
        // Interface sounds (not agent chimes): a soft upward "fwip" when I send, a gentle two-note
        // pop when a reply lands in the chat I'm looking at.
        case "send":
            return Preset(notes: [Note(freq: 360, start: 0, dur: 0.16, endFreq: 1180)],
                          wave: .sine, attack: 0.012, decay: 11, partials: [(1, 1), (2, 0.12)])
        case "receive":
            return Preset(notes: [Note(freq: 987.8, start: 0, dur: 0.09, gain: 0.8), Note(freq: 1480, start: 0.07, dur: 0.16)],
                          attack: 0.003, decay: 17, partials: [(1, 1), (2.0, 0.06)])
        default: // "ping"
            return Preset(notes: [Note(freq: 1046.5, start: 0, dur: 0.45)], decay: 10, partials: [(1, 1), (3, 0.08)])
        }
    }

    /// Render a preset to mono float samples.
    static func render(_ name: String, pitch: Double = 1) -> [Float] {
        let p = preset(name)
        let sr = sampleRate
        let total = Int(((p.notes.map { $0.start + $0.dur }.max() ?? 0.5) + 0.05) * sr)
        var out = [Float](repeating: 0, count: total)
        for note in p.notes {
            let start = Int(note.start * sr)
            let n = Int(note.dur * sr)
            var phases = [Double](repeating: 0, count: p.partials.count)
            for i in 0..<n where start + i < total {
                let t = Double(i) / sr
                var f = note.freq * pitch
                if let end = note.endFreq { f = note.freq * pitch * pow(end / note.freq, t / note.dur) }
                if p.vibrato.depth > 0 { f *= 1 + p.vibrato.depth * sin(2 * .pi * p.vibrato.rate * t) }
                let env = t < p.attack ? t / p.attack : exp(-(t - p.attack) * p.decay)
                let tailFade = min(1, Double(n - i) / (0.01 * sr))
                var s = 0.0
                for (k, partial) in p.partials.enumerated() {
                    let ph = phases[k]
                    switch p.wave {
                    case .sine: s += partial.amp * sin(ph)
                    case .triangle: s += partial.amp * (2 / .pi) * asin(sin(ph))
                    case .soft: s += partial.amp * tanh(2.2 * sin(ph)) / tanh(2.2)
                    }
                    phases[k] = ph + 2 * .pi * f * partial.mult / sr
                }
                out[start + i] += Float(s * env * tailFade * note.gain)
            }
        }
        let peak = out.map { abs($0) }.max() ?? 1
        if peak > 0 { out = out.map { $0 / peak * 0.8 } }
        return out
    }

    private static func buffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { channel.update(from: base, count: samples.count) }
        }
        return buf
    }

    // MARK: live playback

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var engineReady = false

    func play(_ preset: String) {
        guard let buf = ChimeSynth.buffer(ChimeSynth.render(preset)) else { return }
        do {
            if !engineReady {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: buf.format)
                engineReady = true
            }
            if !engine.isRunning { try engine.start() }
            player.stop()
            player.scheduleBuffer(buf, at: nil, options: .interrupts)
            player.play()
        } catch {
            NSLog("Crew: can't play chime: \(error.localizedDescription)")
        }
    }

    private let uiPlayer = AVAudioPlayerNode()
    private var uiReady = false
    private var uiBuffers: [String: AVAudioPCMBuffer] = [:]

    /// Quiet interface sounds (send / receive), on their own player so they never cut a chime off.
    func playUI(_ name: String) {
        let buf = uiBuffers[name] ?? ChimeSynth.buffer(ChimeSynth.render(name))
        guard let buf else { return }
        uiBuffers[name] = buf
        do {
            if !uiReady {
                engine.attach(uiPlayer)
                engine.connect(uiPlayer, to: engine.mainMixerNode, format: buf.format)
                uiPlayer.volume = 0.32
                uiReady = true
            }
            if !engine.isRunning { try engine.start() }
            uiPlayer.scheduleBuffer(buf, at: nil, options: .interrupts)
            uiPlayer.play()
        } catch {
            NSLog("Crew: can't play \(name) sound: \(error.localizedDescription)")
        }
    }

    // MARK: files for UserNotifications

    static var soundsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Sounds", isDirectory: true)
    }

    static func soundName(for agentId: String) -> String { "Crew-\(agentId).caf" }

    private var rendered: [String: String] = [:] // agentId -> preset written

    /// Write ~/Library/Sounds/Crew-<agent>.caf for every agent whose preset changed.
    func renderFiles(for agents: [Agent]) {
        let dir = ChimeSynth.soundsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for agent in agents where rendered[agent.id] != agent.sound {
            let url = dir.appendingPathComponent(ChimeSynth.soundName(for: agent.id))
            guard let buf = ChimeSynth.buffer(ChimeSynth.render(agent.sound)) else { continue }
            do {
                try? FileManager.default.removeItem(at: url)
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: ChimeSynth.sampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: true,
                ]
                let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                try file.write(from: buf)
                rendered[agent.id] = agent.sound
            } catch {
                NSLog("Crew: can't write chime for \(agent.id): \(error.localizedDescription)")
            }
        }
    }
}
