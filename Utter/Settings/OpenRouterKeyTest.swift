import Foundation

// Keep URL validation at the boundary; no forced unwraps in network request paths.
enum OpenRouterEndpoint {
    static func url(_ value: String) throws -> URL {
        guard let url = URL(string: value), url.scheme == "https", url.host == "openrouter.ai" else {
            throw UtterError.message("Invalid OpenRouter endpoint.")
        }
        return url
    }
}

struct OpenRouterKeyInfo: Decodable, Equatable {
    let usage: Double
    let limitRemaining: Double?
    enum CodingKeys: String, CodingKey { case usage; case limitRemaining = "limit_remaining" }
    var message: String {
        if let limitRemaining {
            return "Key works. Remaining key limit: \(limitRemaining.formatted(.currency(code: "USD")))."
        }
        return "Key works. No key spending limit. Usage: \(usage.formatted(.currency(code: "USD"))). Check your account for available credits."
    }
}

enum OpenRouterKeyTest {
    static func request(key: String) throws -> URLRequest {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw UtterError.message("Paste or save an OpenRouter key first.") }
        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/key"))
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
    static func decode(_ data: Data, status: Int) throws -> OpenRouterKeyInfo {
        try OpenRouterRequestBuilder.validate(status, data: data)
        struct Response: Decodable { let data: OpenRouterKeyInfo }
        do { return try JSONDecoder().decode(Response.self, from: data).data }
        catch { throw UtterError.message("OpenRouter returned unreadable key information. Try again.") }
    }
    static func test(key: String, session: URLSession = .shared) async throws -> OpenRouterKeyInfo {
        let (data, response) = try await session.data(for: request(key: key))
        return try decode(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
