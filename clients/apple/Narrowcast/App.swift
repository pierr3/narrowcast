import SwiftUI

@main
struct NarrowcastApp: App {
    @StateObject private var serverStore = ServerStore()
    @StateObject private var favoritesStore = FavoritesStore()
    // Single ConnectionViewModel owned by the app, not the listen view, so
    // popping back to the servers list and tapping in again doesn't tear
    // down the QUIC connection + re-handshake from scratch every time.
    @StateObject private var connection = ConnectionViewModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(serverStore)
                .environmentObject(favoritesStore)
                .environmentObject(connection)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: ServerStore

    // A scanned code and a tapped narrowcast:// link are the same event, and
    // both end at the same confirm sheet. It is presented here, above the
    // navigation stack, so it appears over ListenView too — a link tapped
    // while listening should not open a sheet on a screen nobody is looking
    // at.
    @State private var showScanner = false
    @State private var pending: PendingLink?
    @State private var linkError: String?
    // Held back until the scanner sheet has finished dismissing. Presenting a
    // second sheet while the first is still animating away loses it.
    @State private var scannedResult: Result<ServerLink.Payload, ServerLink.ParseError>?

    var body: some View {
        NavigationStack {
            ServersView(onScanRequested: { showScanner = true })
        }
        .sheet(isPresented: $showScanner, onDismiss: presentScannedResult) {
            ScanServerView { value in
                scannedResult = parse(value)
                showScanner = false
            }
        }
        .sheet(item: $pending) { ConfirmServerLinkView(payload: $0.payload) }
        .alert("Can't add that server", isPresented: linkErrorShown, presenting: linkError) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .onOpenURL { url in
            switch parse(url.absoluteString) {
            case .success(let payload): pending = PendingLink(payload: payload)
            case .failure(let error): linkError = Self.message(for: error)
            }
        }
    }

    private func presentScannedResult() {
        guard let scannedResult else { return }
        self.scannedResult = nil
        switch scannedResult {
        case .success(let payload): pending = PendingLink(payload: payload)
        case .failure(let error): linkError = Self.message(for: error)
        }
    }

    private func parse(_ value: String) -> Result<ServerLink.Payload, ServerLink.ParseError> {
        guard let url = URL(string: value) else { return .failure(.notAServerLink) }
        do {
            return .success(try ServerLink.parse(url))
        } catch let error as ServerLink.ParseError {
            return .failure(error)
        } catch {
            return .failure(.notAServerLink)
        }
    }

    private static func message(for error: ServerLink.ParseError) -> String {
        switch error {
        case .notAServerLink:
            return "That code isn't a Narrowcast server."
        case .unsupportedVersion:
            return "That code was made by a newer version of Narrowcast. Update the app and try again."
        case .missingHost:
            return "That code doesn't say which server to connect to."
        case .badPort(let raw):
            return "That code has an invalid port (\(raw))."
        }
    }

    private var linkErrorShown: Binding<Bool> {
        Binding(get: { linkError != nil }, set: { if !$0 { linkError = nil } })
    }
}

// A payload waiting on its confirm sheet. SwiftUI's sheet(item:) needs an
// identity, and the payload deliberately carries none — it is the scanning
// device that mints one, when the server is actually added.
private struct PendingLink: Identifiable {
    let id = UUID()
    let payload: ServerLink.Payload
}
