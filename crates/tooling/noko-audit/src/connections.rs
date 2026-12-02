//! Identify independently evidenced connection and remote capabilities.
use crate::AuditError;

pub(crate) fn connection_capabilities(
    desktop: &str,
    login: &str,
    remote: &str,
) -> Result<Vec<String>, AuditError> {
    let capabilities: [(&str, &str, &[&str]); 8] = [
        (
            "desktop:local-connection",
            desktop,
            &["DesktopConnection", "value=\"local\""],
        ),
        (
            "desktop:direct-server-connection",
            desktop,
            &["value=\"web\"", "desktopServerOrigin", "type=\"url\""],
        ),
        (
            "desktop:passkey-login",
            login,
            &["signInWithPasskey", "onConnect"],
        ),
        (
            "desktop:device-login-start",
            login,
            &["device/start", "openDesktopLogin"],
        ),
        (
            "desktop:device-login-poll",
            login,
            &["device/poll", "controller.signal"],
        ),
        ("desktop:device-login-cancel", login, &["device/cancel"]),
        (
            "desktop:remote-selection",
            remote,
            &["RemoteSwitcher", "value=\"local\"", "props.remote.select"],
        ),
        (
            "desktop:remote-management",
            remote,
            &["Add remote", "Remove remote", "useRemote"],
        ),
    ];
    capabilities
        .iter()
        .map(|(id, text, markers)| {
            if markers.iter().all(|marker| text.contains(marker)) {
                Ok((*id).to_owned())
            } else {
                Err(AuditError(format!(
                    "missing connection capability evidence: {id}"
                )))
            }
        })
        .collect()
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn each_connection_capability_requires_its_evidence() {
        let desktop =
            "DesktopConnection value=\"local\" value=\"web\" desktopServerOrigin type=\"url\"";
        let login = "signInWithPasskey onConnect device/start openDesktopLogin device/poll controller.signal device/cancel";
        let remote =
            "RemoteSwitcher value=\"local\" props.remote.select Add remote Remove remote useRemote";
        assert_eq!(
            connection_capabilities(desktop, login, remote)
                .expect("inventory")
                .len(),
            8
        );
        for marker in ["DesktopConnection", "desktopServerOrigin"] {
            assert!(connection_capabilities(&desktop.replace(marker, ""), login, remote).is_err());
        }
        for marker in [
            "signInWithPasskey",
            "device/start",
            "device/poll",
            "device/cancel",
        ] {
            assert!(connection_capabilities(desktop, &login.replace(marker, ""), remote).is_err());
        }
        for marker in ["props.remote.select", "Remove remote"] {
            assert!(connection_capabilities(desktop, login, &remote.replace(marker, "")).is_err());
        }
    }
}
