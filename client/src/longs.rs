//! Big-endian longs in Amiga disk blocks.

pub fn put(b: &mut [u8], long: usize, v: u32) {
    b[long * 4..long * 4 + 4].copy_from_slice(&v.to_be_bytes());
}

pub fn get(b: &[u8], long: usize) -> u32 {
    u32::from_be_bytes(b[long * 4..long * 4 + 4].try_into().unwrap())
}

/// Sum of the first `longs` longs of `b`.
pub fn sum(b: &[u8], longs: usize) -> u32 {
    (0..longs).fold(0u32, |s, i| s.wrapping_add(get(b, i)))
}

/// Sets long `at` so the first `longs` longs of `b` sum to 0.
pub fn checksum(b: &mut [u8], longs: usize, at: usize) {
    put(b, at, 0);
    let s = sum(b, longs);
    put(b, at, s.wrapping_neg());
}
