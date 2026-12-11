//! Injectable implementation of the private phone audio commands.
use noko_plugin_apple_cli::Response;
use noko_plugin_apple_config::{AppleConfig, cache_path};
use noko_plugin_apple_core::{AppleError, Encoder, ErrorCode};
use noko_plugin_apple_filestore::CacheStore;
use noko_plugin_apple_native::AudioDeviceDto;
use noko_plugin_apple_phone::{self as phone, RmsDetector};
use noko_tool_kit::EnvMap;
use std::time::Duration;

/// Host-provided audio, timing and termination operations. Frames contain mono PCM samples.
pub trait AudioSessionDeps {
    fn devices(&mut self) -> Result<Vec<AudioDeviceDto>, AppleError>;
    fn capture(&mut self) -> Result<Option<Vec<f32>>, AppleError>;
    fn playback(&mut self, device: &AudioDeviceDto, samples: &[f32]) -> Result<(), AppleError>;
    fn now(&self) -> Duration;
    fn stopped(&self) -> bool;
}

fn storage_error() -> AppleError {
    AppleError::coded(ErrorCode::StorageError, "Audio storage operation failed")
}
fn run(
    args: &[String],
    env: &EnvMap,
    deps: &mut dyn AudioSessionDeps,
) -> Result<serde_json::Value, AppleError> {
    let config = AppleConfig::load(env)?;
    if !config.domains.phone_calls {
        return Err(AppleError::coded(
            ErrorCode::DomainDisabled,
            "Phone calls are disabled",
        ));
    }
    let listener = args[0] == "__phone-audio-listener";
    let configured = if listener {
        &config.phone_calls.capture_audio_device_uid
    } else {
        &config.phone_calls.virtual_audio_device_uid
    };
    let name = args.get(1).or(configured.as_ref()).ok_or_else(|| {
        AppleError::coded(
            ErrorCode::AudioDeviceUnavailable,
            "Audio device unavailable",
        )
    })?;
    if args.len() > 2 {
        return Err(AppleError::coded(
            ErrorCode::InvalidArgument,
            "Invalid audio arguments",
        ));
    }
    let devices = deps.devices()?;
    let device = phone::resolve_audio_device(&devices, name)?;
    let root = cache_path(env)?;
    let subdir = if listener {
        "phone-listener"
    } else {
        "phone-audio"
    };
    create_audio_dir(&root.join(subdir))?;
    let store = CacheStore::open(&root)?;
    let session = if listener {
        serde_json::to_vec(&phone::ListenerSession {
            device_id: device.id.clone(),
            device_name: device.name.clone(),
        })
    } else {
        serde_json::to_vec(&phone::PhoneAudioSession {
            device_id: device.id.clone(),
            device_name: device.name.clone(),
        })
    }
    .map_err(|_| storage_error())?;
    if listener {
        let used = listener_existing_bytes(&root)?;
        if used.saturating_add(session.len() as u64) > config.storage.max_cache_bytes {
            return Err(AppleError::coded(
                ErrorCode::FileTooLarge,
                "Audio storage limit exceeded",
            ));
        }
    }
    store.write(
        if listener {
            phone::LISTENER_SESSION_PATH
        } else {
            phone::PHONE_AUDIO_SESSION_PATH
        },
        &session,
    )?;
    if listener {
        listen(&root, &store, deps, &config)?;
    } else {
        while !deps.stopped() {
            match deps.capture()? {
                Some(frame) => deps.playback(device, &frame)?,
                None => break,
            }
        }
    }
    Ok(serde_json::json!({"device_id":device.id,"device_name":device.name}))
}

pub(crate) fn create_audio_dir(path: &std::path::Path) -> Result<(), AppleError> {
    use rustix::fs::{Mode, OFlags, fchmod, mkdirat, open, openat};
    use std::path::Component;
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let mut dir = open(
        if path.is_absolute() { "/" } else { "." },
        flags,
        Mode::empty(),
    )
    .map_err(|_| storage_error())?;
    let mut components = path.components().peekable();
    while let Some(component) = components.next() {
        let name = match component {
            Component::RootDir | Component::CurDir => continue,
            Component::Normal(name) => name,
            _ => return Err(storage_error()),
        };
        match mkdirat(&dir, name, Mode::from_raw_mode(0o700)) {
            Ok(()) | Err(rustix::io::Errno::EXIST) => (),
            Err(_) => return Err(storage_error()),
        }
        dir = openat(&dir, name, flags, Mode::empty()).map_err(|_| storage_error())?;
        if components.peek().is_none() {
            fchmod(&dir, Mode::from_raw_mode(0o700)).map_err(|_| storage_error())?;
        }
    }
    Ok(())
}

// Count existing data before replacing session.json, so even very small limits fail closed.
pub(crate) fn listener_existing_bytes(root: &std::path::Path) -> Result<u64, AppleError> {
    let mut total = 0u64;
    let events = root.join(phone::AUDIO_INPUT_EVENTS_PATH);
    match std::fs::symlink_metadata(events) {
        Ok(meta) if meta.file_type().is_file() => total = meta.len(),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => (),
        _ => return Err(storage_error()),
    }
    match std::fs::read_dir(root.join(phone::AUDIO_CHUNKS_PATH)) {
        Ok(entries) => {
            for entry in entries {
                let entry = entry.map_err(|_| storage_error())?;
                let meta = std::fs::symlink_metadata(entry.path()).map_err(|_| storage_error())?;
                if !meta.file_type().is_file() {
                    return Err(storage_error());
                }
                total = total.checked_add(meta.len()).ok_or_else(storage_error)?;
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => (),
        Err(_) => return Err(storage_error()),
    }
    Ok(total)
}

fn listen(
    root: &std::path::Path,
    store: &CacheStore,
    deps: &mut dyn AudioSessionDeps,
    config: &AppleConfig,
) -> Result<(), AppleError> {
    create_audio_dir(&root.join(phone::AUDIO_CHUNKS_PATH))?;
    let mut events = match store.read(
        phone::AUDIO_INPUT_EVENTS_PATH,
        config.storage.max_cache_bytes,
    ) {
        Ok(bytes) => bytes,
        Err(_) if !root.join(phone::AUDIO_INPUT_EVENTS_PATH).exists() => Vec::new(),
        Err(err) => return Err(err),
    };
    let mut previous = 0u64;
    for line in events
        .split(|b| *b == b'\n')
        .filter(|line| !line.is_empty())
    {
        let event: phone::AudioInputEvent =
            serde_json::from_slice(line).map_err(|_| storage_error())?;
        if event.seq <= previous {
            return Err(storage_error());
        }
        previous = event.seq;
    }
    let mut detector = RmsDetector::new(0.1, 1);
    let started = deps.now();
    let session_size = std::fs::symlink_metadata(root.join(phone::LISTENER_SESSION_PATH))
        .map_err(|_| storage_error())?
        .len();
    let mut written = u64::try_from(events.len())
        .map_err(|_| storage_error())?
        .saturating_add(session_size);
    let mut chunk = 0u64;
    for entry in
        std::fs::read_dir(root.join(phone::AUDIO_CHUNKS_PATH)).map_err(|_| storage_error())?
    {
        let entry = entry.map_err(|_| storage_error())?;
        let meta = entry.metadata().map_err(|_| storage_error())?;
        if !entry.file_type().map_err(|_| storage_error())?.is_file() {
            return Err(storage_error());
        }
        written = written.checked_add(meta.len()).ok_or_else(storage_error)?;
        let name = entry.file_name();
        let name = name.to_str().ok_or_else(storage_error)?;
        let number = name
            .strip_prefix("chunk-")
            .and_then(|s| s.strip_suffix(".wav"))
            .and_then(|s| s.parse::<u64>().ok())
            .ok_or_else(storage_error)?;
        if phone::chunk_name(number) != name {
            return Err(storage_error());
        }
        chunk = chunk.max(number);
    }
    while !deps.stopped()
        && deps.now().saturating_sub(started)
            < Duration::from_secs(config.write_retry.deadline_secs)
    {
        let Some(samples) = deps.capture()? else {
            break;
        };
        let bytes = samples
            .len()
            .checked_mul(2)
            .and_then(|n| n.checked_add(44))
            .ok_or_else(storage_error)?;
        let event = detector
            .process(&samples)
            .map(|mut event| {
                event.seq = previous.checked_add(event.seq).ok_or_else(storage_error)?;
                let mut line = serde_json::to_vec(&event).map_err(|_| storage_error())?;
                line.push(b'\n');
                Ok::<_, AppleError>(line)
            })
            .transpose()?;
        let event_bytes = event.as_ref().map_or(0, Vec::len);
        if written
            .saturating_add(bytes as u64)
            .saturating_add(event_bytes as u64)
            > config.storage.max_cache_bytes
        {
            break;
        }
        let mut wav = Vec::with_capacity(bytes);
        let data_len = u32::try_from(bytes - 44).map_err(|_| storage_error())?;
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(
            &(36u32.checked_add(data_len).ok_or_else(storage_error)?).to_le_bytes(),
        );
        wav.extend_from_slice(b"WAVEfmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&16000u32.to_le_bytes());
        wav.extend_from_slice(&32000u32.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&data_len.to_le_bytes());
        for sample in &samples {
            let pcm = ((*sample).clamp(-1.0, 1.0) * f32::from(i16::MAX)).round() as i16;
            wav.extend_from_slice(&pcm.to_le_bytes());
        }
        chunk = chunk.checked_add(1).ok_or_else(storage_error)?;
        store.write(
            &format!("{}/{}", phone::AUDIO_CHUNKS_PATH, phone::chunk_name(chunk)),
            &wav,
        )?;
        written += bytes as u64;
        if let Some(line) = event {
            written += line.len() as u64;
            events.extend_from_slice(&line);
            store.write(phone::AUDIO_INPUT_EVENTS_PATH, &events)?;
        }
    }
    Ok(())
}

pub(crate) fn dispatch(
    args: &[String],
    env: &EnvMap,
    deps: &mut dyn AudioSessionDeps,
) -> Option<Response> {
    if !matches!(
        args.first().map(String::as_str),
        Some("__phone-audio-player" | "__phone-audio-listener")
    ) {
        return None;
    }
    Some(match run(args, env, deps) {
        Ok(value) => Response {
            output: Encoder::new(false)
                .encode_ok(value)
                .unwrap_or_else(|_| "{}".into()),
            exit_code: 0,
        },
        Err(err) => Response {
            output: Encoder::new(false)
                .encode_error(&err)
                .unwrap_or_else(|_| "{}".into()),
            exit_code: u8::try_from(err.exit_code()).unwrap_or(1),
        },
    })
}

#[cfg(all(test, unix))]
mod privacy_tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};
    #[test]
    fn audio_directory_is_private_and_rejects_symlink() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join("audio");
        create_audio_dir(&dir).unwrap();
        assert_eq!(
            std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
            0o700
        );
        let target = root.join("target");
        std::fs::create_dir(&target).unwrap();
        let link = root.join("link");
        symlink(&target, &link).unwrap();
        assert!(create_audio_dir(&link).is_err());
    }
}
