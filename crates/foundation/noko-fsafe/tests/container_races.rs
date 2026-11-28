#![cfg(unix)]

use noko_fsafe::{Container, FsafeError};

#[test]
fn destroy_refuses_replaced_container_entry() {
    let temp = tempfile::tempdir().unwrap();
    let container = Container::create(temp.path(), "noko-").unwrap();
    container
        .root()
        .write_atomic("original", b"original", 0o600)
        .unwrap();
    let path = container.path().to_owned();
    let moved = temp.path().join("moved");
    std::fs::rename(&path, &moved).unwrap();
    std::fs::create_dir(&path).unwrap();
    std::fs::write(path.join("replacement"), b"replacement").unwrap();

    assert!(matches!(
        container.destroy(),
        Err(FsafeError::IdentityChanged)
    ));
    assert_eq!(std::fs::read(moved.join("original")).unwrap(), b"original");
    assert_eq!(
        std::fs::read(path.join("replacement")).unwrap(),
        b"replacement"
    );
}
