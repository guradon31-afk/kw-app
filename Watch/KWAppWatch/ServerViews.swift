import SwiftUI

/// 画面の行き先
enum Route: Hashable {
    case server(Server)
    case channel(Server, Channel)
}

/// サーバーごとの情報(チャンネル名・ロール名・カスタム絵文字)。本文の変換やピッカーで使う。
@MainActor
final class ServerContext: ObservableObject {
    private static var cache: [String: ServerContext] = [:]

    static func of(_ server: Server) -> ServerContext {
        if let hit = cache[server.id] { return hit }
        let created = ServerContext(server: server)
        cache[server.id] = created
        return created
    }

    let server: Server
    @Published var channels: [Channel] = []
    @Published var roleNames: [String: String] = [:]
    @Published var emojis: [CustomEmoji] = []
    private var rolesLoaded = false
    private var emojisLoaded = false

    private init(server: Server) {
        self.server = server
    }

    var channelNames: [String: String] {
        Dictionary(channels.compactMap { c in c.name.map { (c.id, $0) } }, uniquingKeysWith: { a, _ in a })
    }

    func loadRolesIfNeeded() async {
        guard !rolesLoaded else { return }
        rolesLoaded = true
        if let roles = try? await ChatAPI.shared.roles(server: server.id) {
            roleNames = Dictionary(roles.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// このサーバーのカスタム絵文字(一度取ったら使い回す)
    func loadEmojisIfNeeded() async {
        guard !emojisLoaded else { return }
        emojisLoaded = true
        emojis = (try? await ChatAPI.shared.emojis(server: server.id)) ?? []
    }
}

/// メッセージ取得で403が返ったチャンネル(グレー表示にするため覚えておく)
enum ForbiddenChannels {
    private static let key = "forbiddenChannels"

    static func contains(_ id: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(id)
    }

    static func add(_ id: String) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        ids.insert(id)
        UserDefaults.standard.set(Array(ids), forKey: key)
    }

    static func remove(_ id: String) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        ids.remove(id)
        UserDefaults.standard.set(Array(ids), forKey: key)
    }
}

struct ServerListView: View {
    @State private var servers: [Server] = []
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        List {
            if loading && servers.isEmpty { ProgressView() }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
                Button("再読み込み") { Task { await load() } }
            }
            ForEach(servers) { server in
                NavigationLink(value: Route.server(server)) {
                    HStack(spacing: 8) {
                        ServerIcon(server: server)
                        Text(server.name).font(.body).lineLimit(2)
                    }
                }
            }
        }
        .navigationTitle("サーバー")
        .navigationDestination(for: Route.self) { route in
            switch route {
            case .server(let server): ChannelListView(server: server)
            case .channel(let server, let channel): MessagesView(server: server, channel: channel)
            }
        }
        .task { if servers.isEmpty { await load() } }
    }

    private func load() async {
        loading = true
        error = nil
        do { servers = try await ChatAPI.shared.servers() } catch { self.error = error.localizedDescription }
        loading = false
    }
}

struct ServerIcon: View {
    let server: Server

    var body: some View {
        Group {
            if let url = ChatAPI.serverIconURL(server) {
                AsyncImage(url: url) { image in image.resizable().scaledToFill() } placeholder: { placeholder }
            } else {
                placeholder
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(Circle())
    }

    private var placeholder: some View {
        ZStack {
            Circle().fill(.gray.opacity(0.4))
            Text(String(server.name.prefix(1))).font(.footnote)
        }
    }
}

struct ChannelListView: View {
    let server: Server

    @StateObject private var context: ServerContext
    @State private var error: String?
    @State private var loading = false
    @State private var forbiddenVersion = 0

    init(server: Server) {
        self.server = server
        _context = StateObject(wrappedValue: ServerContext.of(server))
    }

    /// カテゴリ順・position順に並べる(カテゴリに入っていないチャンネルが先頭)
    private var sections: [(title: String?, channels: [Channel])] {
        let all = context.channels
        let text = all.filter(\.isTextLike)
        let categories = all.filter(\.isCategory).sorted { ($0.position ?? 0, $0.id) < ($1.position ?? 0, $1.id) }
        func sorted(_ list: [Channel]) -> [Channel] {
            list.sorted { ($0.position ?? 0, $0.id) < ($1.position ?? 0, $1.id) }
        }
        var out: [(String?, [Channel])] = []
        let categoryIds = Set(categories.map(\.id))
        let loose = sorted(text.filter { channel in
            guard let parent = channel.parentId else { return true }
            return !categoryIds.contains(parent)
        })
        if !loose.isEmpty { out.append((nil, loose)) }
        for category in categories {
            let inside = sorted(text.filter { $0.parentId == category.id })
            if !inside.isEmpty { out.append((category.name, inside)) }
        }
        return out
    }

    var body: some View {
        List {
            if loading && context.channels.isEmpty { ProgressView() }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
                Button("再読み込み") { Task { await load() } }
            }
            ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                Section(section.title ?? "") {
                    ForEach(section.channels) { channel in
                        let forbidden = ForbiddenChannels.contains(channel.id)
                        NavigationLink(value: Route.channel(server, channel)) {
                            Label(channel.name ?? "", systemImage: channel.type == 5 ? "megaphone" : "number")
                                .foregroundStyle(forbidden ? .secondary : .primary)
                        }
                    }
                }
            }
        }
        .id(forbiddenVersion)
        .navigationTitle(server.name)
        .task { if context.channels.isEmpty { await load() } }
        .onAppear { forbiddenVersion += 1 }  // 戻ってきた時にグレー表示を反映する
    }

    private func load() async {
        loading = true
        error = nil
        do {
            context.channels = try await ChatAPI.shared.channels(server: server.id)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}
