//! Read-only compatibility with legacy MD5 package checksums.
//!
//! MD5 is not collision resistant and must not be used for new package integrity.

const SHIFT: [u32; 64] = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9,
    14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15,
    21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
];
const TABLE: [u32; 64] = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
];

fn compress(state: &mut [u32; 4], block: &[u8; 64]) {
    let mut words = [0_u32; 16];
    let (chunks, _) = block.as_chunks::<4>();
    for (word, bytes) in words.iter_mut().zip(chunks) {
        *word = u32::from_le_bytes(*bytes);
    }
    let [mut a, mut b, mut c, mut d] = *state;
    for i in 0..64 {
        let (f, g) = if i < 16 {
            ((b & c) | (!b & d), i)
        } else if i < 32 {
            ((d & b) | (!d & c), (5 * i + 1) % 16)
        } else if i < 48 {
            (b ^ c ^ d, (3 * i + 5) % 16)
        } else {
            (c ^ (b | !d), (7 * i) % 16)
        };
        let next = b.wrapping_add(
            a.wrapping_add(f)
                .wrapping_add(TABLE[i])
                .wrapping_add(words[g])
                .rotate_left(SHIFT[i]),
        );
        (a, b, c, d) = (d, next, b, c);
    }
    for (word, addend) in state.iter_mut().zip([a, b, c, d]) {
        *word = word.wrapping_add(addend);
    }
}

pub(crate) struct LegacyMd5 {
    state: [u32; 4],
    block: [u8; 64],
    pending: usize,
    length: u64,
}

impl LegacyMd5 {
    pub(crate) fn new() -> Self {
        Self {
            state: [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476],
            block: [0; 64],
            pending: 0,
            length: 0,
        }
    }

    pub(crate) fn update(&mut self, mut bytes: &[u8]) {
        self.length = self.length.wrapping_add(bytes.len() as u64);
        if self.pending != 0 {
            let taken = bytes.len().min(64 - self.pending);
            self.block[self.pending..self.pending + taken].copy_from_slice(&bytes[..taken]);
            self.pending += taken;
            bytes = &bytes[taken..];
            if self.pending != 64 {
                return;
            }
            compress(&mut self.state, &self.block);
        }
        let (blocks, tail) = bytes.as_chunks::<64>();
        for chunk in blocks {
            compress(&mut self.state, chunk);
        }
        self.block[..tail.len()].copy_from_slice(tail);
        self.pending = tail.len();
    }

    pub(crate) fn matches(mut self, expected: &str) -> bool {
        if expected.len() != 32 || !expected.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            return false;
        }
        let bit_len = self.length.wrapping_mul(8).to_le_bytes();
        let mut padding = [0; 72];
        padding[0] = 0x80;
        let count = if self.pending < 56 {
            56 - self.pending
        } else {
            120 - self.pending
        };
        padding[count..count + 8].copy_from_slice(&bit_len);
        self.update(&padding[..count + 8]);

        let hex = b"0123456789abcdef";
        self.state
            .iter()
            .flat_map(|word| word.to_le_bytes())
            .flat_map(|byte| [hex[(byte >> 4) as usize], hex[(byte & 15) as usize]])
            .zip(expected.bytes())
            .all(|(actual, expected)| actual == expected.to_ascii_lowercase())
    }
}

/// Verify a legacy hexadecimal MD5 checksum against the supplied bytes.
/// This helper is only for reading legacy packages, not generating new integrity values.
#[must_use]
pub fn verify_legacy_md5(data: &[u8], expected: &str) -> bool {
    let mut md5 = LegacyMd5::new();
    md5.update(data);
    md5.matches(expected)
}

#[cfg(test)]
mod tests {
    use super::verify_legacy_md5;

    #[test]
    fn rfc_1321_vectors_and_mismatch() {
        let vectors: &[(&[u8], &str)] = &[
            (b"", "d41d8cd98f00b204e9800998ecf8427e"),
            (b"a", "0cc175b9c0f1b6a831c399e269772661"),
            (b"abc", "900150983cd24fb0d6963f7d28e17f72"),
            (b"message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            (
                b"abcdefghijklmnopqrstuvwxyz",
                "c3fcd3d76192e4007dfb496cca67e13b",
            ),
            (
                b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789",
                "d174ab98d277d9f5a5611c2c9f419d9f",
            ),
            (
                b"12345678901234567890123456789012345678901234567890123456789012345678901234567890",
                "57edf4a22be3c955ac49da2e2107b67a",
            ),
        ];
        for (input, expected) in vectors {
            assert!(verify_legacy_md5(input, expected));
            assert!(verify_legacy_md5(input, &expected.to_ascii_uppercase()));
        }
        assert!(!verify_legacy_md5(
            b"abc",
            "00000000000000000000000000000000"
        ));
        assert!(!verify_legacy_md5(b"abc", "bad"));
    }
}
