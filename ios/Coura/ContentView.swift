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
            MainView().modifier(SessionRunner())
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

// Runs while an account is open: publishes its directory entry and Signal keys, then reads its
// messages every 5 s into the chat store (Publisher.swift, Inbox.swift).
struct SessionRunner: ViewModifier {
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @StateObject private var inbox = Inbox()
    @State private var publishStatus = "Publishing…"

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                // For the UI tests: the account's ID and the publishing result, not shown.
                Color.clear.frame(width: 1, height: 1)
                    .accessibilityElement().accessibilityIdentifier("publishStatus").accessibilityLabel(publishStatus)
                Color.clear.frame(width: 1, height: 1)
                    .accessibilityElement().accessibilityIdentifier("homeId").accessibilityLabel(account.couraId ?? "")
            }
            .task {
                guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
                do {
                    let r = try await Publisher.publishIdentity(couraId: id, pubkeyHex: pub, privkey: sk,
                                                                store: account.store, relays: RelayPool())
                    publishStatus = "Directory: \(r.directory) relays · Keys: \(r.prekeys) relays"
                } catch let e {
                    publishStatus = "Publishing failed: \(e)"
                }
                while !Task.isCancelled {
                    await inbox.refresh(myId: id, myPubkeyHex: pub, privkey: sk, store: account.store, relays: RelayPool())
                    for m in inbox.messages {
                        chats.add(.init(id: m.id, text: m.text, ts: m.ts, sent: false, status: "delivered"), peer: m.from)
                    }
                    for mid in inbox.delivered {
                        for c in chats.conversations where c.messages.contains(where: { $0.id == mid && $0.status != "delivered" }) {
                            chats.setStatus("delivered", message: mid, peer: c.id)
                        }
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
    }
}
