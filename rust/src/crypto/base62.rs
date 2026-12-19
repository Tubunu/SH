//! Weibo Mid <-> ID Base62 bidirectional conversion algorithm.
//!
//! 1:1 reproduction of `defpackage.PB.O000000o` (id_to_mid) and
//! `defpackage.PB.O00000Oo` (mid_to_id).
//!
//! Weibo IDs are 64-bit integer strings (e.g. 16 digits like "4629471928471928").
//! In URLs and APIs, they are encoded into 62-base strings (e.g. "KcmHmzxW0")
//! by chunking into 7-digit slices from the right, converting each slice to Base62,
//! and padding with '0' to 4 chars (except the leftmost slice).

pub const BASE62_ALPHABET: &[u8; 62] =
    b"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";

/// O(1) ASCII lookup table mapping Base62 byte -> value (0..61), or 0xFF if invalid.
const fn build_base62_lut() -> [u8; 128] {
    let mut lut = [0xFFu8; 128];
    let mut i = 0;
    while i < 62 {
        lut[BASE62_ALPHABET[i] as usize] = i as u8;
        i += 1;
    }
    lut
}

const BASE62_LUT: [u8; 128] = build_base62_lut();

#[inline]
fn decode_base62_byte(b: u8) -> Option<u8> {
    if b < 128 {
        let v = BASE62_LUT[b as usize];
        if v != 0xFF {
            return Some(v);
        }
    }
    None
}

/// Converts a numeric Weibo status ID (e.g. "4629471928471928") to a Base62 MID string (e.g. "KcmHmzxW0").
///
/// Returns an empty string if `id_str` is empty or invalid.
pub fn id_to_mid(id_str: &str) -> String {
    let trimmed = id_str.trim();
    let bytes = trimmed.as_bytes();
    if bytes.is_empty() || !bytes.iter().all(|b| b.is_ascii_digit()) {
        return String::new();
    }

    let num_chunks = (bytes.len() + 6) / 7;
    let mut out = Vec::with_capacity(num_chunks * 4);
    let mut step = 1usize;
    let mut end = bytes.len();

    // Use zero-allocation stack storage for normal IDs (<= 112 digits), Vec for oversize inputs.
    if num_chunks <= 16 {
        let mut chunks_rev = [[0u8; 8]; 16];
        let mut chunk_lens = [0u8; 16];
        let mut n = 0usize;

        while end > 0 {
            let start = end.saturating_sub(7);
            let slice = &bytes[start..end];
            let mut val: u64 = 0;
            for &d in slice {
                val = val * 10 + (d - b'0') as u64;
            }
            let mut tmp = [0u8; 8];
            let mut tlen = 0usize;
            while val != 0 {
                tmp[tlen] = BASE62_ALPHABET[(val % 62) as usize];
                tlen += 1;
                val /= 62;
            }
            // As in PB.java: if step != 3 (not the 3rd chunk), pad to 4 characters with '0'
            if step != 3 {
                while tlen < 4 {
                    tmp[tlen] = b'0';
                    tlen += 1;
                }
            }
            chunks_rev[n] = tmp;
            chunk_lens[n] = tlen as u8;
            n += 1;
            step += 1;
            end = start;
        }

        for i in (0..n).rev() {
            let tlen = chunk_lens[i] as usize;
            for j in (0..tlen).rev() {
                out.push(chunks_rev[i][j]);
            }
        }
    } else {
        let mut chunks_rev: Vec<([u8; 8], u8)> = Vec::with_capacity(num_chunks);
        while end > 0 {
            let start = end.saturating_sub(7);
            let slice = &bytes[start..end];
            let mut val: u64 = 0;
            for &d in slice {
                val = val * 10 + (d - b'0') as u64;
            }
            let mut tmp = [0u8; 8];
            let mut tlen = 0usize;
            while val != 0 {
                tmp[tlen] = BASE62_ALPHABET[(val % 62) as usize];
                tlen += 1;
                val /= 62;
            }
            if step != 3 {
                while tlen < 4 {
                    tmp[tlen] = b'0';
                    tlen += 1;
                }
            }
            chunks_rev.push((tmp, tlen as u8));
            step += 1;
            end = start;
        }
        for (tmp, tlen) in chunks_rev.into_iter().rev() {
            for j in (0..tlen as usize).rev() {
                out.push(tmp[j]);
            }
        }
    }

    // SAFETY: only ASCII bytes from BASE62_ALPHABET and '0'.
    unsafe { String::from_utf8_unchecked(out) }
}

/// Converts a Base62 Weibo MID string (e.g. "KcmHmzxW0") to a numeric ID string (e.g. "4629471928471928").
///
/// Returns an empty string if `mid_str` is empty or contains characters not in the Base62 alphabet.
pub fn mid_to_id(mid_str: &str) -> String {
    let bytes = mid_str.trim().as_bytes();
    if bytes.is_empty() {
        return String::new();
    }

    // Validate in O(N) using the 128-byte LUT.
    for &b in bytes {
        if decode_base62_byte(b).is_none() {
            return String::new();
        }
    }

    let num_chunks = (bytes.len() + 3) / 4;
    let mut end = bytes.len();
    let mut out = Vec::with_capacity(num_chunks * 7);

    if num_chunks <= 16 {
        let mut chunks_rev = [[0u8; 20]; 16];
        let mut chunk_lens = [0u8; 16];
        let mut n = 0usize;

        while end > 0 {
            let start = end.saturating_sub(4);
            let slice = &bytes[start..end];
            let mut val: u64 = 0;
            for &b in slice {
                val = val * 62 + decode_base62_byte(b).unwrap_or(0) as u64;
            }
            let mut tmp = [0u8; 20];
            let mut tlen = 0usize;
            if val == 0 {
                tmp[0] = b'0';
                tlen = 1;
            } else {
                let mut v = val;
                while v > 0 {
                    tmp[tlen] = b'0' + (v % 10) as u8;
                    tlen += 1;
                    v /= 10;
                }
            }
            if start > 0 {
                while tlen < 7 {
                    tmp[tlen] = b'0';
                    tlen += 1;
                }
            }
            chunks_rev[n] = tmp;
            chunk_lens[n] = tlen as u8;
            n += 1;
            end = start;
        }

        for i in (0..n).rev() {
            let tlen = chunk_lens[i] as usize;
            for j in (0..tlen).rev() {
                out.push(chunks_rev[i][j]);
            }
        }
    } else {
        let mut chunks_rev: Vec<([u8; 20], u8)> = Vec::with_capacity(num_chunks);
        while end > 0 {
            let start = end.saturating_sub(4);
            let slice = &bytes[start..end];
            let mut val: u64 = 0;
            for &b in slice {
                val = val * 62 + decode_base62_byte(b).unwrap_or(0) as u64;
            }
            let mut tmp = [0u8; 20];
            let mut tlen = 0usize;
            if val == 0 {
                tmp[0] = b'0';
                tlen = 1;
            } else {
                let mut v = val;
                while v > 0 {
                    tmp[tlen] = b'0' + (v % 10) as u8;
                    tlen += 1;
                    v /= 10;
                }
            }
            if start > 0 {
                while tlen < 7 {
                    tmp[tlen] = b'0';
                    tlen += 1;
                }
            }
            chunks_rev.push((tmp, tlen as u8));
            end = start;
        }
        for (tmp, tlen) in chunks_rev.into_iter().rev() {
            for j in (0..tlen as usize).rev() {
                out.push(tmp[j]);
            }
        }
    }

    // SAFETY: only ASCII digit bytes '0'..'9'.
    unsafe { String::from_utf8_unchecked(out) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_id_to_mid_and_back() {
        let test_cases = vec![
            ("4629471928471928", "KcmHmzxW0"),
            ("4437812984920401", "IfRGGkE1j"),
            ("4500000000000000", "J00000000"),
            ("3333333333333333", "xdZ9rdZ9r"),
        ];

        for (id, mid) in test_cases {
            assert_eq!(id_to_mid(id), mid, "Failed id_to_mid for id={}", id);
            assert_eq!(mid_to_id(mid), id, "Failed mid_to_id for mid={}", mid);
        }

        // Test arbitrary valid 16-digit IDs roundtrip
        for sample_id in &["4712345678901234", "5019283746501928", "4999999999999999"] {
            let mid = id_to_mid(sample_id);
            assert_eq!(&mid_to_id(&mid), sample_id);
        }
    }

    #[test]
    fn test_edge_cases() {
        // Empty inputs
        assert_eq!(id_to_mid(""), "");
        assert_eq!(mid_to_id(""), "");

        // Whitespace handling
        assert_eq!(id_to_mid("  4629471928471928  "), "KcmHmzxW0");
        assert_eq!(mid_to_id("  KcmHmzxW0  "), "4629471928471928");

        // Invalid characters
        assert_eq!(id_to_mid("abc462947"), "");
        assert_eq!(mid_to_id("KcmHmzxW0!@#"), "");
    }

    #[test]
    fn test_oversize_no_truncation() {
        // >112 digits (>16 chunks of 7 digits) must not be silently truncated.
        let long_id = "1234567".repeat(18); // 126 digits
        let mid = id_to_mid(&long_id);
        assert!(mid.len() > 64, "Expected >64-char mid, got len={}", mid.len());
        assert_eq!(mid_to_id(&mid), long_id);
    }
}
