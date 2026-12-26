import Foundation
import PigeonKit
import StandInCore
import Testing
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
#endif

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DraftTests {
    let recorder = StandInRecorder()

    @Test func typedTextOrARecordingIsComposingAndAnEmptyDraftIsNot() async {
        let draft = Draft(recorder: recorder) { _ in "" }
        #expect(!draft.composing)
        draft.text = "Ple"
        #expect(draft.composing)
        draft.text = ""
        await draft.record()
        #expect(draft.composing)
    }

    @Test func dictationAddsTheTranscriptAfterWhatWasTyped() async {
        var heard: [Data] = []
        let draft = Draft(text: "Please", recorder: recorder) { audio in
            heard.append(audio)
            return "run the tests."
        }
        await draft.record()
        #expect(draft.voice == .recording)
        await draft.finish()
        #expect(heard == [Data("RIFF".utf8)])
        #expect(draft.text == "Please run the tests.")
        #expect(draft.voice == .idle)
    }

    @Test func showsTranscribingUntilTheTextArrives() async throws {
        var answer: CheckedContinuation<String, Never>?
        let draft = Draft(recorder: recorder) { _ in await withCheckedContinuation { answer = $0 } }
        await draft.record()
        let finishing = Task { await draft.finish() }
        try await until { draft.voice == .transcribing && answer != nil }
        answer?.resume(returning: "Hello.")
        await finishing.value
        #expect(draft.text == "Hello.")
    }

    @Test func aFailedTranscriptionKeepsTheRecordingForAnotherTry() async {
        var failures = ["the audio must be 16 kHz mono 16-bit WAV"]
        let draft = Draft(recorder: recorder) { _ in
            if !failures.isEmpty { throw CoreError(failures.removeFirst()) }
            return "Hello."
        }
        await draft.record()
        await draft.finish()
        #expect(draft.voice == .failed("the audio must be 16 kHz mono 16-bit WAV"))
        #expect(!recorder.recording)
        await draft.retry()
        #expect(draft.voice == .idle)
        #expect(draft.text == "Hello.")
    }

    @Test func aMicrophoneItMayNotUseFailsAndTryingAgainRecordsAfresh() async {
        let recorder = StandInRecorder(refusal: "Pigeon may not use the microphone.")
        let draft = Draft(recorder: recorder) { _ in "Hello." }
        await draft.record()
        #expect(draft.voice == .failed("Pigeon may not use the microphone."))
        recorder.refusal = nil
        await draft.retry()
        #expect(draft.voice == .recording)
    }

    @Test func discardingAFailedTranscriptionDropsTheRecording() async {
        var heard = 0
        let draft = Draft(recorder: recorder) { _ in
            heard += 1
            throw CoreError("500 CUDA out of memory")
        }
        await draft.record()
        await draft.finish()
        draft.discard()
        await draft.retry()
        #expect(heard == 1)
        #expect(draft.voice == .recording)
    }

    @Test func discardingARecordingStopsItAndKeepsTheText() async {
        let draft = Draft(text: "Typed.", recorder: recorder) { _ in "Heard." }
        await draft.record()
        draft.discard()
        #expect(!recorder.recording)
        #expect(draft.voice == .idle)
        #expect(draft.text == "Typed.")
    }

    @Test func sendingARecordingSendsOnceItsTranscriptIsInTheText() async {
        let draft = Draft(text: "Please", recorder: recorder) { _ in "run the tests." }
        var sent: [String] = []
        await draft.record()
        await draft.finish { sent.append(draft.text) }
        #expect(sent == ["Please run the tests."])
    }

    @Test func sendingARecordingWhoseTranscriptionFailsSendsNothing() async {
        let draft = Draft(text: "Please", recorder: recorder) { _ in throw CoreError("500 CUDA out of memory") }
        var sent = 0
        await draft.record()
        await draft.finish { sent += 1 }
        #expect(sent == 0)
    }

    @Test func sendingASilentRecordingSendsNothing() async {
        let draft = Draft(recorder: recorder) { _ in "" }
        var sent = 0
        await draft.record()
        await draft.finish { sent += 1 }
        #expect(sent == 0)
    }

    @Test func aRecordingStopsWhenItsDraftGoesAway() async {
        var draft: Draft? = Draft(recorder: recorder) { _ in "Heard." }
        await draft?.record()
        draft = nil
        #expect(!recorder.recording)
    }

    @Test func aRecordingThatStartsAfterItsDraftWasLeftStopsAtOnce() async {
        var draft: Draft? = Draft(recorder: recorder) { _ in "Heard." }
        let recording = Task { [draft] in await draft?.record() }
        draft = nil
        await recording.value
        #expect(!recorder.recording)
    }

    @Test func aSendPigeondAcceptsClearsTheTextAndImages() async throws {
        let draft = Draft(text: "Look.", recorder: recorder) { _ in "" }
        try draft.attach(StandInCore.picture)
        var sent: [(String, [Data])] = []
        await draft.send { text, images in
            sent.append((text, images))
            return true
        }
        #expect(sent.map(\.0) == ["Look."])
        #expect(sent.map(\.1) == [[StandInCore.picture]])
        #expect(draft.isEmpty)
    }

    @Test func aRefusedSendKeepsTheTextAndImages() async throws {
        let draft = Draft(text: "Look.", recorder: recorder) { _ in "" }
        try draft.attach(StandInCore.picture)
        await draft.send { _, _ in false }
        #expect(draft.text == "Look.")
        #expect(draft.images == [StandInCore.picture])
    }

    @Test func textTypedWhileSendingStaysInTheDraftButTheSentImagesLeave() async throws {
        let draft = Draft(text: "Look.", recorder: recorder) { _ in "" }
        try draft.attach(StandInCore.picture)
        await draft.send { _, _ in
            draft.text = "Look again."
            return true
        }
        #expect(draft.text == "Look again.")
        #expect(draft.images.isEmpty)
    }

    @Test func anImageAttachedWhileSendingStaysAndTheSentOneLeaves() async throws {
        let draft = Draft(recorder: recorder) { _ in "" }
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])
        try draft.attach(StandInCore.picture)
        await draft.send { _, _ in
            try? draft.attach(jpeg)
            return true
        }
        #expect(draft.images == [jpeg])
    }

    @Test func aSecondSendWhileTheFirstIsInFlightSendsNothing() async throws {
        let draft = Draft(text: "Look.", recorder: recorder) { _ in "" }
        var sends = 0
        var accept: CheckedContinuation<Bool, Never>?
        let first = Task {
            await draft.send { _, _ in
                sends += 1
                return await withCheckedContinuation { accept = $0 }
            }
        }
        try await until { draft.sending && accept != nil }
        await draft.send { _, _ in
            sends += 1
            return true
        }
        accept?.resume(returning: true)
        await first.value
        #expect(sends == 1)
        #expect(!draft.sending)
    }

    @Test func keepsJPEGAndPNGAsTheyAre() throws {
        let draft = Draft(recorder: recorder) { _ in "" }
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])
        try draft.attach(jpeg)
        try draft.attach(StandInCore.picture)
        #expect(draft.images == [jpeg, StandInCore.picture])
    }

    @Test func removesAnAttachedImage() throws {
        let draft = Draft(recorder: recorder) { _ in "" }
        try draft.attach(Data([0xFF, 0xD8, 0xFF, 0xE0]))
        try draft.attach(StandInCore.picture)
        draft.detach(at: 0)
        #expect(draft.images == [StandInCore.picture])
    }

    @Test func refusesImagesBeyondWhatOneMessageCarries() throws {
        let draft = Draft(recorder: recorder) { _ in "" }
        let photo = Data([0xFF, 0xD8, 0xFF]) + Data(count: 20 << 20)
        try draft.attach(photo)
        try draft.attach(photo)
        #expect(throws: CoreError("One message carries at most 45 MB of images.")) { try draft.attach(photo) }
        #expect(draft.images.count == 2)
    }

    @Test func refusesWhatIsNotAnImage() {
        let draft = Draft(recorder: recorder) { _ in "" }
        #expect(throws: CoreError("Pigeon cannot read this image.")) { try draft.attach(Data("not an image".utf8)) }
        #expect(draft.images.isEmpty)
    }

    @Test func aLeadingBangMakesTheTextAShellCommand() {
        let draft = Draft(text: "! git status ", recorder: recorder) { _ in "" }
        #expect(draft.shellCommand == "git status")
        draft.text = "!"
        #expect(draft.shellCommand == nil)
        draft.text = "Run ! later"
        #expect(draft.shellCommand == nil)
    }

    @Test func aBangWithPhotosGoesToPiAsAPrompt() throws {
        let draft = Draft(text: "!what is this", images: [Data([0xFF, 0xD8, 0xFF])], recorder: recorder) { _ in "" }
        #expect(draft.shellCommand == nil)
    }

    @Test func aSlashListsTheCommandsMatchingWhatFollowsIt() throws {
        let commands = try JSONDecoder().decode([SlashCommand].self, from: Data(#"""
        [{"name":"skill:review","source":"skill"},{"name":"fix-tests","source":"prompt"},{"name":"gate","source":"extension"}]
        """#.utf8))
        let draft = Draft(text: "/", recorder: recorder) { _ in "" }
        #expect(draft.suggestions(from: commands).map(\.name) == ["skill:review", "fix-tests", "gate"])
        draft.text = "/REV"
        #expect(draft.suggestions(from: commands).map(\.name) == ["skill:review"])
        draft.choose(commands[1])
        #expect(draft.text == "/fix-tests ")
        #expect(draft.suggestions(from: commands).isEmpty)
        draft.text = "Use /gate"
        #expect(draft.suggestions(from: commands).isEmpty)
    }

    #if canImport(ImageIO)
    @Test func convertsAnyOtherImageToJPEG() throws {
        let draft = Draft(recorder: recorder) { _ in "" }
        try draft.attach(tiff(StandInCore.picture))
        #expect(try #require(draft.images.first).starts(with: [0xFF, 0xD8, 0xFF]))
    }

    private func tiff(_ png: Data) throws -> Data {
        let tiff = NSMutableData()
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let destination = try #require(CGImageDestinationCreateWithData(tiff, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        try #require(CGImageDestinationFinalize(destination))
        return tiff as Data
    }
    #endif
}
