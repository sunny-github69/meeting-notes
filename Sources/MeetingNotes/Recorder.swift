import AVFoundation
import ScreenCaptureKit

struct Track: Codable {
    static let you = "You"
    static let others = "Others"

    let speaker: String
    let chunks: [ChunkedWavWriter.Chunk]
}

/// Writes mono 16 kHz PCM into 10-minute WAV chunks, so each stays under Whisper's 25 MB upload limit.
final class ChunkedWavWriter {
    struct Chunk: Codable {
        let url: URL
        let offset: TimeInterval  // seconds from the start of the meeting
    }

    private static let sampleRate = 16_000.0
    private static let chunkFrames = AVAudioFramePosition(sampleRate * 600)

    private let dir: URL
    private let name: String
    private let sessionStart: Date
    private let queue = DispatchQueue(label: "wav-writer")
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var framesInChunk: AVAudioFramePosition = 0
    private var chunks: [Chunk] = []
    private var interrupted = false

    init(dir: URL, name: String, sessionStart: Date) {
        self.dir = dir
        self.name = name
        self.sessionStart = sessionStart
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        queue.async {
            do { try self.write(buffer) } catch { NSLog("Audio write failed: \(error)") }
        }
    }

    /// Call when the audio source stopped for a while. The next buffer starts a new chunk timed by the
    /// clock, so what was missed doesn't shift the timestamps of everything after it.
    func interrupt() {
        queue.async {
            self.file = nil
            self.interrupted = true
        }
    }

    func finish() -> [Chunk] {
        queue.sync {
            file = nil
            return chunks
        }
    }

    private func write(_ input: AVAudioPCMBuffer) throws {
        if file == nil || framesInChunk >= Self.chunkFrames { try openChunk() }
        guard let file else { return }
        let outFormat = file.processingFormat
        if converter == nil || converter?.inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: outFormat)
        }
        let capacity = AVAudioFrameCount(Double(input.frameLength) * outFormat.sampleRate / input.format.sampleRate) + 1024
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        if let error { throw error }
        try file.write(from: out)
        framesInChunk += AVAudioFramePosition(out.frameLength)
    }

    private func openChunk() throws {
        let continued = interrupted ? nil : chunks.last.map { $0.offset + Double(framesInChunk) / Self.sampleRate }
        let offset = continued ?? Date().timeIntervalSince(sessionStart)
        interrupted = false
        let url = dir.appendingPathComponent("\(name)-\(chunks.count).wav")
        file = try AVAudioFile(
            forWriting: url,
            settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.sampleRate,
                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false],
            commonFormat: .pcmFormatInt16, interleaved: true)
        framesInChunk = 0
        chunks.append(Chunk(url: url, offset: offset))
    }
}

private extension CMSampleBuffer {
    func pcmBuffer() -> AVAudioPCMBuffer? {
        guard let desc = formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc),
              let format = AVAudioFormat(streamDescription: asbd) else { return nil }
        let frames = AVAudioFrameCount(numSamples)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            self, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }

    var completeFrame: CVPixelBuffer? {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int, SCFrameStatus(rawValue: status) == .complete else { return nil }
        return imageBuffer
    }
}

/// Everything captured for one meeting. Saved as recording.json when recording stops, so the meeting can
/// wait in the processing queue, survive an app restart, and be retried after a failure.
struct Recording: Codable {
    static let fileName = "recording.json"

    let app: MeetingApp?
    let tracks: [Track]
    let speakers: [SpeakerDetector.Sample]
    let participants: [String]  // names seen on screen

    func save(in dir: URL) throws {
        try JSONEncoder().encode(self).write(to: dir.appendingPathComponent(Self.fileName))
    }

    static func load(from dir: URL) -> Recording? {
        (try? Data(contentsOf: dir.appendingPathComponent(fileName)))
            .flatMap { try? JSONDecoder().decode(Recording.self, from: $0) }
    }

    static func isPending(in dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent(fileName).path)
    }

    /// Deletes the audio and intermediate files once the notes are saved. Keeps transcript.md, notes.md
    /// and meeting.json.
    static func discardAudio(in dir: URL) {
        let fm = FileManager.default
        for chunk in load(from: dir)?.tracks.flatMap(\.chunks) ?? [] {
            let base = chunk.url.deletingPathExtension()
            for file in [chunk.url, base.appendingPathExtension("json"), base.appendingPathExtension("segments.json")] {
                try? fm.removeItem(at: file)
            }
        }
        try? fm.removeItem(at: dir.appendingPathComponent(fileName))
    }
}

/// Captures the meeting's audio (the other participants) through ScreenCaptureKit and your microphone
/// through AVAudioEngine. Everything stays on this Mac; no bot joins the call.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let microphoneQueue = DispatchQueue(label: "microphone")  // guards the microphone properties
    private var microphone: AVAudioEngine?
    private var microphoneObserver: NSObjectProtocol?
    private(set) var sessionStart = Date()  // chunk offsets count from here
    private(set) var microphoneRestarts = 0
    private(set) var microphoneFormat = "not started"
    private var others: ChunkedWavWriter?
    private var mine: ChunkedWavWriter?
    private var detector: SpeakerDetector?
    private var app: MeetingApp?

    func start(into dir: URL, app: MeetingApp?, detectSpeakers: Bool,
               onSpeaker: @escaping @MainActor (SpeakerDetector.Status) -> Void) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw AppError("Microphone access denied. Enable it in System Settings → Privacy & Security.")
        }
        let started = Date()
        sessionStart = started
        self.app = app
        others = ChunkedWavWriter(dir: dir, name: "others", sessionStart: started)
        mine = ChunkedWavWriter(dir: dir, name: "you", sessionStart: started)
        try await startCapture(sessionStart: started, detectSpeakers: detectSpeakers, onSpeaker: onSpeaker)
        try microphoneQueue.sync {
            microphoneRestarts = 0
            try startMicrophone()
        }
    }

    func stop() async -> Recording {
        microphoneQueue.sync { stopMicrophone() }
        try? await stream?.stopCapture()
        stream = nil
        let detected = detector?.finish()
        return Recording(
            app: app,
            tracks: [Track(speaker: Track.others, chunks: others?.finish() ?? []),
                     Track(speaker: Track.you, chunks: mine?.finish() ?? [])],
            speakers: detected?.samples ?? [],
            participants: detected?.participants ?? [])
    }

    private func startCapture(sessionStart: Date, detectSpeakers: Bool,
                              onSpeaker: @escaping @MainActor (SpeakerDetector.Status) -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else { throw AppError("No display found.") }
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 1
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)  // 1 fps is plenty for speaker detection
        config.showsCursor = false

        // Zoom: only its own audio and windows. Meet/Teams play audio from helper processes, and with no
        // known app there is nothing to filter on, so those record all system audio (except this app).
        let ownApps = content.applications.filter { running in
            app?.bundleIDs.contains(running.bundleIdentifier) == true
        }
        let filter = app?.capturesOwnAudioOnly == true && !ownApps.isEmpty
            ? SCContentFilter(display: display, including: ownApps, exceptingWindows: [])
            : SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])

        detector = nil
        if let app, detectSpeakers {
            // Retina-sharp name labels for OCR, capped so the per-frame pixel scan stays cheap.
            let scale = min(2, 2560 / Double(display.width))
            config.width = Int(Double(display.width) * scale)
            config.height = Int(Double(display.height) * scale)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            detector = SpeakerDetector(app: app, sessionStart: sessionStart, displayFrame: display.frame,
                                       frameWidth: config.width, onChange: onSpeaker)
        } else {
            config.width = 2  // audio only; keep the unavoidable video stream tiny
            config.height = 2
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "meeting-frames"))
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "system-audio"))
        try await stream.startCapture()
        self.stream = stream
    }

    private func startMicrophone() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // If the audio setup keeps changing under voice processing, go on with the plain microphone.
        if Prefs.echoCancellation, microphoneRestarts < 5 { enableEchoCancellation(on: input) }
        let echoCancelled = input.isVoiceProcessingEnabled
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AppError("No microphone found.") }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [mine] buffer, _ in
            // Voice processing may deliver several channels; the recording is mono, so take the first.
            mine?.append(echoCancelled ? (buffer.firstChannel ?? buffer) : buffer)
        }
        try engine.start()

        stopMicrophone()
        microphone = engine
        microphoneFormat = "\(Int(format.sampleRate)) Hz, \(format.channelCount) channel(s), echo cancellation \(echoCancelled ? "on" : "off")"
        NSLog("Microphone: \(microphoneFormat)")
        // The engine stops itself when the audio device or its format changes (headphones plugged in, another
        // app reconfiguring it). The short delay lets a burst of changes settle.
        microphoneObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            self?.microphoneQueue.asyncAfter(deadline: .now() + 0.3) {
                if let engine { self?.restartMicrophone(replacing: engine) }
            }
        }
    }

    private func stopMicrophone() {
        if let microphoneObserver { NotificationCenter.default.removeObserver(microphoneObserver) }
        microphoneObserver = nil
        microphone?.inputNode.removeTap(onBus: 0)
        microphone?.stop()
        microphone = nil
    }

    /// Replaces a stopped engine with a new one, which picks up the new device and format. Does nothing when
    /// the engine survived the change, was already replaced, or the recording has ended.
    private func restartMicrophone(replacing old: AVAudioEngine) {
        guard microphone === old, !old.isRunning else { return }
        microphoneRestarts += 1
        mine?.interrupt()
        do {
            try startMicrophone()
        } catch {
            NSLog("Microphone restart failed, trying again: \(error)")
            microphoneQueue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.restartMicrophone(replacing: old) }
        }
    }

    /// macOS voice processing subtracts what the speakers play from the microphone signal (experimental,
    /// off by default). It also ducks other apps' volume, so ducking is kept at the minimum. If it can't
    /// start, the plain microphone is recorded.
    private func enableEchoCancellation(on input: AVAudioInputNode) {
        do {
            try input.setVoiceProcessingEnabled(true)
            if #available(macOS 14.0, *) {
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
            }
        } catch {
            NSLog("Echo cancellation unavailable, recording the plain microphone: \(error)")
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard buffer.isValid else { return }
        switch type {
        case .audio:
            if let pcm = buffer.pcmBuffer() { others?.append(pcm) }
        case .screen:
            if let detector, let frame = buffer.completeFrame { detector.process(frame) }
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("Capture stopped: \(error)")
    }
}

private extension AVAudioPCMBuffer {
    /// The first channel as a mono copy, or nil when the buffer is already mono or not Float32.
    var firstChannel: AVAudioPCMBuffer? {
        guard format.channelCount > 1, let source = floatChannelData,
              let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                             channels: 1, interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frameLength),
              let target = mono.floatChannelData else { return nil }
        memcpy(target[0], source[0], Int(frameLength) * MemoryLayout<Float>.size)
        mono.frameLength = frameLength
        return mono
    }
}
