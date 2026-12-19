import Foundation

/// APIクライアント。通信とレート制限の処理はすべてここに集める。
///
/// - トークンはKeychainから読むだけで、ログ出力・外部送信はしない
/// - 429が返ったら retry_after だけ待ってやり直す(最大3回)。全体の制限(global)なら全リクエストを止める
/// - X-RateLimit-* ヘッダーでバケットごとの残り回数を覚え、0ならリセットまで待ってから送る
/// - APIを呼ぶのは画面を開いている時とボタンを押した時だけ(自動処理はしない)
actor ChatAPI {
    static let shared = ChatAPI()

    enum APIError: LocalizedError {
        case notConfigured
        case noToken
        case unauthorized
        case forbidden
        case notFound
        case server(Int, String)

        var errorDescription: String? {
            switch self {
            case .notConfigured: return "接続先が設定されていません"
            case .noToken: return "トークンが設定されていません(iPhoneで設定してください)"
            case .unauthorized: return "トークンが無効です"
            case .forbidden: return "閲覧する権限がありません"
            case .notFound: return "見つかりません"
            case .server(let code, let message): return message.isEmpty ? "エラー(\(code))" : message
            }
        }
    }

    nonisolated static let apiBase: String = info("ApiBase")
    nonisolated static let cdnBase: String = info("CdnBase")

    private nonisolated static func info(_ key: String) -> String {
        let value = (Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        return value.hasPrefix("http") ? value.trimmingCharacters(in: CharacterSet(charactersIn: "/")) : ""
    }

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral  // キャッシュ・Cookieを残さない
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    // MARK: - レート制限

    private struct Bucket {
        var remaining: Int
        var resetAt: Date
    }

    /// ルート(メソッド+主要ID付きのパス) → バケットID
    private var routeBuckets: [String: String] = [:]
    private var buckets: [String: Bucket] = [:]
    private var globalUntil: Date?

    /// レート制限のルート。チャンネル・サーバーのIDは別ルートとして扱い、それ以外のIDはまとめる。
    private func routeKey(_ method: String, _ path: String) -> String {
        let parts = path.split(separator: "/")
        var out: [String] = []
        for (i, part) in parts.enumerated() {
            let isId = part.allSatisfy(\.isNumber)
            let major = i > 0 && (parts[i - 1] == "channels" || parts[i - 1] == "guilds")
            out.append(isId && !major ? ":id" : String(part))
        }
        // リアクションは絵文字ごとに分けない
        if let idx = out.firstIndex(of: "reactions"), idx + 1 < out.count { out[idx + 1] = ":emoji" }
        return method + " " + out.joined(separator: "/")
    }

    private func waitIfLimited(_ route: String) async {
        if let until = globalUntil, until > Date() {
            try? await Task.sleep(for: .seconds(until.timeIntervalSinceNow))
        }
        if let bucketId = routeBuckets[route], let bucket = buckets[bucketId],
           bucket.remaining <= 0, bucket.resetAt > Date() {
            try? await Task.sleep(for: .seconds(bucket.resetAt.timeIntervalSinceNow))
        }
    }

    private func remember(_ route: String, _ http: HTTPURLResponse) {
        guard let bucketId = http.value(forHTTPHeaderField: "X-RateLimit-Bucket") else { return }
        routeBuckets[route] = bucketId
        let remaining = Int(http.value(forHTTPHeaderField: "X-RateLimit-Remaining") ?? "") ?? 1
        let resetAfter = Double(http.value(forHTTPHeaderField: "X-RateLimit-Reset-After") ?? "") ?? 0
        buckets[bucketId] = Bucket(remaining: remaining, resetAt: Date().addingTimeInterval(resetAfter))
    }

    // MARK: - 共通

    private func send(_ method: String, _ path: String, query: [URLQueryItem] = [],
                      json: [String: Any]? = nil) async throws -> Data {
        guard !Self.apiBase.isEmpty, var comps = URLComponents(string: Self.apiBase + path) else {
            throw APIError.notConfigured
        }
        guard let token = Keychain.load() else { throw APIError.noToken }
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else { throw APIError.notConfigured }
        let route = routeKey(method, path)

        for _ in 0..<4 {
            await waitIfLimited(route)
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue(token, forHTTPHeaderField: "Authorization")
            if let json {
                req.httpBody = try JSONSerialization.data(withJSONObject: json)
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw APIError.server(0, "") }
            remember(route, http)
            switch http.statusCode {
            case 200..<300:
                return data
            case 429:
                // 待つ秒数は本文の retry_after(無ければ Retry-After ヘッダー)
                let body = try? decoder.decode(RateLimitBody.self, from: data)
                let wait = body?.retryAfter
                    ?? Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 1
                if body?.global == true || http.value(forHTTPHeaderField: "X-RateLimit-Global") == "true" {
                    globalUntil = Date().addingTimeInterval(wait)
                }
                try await Task.sleep(for: .seconds(max(wait, 0.1)))
                continue
            case 401:
                throw APIError.unauthorized
            case 403:
                throw APIError.forbidden
            case 404:
                throw APIError.notFound
            default:
                let message = (try? decoder.decode(APIErrorBody.self, from: data))?.message ?? ""
                throw APIError.server(http.statusCode, message)
            }
        }
        throw APIError.server(429, "混み合っています。少し待ってからやり直してください")
    }

    private func get<T: Decodable>(_ type: T.Type, _ path: String, query: [URLQueryItem] = []) async throws -> T {
        try decoder.decode(T.self, from: await send("GET", path, query: query))
    }

    /// リアクションの絵文字をURLに入れる形にする(標準はその文字、カスタムは name:id)
    nonisolated static func encodeEmoji(_ emoji: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return emoji.addingPercentEncoding(withAllowedCharacters: allowed) ?? emoji
    }

    // MARK: - API

    func me() async throws -> ChatUser {
        try await get(ChatUser.self, "/users/@me")
    }

    func servers() async throws -> [Server] {
        try await get([Server].self, "/users/@me/guilds")
    }

    func channels(server: String) async throws -> [Channel] {
        try await get([Channel].self, "/guilds/\(server)/channels")
    }

    func roles(server: String) async throws -> [Role] {
        try await get([Role].self, "/guilds/\(server)/roles")
    }

    func emojis(server: String) async throws -> [CustomEmoji] {
        try await get([CustomEmoji].self, "/guilds/\(server)/emojis")
    }

    /// メッセージ(新しい順で返る)。before / after は片方だけ指定する。
    func messages(channel: String, before: String? = nil, after: String? = nil, limit: Int = 30) async throws -> [Message] {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        if let after { query.append(URLQueryItem(name: "after", value: after)) }
        return try await get([Message].self, "/channels/\(channel)/messages", query: query)
    }

    func post(channel: String, content: String) async throws -> Message {
        try decoder.decode(Message.self, from: await send("POST", "/channels/\(channel)/messages",
                                                         json: ["content": content]))
    }

    func addReaction(channel: String, message: String, emoji: String) async throws {
        _ = try await send("PUT", "/channels/\(channel)/messages/\(message)/reactions/\(Self.encodeEmoji(emoji))/@me")
    }

    func removeReaction(channel: String, message: String, emoji: String) async throws {
        _ = try await send("DELETE", "/channels/\(channel)/messages/\(message)/reactions/\(Self.encodeEmoji(emoji))/@me")
    }

    // MARK: - 画像のURL

    nonisolated static func serverIconURL(_ server: Server) -> URL? {
        guard let icon = server.icon, !cdnBase.isEmpty else { return nil }
        return URL(string: "\(cdnBase)/icons/\(server.id)/\(icon).png?size=64")
    }

    nonisolated static func emojiURL(id: String) -> URL? {
        cdnBase.isEmpty ? nil : URL(string: "\(cdnBase)/emojis/\(id).png?size=48")
    }

    /// 添付画像のサムネイル(proxy_url に width/height を付けて小さく取る)
    nonisolated static func thumbnailURL(_ attachment: Attachment, maxWidth: Int = 160) -> URL? {
        let base = attachment.proxyUrl ?? attachment.url
        guard var comps = URLComponents(string: base) else { return nil }
        var width = maxWidth, height = maxWidth
        if let w = attachment.width, let h = attachment.height, w > 0, h > 0 {
            width = min(maxWidth, w)
            height = max(1, Int(Double(h) * Double(width) / Double(w)))
        }
        comps.queryItems = (comps.queryItems ?? []).filter { $0.name != "width" && $0.name != "height" }
            + [URLQueryItem(name: "width", value: String(width)), URLQueryItem(name: "height", value: String(height))]
        return comps.url
    }
}
