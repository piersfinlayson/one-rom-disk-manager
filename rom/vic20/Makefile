# Makefile — One ROM Disk Manager for the VIC-20
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
#
# One 8KB kernal socket image and image 2, for PAL and NTSC machines with a 3K,
# 8K, 16K or 24K expansion.  boot.s describes how it is made, and ../6502/dm_image2.s
# image 2.

AS       = ca65
LD       = ld65

include ../../rbcp.mk

RBCP_6502 = $(RBCP)/reference/host/6502
BUILD     = build
TARGET    = $(BUILD)/vic20_dm_image1.bin
IMAGE2    = $(BUILD)/vic20_dm_image2.bin
IMAGE2_X1 = $(BUILD)/vic20_dm_image2_x1.bin
TOOLS     = ../6502/tools/image2.py ../6502/tools/pack.py

# Where the screens run, in image 2.  SCREENS_X1 is for the BASIC ROM's place.
SCREENS   = E800
SCREENS_X1 = C800

ASFLAGS   = --cpu 6502 -D VARS_IN_ZP=1 -D SCREENS_BASE=$(shell printf %d 0x$(SCREENS)) -I . -I src -I ../6502 -I ../cbm-8bit -I ../cbm-8bit/vic20 \
            -I $(RBCP_6502)/rbcp -I $(RBCP_6502)/common -I $(BUILD) --bin-include-dir $(BUILD)

# dm_module.s is first, because boot.s jumps to the first byte of SLOTCODE and the jump table is
# after it.
SRCS      = ../6502/dm_module.s src/plat.s src/call.s ../6502/dm_module_slot.s ../cbm-8bit/dos_1541.s ../cbm-8bit/dm_start.s ../cbm-8bit/dm_drives.s \
            ../cbm-8bit/dos.s ../cbm-8bit/iec.s src/home.s \
            ../6502/dm_proto.s ../6502/dm_frame.s ../6502/dm_pipe.s ../6502/dm_crc.s \
            ../6502/dm_suspend.s ../6502/dm_image2.s ../6502/dm_status.s \
            $(RBCP_6502)/common/rbcp_recover.s
CMD_SRCS  = $(addprefix ../6502/rbcp/,slot_poke.s slot_poke_knock.s \
            exit_cmd_resp_ack.s exit_cmd_resp_restore.s get_served_slot_info.s get_pipe_capability.s get_pipe_info.s pipe_read.s pipe_write.s)
RBCP_SRCS = $(RBCP_6502)/rbcp/rbcp_core.s $(filter-out $(addprefix %/,get_pipe_capability.s get_pipe_info.s pipe_read.s pipe_write.s),$(wildcard $(RBCP_6502)/rbcp/cmd/*.s)) $(CMD_SRCS)
SCREEN_SRCS = src/screens.s src/loader.s src/remote.s src/rest.s ../cbm-8bit/dm_versions.s src/reset2.s ../cbm-8bit/dm_display.s src/screen.s
BOOT_SRCS = src/boot.s $(RBCP_6502)/common/vic20_tv.s

objects   = $(patsubst %.s,$(BUILD)/obj/%.o,$(notdir $(1)))

DEPS      = rbcp_config.s dm_config.s cbm_config.s src/plat_defs.s src/screen_defs.s \
            $(BUILD)/home.inc $(BUILD)/rest.inc \
            ../6502/dm_defs.s ../6502/vars.s ../cbm-8bit/dos_defs.s ../cbm-8bit/bus_defs.s \
            ../cbm-8bit/drv_defs.s ../cbm-8bit/vic20/iec_pins.s ../6502/unpack.s \
            ../6502/rbcp/rbcp_segment.s ../6502/dm_module_defs.s ../6502/dm_module_load.s \
            $(addprefix ../6502/,dm_caps.s dm_notify.s dm_module_info.s dm_hello.s dm_suspend_check.s dm_suspend_defs.s) \
            $(addprefix ../cbm-8bit/,dm_drive_list.s dm_drive_failed.s dm_models.s) $(BUILD)/rbcp_source

.PHONY: all clean FORCE

# An image that doesn't fit isn't left behind.
.DELETE_ON_ERROR:

all: $(TARGET) $(IMAGE2) $(IMAGE2_X1)

# Changes when the RBCP repo's copy or commit does.
$(BUILD)/rbcp_source: FORCE
	@mkdir -p $(BUILD)
	@echo "$(RBCP_SOURCE)" | cmp -s - $@ || echo "$(RBCP_SOURCE)" > $@

# What doesn't change on the screens.  It is in image 1.
$(BUILD)/home.inc: tools/screens.py dm_config.s ../6502/dm_defs.s ../6502/tools/pack.py
	@mkdir -p $(BUILD)
	python3 tools/screens.py dm_config.s ../6502/dm_defs.s $@ $(BUILD)/rest.inc

$(BUILD)/rest.inc: $(BUILD)/home.inc

# $(1) is a source file.
define OBJECT_RULE

$(call objects,$(1)): $(1) $(DEPS)
	@mkdir -p $$(dir $$@)
	$(AS) $(ASFLAGS) $$< -o $$@

endef

$(foreach s,$(SRCS) $(RBCP_SRCS) $(BOOT_SRCS) $(SCREEN_SRCS),$(eval $(call OBJECT_RULE,$(s))))

# The RBCP library is an archive, so only the commands in use are linked.
$(BUILD)/rbcp.lib: $(call objects,$(RBCP_SRCS))
	@rm -f $@
	ar65 a $@ $^

RAM_OBJS  = $(call objects,$(SRCS)) $(BUILD)/rbcp.lib

$(BUILD)/dm_ram.bin: $(RAM_OBJS) vic20_dm_ram.cfg tools/slotcode.py
	$(LD) -C vic20_dm_ram.cfg $(RAM_OBJS) -o $@ \
	      -m $(BUILD)/map.txt -Ln $(BUILD)/labels.txt
	@python3 tools/slotcode.py $(BUILD)/labels.txt $(BUILD)/map.txt $@ $@.data

# The screens use nothing of image 1 but its variables, which imports.py checks.
$(BUILD)/imports.s: $(BUILD)/dm_ram.bin tools/imports.py $(call objects,$(SCREEN_SRCS))
	python3 tools/imports.py $(BUILD)/labels.txt $(BUILD)/map.txt $(call objects,$(SCREEN_SRCS)) > $@

$(BUILD)/screens_%.bin: $(BUILD)/imports.s vic20_screens.cfg
	$(AS) --cpu 6502 $< -o $(BUILD)/imports.o
	$(LD) -S 0x$* -C vic20_screens.cfg $(call objects,$(SCREEN_SRCS)) $(BUILD)/imports.o -o $@ \
	      -m $(BUILD)/map_screens_$*.txt -Ln $(BUILD)/labels_screens_$*.txt

# The two have the same code and the same build number, and the screens at different
# addresses.
SCREENS_BINS = $(BUILD)/screens_$(SCREENS).bin $(BUILD)/screens_$(SCREENS_X1).bin

$(BUILD)/dm_packed2.bin: $(BUILD)/dm_ram.bin $(SCREENS_BINS) $(TOOLS)
	python3 ../6502/tools/image2.py image $(BUILD)/map.txt $< \
	        $(BUILD)/dm_main.bin $@ $(BUILD)/dm_build.inc pages=8 $(BUILD)/dm_ram.bin.data $(BUILD)/dm_ram.bin.low $(SCREENS_BINS)

$(IMAGE2): $(BUILD)/dm_packed2.bin tools/place.py
	python3 tools/place.py $< $(BUILD)/screens_$(SCREENS).bin $(SCREENS) $@

# For One ROM serving the BASIC socket at $C000 through X1
$(IMAGE2_X1): $(BUILD)/dm_packed2.bin tools/place.py
	python3 tools/place.py $< $(BUILD)/screens_$(SCREENS_X1).bin $(SCREENS_X1) $@

$(BUILD)/dm_main_packed.bin: $(BUILD)/dm_packed2.bin
	python3 ../6502/tools/pack.py $@ $(BUILD)/dm_main.bin
	awk '$$3 == ".unpack" { print "DM_UNPACK = $$" $$2; exit }' $(BUILD)/labels.txt >> $(BUILD)/dm_build.inc

$(call objects,src/boot.s): $(BUILD)/dm_main_packed.bin

$(TARGET): $(call objects,$(BOOT_SRCS)) vic20_dm.cfg $(IMAGE2)
	$(LD) -C vic20_dm.cfg $(filter %.o,$^) -o $@ -m $(BUILD)/map_rom.txt
	@echo "Output: $@ ($$(wc -c < $@ | tr -d ' ') bytes)"
	@python3 ../6502/tools/image2.py free vic20_dm_image1.bin $(BUILD)/map_rom.txt FFF8 $(IMAGE2) \
	        "code=$(BUILD)/map.txt:IMG2DATA:1EE4" "variables=$(BUILD)/map.txt:BSS:03EE"

clean:
	rm -rf $(BUILD)
