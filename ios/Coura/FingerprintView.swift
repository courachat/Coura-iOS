import SwiftUI
import CryptoKit

// "Security check", as Android's FingerprintModal: the code derived from both identity keys (the
// same computation, so both phones show the same 6 blocks), its QR code to scan the other's, copy,
// "The codes match" and "Verify later".
struct FingerprintView: View {
    let peerId: String
    let onDismiss: () -> Void
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @State private var blocks: [String] = []
    @State private var error = false
    @State private var linkUnavailable = false
    @State private var scanning = false
    @State private var localMessage: String?
    private let teal = Color(hex: 0x00a884)
    // A link conversation's code has its own prefix (Android LinkFingerprintModal).
    private var verifyPrefix: String { LinkEngine.isLink(peerId) ? "coura://verify-link/" : "coura://verify/" }
    // Who the code is with: the ID, or for a link conversation its name (else "this contact", plain).
    private var subject: Text {
        guard LinkEngine.isLink(peerId) else { return Text(peerId).foregroundColor(teal).font(roboto(13, .semibold)) }
        let name = chats.conversation(peerId)?.name.trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty || name == peerId ? Text("this contact") : Text(name).foregroundColor(teal).font(roboto(13, .semibold))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button(action: onDismiss) {
                        Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                            .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                    }
                    .accessibilityIdentifier("back")
                    Image("mo_gpp_good").renderingMode(.template).resizable().frame(width: 18, height: 18)
                        .foregroundStyle(Palette.textWhite).padding(.leading, 4)
                    Text("Security check").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 6)
                    Spacer()
                    Button { scanning = true } label: {
                        Image(systemName: "qrcode.viewfinder").font(.system(size: 20))
                            .foregroundStyle(Palette.textWhite.opacity(blocks.isEmpty ? 0.4 : 1)).frame(width: 48, height: 48)
                    }
                    .disabled(blocks.isEmpty)
                }
                .padding(.horizontal, 4).padding(.vertical, 8)
                .background(Palette.bgDark2)
                Rectangle().fill(Palette.border).frame(height: 1)
                ScrollView {
                    VStack(spacing: 0) {
                        // The contact's ID highlighted inside the sentence.
                        Text("Your messages and calls with \(subject) are end-to-end encrypted. This code is derived from the keys used for that encryption — compare it with your contact's, in person or another way, or scan their QR code directly: if it matches on both sides, nobody got in between the two of you.")
                            .font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(5)
                            .padding(.top, 8)
                        ScanQrCard(qrSize: 190, enabled: !blocks.isEmpty, onScan: { scanning = true }) {
                            if !blocks.isEmpty { LogoQr(text: verifyPrefix + blocks.joined()) }
                        }
                        .padding(.top, 20)
                        Group {
                            if linkUnavailable {
                                Text("⚠ Code unavailable for this conversation.")
                                    .font(roboto(12)).foregroundStyle(Color(hex: 0xff5555)).multilineTextAlignment(.center)
                            } else if error {
                                Text("⚠ No secure session with this contact yet — exchange a message first, then try again.")
                                    .font(roboto(12)).foregroundStyle(Color(hex: 0xff5555)).multilineTextAlignment(.center)
                            } else if blocks.isEmpty {
                                ProgressView().tint(Palette.accentBlue)
                            } else {
                                VStack(spacing: 6) {
                                    ForEach([Array(blocks.prefix(3)), Array(blocks.dropFirst(3))], id: \.self) { row in
                                        HStack(spacing: 6) {
                                            ForEach(row, id: \.self) { b in
                                                Text(b).font(mono(14, .bold)).kerning(1).foregroundStyle(teal)
                                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                                    .background(RoundedRectangle(cornerRadius: 8).fill(teal.opacity(0.12)))
                                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(teal.opacity(0.5), lineWidth: 1))
                                            }
                                        }
                                    }
                                }
                                .accessibilityIdentifier("fingerprintBlocks")
                                Button { UIPasteboard.general.string = blocks.joined(separator: " ") } label: {
                                    HStack(spacing: 6) {
                                        Image("coura_copy").renderingMode(.template).resizable().frame(width: 15, height: 15)
                                        Text("Copy the code").font(roboto(13, .medium))
                                    }
                                    .foregroundStyle(teal).frame(maxWidth: .infinity).padding(.vertical, 6)
                                }
                                .padding(.top, 2)
                            }
                        }
                        .padding(.top, 16)
                        Button(action: onDismiss) {
                            Text("✓ The codes match").font(roboto(14, .semibold)).foregroundStyle(.white)
                                .frame(maxWidth: .infinity).frame(height: 44)
                                .background(RoundedRectangle(cornerRadius: 12).fill(Palette.accentBlue))
                        }
                        .padding(.top, 8)
                        Button(action: onDismiss) {
                            Text("Verify later").font(roboto(14)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 40)
                        }
                        .padding(.top, 8)
                    }
                    .padding(24)
                }
            }
            .background(Palette.infoPage.ignoresSafeArea())
            if let localMessage {
                Text(LocalizedStringKey(localMessage)).font(roboto(13)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg2))
                    .padding(.horizontal, 24).padding(.bottom, 40)
            }
        }
        .fullScreenCover(isPresented: $scanning) {
            QrScannerView(onResult: { raw in
                scanning = false
                let scanned = raw.replacingOccurrences(of: verifyPrefix, with: "").trimmingCharacters(in: .whitespaces)
                // Compared with the number from the keys, never with the ID.
                show(!scanned.isEmpty && scanned == blocks.joined() ? "✓ Code verified — identity confirmed" : "⚠ This QR code doesn't match this contact")
            }, onDismiss: { scanning = false })
        }
        .task { compute() }
    }

    private func show(_ text: String) {
        localMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if localMessage == text { localMessage = nil } }
    }

    // The peer's key from the session itself (pinned there), never from the network.
    private func compute() {
        // A conversation opened by a link: its own keys, kept with it (Android LinkFingerprintModal).
        if LinkEngine.isLink(peerId) {
            guard let c = LinkEngine.shared.conv(peerId), let mine = c.myIdentityKey, let theirs = c.peerIdentityKey else {
                linkUnavailable = true; return
            }
            blocks = Self.fingerprintBlocks(mine.base64EncodedString(), theirs.base64EncodedString()); return
        }
        guard let mine = try? couraLsIdentityPublic(store: account.store, ns: Publisher.ns),
              let theirs = (try? couraLsPeerIdentity(store: account.store, ns: Publisher.ns, peer: peerId)) ?? nil else {
            error = true; return
        }
        blocks = Self.fingerprintBlocks(mine.base64EncodedString(), theirs.base64EncodedString())
    }

    // Android computeFingerprintBlocks: SHA-256 of the two keys (base64, sorted, joined by "|"),
    // the last two digits of each of the first 15 bytes, in 6 blocks of 5.
    static func fingerprintBlocks(_ a: String, _ b: String) -> [String] {
        let hash = Array(SHA256.hash(data: Data([a, b].sorted().joined(separator: "|").utf8)))
        let digits = (0..<15).map { String(String(format: "%03d", Int(hash[$0])).suffix(2)) }.joined()
        return stride(from: 0, to: 30, by: 5).map { i in
            String(digits[digits.index(digits.startIndex, offsetBy: i)..<digits.index(digits.startIndex, offsetBy: i + 5)])
        }
    }
}
