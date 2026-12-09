//! Storage for secret values that is overwritten on drop.

/// An owned secret whose whole allocation is zeroed when dropped.
#[derive(Clone)]
pub(crate) struct Secret(String);

impl Secret {
    pub(crate) fn new(value: String) -> Self {
        Self(value)
    }

    pub(crate) fn as_str(&self) -> &str {
        &self.0
    }
}

impl Drop for Secret {
    fn drop(&mut self) {
        wipe_string(&mut self.0);
    }
}

/// Zeroes the whole allocation of `value` and leaves it empty.
pub(crate) fn wipe_string(value: &mut String) {
    wipe_bytes(&mut std::mem::take(value).into_bytes());
}

/// Zeroes the whole capacity, including bytes left beyond the length.
///
/// This avoids `unsafe` volatile writes, so `black_box` is only a best-effort
/// barrier against the compiler removing the store to a buffer about to be freed.
pub(crate) fn wipe_bytes(bytes: &mut Vec<u8>) {
    let capacity = bytes.capacity();
    bytes.clear();
    bytes.resize(capacity, 0);
    std::hint::black_box(bytes.as_mut_slice());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wiping_zeroes_spare_capacity_without_reallocating() {
        let mut bytes = Vec::with_capacity(64);
        bytes.extend_from_slice(b"secret-token-and-a-stale-tail");
        bytes.truncate(6);
        let (address, capacity) = (bytes.as_ptr(), bytes.capacity());
        wipe_bytes(&mut bytes);
        assert_eq!(bytes.as_ptr(), address);
        assert_eq!(bytes, vec![0; capacity]);
    }

    #[test]
    fn wiping_a_string_leaves_it_empty() {
        let mut value = String::from("secret-token");
        wipe_string(&mut value);
        assert!(value.is_empty());
        wipe_string(&mut value);
        assert!(value.is_empty());
    }
}
