import Foundation

struct SavedComputer: Codable, Identifiable, Equatable {
    enum SignIn: String, Codable, CaseIterable, Identifiable {
        case macAccount
        case vncPassword

        var id: String { rawValue }
        var title: String { self == .macAccount ? "Mac Login" : "VNC Password" }
    }

    var id = UUID()
    var name = ""
    var host = ""
    var port: UInt16 = 5900
    var signIn: SignIn = .macAccount
    var username = ""

    var displayName: String { name.isEmpty ? host : name }
    var endpoint: String { "\(host.lowercased()):\(port)" }

    /// The saved credentials, or nil when a password has to be entered first.
    var savedAuthentication: RFBAuthentication? {
        switch signIn {
        case .macAccount:
            guard let credentials = KeychainStore.macCredentials(for: endpoint),
                  credentials.username == username else { return nil }
            return .macAccount(username: credentials.username, password: credentials.password)
        case .vncPassword:
            return KeychainStore.password(for: endpoint).map { .vncPassword($0) }
        }
    }
}

@MainActor
final class ComputerStore: ObservableObject {
    @Published private(set) var computers: [SavedComputer] = []

    private static let key = "savedComputers"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([SavedComputer].self, from: data) {
            computers = saved
        } else {
            migrateLastConnection()
        }
    }

    func save(_ computer: SavedComputer) {
        if let index = computers.firstIndex(where: { $0.id == computer.id }) {
            let previous = computers[index]
            computers[index] = computer
            if previous.endpoint != computer.endpoint { forgetCredentials(for: previous) }
        } else {
            computers.append(computer)
        }
        persist()
    }

    func delete(_ computer: SavedComputer) {
        computers.removeAll { $0.id == computer.id }
        forgetCredentials(for: computer)
        persist()
    }

    /// Credentials are stored per address, so keep them while another entry uses it.
    private func forgetCredentials(for computer: SavedComputer) {
        guard !computers.contains(where: { $0.endpoint == computer.endpoint }) else { return }
        KeychainStore.deleteMacCredentials(for: computer.endpoint)
        KeychainStore.deletePassword(for: computer.endpoint)
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(computers), forKey: Self.key)
    }

    /// Versions before the computer list remembered only the last connection.
    private func migrateLastConnection() {
        guard let host = defaults.string(forKey: "lastHost")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else { return }
        computers = [SavedComputer(
            host: host,
            port: defaults.string(forKey: "lastPort").flatMap(UInt16.init) ?? 5900,
            signIn: defaults.string(forKey: "authenticationMode")
                .flatMap(SavedComputer.SignIn.init) ?? .macAccount,
            username: defaults.string(forKey: "lastMacUsername")?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        )]
        persist()
    }
}
