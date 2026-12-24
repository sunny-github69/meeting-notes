import AVFoundation

/// `MeetingNotes --self-test <report file>` (run it with `scripts/self-test-echo.sh`).
/// Without any meeting, the app plays a sentence through the speakers while it records the microphone and the
/// system audio, once with echo cancellation off and once on, and reports how much of the sentence the
/// microphone picked up. Then it asks you to speak after a beep, to check that your own voice survives echo
/// cancellation. The "echoCancellation" setting is changed for the test and put back afterwards.
enum SelfTest {
    static let sentence = "The quarterly forecast shows steady revenue growth in the northern region"
    private static let sampleRate = 16_000.0

    struct Reading {
        let echoDB: Double?  // microphone level relative to the meeting audio; nil if no meeting audio was heard
        let heardWords: Int?  // sentence words found in the microphone's transcript; nil if not transcribed
    }

    static func reportPath(in arguments: [String] = CommandLine.arguments) -> String? {
        guard let flag = arguments.firstIndex(of: "--self-test"), flag + 1 < arguments.count else { return nil }
        return arguments[flag + 1]
    }

    @MainActor
    static func run(reportPath: String, checkVoice: Bool = !CommandLine.arguments.contains("--no-voice")) async {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: "echoCancellation")
        defer { defaults.set(original, forKey: "echoCancellation") }  // nil removes the key again

        var lines = ["MeetingNotes echo self-test", ""]
        do {
            let off = try await measure(echoCancellation: false)
            let on = try await measure(echoCancellation: true)
            lines.append(describe("OFF", off))
            lines.append(describe("ON ", on))
            var voice: Double?
            if checkVoice { voice = try await measureVoice() }
            lines += verdict(off: off, on: on, voice: voice)
        } catch {
            lines.append("RESULT: ERROR: \(error.localizedDescription)")
        }
        try? (lines.joined(separator: "\n") + "\n").write(toFile: reportPath, atomically: true, encoding: .utf8)
    }

    // MARK: Measuring

    /// Plays the sentence while recording both tracks.
    @MainActor
    private static func measure(echoCancellation: Bool) async throws -> Reading {
        UserDefaults.standard.set(echoCancellation, forKey: "echoCancellation")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetingnotes-selftest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let recorder = Recorder()
        try await recorder.start(into: dir, app: nil, detectSpeakers: false) { _ in }
        try await Task.sleep(nanoseconds: 1_500_000_000)  // let both capture paths settle
        try await runTool("/usr/bin/say", ["-r", "170", sentence])
        try await Task.sleep(nanoseconds: 1_000_000_000)  // the tail of the room echo
        let recording = await recorder.stop()

        let meetingTrack = recording.tracks.first { $0.speaker == Track.others }
        let micTrack = recording.tracks.first { $0.speaker == Track.you }
        let mic = try timeline(of: micTrack)
        let meeting = try timeline(of: meetingTrack)
        let heard = await heardWords(in: micTrack)
        return Reading(echoDB: echoLevel(mic: mic, meeting: meeting), heardWords: heard)
    }

    /// After a beep you speak for three seconds; returns how many dB louder the microphone was than in the
    /// quiet before the beep, with echo cancellation on.
    @MainActor
    private static func measureVoice() async throws -> Double {
        UserDefaults.standard.set(true, forKey: "echoCancellation")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetingnotes-selftest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try await runTool("/usr/bin/say", ["-r", "170", "Last step. After the beep, say hello and keep talking for three seconds."])
        try await Task.sleep(nanoseconds: 500_000_000)
        let recorder = Recorder()
        let began = Date()
        try await recorder.start(into: dir, app: nil, detectSpeakers: false) { _ in }
        let ready = Date().timeIntervalSince(began)
        try await Task.sleep(nanoseconds: 1_500_000_000)  // quiet: the baseline
        try await runTool("/usr/bin/afplay", ["/System/Library/Sounds/Pop.aiff"])
        let beepEnd = Date().timeIntervalSince(began)
        try await Task.sleep(nanoseconds: 3_500_000_000)  // you speak
        let recording = await recorder.stop()

        let mic = try timeline(of: recording.tracks.first { $0.speaker == Track.you })
        func window(_ from: Double, _ to: Double) -> ArraySlice<Float>? {
            let (a, b) = (Int(from * sampleRate), Int(to * sampleRate))
            return b <= mic.count ? mic[a..<b] : nil
        }
        guard let quiet = window(ready + 0.3, ready + 1.3), let speech = window(beepEnd + 0.5, beepEnd + 3.0) else {
            throw AppError("The microphone recording was too short for the voice check.")
        }
        return 10 * log10(max(power(speech), 1e-12) / max(power(quiet), 1e-12))
    }

    private static func heardWords(in track: Track?) async -> Int? {
        guard let track,
              let segments = try? await Transcriber.transcribe(tracks: [track], engine: .local, language: .english,
                                                               progress: { _, _, _ in })
        else { return nil }
        let heard = Set(words(segments.map(\.text).joined(separator: " ")))
        return Set(words(sentence)).filter(heard.contains).count
    }

    // MARK: Signal helpers

    /// The first chunk of a track as samples on the shared timeline (silence up to the chunk's start offset).
    private static func timeline(of track: Track?) throws -> [Float] {
        guard let chunk = track?.chunks.first else { return [] }
        let file = try AVAudioFile(forReading: chunk.url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            return []
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return [Float](repeating: 0, count: Int(chunk.offset * sampleRate))
            + Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    /// How loud the microphone was, in dB relative to the meeting audio, over the 100 ms frames in which the
    /// meeting audio was playing. nil when there was no meeting audio.
    static func echoLevel(mic: [Float], meeting: [Float]) -> Double? {
        let frame = Int(sampleRate / 10)
        var micPower = 0.0
        var meetingPower = 0.0
        for start in stride(from: 0, to: meeting.count - frame, by: frame) {
            let loud = power(meeting[start..<(start + frame)])
            guard loud > 1e-5 else { continue }  // about -50 dBFS: speech, not noise
            meetingPower += loud
            micPower += start + frame <= mic.count ? power(mic[start..<(start + frame)]) : 0
        }
        guard meetingPower > 0 else { return nil }
        return 10 * log10(max(micPower, 1e-12) / meetingPower)
    }

    private static func power(_ samples: ArraySlice<Float>) -> Double {
        samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(samples.count, 1))
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter }.map(String.init)
    }

    /// Runs a command-line tool and waits for it to finish.
    private static func runTool(_ path: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch { done.resume(throwing: error) }
        }
    }

    // MARK: Report

    private static func describe(_ label: String, _ reading: Reading) -> String {
        let level = reading.echoDB.map { String(format: "%.1f dB", $0) } ?? "no meeting audio captured"
        let heard = reading.heardWords.map { "\($0) of \(words(sentence).count) sentence words in its transcript" }
            ?? "transcript check skipped (whisper not available)"
        return "Echo cancellation \(label): microphone at \(level) relative to the meeting audio; \(heard)"
    }

    private static func verdict(off: Reading, on: Reading, voice: Double?) -> [String] {
        guard let offDB = off.echoDB, let onDB = on.echoDB else {
            return ["RESULT: INCONCLUSIVE: no system audio was captured. Is the sound muted, and is Screen Recording allowed?"]
        }
        guard offDB > -50 else {
            return ["RESULT: INCONCLUSIVE: the microphone barely heard the speakers. Turn the volume up, take the headphones off and check the microphone permission."]
        }
        var lines = [String(format: "Echo reduced by %.1f dB", offDB - onDB)]
        var problems: [String] = []
        if offDB - onDB < 6 { problems.append("echo cancellation reduced the echo by less than 6 dB") }
        if let voice {
            lines.append(String(format: "Your voice: %.1f dB above the quiet before the beep", voice))
            if voice < 10 { problems.append("your voice was missing or very quiet with echo cancellation on") }
        } else {
            lines.append("Voice check skipped")
        }
        return lines + [problems.isEmpty ? "RESULT: PASS" + (voice == nil ? " (voice not checked)" : "")
                                         : "RESULT: FAIL: " + problems.joined(separator: "; ")]
    }
}
