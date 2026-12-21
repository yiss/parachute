@preconcurrency import CohereMetal
import Foundation
import Synchronization

/// Runs every transcription on one serial, user-interactive queue: on the GPU with the cohere-metal
/// `Engine` (which handles one transcription at a time), or through a cloud API. Partials, finals and
/// keep-warm passes are serialized here.
final class ASRWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "parachute.voice.asr", qos: .userInteractive)
    private let engine: Engine?
    private let remote: RemoteTranscriber?

    init(modelDirectory: URL) throws {
        let weights = modelDirectory.appendingPathComponent("weights.bin")
        guard FileManager.default.fileExists(atPath: weights.path) else {
            throw VoiceEngine.VoiceError.modelMissing(modelDirectory)
        }
        engine = try Engine(folder: modelDirectory)
        remote = nil
    }

    init(remote config: VoiceEngine.RemoteASR) {
        engine = nil
        remote = RemoteTranscriber(config: config)
    }

    var isRemote: Bool { remote != nil }

    /// Runs on `queue`. Returns the text and the wall time in seconds.
    func transcribe(_ samples: [Float], language: String) -> (text: String, seconds: Double) {
        guard samples.count >= 1_600 else { return ("", 0) }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let text: String
        if let engine {
            text = (try? engine.transcribe(samples, mode: .clean, language: language).text) ?? ""
        } else {
            text = remote?.transcribe(samples, language: language) ?? ""
        }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines),
                Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
    }

    /// Runs on `queue`: the model on 1 s of silence, to keep the GPU clocks up.
    func keepWarm() { try? engine?.keepWarm() }

    var gpuAllocatedBytes: Int { engine?.device.currentAllocatedSize ?? 0 }
}

/// OpenAI-style `POST /audio/transcriptions` (OpenAI, Groq, and compatible servers), called
/// synchronously from the ASR queue.
final class RemoteTranscriber: @unchecked Sendable {
    private let config: VoiceEngine.RemoteASR
    private let session: URLSession

    init(config: VoiceEngine.RemoteASR) {
        self.config = config
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        session = URLSession(configuration: c)
    }

    func transcribe(_ samples: [Float], language: String) -> String {
        let boundary = "parachute-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", config.model)
        field("response_format", "json")
        if language != "auto" { field("language", language) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(Self.wav(samples))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: config.baseURL.appendingPathComponent("audio/transcriptions"))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !config.apiKey.isEmpty { request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = body

        let done = DispatchSemaphore(value: 0)
        let text = Mutex("")
        session.dataTask(with: request) { data, response, _ in
            defer { done.signal() }
            guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            text.withLock { $0 = json["text"] as? String ?? "" }
        }.resume()
        done.wait()
        return text.withLock { $0 }
    }

    /// 16 kHz mono float samples as a 16-bit PCM WAV file.
    static func wav(_ samples: [Float], rate: Int = 16_000) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        d.append(Data("RIFF".utf8)); u32(36 + bytes); d.append(Data("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append(Data("data".utf8)); u32(bytes)
        d.reserveCapacity(d.count + samples.count * 2)
        for s in samples {
            let v = Int16(max(-1, min(1, s)) * 32767)
            withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
        }
        return d
    }
}
