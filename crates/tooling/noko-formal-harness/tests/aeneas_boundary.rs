mod common;

use noko_formal_harness::aeneas_boundary::{check_item, verify};

#[test]
fn manifest_items_have_pure_bodies() {
    verify(&common::workspace()).unwrap();
}

#[test]
fn boundary_masks_comments_and_strings_and_matches_nested_braces() {
    let source = r#"fn good() { /* unsafe { */ let text = "std::env"; if true { let _ = text; } } fn other() { unsafe {} }"#;
    assert!(check_item(source, "crate::good").is_ok());
    assert!(check_item(source, "crate::missing").is_err());
    assert!(check_item(source, "crate::other").is_err());
}

#[test]
fn boundary_checks_the_requested_impl_and_rejects_impure_tokens() {
    let source =
        "impl First { fn go(&self) {} } impl Second { fn go(&self) { std :: env::var(x); } }";
    assert!(check_item(source, "crate::First::go").is_ok());
    assert!(check_item(source, "crate::Second::go").is_err());
    for token in [
        "unsafe",
        "async",
        "await",
        "dyn",
        "Cell",
        "RefCell",
        "Mutex",
        "AtomicU64",
        "std::fs",
        "TcpStream",
        "UdpSocket",
        "std::process",
        "std::env",
        "fs::read(x)",
        "env::var(x)",
        "process::exit(1)",
    ] {
        assert!(
            check_item(&format!("fn f() {{ {token} }}"), "crate::f").is_err(),
            "{token}"
        );
    }
}

#[test]
fn boundary_ignores_trait_impls_for_the_same_owner() {
    let source =
        "impl Target { fn go(&self) {} } impl Display for Target { fn go(&self) { unsafe {} } }";
    assert!(check_item(source, "crate::Target::go").is_ok());
    assert!(
        check_item(
            "impl Display for Target { fn go(&self) {} }",
            "crate::Target::go"
        )
        .is_err()
    );
}

#[test]
fn boundary_rejects_wrong_crate_and_module() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    std::fs::create_dir_all(root.join("formal/aeneas")).unwrap();
    std::fs::create_dir_all(root.join("crates/example/src")).unwrap();
    std::fs::write(
        root.join("crates/example/Cargo.toml"),
        "[package]\nname = 'example'\n",
    )
    .unwrap();
    std::fs::write(root.join("crates/example/src/good.rs"), "pub fn f() {}\n").unwrap();
    for item in ["wrong::good::f", "example::wrong::f"] {
        let manifest =
            format!("[[kernel]]\nitem = '{item}'\nsource = 'crates/example/src/good.rs'\n");
        std::fs::write(root.join("formal/aeneas/kernels.toml"), manifest).unwrap();
        assert!(verify(root).is_err(), "{item}");
    }
}
