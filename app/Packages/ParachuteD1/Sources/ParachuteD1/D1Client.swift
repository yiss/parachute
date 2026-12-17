import Foundation

/// Client for the d1-2B sidecar (`sidecars/d1/run.sh`, default `http://127.0.0.1:9931`).
///
/// One `URLSession` with keep-alive; the sidecar runs requests one at a time, so concurrent `ask`s queue
/// on the server in arrival order. Ask every question about a frame in one call: the picture dominates
/// the cost (≈1.2 s at 1280 px, ≈0.5 s at 768 px on an M3 Pro) and extra questions are nearly free.
public actor D1Client {
    public nonisolated let baseURL: URL
    private let session: URLSession
    private let encoder: JSONEncoder

    public init(baseURL: URL = URL(string: "http://127.0.0.1:9931")!, timeout: TimeInterval = 30) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 4
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
        encoder = JSONEncoder()
        // Base64 has slashes; escaping them would grow every image by ~3%.
        encoder.outputFormatting = [.withoutEscapingSlashes]
    }

    public init(baseURL: String) {
        self.init(baseURL: URL(string: baseURL)!)
    }

    /// True once the server has loaded the model.
    public func health() async -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "health"))
        request.timeoutInterval = 2
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Asks `questions` about `state` (text, or nil when the pictures are the whole state) and `images`
    /// (JPEG or PNG bytes). `box`/`boxes` questions need exactly one image.
    public func ask(state: String?, images: [Data] = [], questions: [String: D1Question]) async throws
        -> [String: D1Answer]
    {
        try await query(state: state, images: images, questions: questions).answers
    }

    /// `ask`, with the token count and server time.
    public func query(state: String?, images: [Data] = [], questions: [String: D1Question]) async throws
        -> D1Response
    {
        let body = Wire.Request(state: state, images: images.map(Self.dataURL), questions: questions)
        var request = URLRequest(url: baseURL.appending(path: "v1/systemone"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return try D1Response.decode(data, status: status)
    }

    static func dataURL(_ image: Data) -> String {
        let mime = image.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
        return "data:\(mime);base64,\(image.base64EncodedString())"
    }
}

/// Answers d1 questions: the local d1-2B server, or a cloud model standing in for it.
public protocol DecisionClient: Sendable {
    func ask(state: String?, images: [Data], questions: [String: D1Question]) async throws -> [String: D1Answer]
    func health() async -> Bool
}

extension D1Client: DecisionClient {}
