import SwiftUI
import WatchConnectivity

@main
struct KWAppWatchApp: App {
    @StateObject private var tokenState = TokenState.shared

    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(tokenState)
        }
    }
}

/// iPhoneから届いたトークンをKeychainに保存する。トークンはログにも画面にも出さない。
@MainActor
final class TokenState: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = TokenState()
    @Published private(set) var hasToken = Keychain.load() != nil

    override init() {
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    private func apply(_ token: String?) {
        guard let token else { return }
        if token.isEmpty {
            Keychain.delete()
        } else {
            Keychain.save(token)
        }
        hasToken = !token.isEmpty
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let token = session.receivedApplicationContext["token"] as? String
        Task { @MainActor in self.apply(token) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let token = applicationContext["token"] as? String
        Task { @MainActor in self.apply(token) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let token = message["token"] as? String
        Task { @MainActor in self.apply(token) }
    }
}

struct RootView: View {
    @EnvironmentObject private var tokenState: TokenState

    var body: some View {
        NavigationStack {
            if tokenState.hasToken {
                ServerListView()
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "iphone").font(.largeTitle)
                    Text("iPhoneのアプリでトークンを設定してください").multilineTextAlignment(.center)
                }
                .padding()
            }
        }
    }
}
