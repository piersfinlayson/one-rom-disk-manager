# Makefile — One ROM Disk Manager for the Apple II
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
#
# For a IIe, two 8KB images.  apple2e/rbcp_config.s describes the first.  ../6502/dm_image2.s
# describes image 2.
#
# For a IIe with a numeric keypad, a IIc and a IIc Plus, the same two in one 16KB image.
# combined/rbcp_config.s describes it.
#
# For a II and II+, eight 2KB images.  apple2/rbcp_config.s describes the first, and
# tools/images.py the others.

AS       = ca65
LD       = ld65

include ../../rbcp.mk

RBCP_6502 = $(RBCP)/reference/host/6502
BUILD     = build
TOOLS     = ../6502/tools/image2.py ../6502/tools/pack.py

# DISPLAY=none builds the drive code without the screens, for test/.
DISPLAY   = screens
DISPLAY_screens = src/screen.s ../cbm-8bit/dm_versions.s $(BUILD)/src/dm_display.s
DISPLAY_none = test/no_display.s

# The files tools/screens.py makes the screens from.
AMIGA     = $(RBCP)/reference/host/68k
SCREENS   = ../amiga/assets/font_bar.s ../amiga/assets/adm_title.bin \
            $(AMIGA)/amiga-boot/assets/logo.bin $(AMIGA)/amiga-common/font_8x8.bin

INCLUDES  = -I apple2e -I src -I $(BUILD) -I ../6502 -I $(RBCP_6502)/rbcp -I $(RBCP_6502)/common

# dm_module.s is first, because boot.s jumps to the first byte and the jump table is after it.
SRCS      = ../6502/dm_module.s src/plat.s src/start.s $(DISPLAY_$(DISPLAY)) src/drives.s src/disk.s src/blocks.s \
            ../6502/dm_proto.s ../6502/dm_frame.s ../6502/dm_pipe.s ../6502/dm_crc.s \
            ../6502/dm_suspend.s ../6502/dm_image2.s ../6502/dm_module_ram.s ../6502/dm_status.s \
            $(RBCP_6502)/common/rbcp_recover.s
CMD_SRCS  = $(addprefix ../6502/rbcp/,slot_poke.s slot_poke_knock.s \
            exit_cmd_resp_ack.s exit_cmd_resp_restore.s get_served_slot_info.s get_pipe_capability.s get_pipe_info.s pipe_read.s pipe_write.s)
RBCP_SRCS = $(RBCP_6502)/rbcp/rbcp_core.s $(filter-out $(addprefix %/,get_pipe_capability.s get_pipe_info.s pipe_read.s pipe_write.s),$(wildcard $(RBCP_6502)/rbcp/cmd/*.s)) $(CMD_SRCS)

objects   = $(patsubst %.s,$(BUILD)/obj/%.o,$(notdir $(1)))

MODULE_DEPS = src/module_drives.s $(addprefix ../6502/,dm_defs.s vars.s dm_caps.s dm_hello.s \
            dm_module_defs.s dm_module_load.s dm_module_info.s dm_request.s dm_elapsed.s dm_progress_send.s dm_other_slot.s dm_suspend_check.s dm_suspend_defs.s)

DEPS      = apple2e/rbcp_config.s apple2e/dm_config.s apple2e/a2_config.s src/plat_defs.s src/drv_defs.s \
            src/screen_defs.s $(BUILD)/screens.inc \
            $(MODULE_DEPS) ../6502/unpack.s ../6502/rbcp/rbcp_segment.s $(BUILD)/rbcp_source

.PHONY: all FORCE

# An image that doesn't fit isn't left behind.
.DELETE_ON_ERROR:

all: $(BUILD)/apple2e_dm_image1.bin $(BUILD)/apple2_dm_combined.bin $(BUILD)/apple2_dm_image1.bin

# Changes when the RBCP repo's copy or commit does, or DISPLAY.
$(BUILD)/rbcp_source: FORCE
	@mkdir -p $(BUILD)/obj
	@echo "$(RBCP_SOURCE) $(DISPLAY)" | cmp -s - $@ || echo "$(RBCP_SOURCE) $(DISPLAY)" > $@

$(BUILD)/screens.inc: tools/screens.py ../c64/tools/screens.py $(SCREENS)
	@mkdir -p $(BUILD)
	python3 -B tools/screens.py $(SCREENS) $@

# This is a copy because ca65 looks for an include file beside the source file first, and
# ../cbm-8bit has a drv_defs.s of its own.
$(BUILD)/src/dm_display.s: ../cbm-8bit/dm_display.s
	@mkdir -p $(BUILD)/src
	cp $< $@

# $(1) is a source file.
define OBJECT_RULE

$(call objects,$(1)): $(1) $(DEPS)
	$(AS) --cpu 6502 $(INCLUDES) $$< -o $$@

endef

$(foreach s,$(SRCS) $(RBCP_SRCS),$(eval $(call OBJECT_RULE,$(s))))

# The RBCP library is an archive, so only the commands in use are linked.
$(BUILD)/rbcp.lib: $(call objects,$(RBCP_SRCS))
	ar65 r $@ $^

$(BUILD)/dm_ram.bin: $(call objects,$(SRCS)) $(BUILD)/rbcp.lib apple2e/dm_ram.cfg
	$(LD) -C apple2e/dm_ram.cfg $(filter %.o,$^) $(BUILD)/rbcp.lib -o $@ \
	      -m $(BUILD)/map.txt -Ln $(BUILD)/labels.txt

# The space for the screen is between the two images' code.  trim.py leaves it out of image 1's.
$(BUILD)/apple2e_dm_image2.bin: $(BUILD)/dm_ram.bin $(TOOLS) tools/trim.py
	python3 -B ../6502/tools/image2.py image $(BUILD)/map.txt $< $(BUILD)/dm_main.bin $@ $(BUILD)/dm_build.inc
	python3 -B tools/trim.py $(BUILD)/map.txt $(BUILD)/dm_main.bin $(BUILD)/dm_build.inc $@

$(BUILD)/dm_packed.bin: $(BUILD)/apple2e_dm_image2.bin
	python3 -B ../6502/tools/pack.py $@ $(BUILD)/dm_main.bin

$(BUILD)/obj/boot.o: src/boot.s $(BUILD)/dm_packed.bin $(DEPS)
	$(AS) --cpu 6502 $(INCLUDES) --bin-include-dir $(BUILD) $< -o $@

$(BUILD)/apple2e_dm_image1.bin: $(BUILD)/obj/boot.o apple2e/dm_image1.cfg
	$(LD) -C apple2e/dm_image1.cfg $< -o $@ -m $(BUILD)/map_rom.txt
	@echo "Output: $@ ($$(wc -c < $@ | tr -d ' ') bytes)"
	@python3 -B ../6502/tools/image2.py free apple2e_dm_image1.bin $(BUILD)/map_rom.txt FFFA \
	        $(BUILD)/apple2e_dm_image2.bin "image 1's code=$(BUILD)/map.txt:ROMDATA:2D00" \
	        "a track in dm_buf=$(BUILD)/map.txt:BSS:9700"

# ---------------------------------------------------------------------------
# The 16KB image
# ---------------------------------------------------------------------------

C         = $(BUILD)/combined
C_INCLUDES = -I combined -I src -I $(C) -I $(BUILD) -I ../6502 -I $(RBCP_6502)/rbcp -I $(RBCP_6502)/common
C_SRCS    = $(SRCS) src/own.s

c_objects = $(patsubst %.s,$(C)/obj/%.o,$(notdir $(1)))

C_DEPS    = $(wildcard combined/*.s) $(filter-out apple2e/%,$(DEPS))

# $(1) is a source file.
define C_RULE

$(call c_objects,$(1)): $(1) $(C_DEPS)
	@mkdir -p $(C)/obj
	$(AS) --cpu 6502 $(C_INCLUDES) $$< -o $$@

endef

$(foreach s,$(C_SRCS) $(RBCP_SRCS),$(eval $(call C_RULE,$(s))))

$(C)/rbcp.lib: $(call c_objects,$(RBCP_SRCS))
	ar65 r $@ $^

$(C)/dm_ram.bin: $(call c_objects,$(C_SRCS)) $(C)/rbcp.lib apple2e/dm_ram.cfg
	$(LD) -C apple2e/dm_ram.cfg $(filter %.o,$^) $(C)/rbcp.lib -o $@ -m $(C)/map.txt -Ln $(C)/labels.txt

$(C)/image2.bin: $(C)/dm_ram.bin $(TOOLS) tools/trim.py
	python3 -B ../6502/tools/image2.py image $(C)/map.txt $< $(C)/dm_main.bin $@ $(C)/dm_build.inc
	python3 -B tools/trim.py $(C)/map.txt $(C)/dm_main.bin $(C)/dm_build.inc $@

$(C)/dm_packed.bin: $(C)/image2.bin
	python3 -B ../6502/tools/pack.py $@ $(C)/dm_main.bin

$(C)/obj/boot.o: src/boot.s $(C)/dm_packed.bin $(C_DEPS)
	$(AS) --cpu 6502 $(C_INCLUDES) --bin-include-dir $(C) $< -o $@

$(C)/image1.bin: $(C)/obj/boot.o apple2e/dm_image1.cfg
	$(LD) -C apple2e/dm_image1.cfg $< -o $@ -m $(C)/map_rom.txt

$(BUILD)/apple2_dm_combined.bin: $(C)/image2.bin $(C)/image1.bin
	cat $^ > $@
	@echo "Output: $@ ($$(wc -c < $@ | tr -d ' ') bytes)"
	@python3 -B ../6502/tools/image2.py free "the second half of apple2_dm_combined.bin" $(C)/map_rom.txt FFFA \
	        $(C)/image2.bin "image 1's code=$(C)/map.txt:ROMDATA:2D00" "a track in dm_buf=$(C)/map.txt:BSS:9700"

# ---------------------------------------------------------------------------
# The II and II+
# ---------------------------------------------------------------------------

II        = $(BUILD)/ii
S         = $(II)/src
II_OTHERS = $(foreach n,2 3 4 5 6 7 8,$(BUILD)/apple2_dm_image$(n).bin)
II_INCLUDES = -I apple2 -I src -I $(BUILD) -I $(S) -I ../6502 -I $(RBCP_6502)/rbcp -I $(RBCP_6502)/common

# early.s is first, because boot.s jumps to the first byte.
II_SRCS   = $(addprefix src/ii/,early.s link.s images.s serve.s plat.s small.s modules.s) \
            $(addprefix ../6502/,dm_module.s dm_module_ram.s dm_status.s) $(DISPLAY_$(DISPLAY)) \
            src/drives.s src/disk.s src/blocks.s \
            $(addprefix $(S)/,dm_proto.s dm_frame.s dm_pipe.s dm_crc.s dm_suspend.s rbcp_recover.s)
II_CMDS   = $(notdir $(filter-out %/enter_cmd_resp.s,$(wildcard $(RBCP_6502)/rbcp/cmd/*.s)))
II_RBCP   = $(RBCP_6502)/rbcp/rbcp_core.s $(RBCP_6502)/rbcp/cmd/enter_cmd_resp.s \
            $(addprefix $(S)/,$(II_CMDS) $(notdir $(CMD_SRCS)))

ii_objects = $(patsubst %.s,$(II)/%.o,$(notdir $(1)))

II_DEPS   = $(wildcard apple2/*.s) src/plat_defs.s src/drv_defs.s src/screen_defs.s $(BUILD)/screens.inc \
            $(MODULE_DEPS) ../6502/unpack.s $(S)/rbcp_segment.s \
            $(BUILD)/rbcp_source

# These copies are made by what is in this file, so each depends on it.
#
# Each part of the shared files goes in the image it is for.  Image 1 has only the code that
# loads the others.
$(S)/dm_proto.s $(S)/dm_pipe.s $(S)/dm_suspend.s: $(S)/%.s: ../6502/%.s Makefile
	@mkdir -p $(S)
	sed -e '/^\.code$$/s/.*/.segment "$(II_CODE)"/' -e 's/"ROMCODE"/"$(II_REST)_CODE"/' \
	    -e 's/DM_SERVED_CODE$$/"$(II_REST)_CODE"/' -e 's/DM_ENTRY_CODE$$/"$(II_REST)_CODE"/' \
	    -e 's/"IMG2CODE"/"$(II_REST)_CODE"/' -e 's/"IMG2DATA"/"$(II_REST)_DATA"/' $< > $@

II_CODE   = S2_CODE
II_REST   = S2
$(S)/dm_suspend.s: II_REST = SU

$(S)/dm_crc.s: ../6502/dm_crc.s Makefile
	@mkdir -p $(S)
	sed -e '/^\.code$$/s/.*/.segment "S0_CODE"/' -e 's/"ROMCODE"/"S0_ONCE"/' -e 's/"IMG2CODE"/"S2_CODE"/' $< > $@

$(S)/dm_frame.s: ../6502/dm_frame.s Makefile
	@mkdir -p $(S)
	sed -e 's/"IMG2CODE"/"S2_CODE"/' $< > $@

$(addprefix $(S)/,$(notdir $(CMD_SRCS)) rbcp_segment.s): $(S)/%.s: ../6502/rbcp/%.s Makefile
	@mkdir -p $(S)
	sed -e 's/"IMG2CODE"/"SU_CODE"/' $< > $@

$(addprefix $(S)/,$(II_CMDS)): $(S)/%.s: $(RBCP_6502)/rbcp/cmd/%.s Makefile
	@mkdir -p $(S)
	sed -e 's/^\.code/.segment "S2_CODE"/' -e 's/"\.\.\/rbcp_defs/"rbcp_defs/' $< > $@

# Image 1 uses it, so its variable can't be one that moves.
$(S)/rbcp_recover.s: $(RBCP_6502)/common/rbcp_recover.s Makefile
	@mkdir -p $(S)
	sed -e 's/^\.bss/.segment "LOWBSS"/' -e 's/^\.segment "BSS"/.segment "LOWBSS"/' $< > $@

# $(1) is a source file.
define II_RULE

$(call ii_objects,$(1)): $(1) $(II_DEPS)
	$(AS) --cpu 6502 $(II_INCLUDES) $$< -o $$@

endef

$(foreach s,$(II_SRCS) $(II_RBCP),$(eval $(call II_RULE,$(s))))

$(II)/rbcp.lib: $(call ii_objects,$(II_RBCP))
	ar65 r $@ $^

$(II)/dm_ram.bin: $(call ii_objects,$(II_SRCS)) $(II)/rbcp.lib apple2/dm_ram.cfg
	$(LD) -C apple2/dm_ram.cfg $(filter %.o,$^) $(II)/rbcp.lib -o $@ -m $(II)/map.txt -Ln $(II)/labels.txt

# The same with the variables a page further on, so that images.py can find the bytes that depend on their address.
$(II)/dm_moved.bin: $(II)/dm_ram.bin
	sed 's/start = \$$6098/start = $$6198/' apple2/dm_ram.cfg > $(II)/moved.cfg
	$(LD) -C $(II)/moved.cfg $(call ii_objects,$(II_SRCS)) $(II)/rbcp.lib -o $@

$(II)/dm_main.bin: $(II)/dm_ram.bin $(II)/dm_moved.bin tools/images.py $(TOOLS)
	python3 -B tools/images.py split $(II)/map.txt $(II)/labels.txt $(II)/dm_ram.bin $(II)/dm_moved.bin $@ $(II)/dm_build.inc $(II_OTHERS)

$(II)/dm_packed.bin: $(II)/dm_main.bin
	python3 -B ../6502/tools/pack.py $@ $<

$(II)/boot.o: src/ii/boot.s $(II)/dm_packed.bin $(II_DEPS)
	$(AS) --cpu 6502 -I $(II) $(II_INCLUDES) --bin-include-dir $(II) $< -o $@

$(BUILD)/apple2_dm_image1.bin: $(II)/boot.o apple2/dm_image1.cfg
	$(LD) -C apple2/dm_image1.cfg $< -o $@ -m $(II)/map_rom.txt
	@echo "Output: $@ ($$(wc -c < $@ | tr -d ' ') bytes)"
	@python3 -B tools/images.py free $(II)/map_rom.txt $(II)/map.txt $(II)/dm_main.bin $(II_OTHERS)
