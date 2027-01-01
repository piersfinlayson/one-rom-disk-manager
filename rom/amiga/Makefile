# Makefile — One ROM Disk Manager for the Amiga
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
#
# Requires:
#   vasmm68k_mot  Motorola 68K assembler from http://sun.hasenbraten.de/vasm/
#                 (no official git repo — the tarball is upstream)
#                   make CPU=m68k SYNTAX=mot
#   font_8x8.bin  2048-byte CP437/ASCII 8x8 bitmap font in amiga-common
#                 (256 glyphs * 8 bytes, no header)
#
# amiga-common, amiga-boot and rbcp are in the RBCP repo, which ../../rbcp.mk
# fetches.
#
# The device stores a slot in its own byte order, so the build also writes a
# swapped image.  That is the one to program.
#
# Build:   make
# Images:  make images
# Clean:   make clean
#
# make images builds both ROM sizes, each with its own file name, for the
# workflow and a release.
#
# The ROM size comes from CONFIG_ROM_KB in rbcp_config.s — change it there,
# not here, so that the assembler and this size check use the same one.

include ../../rbcp.mk

AS        = vasmm68k_mot
ASFLAGS   = -m68000 -Fbin -I . -I $(BUILD) -I $(RBCP_68K) -I $(COMMON) -I $(BOOT)

BUILD     = build
NAME      = amiga_dm
SRC       = amiga_dm.s
TARGET    = $(BUILD)/$(NAME).bin
SWAPPED   = $(BUILD)/$(NAME)_swapped.bin
RBCP_68K  = $(RBCP)/reference/host/68k
COMMON    = $(RBCP_68K)/amiga-common
BOOT      = $(RBCP_68K)/amiga-boot
FONT      = $(COMMON)/font_8x8.bin

# ROM size in KB, 256 or 512.  Defaults to the value in rbcp_config.s.
# Override on the command line for a 512 KB (27C400) socket:  make ROM_KB=512
ROM_KB    ?= $(shell sed -n 's/^CONFIG_ROM_KB[[:space:]][[:space:]]*EQU[[:space:]][[:space:]]*\([0-9][0-9]*\).*/\1/p' rbcp_config.s)
ROM_BYTES := $(shell expr $(ROM_KB) \* 1024)

# Both sizes have the same file names, so make wouldn't rebuild the image for a
# change of size.  The size is recorded beside the image, and a different size
# depends on FORCE, which is never up to date.  make images doesn't require this
# because its two images have different names.
ROM_KB_FILE = $(BUILD)/rom_kb
LAST_ROM_KB := $(shell cat $(ROM_KB_FILE) 2>/dev/null)
ifneq ($(LAST_ROM_KB),$(ROM_KB))
ROM_KB_DEP = FORCE
endif

# The commit the image is built from, displayed on About.  git lengthens the
# short hash as the repository grows.  Outside a git checkout it is empty and
# About displays only the version.  commit.s is rewritten only when the commit
# changes, so an unchanged commit doesn't rebuild the image.
COMMIT     := $(shell git rev-parse --short HEAD 2>/dev/null)
COMMIT_FILE = $(BUILD)/commit.s

# The RBCP repo the image is built from.  It is rewritten only when that
# changes, because the files of another copy can be older than the image.
SOURCE_FILE = $(BUILD)/rbcp_source

COMMON_SRC = $(COMMON)/amiga_defs.s        $(COMMON)/amiga_hw.s           \
             $(COMMON)/amiga_screen.s      $(COMMON)/amiga_screen_data.s  \
             $(COMMON)/amiga_input.s       $(COMMON)/amiga_input_data.s   \
             $(COMMON)/amiga_blit.s        $(COMMON)/amiga_time.s

# The fonts and the title image are made by the tools in tools/ and checked in.
# The logo is the bootloader's.
ASSETS    = assets/font_bar.s           \
            assets/font_body.s          \
            assets/adm_title.s          \
            assets/adm_title.bin        \
            assets/adm_title_mask.bin   \
            $(BOOT)/assets/logo.s       \
            $(BOOT)/assets/logo.bin     \
            $(BOOT)/assets/logo_mask.bin

DEPS      = amiga_dm.s          \
            amiga_dm_ide.s      \
            amiga_dm_floppy.s   \
            amiga_dm_suspend.s  \
            amiga_dm_proto.s    \
            amiga_dm_screen.s   \
            amiga_dm_detect.s   \
            amiga_dm_data.s     \
            amiga_defs.s        \
            rbcp_config.s       \
            $(RBCP_68K)/rbcp/rbcp_defs.s \
            $(RBCP_68K)/rbcp/rbcp.s      \
            $(COMMON_SRC)       \
            $(ASSETS)           \
            $(FONT)             \
            $(COMMIT_FILE)      \
            $(SOURCE_FILE)

.PHONY: all images clean FORCE

all: $(TARGET)

# Both ROM sizes, under the names a release uses.
images: $(BUILD)/$(NAME)_256k.bin $(BUILD)/$(NAME)_512k.bin

FORCE:

$(BUILD):
	mkdir -p $(BUILD)

$(COMMIT_FILE): FORCE | $(BUILD)
	@{ echo 'APP_COMMIT MACRO'; \
	   [ -z "$(COMMIT)" ] || echo '        DC.B    " ($(COMMIT))"'; \
	   echo '        ENDM'; } > $@.new
	@cmp -s $@.new $@ && rm $@.new || mv $@.new $@

$(SOURCE_FILE): FORCE | $(BUILD)
	@echo '$(RBCP_SOURCE)' > $@.new
	@cmp -s $@.new $@ && rm $@.new || mv $@.new $@

$(TARGET): $(DEPS) $(ROM_KB_DEP) | $(BUILD)
	$(AS) $(ASFLAGS) -DCONFIG_ROM_KB=$(ROM_KB) $(SRC) -o $@
	@SIZE=$$(wc -c < $@ | tr -d ' '); \
	 echo "Output: $@ ($$SIZE bytes, expected $(ROM_BYTES) for $(ROM_KB) KB)"; \
	 if [ "$$SIZE" != "$(ROM_BYTES)" ]; then \
	     echo "ERROR: wrong image size — check ORG directives and CONFIG_ROM_KB"; \
	     exit 1; \
	 fi
	@dd if=$(TARGET) of=$(SWAPPED) conv=swab status=none
	@echo "Swapped: $(SWAPPED)"
	@echo $(ROM_KB) > $(ROM_KB_FILE)

# One ROM size, under its own name.  The device is programmed with the swapped
# image, so the unswapped one goes as soon as it has been swapped.
$(BUILD)/$(NAME)_%k.bin: $(DEPS) | $(BUILD)
	$(AS) $(ASFLAGS) -DCONFIG_ROM_KB=$* $(SRC) -o $(BUILD)/$(NAME)_$*k_unswapped.bin
	@SIZE=$$(wc -c < $(BUILD)/$(NAME)_$*k_unswapped.bin | tr -d ' '); \
	 BYTES=$$(($* * 1024)); \
	 echo "Output: $@ ($$SIZE bytes, expected $$BYTES for $* KB)"; \
	 if [ "$$SIZE" != "$$BYTES" ]; then \
	     echo "ERROR: wrong image size — check ORG directives and CONFIG_ROM_KB"; \
	     exit 1; \
	 fi
	@dd if=$(BUILD)/$(NAME)_$*k_unswapped.bin of=$@ conv=swab status=none
	@rm -f $(BUILD)/$(NAME)_$*k_unswapped.bin

clean:
	@echo "Cleaning build artefacts"
	@rm -rf $(BUILD)
