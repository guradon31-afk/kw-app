import SwiftUI

/// 本文の変換: メンション・ロール・チャンネル・カスタム絵文字を、表示用の文字と画像に置き換える
struct MessageText {
    enum Segment: Hashable {
        case text(String)
        case emoji(id: String, name: String)
    }

    private static let pattern = try! NSRegularExpression(
        pattern: #"<@!?(\d+)>|<@&(\d+)>|<#(\d+)>|<a?:(\w+):(\d+)>"#)

    @MainActor
    static func segments(_ message: Message, context: ServerContext) -> [Segment] {
        segments(message.content, mentions: message.mentions, context: context)
    }

    @MainActor
    static func segments(_ content: String, mentions: [ChatUser], context: ServerContext) -> [Segment] {
        let ns = content as NSString
        var out: [Segment] = []
        var cursor = 0
        for match in pattern.matches(in: content, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                out.append(.text(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))))
            }
            func group(_ i: Int) -> String? {
                let r = match.range(at: i)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            if let userId = group(1) {
                let name = mentions.first { $0.id == userId }?.displayName ?? "ユーザー"
                out.append(.text("@\(name)"))
            } else if let roleId = group(2) {
                out.append(.text("@\(context.roleNames[roleId] ?? "ロール")"))
            } else if let channelId = group(3) {
                out.append(.text("#\(context.channelNames[channelId] ?? "チャンネル")"))
            } else if let name = group(4), let id = group(5) {
                out.append(.emoji(id: id, name: name))
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length { out.append(.text(ns.substring(from: cursor))) }
        return out
    }

    /// 文字と絵文字画像を連結した Text(画像が未取得の間は :name: で表示)
    @MainActor
    static func text(_ segments: [Segment], images: EmojiImages) -> Text {
        segments.reduce(Text("")) { result, segment in
            switch segment {
            case .text(let s):
                return result + Text(verbatim: s)
            case .emoji(let id, let name):
                if let image = images.image(id) {
                    return result + Text(Image(uiImage: image))
                }
                return result + Text(verbatim: ":\(name):")
            }
        }
    }
}

struct MessagesView: View {
    let server: Server
    let channel: Channel

    @StateObject private var context: ServerContext
    @ObservedObject private var images = EmojiImages.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var messages: [Message] = []
    @State private var loading = false
    @State private var loadingOlder = false
    @State private var noMoreOlder = false
    @State private var error: String?
    @State private var forbidden = false
    @State private var atBottom = true
    @State private var draft = ""
    @State private var confirmSend = false
    @State private var sending = false
    @State private var pickerTarget: Message?
    @State private var me: ChatUser?

    init(server: Server, channel: Channel) {
        self.server = server
        self.channel = channel
        _context = StateObject(wrappedValue: ServerContext.of(server))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if forbidden {
                        Text("このチャンネルを閲覧する権限がありません").font(.footnote).foregroundStyle(.secondary)
                    } else if !messages.isEmpty, !noMoreOlder {
                        // 上までスクロールしたら過去分を読み込む
                        ProgressView().frame(maxWidth: .infinity)
                            .onAppear { Task { await loadOlder() } }
                    }
                    if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                    if loading && messages.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                    ForEach(messages) { message in
                        MessageRow(message: message, context: context, images: images,
                                   onToggleReaction: { reaction in Task { await toggle(reaction, on: message) } })
                            .id(message.id)
                            .onLongPressGesture { pickerTarget = message }
                            .onAppear { if message.id == messages.last?.id { atBottom = true } }
                            .onDisappear { if message.id == messages.last?.id { atBottom = false } }
                    }
                    if !forbidden { composeBar.id("compose") }
                }
            }
            .onChange(of: messages.last?.id) { _, newLast in
                if atBottom, let newLast { withAnimation { proxy.scrollTo(newLast, anchor: .bottom) } }
            }
            .task {
                await loadInitial()
                if let last = messages.last?.id { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
        .navigationTitle("#\(channel.name ?? "")")
        // 画面を表示している間だけ5秒おきに新しいメッセージを取る(離れたら止まる)
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { break }
                await loadNewer()
            }
        }
        .sheet(item: $pickerTarget) { target in
            EmojiPicker(context: context) { choice in Task { await react(choice, on: target) } }
        }
        .confirmationDialog("送信しますか?", isPresented: $confirmSend) {
            Button("送信") { Task { await send() } }
            Button("やめる", role: .cancel) {}
        } message: {
            Text(draft)
        }
    }

    private var composeBar: some View {
        HStack {
            TextField("メッセージ", text: $draft)
            Button {
                confirmSend = true
            } label: {
                Image(systemName: "paperplane.fill")
            }
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
            .frame(width: 36)
        }
    }

    // MARK: - 読み込み

    private func loadInitial() async {
        guard messages.isEmpty else { return }
        loading = true
        error = nil
        await context.loadRolesIfNeeded()
        if context.channels.isEmpty, let list = try? await ChatAPI.shared.channels(server: server.id) {
            context.channels = list
        }
        do {
            let page = try await ChatAPI.shared.messages(channel: channel.id, limit: 30)
            messages = page.reversed()  // 新しいものを下に
            noMoreOlder = page.count < 30
            ForbiddenChannels.remove(channel.id)
        } catch ChatAPI.APIError.forbidden {
            forbidden = true
            ForbiddenChannels.add(channel.id)
        } catch {
            self.error = error.localizedDescription
        }
        if me == nil { me = try? await ChatAPI.shared.me() }
        loading = false
    }

    private func loadOlder() async {
        guard !loadingOlder, !noMoreOlder, let oldest = messages.first?.id else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        guard let page = try? await ChatAPI.shared.messages(channel: channel.id, before: oldest, limit: 30) else { return }
        let known = Set(messages.map(\.id))
        messages.insert(contentsOf: page.reversed().filter { !known.contains($0.id) }, at: 0)
        noMoreOlder = page.count < 30
    }

    private func loadNewer() async {
        guard !forbidden, let newest = messages.last?.id else { return }
        guard let page = try? await ChatAPI.shared.messages(channel: channel.id, after: newest, limit: 50),
              !page.isEmpty else { return }
        let known = Set(messages.map(\.id))
        messages.append(contentsOf: page.reversed().filter { !known.contains($0.id) })
    }

    // MARK: - 投稿・リアクション

    private func send() async {
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        sending = true
        defer { sending = false }
        do {
            let posted = try await ChatAPI.shared.post(channel: channel.id, content: content)
            draft = ""
            atBottom = true
            if !messages.contains(where: { $0.id == posted.id }) { messages.append(posted) }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// 既存のリアクションをタップ: 自分のリアクションを付け外しする
    private func toggle(_ reaction: Reaction, on message: Message) async {
        guard let choice = EmojiChoice.from(reaction.emoji, serverId: server.id) else { return }
        do {
            if reaction.me {
                try await ChatAPI.shared.removeReaction(channel: channel.id, message: message.id, emoji: choice.key)
            } else {
                try await ChatAPI.shared.addReaction(channel: channel.id, message: message.id, emoji: choice.key)
            }
            update(message.id, choice: choice, add: !reaction.me)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// ピッカーで選んだ絵文字を付ける
    private func react(_ choice: EmojiChoice, on message: Message) async {
        if let existing = message.reactions?.first(where: { EmojiChoice.from($0.emoji, serverId: nil)?.key == choice.key }),
           existing.me {
            return  // もう付けている
        }
        do {
            try await ChatAPI.shared.addReaction(channel: channel.id, message: message.id, emoji: choice.key)
            update(message.id, choice: choice, add: true)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func update(_ messageId: String, choice: EmojiChoice, add: Bool) {
        guard let index = messages.firstIndex(where: { $0.id == messageId }) else { return }
        var reactions = messages[index].reactions ?? []
        if let r = reactions.firstIndex(where: { EmojiChoice.from($0.emoji, serverId: nil)?.key == choice.key }) {
            reactions[r].count += add ? 1 : -1
            reactions[r].me = add
            if reactions[r].count <= 0 { reactions.remove(at: r) }
        } else if add {
            reactions.append(Reaction(count: 1, me: true,
                                      emoji: CustomEmoji(id: choice.customId, name: choice.name, animated: nil)))
        }
        messages[index].reactions = reactions
    }
}

struct MessageRow: View {
    let message: Message
    let context: ServerContext
    let images: EmojiImages
    let onToggleReaction: (Reaction) -> Void

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    private var time: String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = iso.date(from: message.timestamp)
            ?? ISO8601DateFormatter().date(from: message.timestamp)
        return date.map { Self.timeFormatter.string(from: $0) } ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let ref = message.referencedMessage {
                // 返信元を1行で引用表示
                MessageText.text(
                    [.text("↪ \(ref.author.displayName): ")] + MessageText.segments(ref.content, mentions: [], context: context),
                    images: images)
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline) {
                Text(message.member?.nick ?? message.author.displayName).font(.footnote.bold()).lineLimit(1)
                Spacer(minLength: 4)
                Text(time).font(.caption2).foregroundStyle(.secondary)
            }
            if !message.content.isEmpty {
                MessageText.text(MessageText.segments(message, context: context), images: images)
                    .font(.body)
            }
            ForEach(message.attachments) { attachment in
                if attachment.isImage, let url = ChatAPI.thumbnailURL(attachment) {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFit()
                    } placeholder: {
                        RoundedRectangle(cornerRadius: 6).fill(.gray.opacity(0.3)).frame(height: 60)
                    }
                    .frame(maxWidth: 160, maxHeight: 160, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    Text("[\(attachment.filename)]").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let reactions = message.reactions, !reactions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(reactions.enumerated()), id: \.offset) { _, reaction in
                            if let choice = EmojiChoice.from(reaction.emoji, serverId: nil) {
                                Button { onToggleReaction(reaction) } label: {
                                    HStack(spacing: 2) {
                                        EmojiView(choice: choice, size: 16)
                                        Text("\(reaction.count)").font(.caption2)
                                    }
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(reaction.me ? Color.accentColor.opacity(0.35) : Color.gray.opacity(0.25),
                                                in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}
