use std::{fs, path::Path};

fn check_directory(path: &Path, forbidden: &[String]) {
    for entry in fs::read_dir(path).expect("read PDF source directory") {
        let path = entry.expect("read directory entry").path();
        if path.is_dir() {
            check_directory(&path, forbidden);
        } else if path.extension().is_some_and(|extension| extension == "rs") {
            let source = fs::read_to_string(&path).expect("read Rust source");
            for token in forbidden {
                assert!(
                    !source.contains(token),
                    "{} contains forbidden token {token}",
                    path.display()
                );
            }
        }
    }
}

#[test]
fn pdf_crates_do_not_use_network_apis() {
    let forbidden = [
        ["std", "::net"].concat(),
        ["tokio", "::net"].concat(),
        ["hy", "per"].concat(),
        ["req", "west"].concat(),
        ["noko", "_httpx"].concat(),
        ["Tcp", "Stream"].concat(),
    ];
    let pdf_root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("PDF root");
    check_directory(pdf_root, &forbidden);
}
