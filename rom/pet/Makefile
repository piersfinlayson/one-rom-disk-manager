# Makefile — the PET disk manager
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
#
# Four 4KB images for each of the sockets One ROM can go in: the kernal's, $9000 and $A000.
# src/boot.s describes image 1 and tools/images.py the others.
#
# This builds copies of the shared files.  Each copy's code goes in the segments of the image it
# is for.

AS       = ca65
LD       = ld65

include ../../rbcp.mk

RBCP_6502 = $(RBCP)/reference/host/6502
BUILD     = build
S         = $(BUILD)/src
SOCKETS   = f000 9000 a000
SOCKET_f000 = 240
SOCKET_9000 = 144
SOCKET_a000 = 160

INCLUDES  = -I $(S) -I . -I src -I ../6502 -I ../cbm-8bit -I ../cbm-8bit/pet \
            -I $(RBCP_6502)/rbcp -I $(RBCP_6502)/common

SRCS      = ../6502/dm_module.s src/plat.s src/screen.s ../cbm-8bit/dm_display.s src/command.s $(S)/dm_drives.s \
            ../cbm-8bit/dos.s ../cbm-8bit/ieee488.s $(S)/ieee488_id.s $(S)/dm_proto.s $(S)/dm_frame.s $(S)/dm_pipe.s \
            $(S)/dm_crc.s $(S)/dm_suspend.s ../cbm-8bit/dm_versions.s ../6502/dm_module_slot.s \
            src/load.s src/last.s $(S)/dm_module_ram.s ../6502/dm_status.s $(RBCP_6502)/common/rbcp_recover.s
CMD_SRCS  = $(addprefix $(S)/,slot_poke.s slot_poke_knock.s exit_cmd_resp_ack.s exit_cmd_resp_restore.s \
            get_served_slot_info.s get_pipe_capability.s get_pipe_info.s pipe_read.s pipe_write.s)
RBCP_SRCS = $(RBCP_6502)/rbcp/rbcp_core.s $(filter-out $(addprefix %/,get_pipe_capability.s get_pipe_info.s pipe_read.s pipe_write.s),$(wildcard $(RBCP_6502)/rbcp/cmd/*.s)) $(CMD_SRCS)

DEPS      = rbcp_config.s dm_config.s cbm_config.s src/plat_defs.s src/screen_defs.s \
            $(addprefix ../6502/,dm_defs.s vars.s dm_caps.s dm_module_info.s dm_request.s dm_set_bits.s dm_transfer_check.s dm_run_start.s dm_elapsed.s dm_progress_send.s dm_hello.s dm_module_defs.s dm_module_load.s \
            dm_other_slot.s dm_suspend_check.s dm_suspend_defs.s) $(addprefix ../cbm-8bit/,dm_drive_list.s dm_drive_failed.s dm_drives_defs.s dm_transfer.s dm_request_check.s) \
            ../cbm-8bit/dos_defs.s ../cbm-8bit/bus_defs.s \
            ../cbm-8bit/drv_defs.s ../cbm-8bit/pet/ieee488_pins.s ../6502/unpack.s $(S)/rbcp_segment.s

# The segments of the shared files' image 2 are the requests' here, and the drives' in
# dm_drives.s.
REQUESTS  = sed -e 's/"IMG2CODE"/"REQ_CODE"/' -e 's/"IMG2DATA"/"REQ_DATA"/' -e 's/DM_SERVED_CODE$$/"REQ_CODE"/' \
            -e 's/DM_ENTRY_CODE$$/"REQ_CODE"/'

.PHONY: all

.DELETE_ON_ERROR:

all: $(patsubst %,$(BUILD)/pet_dm_%_image1.bin,$(SOCKETS))

$(S)/dm_drives.s: ../cbm-8bit/dm_drives.s
	@mkdir -p $(S)
	sed -e 's/"IMG2CODE"/CONFIG_CBM_CODE/' -e 's/"IMG2DATA"/CONFIG_CBM_DATA/' -e 's/"ROMCODE"/CONFIG_CBM_CODE/' \
	    -e 's/DM_SERVED_CODE$$/CONFIG_CBM_CODE/' -e 's/DM_ENTRY_CODE$$/CONFIG_CBM_CODE/' -e 's/DM_ENTRY_CODE_2$$/CONFIG_CBM_CODE/' $< > $@

$(S)/dm_suspend.s: ../6502/dm_suspend.s
	@mkdir -p $(S)
	$(REQUESTS) -e 's/"ROMCODE"/"REQ_CODE"/' $< | sed -e 's/REQ_CODE/SCR_CODE/' -e 's/REQ_DATA/SCR_DATA/' > $@

$(S)/dm_proto.s $(S)/dm_frame.s $(S)/dm_pipe.s $(S)/dm_crc.s: $(S)/%.s: ../6502/%.s
	@mkdir -p $(S)
	$(REQUESTS) $< > $@

$(S)/dm_module_ram.s: ../6502/dm_module_ram.s
	@mkdir -p $(S)
	cp $< $@

$(CMD_SRCS) $(S)/rbcp_segment.s: $(S)/%.s: ../6502/rbcp/%.s
	@mkdir -p $(S)
	$(REQUESTS) $< > $@

# This is in image 2, to leave room in image 3 for the routines of other drives.
$(S)/ieee488_id.s: ../cbm-8bit/ieee488_id.s
	@mkdir -p $(S)
	sed -e 's/CONFIG_CBM_CODE/"REQ_CODE"/' -e 's/CONFIG_CBM_DATA/"REQ_DATA"/' $< > $@

# $(1) is the socket and $(2) a source file.
define OBJECT_RULE

$(BUILD)/$(1)/$(notdir $(2:.s=.o)): $(2) $(DEPS)
	@mkdir -p $$(dir $$@)
	$(AS) --cpu 6502 $(INCLUDES) -D SOCKET=$(SOCKET_$(1)) $$< -o $$@

endef

# The RBCP library is an archive, so only the commands in use are linked.
define IMAGE_RULES

$(foreach s,$(SRCS) $(RBCP_SRCS),$(call OBJECT_RULE,$(1),$(s)))

$(BUILD)/$(1)/rbcp.lib: $(patsubst %.s,$(BUILD)/$(1)/%.o,$(notdir $(RBCP_SRCS)))
	ar65 r $$@ $$^

$(BUILD)/$(1)/pet_dm_ram.cfg: pet_dm_ram.cfg
	@mkdir -p $$(dir $$@)
	sed -e 's/SOCKET00/$(SOCKET_$(1)) * 256/' -e 's,OUT,$(BUILD)/$(1),' $$< > $$@

$(BUILD)/$(1)/dm_ram.bin: $(patsubst %.s,$(BUILD)/$(1)/%.o,$(notdir $(SRCS))) $(BUILD)/$(1)/rbcp.lib $(BUILD)/$(1)/pet_dm_ram.cfg
	$(LD) -C $(BUILD)/$(1)/pet_dm_ram.cfg $$(filter %.o,$$^) $(BUILD)/$(1)/rbcp.lib -o $$@ \
	      -m $(BUILD)/$(1)/map.txt -Ln $(BUILD)/$(1)/labels.txt

$(BUILD)/$(1)/dm_main.bin: $(BUILD)/$(1)/dm_ram.bin tools/images.py
	python3 -B tools/images.py split $(BUILD)/$(1)/map.txt $(BUILD)/$(1)/labels.txt $$< $$@ $(BUILD)/$(1)/dm_build.inc \
	        $(foreach n,2 3 4,$(BUILD)/pet_dm_$(1)_image$(n).bin)

$(BUILD)/$(1)/dm_packed.bin: $(BUILD)/$(1)/dm_main.bin
	python3 -B ../6502/tools/pack.py $$@ $$<

$(BUILD)/$(1)/boot.o: src/boot.s src/hardware.s src/images.s $(BUILD)/$(1)/dm_packed.bin $(DEPS)
	$(AS) --cpu 6502 $(INCLUDES) -D SOCKET=$(SOCKET_$(1)) -I $(BUILD)/$(1) --bin-include-dir $(BUILD)/$(1) $$< -o $$@

$(BUILD)/pet_dm_$(1)_image1.bin: $(BUILD)/$(1)/boot.o pet_dm_$(1).cfg
	$(LD) -C pet_dm_$(1).cfg $$< -o $$@ -m $(BUILD)/$(1)/map_rom.txt
	@echo "Output: $$@ ($$$$(wc -c < $$@ | tr -d ' ') bytes)"
	@python3 -B tools/images.py free $(BUILD)/$(1)/map_rom.txt $(BUILD)/$(1)/map.txt $(BUILD)/$(1)/dm_main.bin \
	        $(foreach n,2 3 4,$(BUILD)/pet_dm_$(1)_image$(n).bin)

endef

$(foreach s,$(SOCKETS),$(eval $(call IMAGE_RULES,$(s))))
