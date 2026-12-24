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
        let echoDB: Double?  // microphone level relative to the meeting audio; nil if either was not recorded
        let heardWords: Int?  // sentence words found in the microphone's transcript; nil if not transcribed
        let coverage: Double  // share of the run the microphone really recorded; a stopped mic also hears no echo
        let microphone: String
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
            var voice: Result<Double, Error>?
            if checkVoice {
                do { voice = .success(try await measureVoice()) } catch { voice = .failure(error) }
            }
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
        let elapsed = Date().timeIntervalSince(recorder.sessionStart)
        let recording = await recorder.stop()

        let meetingTrack = recording.tracks.first { $0.speaker == Track.others }
        let micTrack = recording.tracks.first { $0.speaker == Track.you }
        let mic = try timeline(of: micTrack)
        let meeting = try timeline(of: meetingTrack)
        let heard = await heardWords(in: micTrack)
        return Reading(echoDB: echoLevel(mic: mic, meeting: meeting), heardWords: heard,
                       coverage: try coverage(of: micTrack, elapsed: elapsed), microphone: describe(recorder))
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
        try await recorder.start(into: dir, app: nil, detectSpeakers: false) { _ in }
        let ready = Date().timeIntervalSince(recorder.sessionStart)
        try await Task.sleep(nanoseconds: 1_500_000_000)  // quiet: the baseline
        try await runTool("/usr/bin/afplay", ["/System/Library/Sounds/Pop.aiff"])
        let beepEnd = Date().timeIntervalSince(recorder.sessionStart)
        try await Task.sleep(nanoseconds: 3_500_000_000)  // you speak
        let elapsed = Date().timeIntervalSince(recorder.sessionStart)
        let recording = await recorder.stop()

        let track = recording.tracks.first { $0.speaker == Track.you }
        let mic = try timeline(of: track)
        guard let quiet = level(of: mic, from: ready + 0.3, to: ready + 1.3),
              let speech = level(of: mic, from: beepEnd + 0.5, to: beepEnd + 3.0) else {
            let share = Int(try coverage(of: track, elapsed: elapsed) * 100)
            throw AppError("the microphone recorded only \(share)% of the voice check (\(describe(recorder)))")
        }
        return 10 * log10(max(speech, 1e-12) / max(quiet, 1e-12))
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

    /// A track as samples on the shared timeline, with NaN where nothing was recorded, so that a gap is never
    /// mistaken for silence.
    private static func timeline(of track: Track?) throws -> [Float] {
        var samples: [Float] = []
        for chunk in track?.chunks ?? [] {
            let file = try AVAudioFile(forReading: chunk.url)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
                continue
            }
            try file.read(into: buffer)
            guard let channel = buffer.floatChannelData?[0] else { continue }
            samples += [Float](repeating: .nan, count: max(0, Int(chunk.offset * sampleRate) - samples.count))
            samples += UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        }
        return samples
    }

    /// How much of the run a track really recorded, from 0 to 1, counted from its first sample.
    private static func coverage(of track: Track?, elapsed: TimeInterval) throws -> Double {
        guard let track, let first = track.chunks.first else { return 0 }
        let recorded = try track.chunks.reduce(0.0) {
            $0 + Double(try AVAudioFile(forReading: $1.url).length) / sampleRate
        }
        return min(1, recorded / max(elapsed - first.offset, 0.1))
    }

    /// How loud the microphone was, in dB relative to the meeting audio, over the 100 ms frames in which the
    /// meeting audio was playing. Frames the microphone didn't record are left out, not counted as silence.
    /// nil when no such frame exists.
    static func echoLevel(mic: [Float], meeting: [Float]) -> Double? {
        let frame = Int(sampleRate / 10)
        var micPower = 0.0
        var meetingPower = 0.0
        for start in stride(from: 0, to: meeting.count - frame, by: frame) {
            let loud = power(meeting[start..<(start + frame)])
            guard loud > 1e-5, start + frame <= mic.count else { continue }  // about -50 dBFS: speech, not noise
            let heard = power(mic[start..<(start + frame)])
            guard !heard.isNaN else { continue }
            meetingPower += loud
            micPower += heard
        }
        guard meetingPower > 0 else { return nil }
        return 10 * log10(max(micPower, 1e-12) / meetingPower)
    }

    /// Mean power between two times in seconds, or nil when less than half of that was recorded.
    static func level(of samples: [Float], from start: Double, to end: Double) -> Double? {
        let first = Int(start * sampleRate)
        let last = Int(end * sampleRate)
        guard first < samples.count else { return nil }
        let recorded = samples[first..<min(last, samples.count)].filter { !$0.isNaN }
        return recorded.count * 2 >= last - first ? power(recorded[...]) : nil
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
        let level = reading.echoDB.map { String(format: "%.1f dB", $0) } ?? "no level"
        let heard = reading.heardWords.map { "\($0) of \(words(sentence).count) sentence words in its transcript" }
            ?? "transcript check skipped (whisper not available)"
        return """
        Echo cancellation \(label): microphone at \(level) relative to the meeting audio; \(heard)
            microphone recorded \(Int(reading.coverage * 100))% of the run (\(reading.microphone))
        """
    }

    private static func describe(_ recorder: Recorder) -> String {
        "\(recorder.microphoneFormat), \(recorder.microphoneRestarts) restart(s)"
    }

    private static func verdict(off: Reading, on: Reading, voice: Result<Double, Error>?) -> [String] {
        guard let offDB = off.echoDB, let onDB = on.echoDB else {
            return ["RESULT: INCONCLUSIVE: the system audio or the microphone was not recorded. Is the sound muted, and are Screen Recording and Microphone allowed?"]
        }
        guard offDB > -50 else {
            return ["RESULT: INCONCLUSIVE: the microphone barely heard the speakers. Turn the volume up, take the headphones off and check the microphone permission."]
        }
        var lines = [String(format: "Echo reduced by %.1f dB", offDB - onDB)]
        var problems: [String] = []
        if offDB - onDB < 6 { problems.append("echo cancellation reduced the echo by less than 6 dB") }
        if min(off.coverage, on.coverage) < 0.9 { problems.append("the microphone stopped recording during part of the test") }
        switch voice {
        case .success(let level):
            lines.append(String(format: "Your voice: %.1f dB above the quiet before the beep", level))
            if level < 10 { problems.append("your voice was missing or very quiet with echo cancellation on") }
        case .failure(let error):
            problems.append(error.localizedDescription)
        case nil:
            lines.append("Voice check skipped")
        }
        return lines + [problems.isEmpty ? "RESULT: PASS" + (voice == nil ? " (voice not checked)" : "")
                                         : "RESULT: FAIL: " + problems.joined(separator: "; ")]
    }
}
