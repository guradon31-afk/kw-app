import SwiftUI
import UIKit

/// カスタム絵文字の画像。本文の文字に混ぜて表示するため、文字の高さに合わせて縮めて持つ。
@MainActor
final class EmojiImages: ObservableObject {
    static let shared = EmojiImages()
    @Published private(set) var images: [String: UIImage] = [:]
    private var loading: Set<String> = []

    func image(_ id: String) -> UIImage? {
        if let hit = images[id] { return hit }
        load(id)
        return nil
    }

    private func load(_ id: String) {
        guard !loading.contains(id), let url = ChatAPI.emojiURL(id: id) else { return }
        loading.insert(id)
        Task {
            defer { loading.remove(id) }
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: data) else { return }
            images[id] = Self.resized(image, height: 18)
        }
    }

    /// 文字に混ぜた時に height ポイントの高さで描かれるよう、画像の scale を設定する
    /// (watchOSには画像を描き直すAPIが無いので、画素はそのままで表示の大きさだけ変える)
    private static func resized(_ image: UIImage, height: CGFloat) -> UIImage {
        guard let cg = image.cgImage else { return image }
        return UIImage(cgImage: cg, scale: max(CGFloat(cg.height) / height, 1), orientation: .up)
    }
}

/// リアクション・ピッカーで扱う絵文字。標準は文字そのもの、カスタムは name:id。
struct EmojiChoice: Hashable, Codable, Sendable {
    let key: String          // APIに送る形(標準: 文字 / カスタム: name:id)
    let customId: String?
    let serverId: String?    // カスタム絵文字の持ち主のサーバー(他サーバーの物はピッカーに出さない)

    var name: String { customId == nil ? key : String(key.split(separator: ":").first ?? "") }

    static func from(_ emoji: CustomEmoji, serverId: String?) -> EmojiChoice? {
        if let id = emoji.id, let name = emoji.name {
            return EmojiChoice(key: "\(name):\(id)", customId: id, serverId: serverId)
        }
        guard let name = emoji.name else { return nil }
        return EmojiChoice(key: name, customId: nil, serverId: nil)
    }
}

/// 絵文字を1つ表示する(標準は文字、カスタムは画像)
struct EmojiView: View {
    let choice: EmojiChoice
    var size: CGFloat = 20
    @ObservedObject private var images = EmojiImages.shared

    var body: some View {
        if let id = choice.customId {
            if let image = images.image(id) {
                Image(uiImage: image).resizable().scaledToFit().frame(height: size)
            } else {
                Text(":\(choice.name):").font(.caption2)
            }
        } else {
            Text(choice.key).font(.system(size: size * 0.9))
        }
    }
}

/// 最近使った絵文字(端末内に保存)
enum RecentEmojis {
    private static let key = "recentEmojis"

    static func all() -> [EmojiChoice] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([EmojiChoice].self, from: data) else { return [] }
        return list
    }

    static func use(_ choice: EmojiChoice) {
        var list = all().filter { $0.key != choice.key }
        list.insert(choice, at: 0)
        if let data = try? JSONEncoder().encode(Array(list.prefix(16))) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// よく使う標準絵文字
let commonEmojis = ["👍", "❤️", "😂", "🤣", "😊", "😭", "🙏", "👀", "🎉", "🔥", "😮", "😢",
                    "😡", "👏", "🙌", "💯", "✅", "❌", "⭐", "😇", "🤔", "😅", "🥺", "😎",
                    "🤝", "👌", "✨", "💀", "🫡", "🥳", "😴", "🍣"]

/// 絵文字ピッカー: 最近 / よく使う標準 / このサーバーのカスタム(他サーバーの物は出さない)
struct EmojiPicker: View {
    let context: ServerContext
    let onPick: (EmojiChoice) -> Void
    @Environment(\.dismiss) private var dismiss

    private let columns = [GridItem(.adaptive(minimum: 36))]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                let recent = RecentEmojis.all().filter { $0.serverId == nil || $0.serverId == context.server.id }
                if !recent.isEmpty {
                    section("最近", recent)
                }
                section("よく使う", commonEmojis.map { EmojiChoice(key: $0, customId: nil, serverId: nil) })
                let custom = context.emojis.compactMap { EmojiChoice.from($0, serverId: context.server.id) }
                if !custom.isEmpty {
                    section("このサーバー", custom)
                }
            }
        }
        .task { await context.loadEmojisIfNeeded() }
    }

    private func section(_ title: String, _ choices: [EmojiChoice]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.footnote).foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(choices, id: \.key) { choice in
                    Button {
                        RecentEmojis.use(choice)
                        onPick(choice)
                        dismiss()
                    } label: {
                        EmojiView(choice: choice, size: 26)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
