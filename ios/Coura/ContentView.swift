import SwiftUI

// First screen of the iOS build: proves the chain works end to end. The identity below is created
// by coura-core (Rust), the same code the Android app uses, through its Swift binding.
struct ContentView: View {
    @State private var identity: DerivedIdentity? = nil
    @State private var error: String? = nil

    var body: some View {
        VStack(spacing: 20) {
            Text("COURA")
                .font(.system(size: 40, weight: .bold))
            Text("iOS — coura-core")
                .foregroundStyle(.secondary)
            if let identity {
                VStack(spacing: 8) {
                    Text("ID")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(identity.couraId)
                        .font(.system(size: 28, weight: .semibold, design: .monospaced))
                    Text(String(identity.pubkeyHex.prefix(16)) + "…")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            } else if let error {
                Text(error).foregroundStyle(.red)
            }
        }
        .padding()
        .onAppear {
            do {
                identity = try couraGenerateRandomIdentity()
            } catch let e {
                error = "\(e)"
            }
        }
    }
}
