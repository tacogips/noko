use noko_app_core::voice::{Inbox, Retention, Vad, VadConfig, wav_bytes};
use std::time::{Duration, SystemTime};
fn config() -> VadConfig {
    VadConfig {
        threshold_dbfs: -45.0,
        pre_roll: Duration::from_millis(10),
        min_speech: Duration::from_millis(10),
        hangover: Duration::from_millis(10),
        max_segment: Duration::from_secs(2),
    }
}
#[test]
fn vad_threshold_boundary() {
    let mut vad = Vad::new(config());
    assert!(vad.push(&[184; 160]).is_empty());
    assert!(vad.push(&[0; 160]).is_empty());
    vad.push(&[185; 160]);
    assert_eq!(vad.push(&[0; 160]).len(), 1);
}
#[test]
fn vad_configurable_threshold() {
    let mut c = config();
    c.threshold_dbfs = -40.0;
    let mut vad = Vad::new(c);
    assert!(vad.push(&[200; 160]).is_empty());
    assert!(vad.push(&[0; 160]).is_empty());
    assert!(vad.push(&[330; 160]).is_empty());
    assert_eq!(vad.push(&[0; 160]).len(), 1);
}
#[test]
fn vad_hysteresis_prevents_chatter() {
    let mut vad = Vad::new(config());
    vad.push(&[200; 160]);
    assert!(vad.push(&[110; 160]).is_empty());
    assert_eq!(vad.push(&[0; 160]).len(), 1);
    assert!(vad.push(&[110; 160]).is_empty());
    assert!(vad.flush().is_empty());
}
#[test]
fn vad_preroll_included() {
    let mut vad = Vad::new(config());
    vad.push(&[4; 160]);
    vad.push(&[200; 160]);
    let segment = vad.push(&[0; 160]);
    assert_eq!(&segment[0][..160], &[4; 160]);
}
#[test]
fn wav_header_exact() {
    let bytes = wav_bytes(&[1, -1]).unwrap();
    assert_eq!(&bytes[..44], b"RIFF\x28\0\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0\x80\x3e\0\0\x00\x7d\0\0\x02\0\x10\0data\x04\0\0\0");
    assert_eq!(&bytes[44..], &[1, 0, 255, 255]);
}
#[test]
fn inbox_retention() {
    let dir = tempfile::tempdir().unwrap();
    let inbox = Inbox::new(
        dir.path().canonicalize().unwrap().join("inbox"),
        Retention {
            max_count: 1,
            max_age: Duration::from_secs(60),
        },
    );
    inbox.write("voice-a.wav", &[1], SystemTime::now()).unwrap();
    inbox.write("voice-b.wav", &[1], SystemTime::now()).unwrap();
    let path = dir.path().canonicalize().unwrap().join("inbox");
    std::fs::write(path.join("notes.txt"), b"keep").unwrap();
    assert!(!path.join("voice-a.wav").exists());
    assert!(path.join("voice-b.wav").exists());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o700
        );
        assert_eq!(
            std::fs::metadata(path.join("voice-b.wav"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }
    inbox
        .prune(SystemTime::now() + Duration::from_secs(61))
        .unwrap();
    assert!(!path.join("voice-b.wav").exists());
    assert_eq!(std::fs::read(path.join("notes.txt")).unwrap(), b"keep");
}

#[test]
fn vad_max_segment_and_min_speech() {
    let mut c = config();
    c.pre_roll = Duration::ZERO;
    c.max_segment = Duration::from_millis(15);
    let mut vad = Vad::new(c);
    let segments = vad.push(&[200; 480]);
    assert_eq!(
        segments.iter().map(Vec::len).collect::<Vec<_>>(),
        vec![240, 240]
    );
    c.min_speech = Duration::from_millis(20);
    c.max_segment = Duration::from_secs(1);
    let mut vad = Vad::new(c);
    vad.push(&[200; 160]);
    assert!(vad.push(&[0; 160]).is_empty());
}

#[test]
fn synthetic_listen_writes_segments() {
    use noko_app_core::voice::{CaptureSource, listen};
    struct Source(Vec<i16>);
    impl CaptureSource for Source {
        fn devices(&self) -> std::io::Result<Vec<String>> {
            Ok(vec![])
        }
        fn read(&mut self, samples: &mut [i16]) -> std::io::Result<usize> {
            let n = samples.len().min(self.0.len());
            samples[..n].copy_from_slice(&self.0[..n]);
            self.0.drain(..n);
            Ok(n)
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("inbox");
    let inbox = Inbox::new(
        &path,
        Retention {
            max_count: 2,
            max_age: Duration::from_secs(60),
        },
    );
    let mut c = config();
    c.pre_roll = Duration::ZERO;
    let mut vad = Vad::new(c);
    let mut pcm = vec![200; 160];
    pcm.extend([0; 160]);
    pcm.extend([300; 160]);
    pcm.extend([0; 160]);
    let mut source = Source(pcm);
    let mut index = 0;
    assert_eq!(
        listen(
            &mut source,
            &mut vad,
            &inbox,
            || false,
            || {
                index += 1;
                (format!("voice-{index}.wav"), SystemTime::now())
            }
        )
        .unwrap(),
        2
    );
    let mut expected = vec![200; 160];
    expected.extend([0; 160]);
    assert_eq!(
        std::fs::read(path.join("voice-1.wav")).unwrap(),
        wav_bytes(&expected).unwrap()
    );
    expected[..160].fill(300);
    assert_eq!(
        std::fs::read(path.join("voice-2.wav")).unwrap(),
        wav_bytes(&expected).unwrap()
    );
}

#[test]
fn inbox_rejects_zero_count() {
    let dir = tempfile::tempdir().unwrap();
    let inbox = Inbox::new(
        dir.path().join("inbox"),
        Retention {
            max_count: 0,
            max_age: Duration::from_secs(1),
        },
    );
    assert!(inbox.write("voice-a.wav", &[1], SystemTime::now()).is_err());
    assert!(!dir.path().join("inbox").exists());
}

#[test]
fn listen_cancellation_flushes_pending_audio() {
    use noko_app_core::voice::{CaptureSource, listen};
    struct OneRead(bool);
    impl CaptureSource for OneRead {
        fn devices(&self) -> std::io::Result<Vec<String>> {
            Ok(vec![])
        }
        fn read(&mut self, samples: &mut [i16]) -> std::io::Result<usize> {
            assert!(!self.0);
            self.0 = true;
            samples[..160].fill(200);
            Ok(160)
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("inbox");
    let inbox = Inbox::new(
        &path,
        Retention {
            max_count: 1,
            max_age: Duration::from_secs(60),
        },
    );
    let mut c = config();
    c.pre_roll = Duration::ZERO;
    let mut vad = Vad::new(c);
    let mut calls = 0;
    assert_eq!(
        listen(
            &mut OneRead(false),
            &mut vad,
            &inbox,
            || {
                calls += 1;
                calls > 1
            },
            || ("voice-cancel.wav".into(), SystemTime::now())
        )
        .unwrap(),
        1
    );
    assert_eq!(
        std::fs::read(path.join("voice-cancel.wav")).unwrap(),
        wav_bytes(&[200; 160]).unwrap()
    );
}
