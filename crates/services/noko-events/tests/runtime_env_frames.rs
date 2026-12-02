#![cfg(unix)]
use noko_events::runtime_env::{
    EnvironmentFrame, FrameError, FrameReader, FrameValidator, MAX_FRAME_BYTES, MAX_MANAGED_NAMES,
};
use std::collections::BTreeMap;
use std::io::Write;

#[test]
fn runtime_env_frame_bounds() {
    let mut file = tempfile::tempfile().unwrap();
    file.write_all(&vec![b'x'; MAX_FRAME_BYTES + 1]).unwrap();
    use std::io::Seek;
    file.rewind().unwrap();
    let mut reader = FrameReader::new(file).unwrap();
    assert!(matches!(
        reader.next_frame(),
        Err(FrameError::FrameTooLarge)
    ));
    assert!(matches!(reader.next_frame(), Err(FrameError::InvalidFrame)));
    let mut validator = FrameValidator::default();
    let values = (0..=MAX_MANAGED_NAMES)
        .map(|i| (format!("NAME_{i}"), None))
        .collect();
    assert!(matches!(
        validator.accept(EnvironmentFrame {
            generation: 1,
            values
        }),
        Err(FrameError::TooManyNames)
    ));
}

#[test]
fn runtime_env_invalid_names_and_values() {
    for (name, value) in [
        ("", "ok"),
        ("A=B", "ok"),
        ("A\0B", "ok"),
        ("A", "bad\0value"),
    ] {
        let mut validator = FrameValidator::default();
        let frame = EnvironmentFrame {
            generation: 1,
            values: BTreeMap::from([(name.to_owned(), Some(value.to_owned()))]),
        };
        assert!(matches!(
            validator.accept(frame),
            Err(FrameError::InvalidFrame)
        ));
    }
}

#[test]
fn runtime_env_generation_monotonic() {
    let mut validator = FrameValidator::default();
    let frame = |generation, name: &str| EnvironmentFrame {
        generation,
        values: BTreeMap::from([(name.to_owned(), Some("secret".to_owned()))]),
    };
    validator.accept(frame(1, "A")).unwrap();
    assert!(matches!(
        validator.accept(frame(1, "A")),
        Err(FrameError::NonIncreasingGeneration)
    ));
    assert!(matches!(
        validator.accept(frame(2, "B")),
        Err(FrameError::ManagedNamesChanged)
    ));
    validator.accept(frame(2, "A")).unwrap();
}

#[tokio::test]
async fn runtime_env_async_channel_forwards_and_rejects_invalid_generation() {
    let input = &b"{\"generation\":1,\"values\":{\"TOKEN\":\"a\"}}\n{\"generation\":1,\"values\":{\"TOKEN\":\"b\"}}\n"[..];
    let (tx, mut rx) = tokio::sync::mpsc::channel(2);
    let result = noko_events::runtime_env::forward_frames(
        input,
        tx,
        tokio_util::sync::CancellationToken::new(),
    )
    .await;
    assert!(matches!(result, Err(FrameError::NonIncreasingGeneration)));
    assert_eq!(rx.recv().await.unwrap().generation, 1);
    assert!(rx.recv().await.is_none());
}
