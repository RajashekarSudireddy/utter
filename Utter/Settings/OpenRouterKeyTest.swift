import Foundation

// Keep URL validation at the boundary; no forced unwraps in network request paths.
enum OpenRouterEndpoint {
    static func url(_ value: String) throws -> URL {
        UtterCoreBridge.ensureThread()
        let valid = UtterCoreBridge.withUTF8(value) { ptr, len in
            utter_openrouter_validate_endpoint(ptr, len)
        }
        guard valid, let url = URL(string: value) else {
            throw UtterError.message("Invalid OpenRouter endpoint.")
        }
        return url
    }
}

struct OpenRouterKeyInfo: Decodable, Equatable, Sendable {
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
        let key = APIKeyStore.normalize(key)
        guard !key.isEmpty else { throw UtterError.message("Paste or save an OpenRouter key first.") }
        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/key"))
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
    static func decode(_ data: Data, status: Int) throws -> OpenRouterKeyInfo {
        let code = Int32(clamping: status)
        var usage: Double = 0
        var hasLimit = false
        var limit: Double = 0
        _ = try UtterCoreBridge.withData(data) { ptr, len in
            try UtterCoreBridge.callBytes(initialCapacity: 256) { outPtr, outLen, outHandle, outStatus in
                utter_openrouter_decode_key_info(
                    code,
                    ptr, len,
                    &usage, &hasLimit, &limit,
                    outPtr, outLen, outHandle, outStatus
                )
            }
        }
        return OpenRouterKeyInfo(usage: usage, limitRemaining: hasLimit ? limit : nil)
    }
    static func test(key: String, session: URLSession = .shared) async throws -> OpenRouterKeyInfo {
        let (data, response) = try await session.data(for: request(key: key))
        return try decode(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
