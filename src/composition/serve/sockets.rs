//! Private listener and operator credential setup.
use noko_app_core::paths::HostPaths;
use ring::rand::{SecureRandom, SystemRandom};
use std::io::{Read, Seek, Write};
use tokio::net::UnixListener;

pub(super) struct PrivateSockets {
    pub plugin: UnixListener,
    pub control: UnixListener,
    pub token: String,
}

pub(super) fn bind(
    paths: &HostPaths,
    bind_paths: &HostPaths,
    profile: &str,
) -> Result<PrivateSockets, String> {
    // Canonical private parents are validated before creating either socket.
    for parent in [&paths.app_root, &paths.app_root.join("plugin")] {
        noko_fsafe::ensure_private_dir(parent, &Default::default()).map_err(|e| e.to_string())?;
    }
    // ensure_layout validates owner and mode of both parent directories before bind.
    let profile_root = crate::composition::instances::profile::root(&paths.app_root, profile);
    noko_fsafe::ensure_private_dir(&profile_root, &Default::default())
        .map_err(|e| e.to_string())?;
    let token = operator_token(&HostPaths {
        app_root: profile_root,
    })?;
    let plugin_path = bind_paths.plugin_socket_path().map_err(|e| e.to_string())?;
    let control_path = HostPaths {
        app_root: crate::composition::instances::profile::root(&bind_paths.app_root, profile),
    }
    .control_socket_path()
    .map_err(|e| e.to_string())?;
    let plugin = noko_server::bind_private_unix(&plugin_path).map_err(|e| e.to_string())?;
    let control = match noko_server::bind_private_unix(&control_path) {
        Ok(listener) => listener,
        Err(error) => {
            let _ = std::fs::remove_file(plugin_path);
            return Err(error.to_string());
        }
    };
    Ok(PrivateSockets {
        plugin,
        control,
        token,
    })
}

fn operator_token(paths: &HostPaths) -> Result<String, String> {
    let root = noko_fsafe::Root::open(&paths.app_root, true, None).map_err(|e| e.to_string())?;
    let (mut file, info) = root
        .open_lock_file("operator.token", 0o600)
        .map_err(|e| e.to_string())?;
    noko_fsafe::check_owner_policy(
        &info,
        &noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
        noko_fsafe::current_euid(),
    )
    .map_err(|e| e.to_string())?;
    file.lock().map_err(|e| e.to_string())?;
    if file.metadata().map_err(|e| e.to_string())?.len() == 0 {
        let mut bytes = [0u8; 32];
        SystemRandom::new()
            .fill(&mut bytes)
            .map_err(|_| "random generation failed")?;
        let token = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
        file.write_all(token.as_bytes())
            .and_then(|()| file.sync_all())
            .map_err(|e| e.to_string())?;
    }
    file.rewind().map_err(|e| e.to_string())?;
    let mut token = String::new();
    file.take(129)
        .read_to_string(&mut token)
        .map_err(|e| e.to_string())?;
    if token.len() != 64 || !token.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err("invalid operator token".into());
    }
    Ok(token)
}
