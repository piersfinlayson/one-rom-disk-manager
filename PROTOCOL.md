# One ROM Disk Manager Protocol

Version 1.0

The protocol between the two One ROM Disk Manager components:

- The Disk Manager ROM, "the ROM" here, runs on the retro machine and accesses
  its drives.
- The client, `or-dm`, runs on a PC. It sends requests to the ROM. The ROM
  executes each request and sends a response.

One ROM serves the ROM's image to the machine and is connected to the PC over
USB. The ROM is the host of the
[ROM Bus Control Protocol](https://github.com/piersfinlayson/rom-bus-control-protocol/blob/main/spec/rbcp.md)
(RBCP).

## Transport

### Pipes

The ROM sends frames with PIPE_WRITE on the lowest-numbered pipe that supports
the OUT direction. It receives frames with PIPE_READ on the lowest-numbered
pipe that supports the IN direction. See
[RBCP Group 0x04](https://github.com/piersfinlayson/rom-bus-control-protocol/blob/main/spec/rbcp.md#group-0x04--pipes).

On One ROM with the host-control plugin these are:

| Pipe | Direction | One ROM log channel |
| --- | --- | --- |
| 0 | ROM to client | 0 |
| 1 | Client to ROM | 1 |

One ROM's USB plugin connects both channels to One ROM's first USB serial port.
The client reads frames from that port and writes frames to it. One ROM ignores
the baud rate and the other line settings. One ROM doesn't send to the port
until the client asserts DTR.

### Behaviour of the transport

- One ROM writes its own log into channel 0. The client receives One ROM's
  banner when it opens the port, and error messages at any time. These bytes
  can appear between frames and rarely inside one.
- A PIPE_WRITE fails while channel 0 is full. Channel 0 isn't drained while the
  port is closed. The next client to open the port receives the bytes the ROM
  sent meanwhile.
- When channel 1 is full One ROM stops reading bytes from USB until the ROM
  reads from the channel. The client can write a frame of any length in one
  write.
- Bytes One ROM had passed to USB for an earlier connection are lost when a
  client opens the port.
- A debug probe reading One ROM's log removes bytes from channel 0.

## Frames

### Layout

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | SOF | Start of frame, 0xA5 |
| 1 | 1 | MESSAGE_TYPE | See [Message types](#message-types). |
| 2 | 2 | SEQ | Sequence number. See [Sequence numbers](#sequence-numbers). |
| 4 | 1 | STATUS | The result in a response. 0 in a request and in a notification. See [Status codes](#status-codes). |
| 5 | 1 | FLAGS | All bits reserved |
| 6 | 2 | LEN | Payload length in bytes. A multiple of 4, at most 65532. |
| 8 | 6 | Reserved | |
| 14 | 2 | HCRC | CRC-16 of bytes 0 to 13 |
| 16 | LEN | PAYLOAD | |
| 16 + LEN | 4 | PCRC | CRC-32 of PAYLOAD. Absent when LEN is 0. |

- Every integer is unsigned and big-endian, the CRCs included.
- Every integer in a payload is at an offset that is a multiple of its size.
- A sender sets reserved fields and reserved bits to 0. A receiver ignores
  them.
- Strings are ASCII, padded with spaces and not terminated.
- Bit n of a bitmap is bit n mod 8 of byte n div 8. Bit 0 is the least
  significant bit of a byte.

### Message types

| MESSAGE_TYPE | Message |
| --- | --- |
| 0x00 | Not used |
| 0x01–0x7E | A request. See [Commands](#commands). |
| 0x7F–0x80 | Not used |
| 0x81–0xFE | A response: the request's MESSAGE_TYPE with bit 7 set |
| 0xFF | A notification. See [Notifications](#notifications). |

The ROM ignores a frame whose MESSAGE_TYPE isn't a request.

### Checks

| Parameter | HCRC | PCRC |
| --- | --- | --- |
| Name | CRC-16/IBM-3740 | CRC-32/ISO-HDLC |
| Width | 16 | 32 |
| Polynomial | 0x1021 | 0x04C11DB7 |
| Initial value | 0xFFFF | 0xFFFFFFFF |
| Input reflected | No | Yes |
| Output reflected | No | Yes |
| Final XOR | 0x0000 | 0xFFFFFFFF |
| Check value | 0x29B1 | 0xCBF43926 |

The names are those of the
[CRC catalogue](https://reveng.sourceforge.io/crc-catalogue/all.htm). The check
value is the CRC of the ASCII string `123456789`. CRC-16/IBM-3740 is also known
as CRC-16/CCITT-FALSE. CRC-32/ISO-HDLC is zlib's CRC-32.

### Receiving

A receiver finds frames in the byte stream as follows:

1. Discard bytes up to the next SOF.
2. Read the 16-byte header. Reject the frame if HCRC is wrong or LEN isn't a
   multiple of 4.
3. Read LEN bytes of payload and, when LEN isn't 0, the 4 bytes of PCRC. Reject
   the frame if PCRC is wrong.

When a frame is rejected for its header, or before its header is complete, only
its SOF is discarded. The search starts again at the byte after it.

When a frame with a correct header is rejected, every byte read for it is
discarded. The search starts again at the next byte to arrive.

The ROM also rejects a partially received frame when no byte arrives for
T_IDLE.

The client rejects a frame that isn't complete within T_PAYLOAD of the end of
its header.

When the ROM rejects a request whose header is correct it sends a response:

- PCRC wrong: STATUS BAD_FRAME.
- LEN larger than the ROM can receive: STATUS BAD_REQUEST, or an earlier status
  in the order in [Status codes](#status-codes). The ROM discards the next
  LEN + 4 bytes without searching them, or fewer if no byte arrives for T_IDLE.

It doesn't respond to a frame it rejects for T_IDLE. Every ROM can receive a
LEN of 16 + MAX_DATA. MAX_DATA is in
[GET_CAPABILITIES](#get_capabilities-0x0a).

## Requests and responses

- The client sends a request and waits for its response before it sends the
  next request.
- The ROM sends at most one response for each request it receives.
- A response has the request's MESSAGE_TYPE with bit 7 set and the request's
  SEQ.
- The ROM sends a response once the command is complete.

### Sequence numbers

- The client increments SEQ for each new request, wrapping from 0xFFFF to
  0x0000.
- The first request the client sends after opening the serial port has a random
  SEQ.
- A retransmission repeats the request byte for byte, SEQ included.
- The client accepts the first response whose MESSAGE_TYPE and SEQ match the
  outstanding request. It handles a notification as
  [Notifications](#notifications) defines and ignores every other frame.

### Retransmission

The client retransmits the outstanding request when:

- the request isn't sent within T_SEND
- the header of the response doesn't arrive within the response timeout
- the rest of the response doesn't arrive within T_PAYLOAD of its header
- the response fails its PCRC
- the response has STATUS BAD_FRAME.

After MAX_RETRANSMITS retransmissions of one request without a valid response,
the session ends.

The ROM keeps the SEQ of the last request it responded to, and that response. A
response with STATUS BAD_FRAME isn't kept. If the subsequent request has the
same SEQ, it is a retransmission. The ROM sends the kept response again and
doesn't execute the request.

- HELLO is always executed, because a new client starts from a random SEQ.
- The kept SEQ is cleared when the ROM starts and when a session opens or
  closes, except when SUSPEND closes it.

### Timing

| Name | Value | Rule |
| --- | --- | --- |
| T_SEND | 1 s + 200 µs × (LEN + 20) | Client: longest time to send a request, from the start of the write |
| T_RESP | 10 s | Client: longest wait from the end of a request to the end of its response's header, for every request not listed for T_RESP_SHORT. Starts again at each PROGRESS for the request. |
| T_RESP_SHORT | 1 s | Client: the same for HELLO, NOP, GET_CAPABILITIES, BYE, SUSPEND, RESUME and REBOOT |
| T_PAYLOAD | 1 s + 200 µs × (LEN + 4) | Client: longest wait from the end of a frame's header to the end of the frame |
| T_KEEPALIVE | 1 s | Client: longest time with no request outstanding while a session is open |
| MAX_RETRANSMITS | 2 | Client: retransmissions of one request before the session ends |
| T_IDLE | 1 s | ROM: a partially received frame is rejected when no byte arrives for this long |
| T_STALL | 1 s | ROM: a frame is abandoned when PIPE_WRITE has failed for this long |
| T_SESSION | 30 s | ROM: the session is closed this long after the last byte received or the last response, whichever is later |

A request is sent once the serial port's output queue is empty, not when the
write to the port returns.

## Notifications

During a session the ROM can send a notification between any two frames. A
notification has MESSAGE_TYPE 0xFF, STATUS 0 and the SEQ of the last request
the ROM received. Nothing is sent in reply, and it isn't retransmitted.

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | NOTIFICATION | The notification type |
| 1 | 3 | Reserved | |
| 4 | | | As NOTIFICATION defines |

A client ignores a notification of a type it doesn't implement.

| Type | Name |
| --- | --- |
| 0x00 | Not used |
| 0x01 | MEDIA_CHANGED |
| 0x02 | PROGRESS |

### MEDIA_CHANGED (0x01)

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 4 | 1 | DRIVE | Drive handle |
| 5 | 3 | Reserved | |

Sent when the ROM detects during a session that media has been removed from the
drive or inserted. The drive's media changed flag is set as well. See
[Drives](#drives).

### PROGRESS (0x02)

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 4 | 4 | DONE | Sectors completed |
| 8 | 4 | TOTAL | Sectors in the command. 0 for a command that isn't counted in sectors. |

Sent for the outstanding request while its command runs. For a command whose
timeout is T_RESP, the ROM sends PROGRESS or the response within T_RESP of the
request and of each PROGRESS. This includes the time it waits for a drive, when
DONE doesn't change.

The ROM limits how long it waits for a drive. A command to a drive that stops
responding fails with DRIVE_TIMEOUT. For DRIVE_COMMAND the limit is the
request's TIMEOUT.

## Sessions

- The ROM starts with no session open. While none is open, every request the
  ROM supports, other than HELLO and BYE, fails with NO_SESSION. In suspend
  mode see [Requests in suspend mode](#requests-in-suspend-mode).
- A HELLO that succeeds opens a session and closes any open one. It clears the
  media changed flag of every drive.
- The client sends HELLO to open a session, and retransmits it every
  T_RESP_SHORT until a response arrives. It then sends GET_CAPABILITIES and
  LIST_DRIVES.
- BYE closes the session. With no session open it still succeeds.
- SUSPEND closes the session. See [Suspend mode](#suspend-mode).
- The ROM closes the session after T_SESSION. See [Timing](#timing).
- The session ends at the client when a response has STATUS NO_SESSION, when a
  request has used its retransmissions, or when the client sends HELLO or BYE.
- The client discards every cached sector when a session ends.
- While a session is open the client goes no longer than T_KEEPALIVE with no
  request outstanding. It sends NOP when it has nothing else to send.

### Version check

The HELLO request contains the client's protocol version and the response
contains the ROM's.

- The ROM sends OK when the major versions are equal and BAD_VERSION when they
  differ. A BAD_VERSION response doesn't open a session or close an open one.
- In every version of the protocol the HELLO request and response use the frame
  format defined here, with MAJOR at payload offset 0 and MINOR at offset 1.
  Every other message can change in a new major version.
- MINOR is the minor version of this document. It is incremented when a
  revision adds to the protocol under
  [Extending the protocol](#extending-the-protocol). A ROM and a client with
  different minor versions work together.

## Suspend mode

In suspend mode the ROM runs only from the machine's RAM and doesn't access the
drives, so the image One ROM serves can be replaced. It leaves suspend mode
when it receives the resume or the reboot instruction.

SUSPEND closes the session. The ROM sends the response, then stays in or leaves
[command-response mode](https://github.com/piersfinlayson/rom-bus-control-protocol/blob/main/spec/rbcp.md#command-response-mode)
as CMD_RESP sets, and enters suspend mode.

### Instructions

The client sends an instruction in one of two ways:

- As a RESUME or REBOOT request over the pipes. The ROM reads the pipes in
  suspend mode only while One ROM is still in command-response mode. That
  requires the ROM to have stayed in it, and One ROM not to have rebooted since
  SUSPEND.
- By writing a value to the instruction location in the image One ROM serves,
  with One ROM's own USB commands, for example `onerom poke`, and not over the
  pipes. The ROM polls the location, so this works whether or not One ROM has
  rebooted since SUSPEND.

When a SUSPEND with CMD_RESP 0x01 or 0x02 gets no response, the client sends
HELLO, retransmitted as any request is. An OK response means the SUSPEND wasn't
executed, and the HELLO has opened a session. With no response after
MAX_RETRANSMITS retransmissions, the client treats the ROM as being in suspend
mode.

SUSPEND contains the instruction location as a byte offset into the image. In
an image for a 16-bit ROM chip, byte offsets count through each word low byte
first, then high byte. The image served when the instruction is written must be
of the same ROM type as the one the ROM was started from. The ROM resumes when
the bytes at the location equal RESUME_VALUE and reboots the machine when they
equal REBOOT_VALUE. A resume that fails isn't tried again until the location
has contained other bytes.

Before it resumes or reboots the machine, the ROM sends the response to RESUME
or REBOOT, then writes RESTORE to the instruction location in RAM_SLOT with
RBCP's SLOT_POKE.

### Resume

When the ROM receives the resume instruction, it resumes in one of two ways,
depending on the ROM:

- It continues from where it was. Whether it re-enters command-response mode
  depends on how the instruction arrived. As RESUME, it doesn't. From the
  instruction location it does, and it sends the RBCP reset sequence first. If
  that fails, for example because One ROM doesn't have the host-control plugin,
  the ROM stays in suspend mode.
- It starts again from the beginning, as it does when the machine is switched
  on. However the instruction arrived, it sends the RBCP reset sequence and
  enters command-response mode.

A ROM can require One ROM to serve the image the ROM was started from. With any
other image it stays in suspend mode, and RESUME fails with SUSPENDED. Rebooting
doesn't require it.

After a resume the client opens a new session. See [Sessions](#sessions).

### Reboot

When the ROM receives the reboot instruction, it sends the RBCP reset sequence,
writes RESTORE, and reboots the machine into the served image.

### Requests in suspend mode

While it reads the pipes in suspend mode, the ROM executes RESUME and REBOOT.
HELLO fails with SUSPENDED. BYE succeeds and every other request the ROM
supports fails with NO_SESSION, as when no session is open.

## Extending the protocol

These rules allow additions within a major version.

- A field is added at the end of a request, response, notification or
  LIST_DRIVES entry. Its definition states the value a receiver uses when the
  payload ends before it.
- A receiver accepts a payload at least as long as the fields it implements and
  ignores the bytes after them.
- The length of a variable-length field is set by an earlier field, so fields
  can follow it. The length of a bitmap in a response is set by the request's
  COUNT.
- New commands, notification types, test pattern generators, machines, drive
  types, ADDRESSING values, densities and status codes are added as new values.
  GET_CAPABILITIES and LIST_DRIVES list the commands, notification types and
  test pattern generators a ROM supports.
- A client reads and writes a drive with a TYPE it doesn't implement as its
  ADDRESSING defines. It doesn't use a drive with an ADDRESSING it doesn't
  implement.
- A reserved field is assigned a meaning in which 0 keeps the meaning it had
  before.

A change these rules don't allow requires a new major version.

## Drives

A drive handle identifies a drive, or a unit of drives that share a controller
and a DOS, for example an 8050. The drives in a unit are numbered within it.
The value of a handle isn't defined.

The ROM detects its drives when it starts. Where drives are on a bus and can be
switched on later, for example a C64's serial bus, it detects them again when
LIST_DRIVES starts from handle 0. A drive that is no longer detected isn't
listed. A handle stays the same until the ROM restarts. On a bus each address
has its own handle.

A drive with removable media is listed whether or not media is in it.

### Sector addresses

A drive's ADDRESSING, in LIST_DRIVES, is the form of address it uses. The ROM
uses an address unconverted. An ADDRESS field is 8 bytes.

| ADDRESSING | Name |
| --- | --- |
| 0x00 | Not used |
| 0x01 | LBA |
| 0x02 | TRACK |

LBA:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 8 | LBA | The drive's own LBA, from 0 |

TRACK:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 2 | TRACK | The track, or the cylinder of a drive whose sides are selected by SIDE |
| 2 | 1 | SIDE | The side. 0 for a drive whose addresses don't include one. |
| 3 | 1 | DRIVE_NUMBER | The drive's number within its unit. 0 for a unit with one drive. |
| 4 | 2 | SECTOR | The sector's number on the track |
| 6 | 2 | Reserved | |

Each number starts where the drive's own numbering starts:

| Drive | TRACK | SIDE | SECTOR |
| --- | --- | --- | --- |
| Amiga floppy drive | Cylinder, from 0 | 0 or 1 | From 0 |
| Drive with its own DOS | The DOS's track number, from 1. A 1571's second side starts at 36. | 0 | From 0 |

### Sector ranges

READ, WRITE, WRITE_TEST_PATTERN, VERIFY_TEST_PATTERN, FORMAT_TRACK,
COPY_TRACK, WRITE_SET and READ_SET start with a sector range:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | DRIVE | Drive handle |
| 1 | 1 | | As the command defines |
| 2 | 2 | SECTOR_SIZE | Bytes per sector. A multiple of 4. |
| 4 | 4 | COUNT | Sectors |
| 8 | 8 | ADDRESS | First sector. See [Sector addresses](#sector-addresses). |

- With LBA addressing the range is COUNT sectors from LBA onwards.
- With TRACK addressing the range is COUNT consecutive sector numbers from
  SECTOR, all on one track. The ROM can access them in any order.
- Sector data are in order of sector number, and each sector's bytes are in the
  order a PC reads them from an image of the disk.
- Sector size and sectors per track can differ between the tracks of a disk.
  The client sets SECTOR_SIZE and COUNT from the disk's layout, which it works
  out from the machine, the drive and the disk.

A range fails with:

- BAD_REQUEST when COUNT is 0 or above the most the command allows, or the
  drive doesn't support SECTOR_SIZE.
- OUT_OF_RANGE when:
  - LBA + COUNT is above CAPACITY
  - the ROM controls the drive directly, and the disk doesn't have a sector in
    the range
  - a number is one the drive can't be sent, for example SIDE 1 where addresses
    don't include a side

A drive with its own DOS checks the address itself. An address it rejects fails
with DRIVE_ERROR. VERIFY_TEST_PATTERN of a track the disk doesn't have
succeeds, with every sector UNREADABLE, when the drive compares the pattern
itself.

### Media changes

DETECTS, in IDENTIFY, is what the drive's hardware reports about its media.
Only a drive that detects changes has a media changed flag, set when media is
removed or inserted. IDENTIFY, READ, WRITE, FLUSH, WRITE_TEST_PATTERN,
VERIFY_TEST_PATTERN, FORMAT_TRACK, COPY_TRACK, WRITE_SET and READ_SET to a
drive with the flag set
fail with MEDIA_CHANGED and clear it. A request that fails with another status
leaves the flag set.

For a drive that doesn't detect changes the ROM never sends MEDIA_CHANGED. For
one that doesn't detect whether media is present it never sends NO_MEDIA.

## Commands

| MESSAGE_TYPE | Name | Request payload | Response payload |
| --- | --- | --- | --- |
| 0x01 | HELLO | 4 | 20 |
| 0x02 | NOP | 0 | 0 |
| 0x03 | IDENTIFY | 4 | 88 |
| 0x04 | READ | 16 | COUNT × SECTOR_SIZE |
| 0x05 | WRITE | 16 + COUNT × SECTOR_SIZE | 0 |
| 0x06 | FLUSH | 4 | 0 |
| 0x07 | WRITE_TEST_PATTERN | 20 + PARAMS_LEN | 4 + B |
| 0x08 | VERIFY_TEST_PATTERN | 20 + PARAMS_LEN | 4 + 2 × B + RESULT_LEN |
| 0x09 | BYE | 44 | 0 |
| 0x0A | GET_CAPABILITIES | 0 | 56 |
| 0x0B | LIST_DRIVES | 4 | The drive entries |
| 0x0C | SUSPEND | 20 + 2 × P + R | 0 |
| 0x0D | RESUME | 0 | 0 |
| 0x0E | REBOOT | 0 | 0 |
| 0x0F | DRIVE_COMMAND | 8 + C | 4 + Y |
| 0x10 | FORMAT_TRACK | 20 | 4 |
| 0x11 | COPY_TRACK | 24 | 4 + 2 × B |
| 0x12 | MODULE_WRITE | 8 + W | 0 |
| 0x13 | MODULE_START | 56 | 0 |
| 0x14 | MODULE_LIST | 4 | 12 + the module entries |
| 0x15 | MODULE_INFO | 0 | 12 + the records |
| 0x16 | WRITE_SET | 16 + N × SECTOR_SIZE + B | 0 |
| 0x17 | READ_SET | 16 + B | N × SECTOR_SIZE |

- Every ROM supports HELLO, NOP, BYE, GET_CAPABILITIES and LIST_DRIVES. A ROM
  that supports SUSPEND also supports RESUME and REBOOT.
- A request whose MESSAGE_TYPE the ROM doesn't support fails with
  UNKNOWN_COMMAND.
- A request to a drive that doesn't support the command fails with UNSUPPORTED.
- A request shorter than the size in this table fails with BAD_REQUEST.
- The response payload sizes are those of an OK response. See
  [Status codes](#status-codes) for the payload of any other response.
- B is the length of a bitmap with a bit for each sector in the request's
  range: COUNT bits, rounded up to a multiple of 4 bytes. Bit n is sector LBA +
  n or SECTOR + n.
- N, W, P, R, C and Y are defined with their commands.
- RETRIES in a response is the number of times the ROM repeated a read or write
  of a track, or a compare of a sector. 65535 means that many or more. It
  doesn't include the repeats a drive makes itself. 0 for a drive with LBA
  addressing.

### HELLO (0x01)

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | MAJOR | The client's major version, 1 |
| 1 | 1 | MINOR | The client's minor version, 0 |
| 2 | 2 | Reserved | |

Response, with STATUS OK, BAD_VERSION or SUSPENDED:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | MAJOR | The ROM's major version |
| 1 | 1 | MINOR | The ROM's minor version |
| 2 | 2 | Reserved | |
| 4 | 16 | MACHINE | The machine the ROM is for: "Amiga", "C64" or "VIC-20" |

### NOP (0x02)

NOP succeeds whenever a session is open.

### IDENTIFY (0x03)

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | DRIVE | Drive handle |
| 1 | 3 | Reserved | |

Response:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | TYPE | Drive type, as in [LIST_DRIVES](#list_drives-0x0b) |
| 1 | 1 | FLAGS | Bit 0: the media can be removed. Bit 1: media is present. Bit 2: the media is write-protected. Bits 3–7 reserved. |
| 2 | 2 | SECTOR_SIZE | Bytes per sector. The disk's where the hardware detects it, otherwise the size the drive normally uses. |
| 4 | 1 | DETECTS | Bit 0 reserved. Bit 1: FLAGS bit 1 is detected. Bit 2: FLAGS bit 2 is detected. Bit 3: a media change is detected. Bits 4–7 reserved. Bits 1 and 2 of FLAGS are 0 when they aren't detected. |
| 5 | 1 | DENSITY | The density of the disk in the drive. 0x00 not detected or no disk, 0x01 DD, 0x02 HD. |
| 6 | 1 | SLOW_REASON | Why the ROM's access to the drive is slow. 0x00 the drive isn't slow, or it isn't reported. 0x01 the machine doesn't have enough RAM. |
| 7 | 1 | DRIVES | Number of drives in the unit, or 0 if it has only one |
| 8 | 8 | CAPACITY | Sectors on the media. 0 for a drive with TRACK addressing. |
| 16 | 2 | CYLINDERS | |
| 18 | 1 | HEADS | |
| 19 | 1 | SECTORS_PER_TRACK | |
| 20 | 40 | MODEL | |
| 60 | 20 | SERIAL | |
| 80 | 8 | FIRMWARE | |

IDENTIFY succeeds whether or not media is in the drive. IDENTIFY resets a drive
with its own DOS.

For an ATA disk CAPACITY, the geometry fields, MODEL, SERIAL and FIRMWARE are
those of the drive's IDENTIFY DEVICE data. FLAGS and DETECTS are both 0x02,
media present and detected.

For any other drive the geometry fields are 0 and SERIAL and FIRMWARE contain
spaces, apart from CYLINDERS for a drive with its own DOS. That is the number of
cylinders on a side that the ROM can access without the DOS, or 0 when it uses
the DOS. MODEL contains:

- For a floppy drive, a description of the drive.
- For a drive with its own DOS, the message it returns after a reset, cut to 40
  characters. For example "73,CBM DOS V2.6 1541,00,00".

### READ (0x04)

The request is a [sector range](#sector-ranges) with offset 1 reserved. COUNT ×
SECTOR_SIZE is at most MAX_DATA.

The response payload is the COUNT sectors of the range.

### WRITE (0x05)

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 16 | | A [sector range](#sector-ranges) with offset 1 reserved. COUNT × SECTOR_SIZE is at most MAX_DATA. |
| 16 | COUNT × SECTOR_SIZE | DATA | The sectors |

The ROM sends the response once the drive reports every sector written. An ATA
disk with its write cache enabled, or a 1581, can report a sector written
before it is on the media. FLUSH writes an ATA disk's cache to the media. A
1581 writes its last sectors within a second.

Except on a 1581, the ROM sends the response to a WRITE to a floppy disk after
it or the drive has read each sector back and compared it.

### FLUSH (0x06)

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | DRIVE | Drive handle |
| 1 | 3 | Reserved | |

The ROM sends the response once the drive's write cache has been written to the
media. A FLUSH to a drive without a write cache or a flush command only checks
the media. It fails with NO_MEDIA or MEDIA_CHANGED as a READ does.

### Test patterns

WRITE_TEST_PATTERN writes test data the ROM generates to a range of sectors, so
the data isn't sent over the pipes. VERIFY_TEST_PATTERN reads the sectors back
and compares them with the same data. GENERATOR selects how the data is
generated. Both commands have this request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 16 | | A [sector range](#sector-ranges). COUNT is at most MAX_COUNT. |
| 1 | 1 | GENERATOR | Test pattern generator, in the range's offset 1 |
| 16 | 2 | PARAMS_LEN | Length of PARAMS, a multiple of 4 |
| 18 | 2 | Reserved | |
| 20 | PARAMS_LEN | PARAMS | As GENERATOR defines |

LEN under 20 + PARAMS_LEN, or a PARAMS_LEN that isn't a multiple of 4, is
BAD_REQUEST for LEN in the order in [Status codes](#status-codes). PARAMS
shorter than GENERATOR defines, or with a value it doesn't allow, is
BAD_REQUEST for a field. A GENERATOR the drive doesn't support is UNSUPPORTED.

A drive's error that isn't for a single sector, for example write-protected
media, fails the command with DRIVE_ERROR. An ATA disk's error is for a single
sector unless DF is set, ERR is clear, or ABRT is the only bit set in the Error
register. The error of a drive with its own DOS is for a single sector when its
number is 20 to 28, except 26.

The generated data starts at the first sector of the request. A
VERIFY_TEST_PATTERN that is to match a WRITE_TEST_PATTERN has the same
GENERATOR, PARAMS, SECTOR_SIZE and ADDRESS.

| Generator | Name | PARAMS |
| --- | --- | --- |
| 0x00 | Not used | |
| 0x01 | RANDOM | 8 bytes |
| 0x02 | RANDOM_SECTOR | 8 bytes |

#### RANDOM (0x01)

| Offset in PARAMS | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 4 | SEED | Not 0 |
| 4 | 4 | MASK | Exclusive-ored into every long |

```
x = SEED
for each long of the sectors:
    x ^= x << 13
    x ^= x >> 17
    x ^= x << 5
    long = x ^ MASK
```

x and a long are 32-bit unsigned values. The longs fill the sectors in the
order of the range, each big-endian.

#### RANDOM_SECTOR (0x02)

PARAMS and the data are those of RANDOM, except that x is set to SEED at the
start of every sector.

### WRITE_TEST_PATTERN (0x07)

Request as in [Test patterns](#test-patterns).

Response:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 2 | Reserved | |
| 2 | 2 | RETRIES | |
| 4 | B | UNWRITTEN | Bitmap. Bit n set when sector n of the range couldn't be written. |

The ROM writes the test pattern and sends OK once every sector has been written
or has failed. It doesn't read the sectors back. A track that is written whole
and can't be written fails with TRACK_ERROR.

### VERIFY_TEST_PATTERN (0x08)

Request as in [Test patterns](#test-patterns).

Response:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 2 | RESULT_LEN | Length of RESULT, a multiple of 4 |
| 2 | 2 | RETRIES | |
| 4 | B | UNREADABLE | Bitmap. Bit n set when sector n of the range couldn't be read. |
| 4 + B | B | DIFFERS | Bitmap. Bit n set when sector n of the range was read and isn't the test pattern. |
| 4 + 2 × B | RESULT_LEN | RESULT | As GENERATOR defines |

RANDOM and RANDOM_SECTOR have no RESULT.

The ROM reads every sector from the drive, never from a copy in RAM. An ATA
disk or a 1581 can return a sector from its own cache. Every sector that was
read is compared with the test pattern. A sector that couldn't be read or
differs is reported in the bitmaps, with STATUS OK.

### BYE (0x09)

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | REASON | 0x01 finished, 0x02 aborted, 0x03 error. |
| 1 | 3 | Reserved | |
| 4 | 40 | MESSAGE | Text about the reason, or spaces. A ROM can ignore REASON and MESSAGE. |

The ROM closes the session and sends OK, with or without a session open.

### GET_CAPABILITIES (0x0A)

Response:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 16 | COMMANDS | Bitmap. Bit n set when the request with MESSAGE_TYPE n is supported. |
| 16 | 32 | NOTIFICATIONS | Bitmap. Bit n set when the ROM sends notification type n. |
| 48 | 4 | MAX_COUNT | Largest COUNT allowed in WRITE_TEST_PATTERN, VERIFY_TEST_PATTERN, FORMAT_TRACK and COPY_TRACK. At least the sectors on the longest track of every drive the ROM supports. The response for this COUNT is at most 65532 bytes. |
| 52 | 4 | MAX_DATA | Largest COUNT × SECTOR_SIZE allowed in READ and WRITE. At least one sector of every drive the ROM supports, and at most 65516. |

### LIST_DRIVES (0x0B)

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | FIRST | The lowest drive handle to list |
| 1 | 3 | Reserved | |

The response payload is one entry for each drive from FIRST onwards, in the
order of their handles. When the entries don't all fit in the ROM's memory the
payload ends after the last whole one that does. The client sends LIST_DRIVES
again from the handle after the last one, until a response has no payload.

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 2 | LENGTH | Length of the entry in bytes. A multiple of 4. |
| 2 | 1 | DRIVE | Drive handle |
| 3 | 1 | TYPE | 0x01 ATA disk, 0x02 floppy drive the ROM controls directly, 0x03 drive with its own DOS, for example a 1541 |
| 4 | 1 | ADDRESSING | See [Sector addresses](#sector-addresses). |
| 5 | 3 | Reserved | |
| 8 | 16 | NAME | The drive's name, for example "HD0" or "DF0". For a drive with its own DOS it is the device number, for example "8". |
| 24 | 16 | COMMANDS | Bitmap. Bit n set when the drive supports the command with MESSAGE_TYPE n. Only commands whose request has DRIVE are set. |
| 40 | 32 | GENERATORS | Bitmap. Bit n set when test pattern generator n is supported on the drive. |

The next entry starts LENGTH bytes after the start of this one.

### SUSPEND (0x0C)

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | CMD_RESP | 0x00 stay in command-response mode, 0x01 leave it, 0x02 leave it and restore the back-channel region to the bytes it contained before the ROM entered command-response mode |
| 1 | 1 | RAM_SLOT | The RAM slot RESTORE is written to |
| 2 | 2 | Reserved | |
| 4 | 4 | OFFSET | Byte offset of the instruction location |
| 8 | 4 + P | RESUME_VALUE | A byte field. Its LENGTH is the length of the instruction location, at least 1. |
| 12 + P | 4 + P | REBOOT_VALUE | A byte field the same length as RESUME_VALUE |
| 16 + 2 × P | 4 + R | RESTORE | A byte field of length 0 or the same length as RESUME_VALUE. Written to the instruction location before the ROM resumes or reboots the machine. Length 0: nothing is written. |

P is RESUME_VALUE's LENGTH rounded up to a multiple of 4. R is RESTORE's LENGTH
rounded up to a multiple of 4.

A byte field:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 2 | LENGTH | Length of BYTES |
| 2 | 2 | Reserved | |
| 4 | LENGTH rounded up to a multiple of 4 | BYTES | The bytes, padded with 0 to a multiple of 4 |

SUSPEND fails with BAD_REQUEST when:

- LEN is too short for RESUME_VALUE, REBOOT_VALUE and RESTORE, each found from
  the LENGTH of the one before
- CMD_RESP isn't defined
- RAM_SLOT is 0xAA
- RESUME_VALUE has length 0 or equals REBOOT_VALUE
- REBOOT_VALUE isn't the same length as RESUME_VALUE
- RESTORE isn't length 0 or the same length as RESUME_VALUE
- the instruction location is past the end of the image, or overlaps the ROM's
  command page or back-channel region
- the instruction location crosses between two parts of the image that aren't
  next to each other in the machine's memory
- RESUME_VALUE or REBOOT_VALUE equals the bytes at the instruction location
- a byte field is longer than the ROM accepts. Every ROM accepts 32 bytes.

See [Suspend mode](#suspend-mode).

### RESUME (0x0D)

RESUME is the resume instruction. See [Suspend mode](#suspend-mode). Outside
suspend mode it fails with NOT_SUSPENDED, or with NO_SESSION when no session is
open. It fails with SUSPENDED when the ROM can't resume from the image One ROM
serves.

### REBOOT (0x0E)

REBOOT is the reboot instruction. See [Suspend mode](#suspend-mode). Outside
suspend mode it fails with NOT_SUSPENDED, or with NO_SESSION when no session is
open.

### DRIVE_COMMAND (0x0F)

Sends a command to a drive that has its own DOS and returns the drive's reply.
Both use the drive's command channel. The reply is the drive's status message,
or the bytes read by a command that returns data, for example M-R.

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | DRIVE | Drive handle |
| 1 | 1 | Reserved | |
| 2 | 2 | TIMEOUT | Longest time to wait for the drive to finish the command and reply, in seconds. Not 0. |
| 4 | 2 | COMMAND_LEN | Length of COMMAND, 1 to 255. |
| 6 | 2 | Reserved | |
| 8 | C | COMMAND | The command, padded with 0 to a multiple of 4 |

Response:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 2 | REPLY_LEN | Length of REPLY, at most 256. The rest of a longer reply is discarded. |
| 2 | 2 | Reserved | |
| 4 | Y | REPLY | The reply, padded with 0 to a multiple of 4 |

C is COMMAND_LEN rounded up to a multiple of 4. Y is REPLY_LEN rounded up to a
multiple of 4.

- COMMAND and REPLY are the bytes the drive receives and sends. The ROM doesn't
  convert or interpret them.
- STATUS is OK when the drive replies, whether or not the reply reports an
  error.
- The command applies to the whole unit. A command for one drive in a unit
  contains the drive's number.
- The request fails with DRIVE_TIMEOUT when the drive doesn't reply within
  TIMEOUT. The drive may still be executing the command.

### FORMAT_TRACK (0x10)

Writes a track of blank sectors in the machine's own track format, replacing
everything on the track. The disk doesn't have to be formatted already.

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 16 | | A [sector range](#sector-ranges) with offset 1 reserved |
| 16 | 2 | ID | The disk's ID, which is in every sector's header. Ignored for a drive whose sectors don't have one. |
| 18 | 2 | Reserved | |

COUNT is the number of sectors the track is to have, and SECTOR the lowest
sector number. A COUNT, SECTOR or SECTOR_SIZE that the track format doesn't
allow at the disk's density fails with BAD_REQUEST.

Response:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 2 | Reserved | |
| 2 | 2 | RETRIES | |

Every byte of the sectors is 0. The ROM reads the track back and sends OK when
every sector is correct.

A drive with its own DOS supports FORMAT_TRACK when the ROM can format its
tracks without the DOS. Any other formats a disk with a command sent by
DRIVE_COMMAND.

- A track with some sectors that can't be read back fails with TRACK_ERROR.
- When not one sector can be read back, a drive with its own DOS fails with
  DRIVE_ERROR and the message "21,READ ERROR,17,00", where 17 is the track. One
  that doesn't detect that it has no disk fails in the same way.
- The drive's DOS uses the ID of the disk it last read. The client has it read
  the new one with DRIVE_COMMAND.

### COPY_TRACK (0x11)

Copies sectors on one track to another drive, which can be in the same unit.
Both drives have TRACK addressing. TO_DRIVE can be the same as DRIVE if the
sectors to read and to write don't overlap.

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 16 | | A [sector range](#sector-ranges), the sectors to read. COUNT is at most MAX_COUNT. |
| 1 | 1 | TO_DRIVE | Handle of the drive to write to, in the range's offset 1 |
| 16 | 8 | TO_ADDRESS | The first sector to write, as [ADDRESS](#sector-addresses) |

Response:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 2 | Reserved | |
| 2 | 2 | RETRIES | For both tracks |
| 4 | B | UNREADABLE | Bitmap. Bit n set when sector n of the range couldn't be read. It is written as zeros. |
| 4 + B | B | UNWRITTEN | Bitmap. Bit n set when sector n of the range couldn't be written. |

The sectors are written as WRITE writes them. A track that is written whole and
can't be written fails with TRACK_ERROR. A drive's error that isn't for a
single sector fails the command with DRIVE_ERROR.

### Modules

A module is code that the client sends to the ROM. The format of its header is
in [module.inc](rom/modules/module.inc). Numbers in these requests are high byte
first, apart from those in the module's header, LOADED and CRC.

GET_CAPABILITIES doesn't list the commands that a module adds. The COMMANDS of a
drive in LIST_DRIVES does. MAX_DATA can change when a module starts or is
removed.

### MODULE_WRITE (0x12)

Writes whole pages of 256 bytes to a RAM slot.

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | SLOT | RAM slot, SLOT in MODULE_INFO or a higher one |
| 1 | 1 | PAGE | First page in it. The pages go on in the next slot. |
| 2 | 1 | PLACE | The loaded module that the pages are for, or 0xFF |
| 3 | 1 | IMAGE | 1 in the first MODULE_WRITE for a slot that a module is to run from, otherwise 0 |
| 4 | 2 | LOADED | Bits to set in the LOADED of that module's header, low byte first |
| 6 | 2 | Reserved | |
| 8 | W | PAGES | Whole pages, at most MAX_DATA bytes, or none |

- A module that runs from a slot that is written is stopped and removed first.
- A SLOT that the ROM uses fails with BAD_REQUEST and nothing is written.
- A PLACE without a module fails with BAD_MODULE. The pages are written.

### MODULE_START (0x13)

Removes modules, then loads one and starts it.

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 4 | BUILD | From MODULE_INFO |
| 4 | 1 | SLOT | The RAM slot that the module runs from, or 0 if it runs from RAM |
| 5 | 1 | REMOVE | Bit n is set to remove the module in place n |
| 6 | 2 | Reserved | |
| 8 | 8 | PART | Where the module's pages are: slot, page in it, number of pages, first page in RAM, then their CRC-32, CRC |
| 16 | 40 | HEADER | The first 40 bytes of the module's header |

With 0 pages in PART the modules in REMOVE are removed and none is loaded.

- The ROM also removes a module with the same number, and one whose memory the
  new one uses.
- A BUILD from another ROM fails with UNSUPPORTED and removes nothing.
- A wrong CRC-32, or a slot that can't be written, fails with BAD_MODULE. A
  module that fails to start fails with its own status. The removed modules stay
  removed.
- With every place in use and no module removed, it fails with BAD_REQUEST.

### MODULE_LIST (0x14)

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | FIRST | The first place to list |
| 1 | 3 | Reserved | |

The response has the modules from that place on, as many as 256 bytes hold. It
has none after the last one.

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 8 | FAILED | Bit n is set if module number n, 0 to 63, has failed to start since the machine started |
| 8 | 1 | LENGTH | Length of an entry, 44 |
| 9 | 3 | Reserved | |
| 12 | LENGTH each | | PLACE, SLOT, 2 reserved bytes and the first 40 bytes of the module's header |

### MODULE_INFO (0x15)

Response:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 4 | BUILD | The ROM's build number |
| 4 | 1 | SLOT | First free RAM slot |
| 5 | 1 | SLOTS | Number of free slots from it, 0 if One ROM doesn't respond |
| 6 | 1 | SLOT_PAGES | Pages in a RAM slot |
| 7 | 1 | PLACES | Modules that can be loaded at once |
| 8 | 1 | GROUPS | Number of group records |
| 9 | 1 | GROUP_LENGTH | 6 |
| 10 | 1 | AREAS | Number of area records |
| 11 | 1 | AREA_LENGTH | 6 |
| 12 | | | The group records, then the area records, padded with 0 to a multiple of 4 |

- A group record is the group's number, its major and minor version, a bit for
  each TRANSFER operation the ROM has for its own drives, and the address of its
  table (2 bytes).
- An area record is its kind, a reserved byte, its address and its size in bytes
  (2 bytes each). An area with size 0 isn't there.

### WRITE_SET (0x16)

Writes sectors of a track that don't have to be next to each other.

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 16 | | A [sector range](#sector-ranges) with offset 1 reserved. It is on one track. |
| 16 | N × SECTOR_SIZE | DATA | The N sectors of SET, in ascending order. N × SECTOR_SIZE is at most MAX_DATA. |
| 16 + N × SECTOR_SIZE | B | SET | Bit n is set when sector n of the range is written. At least one bit is set. |

The ROM sends the response once the drive reports every sector of SET written.
The other sectors of the range don't change. Every ROM with WRITE_SET can
receive a LEN of 16 + MAX_DATA + B.

### READ_SET (0x17)

Reads sectors of a track that don't have to be next to each other.

Request:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 16 | | A [sector range](#sector-ranges) with offset 1 reserved. It is on one track. |
| 16 | B | SET | Bit n is set when sector n of the range is read. At least one bit is set. |

The response payload is the N sectors of SET, in ascending order. N ×
SECTOR_SIZE is at most MAX_DATA.

## Status codes

| Code | Name | Meaning |
| --- | --- | --- |
| 0x00 | OK | The command succeeded. |
| 0x01 | BAD_FRAME | The request's PCRC was wrong. |
| 0x02 | UNKNOWN_COMMAND | MESSAGE_TYPE isn't a supported request. |
| 0x03 | BAD_REQUEST | LEN is too short for the command or too large for the ROM, or a field is out of range. |
| 0x04 | NO_SESSION | No session is open. |
| 0x05 | BAD_VERSION | The major versions differ. |
| 0x06 | UNSUPPORTED | The drive doesn't support the request. |
| 0x07 | SUSPENDED | The ROM is in suspend mode. Sent for HELLO, and for a RESUME after which the ROM stays in it. |
| 0x08 | NOT_SUSPENDED | RESUME or REBOOT was sent outside suspend mode. |
| 0x09 | BAD_MODULE | A module couldn't be loaded. See [Modules](#modules). |
| 0x10 | NO_DRIVE | No drive has the handle in DRIVE. |
| 0x11 | OUT_OF_RANGE | A sector in the range isn't on the media. See [Sector ranges](#sector-ranges). |
| 0x12 | NO_MEDIA | The drive doesn't have media in it. |
| 0x13 | MEDIA_CHANGED | The media has changed since the last command to the drive. |
| 0x14 | WRITE_PROTECTED | The media is write-protected. |
| 0x20 | DRIVE_ERROR | The drive reported an error. |
| 0x21 | DRIVE_TIMEOUT | The drive didn't complete within the time the ROM allows. |
| 0x22 | TRACK_ERROR | The ROM couldn't read or write a floppy track. |
| 0x23 | DRIVE_ABSENT | The drive didn't respond on its bus. |

- The ROM sends codes 0x01 to 0x1F without accessing the media.
- Codes 0x20 to 0x2F mean the drive failed during the command. A command that
  writes and fails with one of them may have written some of its sectors.
- A status code not defined here is a failure of the request.
- When more than one status applies, the ROM sends the first in this order:
  1. UNKNOWN_COMMAND
  2. SUSPENDED, for HELLO
  3. NO_SESSION, except for HELLO and BYE, and for RESUME and REBOOT in suspend
     mode
  4. NOT_SUSPENDED
  5. BAD_REQUEST for LEN, which for WRITE includes DATA. A ROM whose drives all
     have one sector size can use that size here in place of SECTOR_SIZE.
  6. NO_DRIVE
  7. UNSUPPORTED
  8. NO_MEDIA
  9. MEDIA_CHANGED
  10. BAD_REQUEST for a field
  11. OUT_OF_RANGE
  12. WRITE_PROTECTED
- For COPY_TRACK each status from NO_DRIVE to OUT_OF_RANGE is checked for DRIVE
  and then for TO_DRIVE before the next status is checked. WRITE_PROTECTED
  applies only to TO_DRIVE.
- When the drive's own DOS executes the command it reports write-protected or
  missing media itself, so the request fails with DRIVE_ERROR.

A response with STATUS 0x20 to 0x2F has this payload:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | ATA_COMMAND | The ATA command that failed. 0 for any other drive. |
| 1 | 1 | ATA_STATUS | The Status register after the failure. 0 for any other drive. |
| 2 | 1 | ATA_ERROR | The Error register, where ATA_STATUS has ERR set. Otherwise 0. |
| 3 | 1 | FAILED | For COPY_TRACK, 0 when DRIVE failed and 1 when TO_DRIVE failed. Otherwise 0. |
| 4 | 2 | DONE | For READ, the sectors read without error from the start of the range up to the first that wasn't read. When the ROM reads them in another order, that isn't always the sector that failed. For WRITE to a floppy drive that is written one sector at a time, the same for sectors written. Otherwise 0. |
| 6 | 2 | ELAPSED_MS | The milliseconds the ROM had spent on the command when it failed. 65535 for that or more. |
| 8 | 2 | RETRIES | As in [Commands](#commands). For COPY_TRACK, for both tracks. |
| 10 | 2 | MESSAGE_LEN | Length of MESSAGE. 0 for a drive without its own DOS. |
| 12 | MESSAGE_LEN rounded up to a multiple of 4 | MESSAGE | The drive's status message without its carriage return, padded with 0 to a multiple of 4. For example "23,READ ERROR,18,00". |

A COPY_TRACK response with STATUS 0x10 to 0x1F has this payload:

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| 0 | 1 | FAILED | 0 when the status applies to DRIVE, 1 when it applies to TO_DRIVE |
| 1 | 3 | Reserved | |

A BAD_VERSION or SUSPENDED response to HELLO has the HELLO response payload. A
response with any other STATUS except OK doesn't have a payload.

## Example

The client opens a session with an Amiga, with SEQ 0x3C3C. Each frame is the
header, then the payload and PCRC when LEN isn't 0.

```
Client  A5 01 3C 3C 00 00 00 04 00 00 00 00 00 00 22 B8  01 00 00 00  99 F8 B8 79  HELLO 1.0
ROM     A5 81 3C 3C 00 00 00 14 00 00 00 00 00 00 A0 63  01 00 00 00
        41 6D 69 67 61 20 20 20 20 20 20 20 20 20 20 20  3B 6B EE AF  OK, 1.0, Amiga
Client  A5 02 3C 3D 00 00 00 00 00 00 00 00 00 00 F4 92                            NOP
ROM     A5 82 3C 3D 00 00 00 00 00 00 00 00 00 00 41 32                            OK
```

If the ROM is reset between the HELLO and the NOP, it responds to the NOP with:

```
ROM     A5 82 3C 3D 04 00 00 00 00 00 00 00 00 00 EC 07                            NO_SESSION
```
