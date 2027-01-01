# Makefile — the RBCP repo's reliability meter for a PET's kernal, $9000 and $A000 sockets
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

include ../../../../rbcp.mk

HOST      = $(RBCP)/reference/host/6502
BUILD     = ../../build/meter
PET       = ../..
INCLUDES  = -I . -I $(HOST)/stress -I $(HOST)/common -I $(HOST)/rbcp -I $(PET)/../6502 -I $(PET)/src
SRCS      = plat.s $(addprefix $(HOST)/stress/,stress.s display.s report.s ratio.s session.s) \
            $(HOST)/common/rbcp_recover.s
RBCP_SRCS = $(HOST)/rbcp/rbcp_core.s $(wildcard $(HOST)/rbcp/cmd/*.s)
DEPS      = plat_defs.s rbcp_config.s $(PET)/src/hardware.s

.PHONY: all

.DELETE_ON_ERROR:

all: $(BUILD)/pet_meter_f000.bin $(BUILD)/pet_meter_9000.bin $(BUILD)/pet_meter_a000.bin

# $(1) is the socket, $(2) its first page and $(3) a source file.
define OBJECT_RULE

$(BUILD)/$(1)/$(notdir $(3:.s=.o)): $(3) $(DEPS)
	@mkdir -p $$(dir $$@)
	ca65 --cpu 6502 $(INCLUDES) -D SOCKET=$(2) $$< -o $$@

endef

define IMAGE_RULES

$(foreach s,$(SRCS) $(RBCP_SRCS),$(call OBJECT_RULE,$(1),$(2),$(s)))

$(BUILD)/$(1)/rbcp.lib: $(patsubst %.s,$(BUILD)/$(1)/%.o,$(notdir $(RBCP_SRCS)))
	ar65 r $$@ $$^

$(BUILD)/$(1)/meter.bin: $(patsubst %.s,$(BUILD)/$(1)/%.o,$(notdir $(SRCS))) $(BUILD)/$(1)/rbcp.lib meter_ram.cfg
	ld65 -C meter_ram.cfg $$(filter %.o,$$^) $(BUILD)/$(1)/rbcp.lib -o $$@ -m $(BUILD)/$(1)/map.txt
	python3 -B $(PET)/../6502/tools/pack.py $(BUILD)/$(1)/meter_packed.bin $$@
	echo "METER_LENGTH = $$$$(wc -c < $$@ | tr -d ' ')" > $(BUILD)/$(1)/meter.inc

$(BUILD)/pet_meter_$(1).bin: boot.s $(BUILD)/$(1)/meter.bin $(PET)/pet_dm_$(1).cfg
	ca65 --cpu 6502 $(INCLUDES) -I $(BUILD)/$(1) --bin-include-dir $(BUILD)/$(1) -D SOCKET=$(2) $$< -o $(BUILD)/$(1)/boot.o
	ld65 -C $(PET)/pet_dm_$(1).cfg $(BUILD)/$(1)/boot.o -o $$@
	@echo "Output: $$@ ($$$$(wc -c < $$@ | tr -d ' ') bytes)"

endef

$(eval $(call IMAGE_RULES,f000,240))
$(eval $(call IMAGE_RULES,9000,144))
$(eval $(call IMAGE_RULES,a000,160))
