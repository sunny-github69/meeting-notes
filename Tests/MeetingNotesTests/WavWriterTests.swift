import AVFoundation
import XCTest
@testable import MeetingNotes

final class WavWriterTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: dir)
    }

    private func buffer(seconds: Double, sampleRate: Double) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let frames = AVAudioFrameCount(seconds * sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        return buffer
    }

    func testKeepsOneChunkWhileAudioIsContinuous() throws {
        let writer = ChunkedWavWriter(dir: dir, name: "you", sessionStart: Date())
        for _ in 0..<10 { writer.append(try buffer(seconds: 0.1, sampleRate: 48_000)) }
        let chunks = writer.finish()
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(Double(try AVAudioFile(forReading: chunks[0].url).length) / 16_000, 1, accuracy: 0.05)
    }

    func testAnInterruptionStartsANewChunkTimedByTheClock() throws {
        let writer = ChunkedWavWriter(dir: dir, name: "you", sessionStart: Date())
        writer.append(try buffer(seconds: 0.1, sampleRate: 48_000))
        writer.interrupt()
        Thread.sleep(forTimeInterval: 1)
        writer.append(try buffer(seconds: 0.1, sampleRate: 24_000))  // the new device may use another rate
        let chunks = writer.finish()
        XCTAssertEqual(chunks.count, 2)
        XCTAssertGreaterThanOrEqual(chunks[1].offset - chunks[0].offset, 0.9)  // not 0.1, the audio written
    }
}
