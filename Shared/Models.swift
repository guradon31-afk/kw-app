import Foundation

// APIの応答。キーは snake_case → camelCase に変換して読む。

struct ChatUser: Codable, Hashable, Sendable {
    let id: String
    let username: String
    let globalName: String?
    let avatar: String?

    var displayName: String { globalName ?? username }
}

struct Member: Codable, Hashable, Sendable {
    let nick: String?
}

struct Server: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let icon: String?
}

struct Channel: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let type: Int
    let name: String?
    let position: Int?
    let parentId: String?

    /// 0=テキスト, 5=アナウンス, 4=カテゴリ
    var isTextLike: Bool { type == 0 || type == 5 }
    var isCategory: Bool { type == 4 }
}

struct Role: Codable, Hashable, Sendable {
    let id: String
    let name: String
}

struct CustomEmoji: Codable, Hashable, Identifiable, Sendable {
    let id: String?
    let name: String?
    let animated: Bool?
}

struct Attachment: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let filename: String
    let url: String
    let proxyUrl: String?
    let width: Int?
    let height: Int?
    let contentType: String?

    var isImage: Bool {
        if let contentType { return contentType.hasPrefix("image/") }
        let lower = filename.lowercased()
        return [".png", ".jpg", ".jpeg", ".gif", ".webp"].contains { lower.hasSuffix($0) }
    }
}

struct Reaction: Codable, Hashable, Sendable {
    var count: Int
    var me: Bool
    let emoji: CustomEmoji
}

/// 返信元は1段だけ持てばよいので、再帰しない別の型で受ける
struct ReferencedMessage: Codable, Hashable, Sendable {
    let id: String
    let content: String
    let author: ChatUser
}

struct Message: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let channelId: String
    let content: String
    let author: ChatUser
    let timestamp: String
    let mentions: [ChatUser]
    let mentionRoles: [String]?
    let attachments: [Attachment]
    var reactions: [Reaction]?
    let referencedMessage: ReferencedMessage?
    let member: Member?
}

struct RateLimitBody: Codable, Sendable {
    let retryAfter: Double?
    let global: Bool?
    let message: String?
}

struct APIErrorBody: Codable, Sendable {
    let message: String?
    let code: Int?
}
