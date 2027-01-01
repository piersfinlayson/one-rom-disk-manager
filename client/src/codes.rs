//! MESSAGE_TYPE, status, notification, generator, drive type and ADDRESSING
//! values from PROTOCOL.md, used by the client and by amiga-sim.

pub const HELLO: u8 = 0x01;
pub const NOP: u8 = 0x02;
pub const IDENTIFY: u8 = 0x03;
pub const READ: u8 = 0x04;
pub const WRITE: u8 = 0x05;
pub const FLUSH: u8 = 0x06;
pub const WRITE_TEST_PATTERN: u8 = 0x07;
pub const VERIFY_TEST_PATTERN: u8 = 0x08;
pub const BYE: u8 = 0x09;
pub const GET_CAPABILITIES: u8 = 0x0A;
pub const LIST_DRIVES: u8 = 0x0B;
pub const SUSPEND: u8 = 0x0C;
pub const RESUME: u8 = 0x0D;
pub const REBOOT: u8 = 0x0E;
pub const DRIVE_COMMAND: u8 = 0x0F;
pub const FORMAT_TRACK: u8 = 0x10;
pub const COPY_TRACK: u8 = 0x11;
pub const MODULE_WRITE: u8 = 0x12;
pub const MODULE_START: u8 = 0x13;
pub const MODULE_LIST: u8 = 0x14;
pub const MODULE_INFO: u8 = 0x15;
pub const WRITE_SET: u8 = 0x16;
pub const READ_SET: u8 = 0x17;

/// Bit 7 of MESSAGE_TYPE, set in a response.
pub const RESPONSE: u8 = 0x80;
pub const NOTIFICATION: u8 = 0xFF;

pub const OK: u8 = 0x00;
pub const BAD_FRAME: u8 = 0x01;
pub const UNKNOWN_COMMAND: u8 = 0x02;
pub const BAD_REQUEST: u8 = 0x03;
pub const NO_SESSION: u8 = 0x04;
pub const BAD_VERSION: u8 = 0x05;
pub const UNSUPPORTED: u8 = 0x06;
pub const SUSPENDED: u8 = 0x07;
pub const NOT_SUSPENDED: u8 = 0x08;
pub const BAD_MODULE: u8 = 0x09;
pub const NO_DRIVE: u8 = 0x10;
pub const OUT_OF_RANGE: u8 = 0x11;
pub const NO_MEDIA: u8 = 0x12;
pub const MEDIA_CHANGED: u8 = 0x13;
pub const WRITE_PROTECTED: u8 = 0x14;
pub const DRIVE_ERROR: u8 = 0x20;
pub const DRIVE_TIMEOUT: u8 = 0x21;
pub const TRACK_ERROR: u8 = 0x22;
pub const DRIVE_ABSENT: u8 = 0x23;
pub const NO_DATA: u8 = 0x24;
pub const OTHER_FORMAT: u8 = 0x25;

/// NOTIFICATION values.
pub const NOTIFY_MEDIA_CHANGED: u8 = 0x01;
pub const NOTIFY_PROGRESS: u8 = 0x02;

/// SLOW_REASON in IDENTIFY.
pub const NOT_ENOUGH_RAM: u8 = 0x01;

/// GENERATOR in WRITE_TEST_PATTERN and VERIFY_TEST_PATTERN.
pub const RANDOM: u8 = 0x01;
pub const RANDOM_SECTOR: u8 = 0x02;

/// TRIES in READ.
pub const ONE_TRY: u8 = 0x01;

/// TYPE in IDENTIFY and LIST_DRIVES.
pub const ATA_DISK: u8 = 0x01;
pub const FLOPPY_DRIVE: u8 = 0x02;
pub const COMMODORE_DRIVE: u8 = 0x03;
pub const BLOCK_DRIVE: u8 = 0x04;

/// ADDRESSING in LIST_DRIVES.
pub const BY_LBA: u8 = 0x01;
pub const BY_TRACK: u8 = 0x02;

/// Bits of FLAGS and DETECTS in IDENTIFY.
pub const REMOVABLE: u8 = 0x01;
pub const PRESENT: u8 = 0x02;
pub const PROTECTED: u8 = 0x04;
pub const CHANGES: u8 = 0x08;

/// DENSITY in IDENTIFY.
pub const DENSITY_DD: u8 = 0x01;
pub const DENSITY_HD: u8 = 0x02;

/// BYE's REASON.
pub const FINISHED: u8 = 0x01;
pub const ABORTED: u8 = 0x02;
pub const ERROR: u8 = 0x03;

/// SUSPEND's CMD_RESP.
pub const STAY_IN_CMD_RESP: u8 = 0x00;
pub const LEAVE_CMD_RESP: u8 = 0x01;
pub const LEAVE_CMD_RESP_RESTORE: u8 = 0x02;

/// The bit for `n` in a bitmap: bit n mod 8 of byte n div 8.
pub fn bit(bitmap: &[u8], n: usize) -> bool {
    bitmap.get(n / 8).is_some_and(|b| b & (1 << (n % 8)) != 0)
}

pub fn set_bit(bitmap: &mut [u8], n: usize) {
    bitmap[n / 8] |= 1 << (n % 8);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bitmap_bit_order() {
        let mut m = [0u8; 4];
        for n in [0, 7, 8, 13, 31] {
            set_bit(&mut m, n);
        }
        assert_eq!(m, [0x81, 0x21, 0x00, 0x80]);
        let set: Vec<usize> = (0..40).filter(|&n| bit(&m, n)).collect();
        assert_eq!(set, [0, 7, 8, 13, 31]);
    }
}
