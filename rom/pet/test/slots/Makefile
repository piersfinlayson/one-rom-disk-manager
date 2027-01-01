# Makefile — the PET's test of One ROM's RAM slots, for the kernal's socket
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

include ../../../../rbcp.mk

HOST      = $(RBCP)/reference/host/6502
PET       = ../..
METER     = ../meter
BUILD     = $(PET)/build/slots
INCLUDES  = -I . -I $(METER) -I $(HOST)/stress -I $(HOST)/common \
            -I $(HOST)/rbcp -I $(PET)/../6502 -I $(PET)/src
FLAGS     = --cpu 6502 -D SOCKET=240
SRCS      = $(METER)/plat.s slots.s ../line.s $(HOST)/stress/ratio.s $(HOST)/common/rbcp_recover.s
RBCP_SRCS = $(HOST)/rbcp/rbcp_core.s $(wildcard $(HOST)/rbcp/cmd/*.s)

.PHONY: all

.DELETE_ON_ERROR:

all: $(PET)/build/pet_slots_f000.bin

define OBJECT_RULE

$(BUILD)/$(notdir $(1:.s=.o)): $(1) $(METER)/plat_defs.s $(METER)/rbcp_config.s
	@mkdir -p $(BUILD)
	ca65 $(FLAGS) $(INCLUDES) $$< -o $$@

endef

$(foreach s,$(SRCS) $(RBCP_SRCS),$(eval $(call OBJECT_RULE,$(s))))

$(BUILD)/rbcp.lib: $(patsubst %.s,$(BUILD)/%.o,$(notdir $(RBCP_SRCS)))
	ar65 r $@ $^

$(BUILD)/meter.bin: $(patsubst %.s,$(BUILD)/%.o,$(notdir $(SRCS))) $(BUILD)/rbcp.lib $(METER)/meter_ram.cfg
	ld65 -C $(METER)/meter_ram.cfg $(filter %.o,$^) $(BUILD)/rbcp.lib -o $@ -m $(BUILD)/map.txt -Ln $(BUILD)/labels.txt
	python3 -B $(PET)/../6502/tools/pack.py $(BUILD)/meter_packed.bin $@
	echo "METER_LENGTH = $$(wc -c < $@ | tr -d ' ')" > $(BUILD)/meter.inc

$(PET)/build/pet_slots_f000.bin: $(METER)/boot.s $(BUILD)/meter.bin $(PET)/pet_dm_f000.cfg
	ca65 $(FLAGS) $(INCLUDES) -I $(BUILD) --bin-include-dir $(BUILD) $< -o $(BUILD)/boot.o
	ld65 -C $(PET)/pet_dm_f000.cfg $(BUILD)/boot.o -o $@
	@echo "Output: $@ ($$(wc -c < $@ | tr -d ' ') bytes)"
