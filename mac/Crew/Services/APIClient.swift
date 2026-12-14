import AppKit
import Foundation

struct APIError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

/// Thin REST client for the Crew engine. Every request carries `Authorization: Bearer <token>`.
struct APIClient {
    let baseURL: URL
    let token: String

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private static let decoder = JSONDecoder()

    func url(_ path: String) -> URL {
        URL(string: baseURL.absoluteString + path)!
    }

    private func makeRequest(_ method: String, _ path: String, body: Data?, contentType: String?) -> URLRequest {
        var req = URLRequest(url: url(path))
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        req.httpBody = body
        return req
    }

    private func perform(_ req: URLRequest) async throws -> Data {
        let (data, response) = try await APIClient.session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw APIError(status: status, message: msg ?? HTTPURLResponse.localizedString(forStatusCode: status))
        }
        return data
    }

    /// JSON request with a dictionary body (keeps patches flexible).
    func send<T: Decodable>(_ method: String, _ path: String, json: [String: Any]? = nil, as type: T.Type = T.self) async throws -> T {
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) }
        let data = try await perform(makeRequest(method, path, body: body, contentType: body == nil ? nil : "application/json"))
        return try APIClient.decoder.decode(T.self, from: data)
    }

    func get<T: Decodable>(_ path: String, as type: T.Type = T.self) async throws -> T {
        try await send("GET", path, as: T.self)
    }

    /// Fire a request whose response body we don't need.
    func call(_ method: String, _ path: String, json: [String: Any]? = nil) async throws {
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) }
        _ = try await perform(makeRequest(method, path, body: body, contentType: body == nil ? nil : "application/json"))
    }

    func raw(_ path: String) async throws -> Data {
        try await perform(makeRequest("GET", path, body: nil, contentType: nil))
    }

    func upload<T: Decodable>(_ method: String, _ path: String, data: Data, mime: String, filename: String? = nil, as type: T.Type = T.self) async throws -> T {
        var req = makeRequest(method, path, body: data, contentType: mime)
        if let filename, let enc = filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            req.setValue(enc, forHTTPHeaderField: "X-Filename")
        }
        return try APIClient.decoder.decode(T.self, from: try await perform(req))
    }

    func health() async throws {
        var req = URLRequest(url: url("/health"))
        req.timeoutInterval = 5
        _ = try await perform(req)
    }

    static func pathEscape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }
}

/// Loads (and caches) authenticated images: agent avatars and chat photos.
@MainActor
final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, NSImage>()
    private var inflight: [String: Task<NSImage?, Never>] = [:]

    func cached(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }

    func image(path: String, api: APIClient?) async -> NSImage? {
        if let hit = cache.object(forKey: path as NSString) { return hit }
        guard let api else { return nil }
        if let running = inflight[path] { return await running.value }
        let task = Task<NSImage?, Never> {
            guard let data = try? await api.raw(path), let img = NSImage(data: data) else { return nil }
            return img
        }
        inflight[path] = task
        let img = await task.value
        inflight[path] = nil
        if let img { cache.setObject(img, forKey: path as NSString) }
        return img
    }

    func insert(_ image: NSImage, for path: String) { cache.setObject(image, forKey: path as NSString) }
}
