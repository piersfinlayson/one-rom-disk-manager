# Makefile — Commodore drive code and its test
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
#
# Each ROM assembles iec.s and dos.s with its own cbm_config.s.  This
# builds them into the test program, one image for each machine.

AS       = ca65
LD       = ld65

BUILD    = build
MACHINES = c64 vic20

DEPS     = bus_defs.s dos_defs.s ../6502/vars.s test/cbm_config.s test/copy.s
OBJS     = plat.o drive_test.o iec.o dos.o dos_text.o

.PHONY: all clean test times

all: $(patsubst %,$(BUILD)/drive_test_%.bin,$(MACHINES))

# $(1) is the machine.
define MACHINE_RULES

$(BUILD)/$(1)/%.o: %.s $(DEPS) $(1)/iec_pins.s
	@mkdir -p $$(dir $$@)
	$(AS) --cpu 6502 -I $(1) -I ../6502 -I test $$< -o $$@

$(BUILD)/$(1)/%.o: test/%.s $(DEPS)
	@mkdir -p $$(dir $$@)
	$(AS) --cpu 6502 -I . -I ../6502 -I test $$< -o $$@

$(BUILD)/$(1)/%.o: test/$(1)/%.s $(DEPS)
	@mkdir -p $$(dir $$@)
	$(AS) --cpu 6502 -I . -I ../6502 -I test $$< -o $$@

$(BUILD)/drive_test_$(1).bin: $(addprefix $(BUILD)/$(1)/,$(OBJS)) test/$(1)/drive_test.cfg
	$(LD) -C test/$(1)/drive_test.cfg $$(filter %.o,$$^) -o $$@ \
	      -m $(BUILD)/$(1)/map.txt -Ln $(BUILD)/$(1)/labels.txt
	@echo "Output: $$@ ($$$$(wc -c < $$@) bytes)"

endef

$(foreach m,$(MACHINES),$(eval $(call MACHINE_RULES,$(m))))

# ROMS is the directory of ROM files, which aren't in this repository.
# TARGET is one of the machines in test/run.sh, and the default is all.
test: all
	@[ -n "$(ROMS)" ] || { echo "usage: make test ROMS=<rom-dir> [TARGET=c64|c64p|vic20|vic20p]" >&2; exit 1; }
	@CBM_TARGET=$(TARGET) test/run.sh "$(ROMS)"

times: all
	@[ -n "$(ROMS)" ] || { echo "usage: make times ROMS=<rom-dir> [TARGET=c64|c64p|vic20|vic20p]" >&2; exit 1; }
	@CBM_TARGET=$(TARGET) CBM_TIMES=1 test/run.sh "$(ROMS)"

clean:
	rm -rf $(BUILD)
