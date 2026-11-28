//! Pure ACL result validation shared by platform implementations and tests.
#[cfg(any(target_os = "linux", test))]
use crate::FsafeError;

#[cfg(any(target_os = "macos", test))]
pub(crate) fn darwin_extract_filesec_payload(
    reply_len: u32,
    data_offset: i32,
    attr_len: u32,
    buf_len: usize,
    tail: &[u8],
) -> Option<&[u8]> {
    let reply_len = reply_len as usize;
    if reply_len > buf_len || reply_len < 12 || attr_len == 0 || data_offset < 8 {
        return None;
    }
    let start = 4usize.checked_add(data_offset as usize)?;
    let end = start.checked_add(attr_len as usize)?;
    if end > reply_len {
        return None;
    }
    tail.get(start - 12..end - 12)
}

#[cfg(any(target_os = "macos", test))]
pub(crate) fn darwin_staging_parent_acl_safe_payload(payload: &[u8]) -> bool {
    fn word(bytes: &[u8]) -> u32 {
        u32::from_ne_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
    }
    if payload.len() < 44 || word(&payload[0..4]) != 0x012c_c16d {
        return false;
    }
    let count = word(&payload[36..40]);
    if !(1..=128).contains(&count)
        || payload.len() != 44 + count as usize * 24
        || word(&payload[40..44]) != 0
    {
        return false;
    }
    payload[44..]
        .as_chunks::<24>()
        .0
        .iter()
        .all(|ace| word(&ace[16..20]) == 2 && word(&ace[20..24]) == 0x10)
}

#[cfg(any(target_os = "linux", test))]
pub(crate) fn classify_linux_posix_acl_results(
    access: Result<usize, rustix::io::Errno>,
    default: Result<usize, rustix::io::Errno>,
) -> Result<bool, FsafeError> {
    fn classify(result: Result<usize, rustix::io::Errno>) -> Result<bool, FsafeError> {
        match result {
            Ok(len) => Ok(len > 0),
            Err(rustix::io::Errno::NODATA) => Ok(false),
            Err(source) => Err(FsafeError::Io {
                op: "fgetxattr",
                path: String::new(),
                source: source.into(),
            }),
        }
    }
    Ok(classify(access)? || classify(default)?)
}

#[cfg(any(target_os = "linux", test))]
pub(crate) fn staging_parent_safe_from_has_acl(
    has_acl: Result<bool, FsafeError>,
) -> Result<bool, FsafeError> {
    Ok(!has_acl?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustix::io::Errno;

    fn payload(count: usize) -> Vec<u8> {
        let mut data = vec![0; 44 + 24 * count];
        data[0..4].copy_from_slice(&0x012c_c16du32.to_ne_bytes());
        data[36..40].copy_from_slice(&(count as u32).to_ne_bytes());
        for ace in data[44..].as_chunks_mut::<24>().0.iter_mut() {
            ace[16..20].copy_from_slice(&2u32.to_ne_bytes());
            ace[20..24].copy_from_slice(&0x10u32.to_ne_bytes());
        }
        data
    }
    fn put(data: &mut [u8], offset: usize, value: u32) {
        data[offset..offset + 4].copy_from_slice(&value.to_ne_bytes());
    }
    #[test]
    fn darwin_payload_accepts_only_deny_delete() {
        assert!(darwin_staging_parent_acl_safe_payload(&payload(1)));
        assert!(darwin_staging_parent_acl_safe_payload(&payload(2)));
        assert!(!darwin_staging_parent_acl_safe_payload(&[0; 43]));
        for (offset, values) in [
            (0, vec![0]),
            (36, vec![0, u32::MAX, 129, 2]),
            (40, vec![1, 1 << 16, 1 << 17]),
            (
                60,
                vec![1, 3, 4, 0x12, 0x22, 0x42, 0x82, 0x102, 2 | (1 << 31)],
            ),
            (64, vec![0, 0x14, 0x40, 2]),
        ] {
            for value in values {
                let mut data = payload(1);
                put(&mut data, offset, value);
                assert!(
                    !darwin_staging_parent_acl_safe_payload(&data),
                    "offset {offset}, value {value}"
                );
            }
        }
        let mut data = payload(1);
        data.push(0);
        assert!(!darwin_staging_parent_acl_safe_payload(&data));
    }
    #[test]
    fn darwin_reply_bounds() {
        let data = payload(1);
        assert_eq!(
            darwin_extract_filesec_payload(80, 8, 68, 4096, &data),
            Some(data.as_slice())
        );
        for (len, offset, size) in [
            (4097, 8, 68),
            (11, 8, 1),
            (80, -1, 68),
            (80, 7, 68),
            (79, 8, 68),
            (80, 8, 0),
        ] {
            assert!(darwin_extract_filesec_payload(len, offset, size, 4096, &data).is_none());
        }
        assert!(darwin_extract_filesec_payload(80, 8, 68, 4096, &data[..5]).is_none());
    }
    #[test]
    fn linux_classifier_and_staging() {
        for (access, default, expected) in [
            (Ok(0), Ok(0), false),
            (Ok(0), Err(Errno::NODATA), false),
            (Err(Errno::NODATA), Err(Errno::NODATA), false),
            (Ok(28), Err(Errno::NODATA), true),
            (Err(Errno::NODATA), Ok(28), true),
        ] {
            assert_eq!(
                classify_linux_posix_acl_results(access, default).unwrap(),
                expected
            );
            assert_eq!(
                staging_parent_safe_from_has_acl(classify_linux_posix_acl_results(access, default))
                    .unwrap(),
                !expected
            );
        }
        for (access, default) in [
            (Err(Errno::OPNOTSUPP), Err(Errno::OPNOTSUPP)),
            (Err(Errno::NODATA), Err(Errno::OPNOTSUPP)),
            (Err(Errno::OPNOTSUPP), Ok(0)),
        ] {
            for result in [
                classify_linux_posix_acl_results(access, default),
                staging_parent_safe_from_has_acl(classify_linux_posix_acl_results(access, default)),
            ] {
                match result {
                    Err(FsafeError::Io {
                        op: "fgetxattr",
                        source,
                        ..
                    }) => assert_eq!(source.raw_os_error(), Some(libc::EOPNOTSUPP)),
                    other => panic!("unexpected result: {other:?}"),
                }
            }
        }
    }
}
