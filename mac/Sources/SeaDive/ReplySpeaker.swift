import AVFoundation
import Foundation

/// Only the text of the reply goes to the configured gateway. Playback uses
/// the returned audio in memory, with no system voice or on-disk audio cache.
@MainActor
protocol ReplySpeaker: AnyObject {
    var isSpeaking: Bool { get }
    func prepare(_ request: URLRequest) async throws
    func play() throws
    func stop()
}

@MainActor
final class OpenAICompatibleSpeaker: ReplySpeaker {
    static let defaultModel = "tts-1"
    static let defaultVoice = "alloy"

    private var player: AVAudioPlayer?
    private let network: URLSession
    var isSpeaking: Bool { player?.isPlaying == true }

    init(network: URLSession = URLSession(configuration: .ephemeral)) {
        self.network = network
    }

    func prepare(_ request: URLRequest) async throws {
        stop()
        let bytes: Data
        let response: URLResponse
        do {
            (bytes, response) = try await network.data(for: request, delegate: NoModelRedirects())
        } catch {
            try Task.checkCancellation()
            if (error as? URLError)?.code == .timedOut {
                throw ObservationError("The speech request timed out.")
            }
            throw ObservationError("Couldn’t reach the speech endpoint.")
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw ObservationError("Missing HTTP response for speech.")
        }
        switch http.statusCode {
        case 200...299: break
        case 401, 403: throw ObservationError("The endpoint denied speech access. Check the key and model access.")
        case 400, 404, 422: throw ObservationError("Check the speech model, voice and audio/speech route.")
        case 429: throw ObservationError("The speech endpoint is busy. Try again shortly.")
        default: throw ObservationError("Speech request failed (HTTP \(http.statusCode)).")
        }
        // Errors from a proxy may contain a copy of the original request.
        // Never display a server response body or send it to the command parser.
        guard (44...12_000_000).contains(bytes.count),
              bytes.starts(with: "RIFF".utf8), bytes[8..<12].elementsEqual("WAVE".utf8),
              let audio = try? AVAudioPlayer(data: bytes, fileTypeHint: AVFileType.wav.rawValue),
              audio.duration.isFinite, audio.duration > 0, audio.duration < 180 else {
            throw ObservationError("The endpoint returned invalid or oversized WAV audio.")
        }
        try Task.checkCancellation()
        player = audio
    }

    func play() throws {
        guard let player, player.prepareToPlay(), player.play() else {
            throw ObservationError("Couldn’t play the spoken reply. Check audio output.")
        }
    }

    func stop() {
        player?.stop()
        player = nil
    }
}
