# Makefile — the PET's drive test
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

CBM      = ../../cbm-8bit
BUILD    = ../build/test
OBJS     = $(addprefix $(BUILD)/,plat.o drive_test.o ieee488.o ieee488_id.o dos.o dos_text.o)
DEPS     = $(CBM)/bus_defs.s $(CBM)/dos_defs.s ../../6502/vars.s $(CBM)/pet/ieee488_pins.s $(CBM)/test/cbm_config.s
ASFLAGS  = --cpu 6502 -D CONFIG_CBM_IEEE488=1 -I $(CBM) -I $(CBM)/pet -I ../../6502 -I $(CBM)/test

vpath %.s . $(CBM) $(CBM)/test

.PHONY: all clean

all: $(BUILD)/drive_test.prg

$(BUILD)/%.o: %.s $(DEPS)
	@mkdir -p $(BUILD)
	ca65 $(ASFLAGS) $< -o $@

$(BUILD)/drive_test.prg: $(OBJS) drive_test.cfg
	ld65 -C drive_test.cfg $(OBJS) -o $@ -m $(BUILD)/drive_test_map.txt -Ln $(BUILD)/drive_test_labels.txt
	@echo "Output: $@ ($$(wc -c < $@ | tr -d ' ') bytes)"

clean:
	rm -rf $(BUILD)
