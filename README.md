# One ROM Disk Manager

Access a retro system's disk drives from a PC using [One ROM](https://onerom.org):

- list and copy files to and from the retro system
- copy floppy disks to and from disk image files on the PC
- copy files and disks to other disks on the system
- format and test disks
- mount the retro system disks on the PC

<!-- Needs screenshot(s) -->

## Supported Machines

| Machine | Drives |
| --- | --- |
| Amiga 500/600/2000 | Floppy drives and IDE hard disks |
| Commodore 64 | 5.25" and 3.5" IEC drives |
| VIC-20 | 5.25" and 3.5" IEC drives |
| PET | 5.25" IEEE-488 drives |
| Apple II | 5.25" and 3.5" drives and hard disks |

## Using it

<!-- Needs rewriting to use published images -->

1. [Build](DEVELOPMENT.md#building) the client, `or-dm`.
2. Fit One ROM in the machine and connect it to a PC over USB.
3. Program One ROM with the Disk Manager ROM. See the table below for the value of `<slots>` for your system.

   ```bash
   onerom program --plugin usb --plugin host-control <slots>
   ```

   For a C64, add `--addr-mon-min-cs-act-ns 200`.

4. Run `or-dm --help` on the PC.

<!-- Table needs PET and Apple II -->

| Machine and socket | One ROM | `<slots>` |
| --- | --- | --- |
| Amiga, 512 KB | Fire 40 | `--slot file=<files>/amiga_dm_512k.bin,type=27C400` |
| Amiga, 256 KB | Fire 40 | `--slot file=<files>/amiga_dm_256k.bin,type=27C200` |
| Amiga 500 rev 5, 512 KB | Fire 40 B | `--slot file=<files>/amiga_dm_512k.bin,type=27C400Pin31A17` |
| Amiga 500 rev 5, 256 KB | Fire 40 | `--slot file=<files>/amiga_dm_256k.bin,type=27C200Pin31NC` |
| C64 shortboard | Fire 28 | `--slot file=<files>/c64_dm_combined.bin,type=23128,cs1=active-low,cs2=active-low,cs3=active-high,label="Disk Manager"` |
| C64 longboard, kernal | Fire 24 | `--slot file=<files>/c64_dm_image1.bin,type=2364,cs1=active-low,label="Disk Manager 1/2"`<br>`--slot file=<files>/c64_dm_image2.bin,type=2364,cs1=active-low,label="Disk Manager 2/2 (do not boot)"` |
| VIC-20, kernal | Fire 24 | `--slot file=<files>/vic20_dm_image1.bin,type=2364,cs1=active-low,label="Disk Manager 1/2"`<br>`--slot file=<files>/vic20_dm_image2.bin,type=2364,cs1=active-low,label="DM 2/2 do not boot"` |

`<files>` is `https://images.onerom.org/roms/host-control/disk-manager/<machine>/latest`, where `<machine>` is one of:
- `amiga`
- `c64`
- `vic20`
- `pet`
- `apple2`

If One ROM is also used to serve the BASIC socket using the X1 pin, the second image can replace the regular BASIC ROM. On a VIC-20 use `vic20_dm_image2_x1.bin`.

### Bootloader

<!-- Needs to include Apple II -->

On a One ROM that already has a C64 or VIC-20 bootloader and other ROMs, add the Disk Manager ROM(s) to them:

```bash
onerom update add-slot <slots>
```

Hold C= while turning the machine on, and select `Disk Manager 1/2`, or `Disk Manager` on a C64 shortboard. After that
the bootloader starts it by itself.

## License

MIT — see [LICENSE](LICENSE).
