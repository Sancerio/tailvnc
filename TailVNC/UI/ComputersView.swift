import SwiftUI

struct ComputersView: View {
    @ObservedObject var session: RemoteSessionModel
    @ObservedObject var store: ComputerStore
    @State private var editor: EditorRequest?
    @State private var computerToDelete: SavedComputer?

    private struct EditorRequest: Identifiable {
        let id = UUID()
        let computer: SavedComputer
        let isNew: Bool
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.computers.isEmpty {
                    emptyState
                } else {
                    list
                }
            }
            .navigationTitle("Computers")
            .toolbar {
                if !store.computers.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Add computer", systemImage: "plus", action: add)
                            .accessibilityIdentifier("addComputerButton")
                    }
                }
            }
        }
        .tint(.cyan)
        .sheet(item: $editor) { request in
            ComputerEditor(computer: request.computer, isNew: request.isNew) { computer, authentication in
                store.save(computer)
                session.connect(to: computer, authentication: authentication)
            } onSave: { computer in
                store.save(computer)
            }
        }
        .confirmationDialog(
            "Delete \(computerToDelete?.displayName ?? "computer")?",
            isPresented: Binding(get: { computerToDelete != nil }, set: { if !$0 { computerToDelete = nil } }),
            titleVisibility: .visible,
            presenting: computerToDelete
        ) { computer in
            Button("Delete", role: .destructive) { store.delete(computer) }
        } message: { _ in
            Text("Its saved password is removed from this device.")
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No computers yet", systemImage: "desktopcomputer")
        } description: {
            Text("Turn on Screen Sharing on your Mac, then add its Tailscale name or address.")
        } actions: {
            Button("Add computer", action: add)
                .buttonStyle(.borderedProminent)
                .foregroundStyle(.black)
                .controlSize(.large)
                .accessibilityIdentifier("addComputerButton")
        }
    }

    private var list: some View {
        List {
            if case .failed(let message) = session.phase {
                errorSection(message)
            }
            Section {
                ForEach(store.computers) { computer in
                    row(computer)
                }
            }
        }
    }

    private func errorSection(_ message: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .accessibilityIdentifier("connectionError")
                HStack {
                    if let failed = session.computer.flatMap({ last in
                        store.computers.first { $0.id == last.id }
                    }) {
                        Button("Try again") { connect(failed) }
                        Button("Edit") { edit(failed) }
                    }
                    Spacer()
                    Button("Dismiss") { session.dismissError() }
                }
                .buttonStyle(.bordered)
            }
            .font(.subheadline)
            .padding(.vertical, 4)
        }
    }

    private func row(_ computer: SavedComputer) -> some View {
        HStack(spacing: 14) {
            Button { connect(computer) } label: {
                HStack(spacing: 14) {
                    Image(systemName: "desktopcomputer")
                        .font(.title2)
                        .foregroundStyle(.cyan)
                        .frame(width: 36)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(computer.displayName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(detail(computer))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("computer-\(computer.displayName)")

            Button { edit(computer) } label: {
                Image(systemName: "info.circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(.cyan)
            .accessibilityLabel("Edit \(computer.displayName)")
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
        .swipeActions {
            Button("Delete", systemImage: "trash") { computerToDelete = computer }
                .tint(.red)
        }
    }

    private func detail(_ computer: SavedComputer) -> String {
        let address = computer.port == 5900 ? computer.host : "\(computer.host):\(computer.port)"
        if computer.name.isEmpty {
            return computer.username.isEmpty ? "VNC password" : computer.username
        }
        return computer.username.isEmpty ? address : "\(computer.username) · \(address)"
    }

    private func add() {
        editor = EditorRequest(computer: SavedComputer(), isNew: true)
    }

    private func edit(_ computer: SavedComputer) {
        editor = EditorRequest(computer: computer, isNew: false)
    }

    private func connect(_ computer: SavedComputer) {
        if let authentication = computer.savedAuthentication {
            session.connect(to: computer, authentication: authentication)
        } else {
            edit(computer)
        }
    }
}

private struct ComputerEditor: View {
    @State var computer: SavedComputer
    let isNew: Bool
    let onConnect: (SavedComputer, RFBAuthentication) -> Void
    let onSave: (SavedComputer) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("rememberPassword") private var rememberPassword = true
    @State private var password = ""
    @State private var portText = ""
    @State private var saveError: String?
    @FocusState private var focus: Field?

    private enum Field { case host, name, username, password, port }

    private var cleaned: SavedComputer? {
        var result = computer
        result.host = computer.host.trimmingCharacters(in: .whitespacesAndNewlines)
        result.name = computer.name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.username = computer.signIn == .macAccount
            ? computer.username.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        guard !result.host.isEmpty, let port = UInt16(portText), port > 0 else { return nil }
        if result.signIn == .macAccount, result.username.isEmpty { return nil }
        result.port = port
        return result
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Address", text: $computer.host, prompt: Text("Tailscale name or 100.x.x.x"))
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .focused($focus, equals: .host)
                        .submitLabel(.next)
                        .onSubmit { focus = computer.signIn == .macAccount ? .username : .password }
                        .accessibilityIdentifier("hostField")
                    TextField("Name (optional)", text: $computer.name)
                        .textInputAutocapitalization(.words)
                        .focused($focus, equals: .name)
                        .accessibilityIdentifier("nameField")
                } header: {
                    Text("Computer")
                }

                Section {
                    Picker("Sign in with", selection: $computer.signIn) {
                        ForEach(SavedComputer.SignIn.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("authenticationPicker")

                    if computer.signIn == .macAccount {
                        TextField("Mac username", text: $computer.username)
                            .textContentType(.username)
                            .focused($focus, equals: .username)
                            .submitLabel(.next)
                            .onSubmit { focus = .password }
                            .accessibilityIdentifier("usernameField")
                    }
                    SecureField(
                        computer.signIn == .macAccount ? "Mac password" : "VNC password",
                        text: $password
                    )
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(connect)
                    .accessibilityIdentifier("passwordField")

                    Toggle("Remember password", isOn: $rememberPassword)
                } header: {
                    Text("Sign in")
                } footer: {
                    Text(computer.signIn == .macAccount
                         ? "Use the short account name and password you log in to the Mac with."
                         : "VNC passwords use only the first 8 characters and can’t unlock a locked Mac.")
                }

                Section("Advanced") {
                    LabeledContent("Port") {
                        TextField("5900", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .focused($focus, equals: .port)
                            .accessibilityIdentifier("portField")
                    }
                }

                if let saveError {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .scrollDismissesKeyboard(.interactively)
            // Stays above the keyboard, so connecting never needs a scroll first.
            .safeAreaInset(edge: .bottom) {
                Button(action: connect) {
                    Text("Connect").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(.black)
                .controlSize(.large)
                .disabled(cleaned == nil || password.isEmpty)
                .accessibilityIdentifier("connectButton")
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
            .navigationTitle(isNew ? "Add computer" : "Edit computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(cleaned == nil)
                        .accessibilityIdentifier("saveButton")
                }
            }
        }
        .tint(.cyan)
        .onAppear {
            portText = String(computer.port)
            loadPassword()
            if isNew { focus = .host } else if password.isEmpty { focus = .password }
        }
        .onChange(of: computer.signIn) { loadPassword() }
    }

    private func loadPassword() {
        switch computer.savedAuthentication {
        case .macAccount(_, let saved), .vncPassword(let saved): password = saved
        case nil: password = ""
        }
    }

    private func connect() {
        guard let computer = cleaned, !password.isEmpty, storePassword(for: computer) else { return }
        dismiss()
        onConnect(computer, computer.signIn == .macAccount
            ? .macAccount(username: computer.username, password: password)
            : .vncPassword(password))
    }

    private func save() {
        guard let computer = cleaned, storePassword(for: computer) else { return }
        onSave(computer)
        dismiss()
    }

    private func storePassword(for computer: SavedComputer) -> Bool {
        do {
            switch computer.signIn {
            case .macAccount:
                if rememberPassword, !password.isEmpty {
                    try KeychainStore.save(
                        macCredentials: MacCredentials(username: computer.username, password: password),
                        for: computer.endpoint
                    )
                } else {
                    KeychainStore.deleteMacCredentials(for: computer.endpoint)
                }
            case .vncPassword:
                if rememberPassword, !password.isEmpty {
                    try KeychainStore.save(password: password, for: computer.endpoint)
                } else {
                    KeychainStore.deletePassword(for: computer.endpoint)
                }
            }
            return true
        } catch {
            saveError = "The password couldn’t be saved. Turn off Remember password to continue."
            return false
        }
    }
}
