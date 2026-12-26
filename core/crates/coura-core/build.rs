// Generates the UniFFI "scaffolding" at build time: the Rust code that exposes the crate's types
// through the FFI, used by the Kotlin/Swift bindings generated separately.
//
// UniFFI pipeline order:
//   1. build.rs (here) reads coura.udl and writes a Rust file to $OUT_DIR/, included in lib.rs
//      through uniffi::include_scaffolding!.
//   2. Separately, the `uniffi-bindgen` binary reads the same .udl and generates the Kotlin
//      (coura.kt) and Swift (coura.swift) files.
//
// Keeping the two steps apart keeps the Rust build fast (no binding generation on every `cargo
// build`) and deterministic.

fn main() {
    uniffi::generate_scaffolding("uniffi/coura.udl")
        .expect("UniFFI scaffolding generation");
}
