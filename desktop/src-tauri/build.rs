fn main() {
    println!("cargo:rustc-check-cfg=cfg(neural_hub)");
    println!("cargo:rerun-if-env-changed=NEURAL_HUB_SDK");
    if let Some(sdk) = std::env::var_os("NEURAL_HUB_SDK") {
        let sdk = std::path::PathBuf::from(sdk).canonicalize().expect("Neural Hub SDK");
        println!("cargo:rustc-cfg=neural_hub");
        println!("cargo:rustc-env=HUB_BRIDGE={}", sdk.join("bridge.rs").display());
        println!("cargo:rustc-link-search=native={}", sdk.display());
        println!("cargo:rerun-if-changed={}", sdk.display());
    }
    tauri_build::build()
}
