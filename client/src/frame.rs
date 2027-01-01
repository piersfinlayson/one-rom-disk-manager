//! Frame layout and checks of PROTOCOL.md.

use crc::{CRC_16_IBM_3740, CRC_32_ISO_HDLC, Crc};

pub const SOF: u8 = 0xA5;
pub const HEADER_LEN: usize = 16;
pub const PCRC_LEN: usize = 4;
pub const MAX_LEN: usize = 65532;

/// Bytes of the header HCRC covers.
const HCRC_OVER: usize = 14;

const HCRC: Crc<u16> = Crc::<u16>::new(&CRC_16_IBM_3740);
const PCRC: Crc<u32> = Crc::<u32>::new(&CRC_32_ISO_HDLC);

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Header {
    pub message_type: u8,
    pub seq: u16,
    pub status: u8,
    pub len: usize,
}

impl Header {
    /// Parses a header that has the SOF, a correct HCRC and a LEN that is a
    /// multiple of 4.
    pub fn parse(b: &[u8]) -> Option<Header> {
        let b: &[u8; HEADER_LEN] = b.get(..HEADER_LEN)?.try_into().ok()?;
        let len = u16::from_be_bytes([b[6], b[7]]) as usize;
        let hcrc = u16::from_be_bytes([b[14], b[15]]);
        if b[0] != SOF || HCRC.checksum(&b[..HCRC_OVER]) != hcrc || !len.is_multiple_of(4) {
            return None;
        }
        Some(Header {
            message_type: b[1],
            seq: u16::from_be_bytes([b[2], b[3]]),
            status: b[4],
            len,
        })
    }

    pub fn frame_len(&self) -> usize {
        HEADER_LEN + self.len + if self.len == 0 { 0 } else { PCRC_LEN }
    }
}

/// Checks the PCRC of an entire frame whose header has been parsed.
pub fn payload_ok(h: &Header, frame: &[u8]) -> bool {
    if h.len == 0 {
        return true;
    }
    let payload = &frame[HEADER_LEN..HEADER_LEN + h.len];
    let pcrc = &frame[HEADER_LEN + h.len..h.frame_len()];
    PCRC.checksum(payload).to_be_bytes() == pcrc
}

/// Builds a frame. `payload` must be a multiple of 4 bytes and at most
/// MAX_LEN.
pub fn encode(message_type: u8, seq: u16, status: u8, payload: &[u8]) -> Vec<u8> {
    assert!(payload.len().is_multiple_of(4) && payload.len() <= MAX_LEN);
    let mut f = Vec::with_capacity(HEADER_LEN + payload.len() + PCRC_LEN);
    f.extend_from_slice(&[SOF, message_type]);
    f.extend_from_slice(&seq.to_be_bytes());
    f.extend_from_slice(&[status, 0]);
    f.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    f.extend_from_slice(&[0; HCRC_OVER - 8]);
    f.extend_from_slice(&HCRC.checksum(&f).to_be_bytes());
    if !payload.is_empty() {
        f.extend_from_slice(payload);
        f.extend_from_slice(&PCRC.checksum(payload).to_be_bytes());
    }
    f
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn check_values() {
        assert_eq!(HCRC.checksum(b"123456789"), 0x29B1);
        assert_eq!(PCRC.checksum(b"123456789"), 0xCBF43926);
    }

    fn hex(s: &str) -> Vec<u8> {
        s.split_whitespace()
            .map(|b| u8::from_str_radix(b, 16).unwrap())
            .collect()
    }

    /// The frames of the example in PROTOCOL.md.
    #[test]
    fn protocol_example() {
        let frames = [
            (
                encode(0x01, 0x3C3C, 0, &[1, 0, 0, 0]),
                "A5 01 3C 3C 00 00 00 04 00 00 00 00 00 00 22 B8  01 00 00 00  99 F8 B8 79",
            ),
            (
                encode(0x81, 0x3C3C, 0, b"\x01\0\0\0Amiga           "),
                "A5 81 3C 3C 00 00 00 14 00 00 00 00 00 00 A0 63  01 00 00 00 \
                 41 6D 69 67 61 20 20 20 20 20 20 20 20 20 20 20  3B 6B EE AF",
            ),
            (
                encode(0x02, 0x3C3D, 0, &[]),
                "A5 02 3C 3D 00 00 00 00 00 00 00 00 00 00 F4 92",
            ),
            (
                encode(0x82, 0x3C3D, 0, &[]),
                "A5 82 3C 3D 00 00 00 00 00 00 00 00 00 00 41 32",
            ),
            (
                encode(0x82, 0x3C3D, 0x04, &[]),
                "A5 82 3C 3D 04 00 00 00 00 00 00 00 00 00 EC 07",
            ),
        ];
        for (got, want) in frames {
            let want = hex(want);
            assert_eq!(got, want);
            let h = Header::parse(&want).unwrap();
            assert_eq!(h.message_type, want[1]);
            assert_eq!(h.seq, u16::from_be_bytes([want[2], want[3]]));
            assert_eq!(h.status, want[4]);
            assert_eq!(h.frame_len(), want.len());
            assert!(payload_ok(&h, &want));
        }
    }

    #[test]
    fn parse_checks_header() {
        let f = encode(0x84, 0x1234, 0, &[0; 8]);
        let h = Header::parse(&f).unwrap();
        assert_eq!(
            h,
            Header {
                message_type: 0x84,
                seq: 0x1234,
                status: 0,
                len: 8
            }
        );
        assert_eq!(h.frame_len(), 28);
        assert!(payload_ok(&h, &f));
        for i in 0..HEADER_LEN {
            let mut bad = f.clone();
            bad[i] ^= 0x10;
            assert!(Header::parse(&bad).is_none(), "byte {i}");
        }
        let mut bad = f.clone();
        bad[HEADER_LEN + 3] ^= 1;
        assert!(!payload_ok(&h, &bad));
    }

    /// Reserved bytes are covered by HCRC but their value isn't checked.
    #[test]
    fn reserved_bytes_are_ignored() {
        let mut f = encode(0x81, 7, 0, &[]);
        f[5] = 0x80;
        f[8..14].copy_from_slice(&[1, 2, 3, 4, 5, 6]);
        let hcrc = HCRC.checksum(&f[..HCRC_OVER]).to_be_bytes();
        f[14..16].copy_from_slice(&hcrc);
        assert_eq!(Header::parse(&f).unwrap().message_type, 0x81);
    }
}
