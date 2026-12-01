use super::verify_principal;
use std::os::unix::net::UnixStream;

#[test]
fn peer_is_bound_to_uid_and_pid() {
    let (socket, _other) = UnixStream::pair().unwrap();
    let uid = rustix::process::getuid().as_raw();
    let pid = rustix::process::getpid().as_raw_pid();
    assert!(verify_principal(&socket, (uid, rustix::process::getgid().as_raw(), pid)).is_ok());
    assert!(
        verify_principal(
            &socket,
            (uid.wrapping_add(1), rustix::process::getgid().as_raw(), pid)
        )
        .is_err()
    );
    assert!(
        verify_principal(
            &socket,
            (uid, rustix::process::getgid().as_raw(), pid.wrapping_add(1))
        )
        .is_err()
    );
}
