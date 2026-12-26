#if canImport(UIKit)
import AVFoundation
import PigeonKit

@MainActor
final class Microphone: Recorder {
    private let file = URL.temporaryDirectory.appending(path: "recording.wav")
    private var recorder: AVAudioRecorder?

    func start() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw CoreError("Pigeon may not use the microphone. Allow it in Settings.")
        }
        try AVAudioSession.sharedInstance().setCategory(.record)
        try AVAudioSession.sharedInstance().setActive(true)
        do {
            let recorder = try AVAudioRecorder(url: file, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ])
            guard recorder.record() else { throw CoreError("Pigeon could not start recording.") }
            self.recorder = recorder
        } catch {
            cancel()
            throw error
        }
    }

    func stop() throws -> Data {
        recorder?.stop()
        defer { cancel() }
        return try Data(contentsOf: file)
    }

    func cancel() {
        recorder?.stop()
        recorder?.deleteRecording()
        recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
#endif
