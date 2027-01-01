# Development

<!-- Needs a review to ensure it's current --->

## Building

The Amiga ROM requires vasm (`vasmm68k_mot`). The C64 and VIC-20 ROMs and the
modules require cc65 and Python 3. The client requires Rust, and WinFsp's developer files on
Windows.

```bash
make -C rom/amiga images
make -C rom/c64
make -C rom/vic20
make -C rom/modules
cd client && cargo build --release
```

`make -C rom/modules` writes the modules to `client/modules`, which
`cargo build` includes in the client. Commit them with their source.

## Testing

Test the client, from `client/`:

```bash
cargo clippy --all-targets -- -D warnings
cargo test
GEOS_DIR=<geos-dir> cargo test geos_ -- --ignored
```

`src/fs/cbm/geos_tests.rs` lists the files in `<geos-dir>`.

Simulate the Disk Manager ROM for the client to connect to, from `client/`, on
macOS or Linux:

```bash
cargo run --release --example amiga-sim -- --help
```

Test the ROMs in MAME:

```bash
make -C rom/amiga
make -C rom/cbm-8bit
rom/amiga/test/run.sh <rom-dir>
rom/c64/test/run.sh <rom-dir>
rom/vic20/test/run.sh <rom-dir>
rom/cbm-8bit/test/run.sh <rom-dir>
```

Test the drive code in `rom/modules/helper` in its simulator:

```bash
cd rom/modules/helper/test
export DRIVE_ROMS=<rom-dir>
./build.sh
./all.sh <name>
./w5.sh
```

Test the client with the ROMs in MAME, `run_pc.py` on macOS only:

```bash
rom/amiga/test/run_pc.py <rom-dir>
rom/cbm-8bit/test/run_client.py c64-image1 rom/c64/build/c64_dm_image1.bin <rom-dir>
rom/cbm-8bit/test/run_client.py vic20p-3k rom/vic20/build/vic20_dm_image1.bin <rom-dir>
```

`<rom-dir>` contains the ROM files a test requires, with the file names MAME
uses. Each script's header lists its options.

## Releasing a ROM

1. Raise `APP_VERSION` in `rom/amiga/amiga_dm.s`, `rom/c64/dm_config.s` or
   `rom/vic20/dm_config.s`, commit and push.
2. Build and publish it. `<one-rom-images>` is a checkout of `one-rom-images`.

   ```bash
   make -C rom/amiga clean
   make -C rom/amiga images RELEASE=1
   tools/publish.py <one-rom-images> app disk-manager/amiga rom/amiga/build/amiga_dm_{256k,512k}.bin
   ```

   ```bash
   make -C rom/c64 clean
   make -C rom/c64 RELEASE=1
   tools/publish.py <one-rom-images> app disk-manager/c64 rom/c64/build/c64_dm_{image1,image2,combined}.bin
   ```

   ```bash
   make -C rom/vic20 clean
   make -C rom/vic20 RELEASE=1
   tools/publish.py <one-rom-images> app disk-manager/vic20 rom/vic20/build/vic20_dm_{image1,image2,image2_x1}.bin
   ```

3. Commit and push `one-rom-images`.

## Releasing the client

1. Raise `version` in `client/Cargo.toml`, use `cargo check` to update
   `Cargo.lock`, commit and push.
2. Build, sign and publish it, from `client/`:

   ```bash
   scripts/build-release.sh pin=XXXX
   scripts/release.py --input-dir build/dist --images-dir <one-rom-images>
   ```

   `XXXX` is the PIN of the Windows code signing smartcard. Each script's header
   lists its requirements.

3. Commit and push `one-rom-images`.
