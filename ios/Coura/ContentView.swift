import SwiftUI

// The account screens: welcome, new account (its recovery code), recovery, then home. Texts are in
// English for now; the app's 21 languages come with the settings step.
struct ContentView: View {
    @EnvironmentObject var account: Account
    // A new account is shown its code once before reaching home.
    @State private var showingNewCode = false

    // Each state has its own navigation: once the account exists (created or recovered), the
    // welcome stack with its recovery screen is replaced as a whole, not left on top.
    var body: some View {
        if account.hasAccount && !showingNewCode {
            NavigationStack { HomeView() }
        } else if account.hasAccount {
            NavigationStack { NewAccountView { showingNewCode = false } }
        } else {
            NavigationStack { WelcomeView(onCreated: { showingNewCode = true }) }
        }
    }
}

struct WelcomeView: View {
    @EnvironmentObject var account: Account
    let onCreated: () -> Void
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Text("COURA").font(.system(size: 44, weight: .bold))
            Text("Private messaging").foregroundStyle(.secondary)
            Spacer()
            if working { ProgressView() }
            Button {
                working = true
                Task {
                    do {
                        try await account.open(withCode: Account.newRecoveryCode())
                        onCreated()
                    } catch let e { error = "\(e)" }
                    working = false
                }
            } label: {
                Text("New user").frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("newUser")
            .disabled(working)
            NavigationLink {
                RestoreView()
            } label: {
                Text("I already have an account").frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("haveAccount")
            .disabled(working)
            if let error { Text(error).foregroundStyle(.red).font(.footnote) }
        }
        .padding(24)
    }
}

struct NewAccountView: View {
    @EnvironmentObject var account: Account
    let onDone: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Your ID").font(.caption).foregroundStyle(.secondary)
                Text(account.couraId ?? "")
                    .font(.system(size: 28, weight: .semibold, design: .monospaced))
                    .accessibilityIdentifier("couraId")
                Text("Recovery code").font(.caption).foregroundStyle(.secondary)
                Text(account.recoveryCode ?? "")
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("recoveryCode")
                Text("Write this code down and keep it safe. It is the only way to get your account back on a new phone.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button {
                    onDone()
                } label: {
                    Text("I wrote my code down").frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("savedCode")
            }
            .padding(24)
        }
    }
}

struct RestoreView: View {
    @EnvironmentObject var account: Account
    @State private var code = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Enter your recovery code").font(.headline)
            TextField("XXXX-XXXX-…", text: $code, axis: .vertical)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .padding(12)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier("codeField")
            if working { ProgressView() }
            Button {
                working = true
                Task {
                    do { try await account.open(withCode: code) } catch let e { error = "\(e)" }
                    working = false
                }
            } label: {
                Text("Recover my account").frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(working || !Account.isComplete(code))
            .accessibilityIdentifier("restore")
            if let error { Text(error).foregroundStyle(.red).font(.footnote) }
            Spacer()
        }
        .padding(24)
        .navigationTitle("Recovery")
    }
}

struct HomeView: View {
    @EnvironmentObject var account: Account
    // Publishing the directory entry and Signal keys (Publisher.swift), done on opening.
    @State private var publishStatus = "Publishing…"

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("COURA").font(.system(size: 40, weight: .bold))
            Text("Your ID").font(.caption).foregroundStyle(.secondary)
            Text(account.couraId ?? "")
                .font(.system(size: 28, weight: .semibold, design: .monospaced))
                .accessibilityIdentifier("homeId")
            Text(publishStatus)
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("publishStatus")
            SendTestView()
            InboxTestView()
            Spacer()
        }
        .padding()
        .task {
            guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
            do {
                let r = try await Publisher.publishIdentity(couraId: id, pubkeyHex: pub, privkey: sk,
                                                            store: account.store, relays: RelayPool())
                publishStatus = "Directory: \(r.directory) relays · Keys: \(r.prekeys) relays"
            } catch let e {
                publishStatus = "Publishing failed: \(e)"
            }
        }
    }
}

// Temporary: sends a text to an ID, to check iPhone → Android before the real conversation screens.
struct SendTestView: View {
    @EnvironmentObject var account: Account
    @State private var to = ""
    @State private var text = "Hello from COURA iOS"
    @State private var status = ""
    @State private var sending = false

    var body: some View {
        VStack(spacing: 10) {
            TextField("Recipient ID", text: $to)
                .textInputAutocapitalization(.characters).autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("sendTo")
            TextField("Message", text: $text)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("sendText")
            Button(sending ? "Sending…" : "Send") {
                guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
                sending = true
                status = ""
                Task {
                    do {
                        let n = try await Messenger.sendText(text, to: to.trimmingCharacters(in: .whitespaces).uppercased(),
                                                             myId: id, myPubkeyHex: pub, privkey: sk,
                                                             store: account.store, relays: RelayPool())
                        status = "Sent on \(n) relays"
                    } catch let e {
                        status = "Failed: \(e)"
                    }
                    sending = false
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(sending || to.isEmpty || text.isEmpty)
            .accessibilityIdentifier("sendButton")
            Text(status).font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("sendStatus")
        }
        .padding(.top, 20)
    }
}

// Temporary: messages received, checked every 5 s while home is open.
struct InboxTestView: View {
    @EnvironmentObject var account: Account
    @StateObject private var inbox = Inbox()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Received: \(inbox.messages.count)")
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("inboxCount")
            ForEach(inbox.messages) { m in
                Text("\(m.from): \(m.text)")
                    .font(.callout)
                    .accessibilityIdentifier("inboxMessage")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 12)
        .task {
            while !Task.isCancelled {
                if let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() {
                    await inbox.refresh(myId: id, myPubkeyHex: pub, privkey: sk, store: account.store, relays: RelayPool())
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }
}
