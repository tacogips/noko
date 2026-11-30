// Share bindgen's runtime loader with sqlite-plugin's host build so macOS
// task shells can build without passing a dynamic loader environment variable.
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=LIBCLANG_PATH");
    #[cfg(unix)]
    println!("cargo:metadata=libclang={}", bindgen::clang_version().full);
}
