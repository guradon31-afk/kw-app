import SwiftUI
import WatchConnectivity

@main
struct KWAppApp: App {
    @StateObject private var sync = WatchSync.shared

    var body: some Scene {
        WindowGroup {
            SettingsView().environmentObject(sync)
        }
    }
}

/// トークンをWatchへ送る(WatchConnectivity)。送るのは保存・ログアウトの操作をした時だけ。
@MainActor
final class WatchSync: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = WatchSync()
    @Published var status = ""

    override init() {
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    /// トークンを送る(空文字はログアウト)。Watchが離れていても、次につながった時に届く。
    func send(token: String) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else {
            status = "Watchとの接続を準備中です。少し待ってからもう一度押してください"
            return
        }
        do {
            try session.updateApplicationContext(["token": token, "at": Date().timeIntervalSince1970])
        } catch {
            status = "Watchへの転送に失敗しました"
            return
        }
        if session.isReachable {
            session.sendMessage(["token": token], replyHandler: nil, errorHandler: nil)
        }
        status = token.isEmpty ? "Watchからも削除しました" : "Watchへ転送しました"
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {}
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}

struct SettingsView: View {
    @EnvironmentObject private var sync: WatchSync
    @State private var token = ""
    @State private var saved = Keychain.load() != nil
    @State private var testResult = ""
    @State private var testing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("トークン") {
                    SecureField(saved ? "保存済み(変更する時だけ入力)" : "トークンを入力", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("保存してWatchへ転送") {
                        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        Keychain.save(trimmed)
                        token = ""
                        saved = true
                        sync.send(token: trimmed)
                    }
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if saved, let stored = Keychain.load() {
                        Button("もう一度Watchへ転送") { sync.send(token: stored) }
                    }
                    if !sync.status.isEmpty {
                        Text(sync.status).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("接続テスト") {
                    Button(testing ? "確認中…" : "接続テスト") { Task { await test() } }
                        .disabled(!saved || testing)
                    if !testResult.isEmpty { Text(testResult) }
                }
                Section {
                    Button("ログアウト(トークンを削除)", role: .destructive) {
                        Keychain.delete()
                        saved = false
                        testResult = ""
                        sync.send(token: "")
                    }
                    .disabled(!saved)
                }
            }
            .navigationTitle("設定")
        }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        do {
            let me = try await ChatAPI.shared.me()
            testResult = "接続できました: \(me.displayName)"
        } catch {
            testResult = error.localizedDescription
        }
    }
}
