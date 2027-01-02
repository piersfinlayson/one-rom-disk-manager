# Makefile — One ROM Disk Manager for the C64
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
#
# Two images.  rbcp_config.s describes them.  Image 1 is used with image 2, and the
# combined one contains both.  ../6502/dm_image2.s describes image 2.

AS       = ca65
LD       = ld65

include ../../rbcp.mk

RBCP_6502 = $(RBCP)/reference/host/6502
BUILD     = build
IMAGES    = image1 combined
TOOLS     = ../6502/tools/image2.py ../6502/tools/pack.py

# CONFIG_MODULE_PAGE, less dm_buf with 40 sectors and the 16 bytes before them.
RAM_CODE_END = 4FF0

ASFLAGS_image1   =
ASFLAGS_combined = -D COMBINED=1

INCLUDES  = -I . -I src -I $(BUILD) -I ../6502 -I ../cbm-8bit -I ../cbm-8bit/c64 \
            -I $(RBCP_6502)/rbcp -I $(RBCP_6502)/common

# dm_module.s is first, because boot.s jumps to the first byte and the jump table is after it.
SRCS      = ../6502/dm_module.s src/plat.s src/screen.s ../cbm-8bit/dm_start.s ../cbm-8bit/dm_display.s \
            ../cbm-8bit/dm_drives.s ../cbm-8bit/dm_versions.s ../cbm-8bit/dos.s \
            ../cbm-8bit/iec.s ../cbm-8bit/dos_1541.s \
            ../6502/dm_proto.s ../6502/dm_frame.s ../6502/dm_pipe.s ../6502/dm_crc.s \
            ../6502/dm_suspend.s ../6502/dm_image2.s ../6502/dm_module_ram.s ../6502/dm_status.s \
            $(RBCP_6502)/common/rbcp_recover.s
CMD_SRCS  = $(addprefix ../6502/rbcp/,slot_poke.s slot_poke_knock.s \
            exit_cmd_resp_ack.s exit_cmd_resp_restore.s get_served_slot_info.s get_pipe_capability.s get_pipe_info.s pipe_read.s pipe_write.s)
RBCP_SRCS = $(RBCP_6502)/rbcp/rbcp_core.s $(filter-out $(addprefix %/,get_pipe_capability.s get_pipe_info.s pipe_read.s pipe_write.s),$(wildcard $(RBCP_6502)/rbcp/cmd/*.s)) $(CMD_SRCS)

# Prerequisites of every object.  ca65 writes the files that a source includes to a .d beside the object.
DEPS      = Makefile $(BUILD)/screens.inc $(BUILD)/rbcp_source

.PHONY: all clean FORCE

# An image that doesn't fit isn't left behind.
.DELETE_ON_ERROR:

all: $(patsubst %,$(BUILD)/c64_dm_%.bin,$(IMAGES))

# Changes when the RBCP repo's copy or commit does.
$(BUILD)/rbcp_source: FORCE
	@mkdir -p $(BUILD)
	@echo "$(RBCP_SOURCE)" | cmp -s - $@ || echo "$(RBCP_SOURCE)" > $@

# The images on the screens, from the Amiga's.
AMIGA_BOOT = $(RBCP)/reference/host/68k/amiga-boot
ASSETS     = ../amiga/assets/font_bar.s ../amiga/assets/adm_title.bin $(AMIGA_BOOT)/assets/logo.bin

$(BUILD)/screens.inc: tools/screens.py $(ASSETS) $(BUILD)/rbcp_source
	python3 tools/screens.py $(ASSETS) $@

# $(1) is the image and $(2) a source file.
define OBJECT_RULE

$(BUILD)/$(1)/$(notdir $(2:.s=.o)): $(2) $(DEPS)
	@mkdir -p $$(dir $$@)
	$(AS) --create-dep $$(@:.o=.d) --cpu 6502 $(INCLUDES) --bin-include-dir $(BUILD) $(ASFLAGS_$(1)) $$< -o $$@

endef

# The RBCP library is an archive, so only the commands in use are linked.
define IMAGE_RULES

$(foreach s,$(SRCS) $(RBCP_SRCS),$(call OBJECT_RULE,$(1),$(s)))

$(BUILD)/$(1)/rbcp.lib: $(patsubst %.s,$(BUILD)/$(1)/%.o,$(notdir $(RBCP_SRCS)))
	@rm -f $$@
	ar65 a $$@ $$^

$(BUILD)/$(1)/dm_ram.bin: $(patsubst %.s,$(BUILD)/$(1)/%.o,$(notdir $(SRCS))) $(BUILD)/$(1)/rbcp.lib c64_dm_ram.cfg
	$(LD) -C c64_dm_ram.cfg $$(filter %.o,$$^) $(BUILD)/$(1)/rbcp.lib -o $$@ \
	      -m $(BUILD)/$(1)/map.txt -Ln $(BUILD)/$(1)/labels.txt

$(BUILD)/$(1)/image2.bin: $(BUILD)/$(1)/dm_ram.bin $(TOOLS)
	python3 ../6502/tools/image2.py image $(BUILD)/$(1)/map.txt $$< \
	        $(BUILD)/$(1)/dm_main.bin $$@ $(BUILD)/$(1)/dm_build.inc

$(BUILD)/$(1)/dm_packed.bin: $(BUILD)/$(1)/image2.bin
	python3 ../6502/tools/pack.py $$@ $(BUILD)/$(1)/dm_main.bin

$(BUILD)/$(1)/boot.o: src/boot.s $(BUILD)/$(1)/dm_packed.bin $(DEPS)
	$(AS) --create-dep $$(@:.o=.d) --cpu 6502 $(INCLUDES) -I $(BUILD)/$(1) --bin-include-dir $(BUILD)/$(1) \
	      $(ASFLAGS_$(1)) $$< -o $$@

$(BUILD)/c64_dm_$(1).bin: $(BUILD)/$(1)/boot.o c64_dm_$(1).cfg
	$(LD) -C c64_dm_$(1).cfg $$< -o $$@ -m $(BUILD)/$(1)/map_rom.txt
	@echo "Output: $$@ ($$$$(wc -c < $$@ | tr -d ' ') bytes)"
	$(if $(filter combined,$(1)),,cp $(BUILD)/$(1)/image2.bin $(BUILD)/c64_dm_image2.bin)
	@python3 ../6502/tools/image2.py free c64_dm_$(1).bin $(BUILD)/$(1)/map_rom.txt \
	        FFFA $(if $(filter combined,$(1)),$(BUILD)/$(1)/image2.bin,$(BUILD)/c64_dm_image2.bin) \
	        "code, with a 1581's track in the buffer=$(BUILD)/$(1)/map.txt:BUFFER:$(RAM_CODE_END)"

endef

$(foreach s,$(IMAGES),$(eval $(call IMAGE_RULES,$(s))))

clean:
	rm -rf $(BUILD)

-include $(shell find $(BUILD) -name '*.d' 2>/dev/null)
