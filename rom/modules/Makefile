# Makefile — the modules or-dm loads into the 8-bit Disk Manager ROMs
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
#
# Requires cc65 and Python 3.  Each module's files go into client/modules/<name>/,
# which client/build.rs reads.

BUILD    = build
OUT      = ../../client/modules

HELPER   = $(wildcard cbm/* helper/*.s helper/*.inc helper/*.py helper/drive/*) module.inc module.py
HELPER_SYSTEMS = c64 vic20

# The first page of the module's RAM
PAGE_c64   = 0x74
PAGE_vic20 = 0x24

HELPER1581 = $(wildcard cbm/* helper1581/* helper1581/drive/*) module.inc module.py

.PHONY: all clean
.SECONDARY:

all: $(OUT)/map/c64.bin $(foreach s,$(HELPER_SYSTEMS),$(OUT)/helper/$(s).bin $(OUT)/helper/$(s).sets) $(OUT)/helper1581/c64.bin

# One run writes the file of every system.
$(OUT)/map/c64.bin: map/map.s module.inc module.py
	python3 -B module.py map/map.s . $(OUT)/map

$(OUT)/helper1581/c64.bin: $(HELPER1581)
	python3 -B helper1581/build.py $(BUILD)/helper1581
	python3 -B module.py helper1581/helper1581.s . $(OUT)/helper1581

$(BUILD)/helper_%.s: $(HELPER)
	@mkdir -p $(BUILD)
	python3 -B helper/build.py $(BUILD)/$* $* $(PAGE_$*) -
	python3 -B helper/one_file.py $* $(BUILD)/$* $@

$(OUT)/helper/%.bin: $(BUILD)/helper_%.s module.inc module.py
	python3 -B module.py $< . $(OUT)/helper

$(OUT)/helper/%.sets: helper/%.sets
	@mkdir -p $(OUT)/helper
	cp $< $@

clean:
	rm -rf $(BUILD)
