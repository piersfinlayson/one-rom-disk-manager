# rbcp.mk — fetches the RBCP repo for a ROM build
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
#
# A ROM Makefile includes this file and uses $(RBCP), the path of the RBCP repo.
# It rebuilds its image when $(RBCP_SOURCE) changes.
#
# The build clones the RBCP repo into rbcp/ and checks out RBCP_COMMIT every
# time.  It stops if rbcp/ has local edits.
#
# To use a local copy, which the build doesn't change:
#
#   make RBCP_DIR=<path>
#
# A relative path is relative to the directory make runs in.  RELEASE=1 doesn't
# allow RBCP_DIR.

RBCP_COMMIT := da15e73a38d9e261f18e40e1bd15b8c32a3f7edb
RBCP_URL    := https://github.com/piersfinlayson/rom-bus-control-protocol.git
RBCP_CLONE  := $(dir $(lastword $(MAKEFILE_LIST)))rbcp

ifneq ($(strip $(RBCP_DIR)),)
RBCP := $(abspath $(RBCP_DIR))
else
RBCP := $(RBCP_CLONE)
endif

# make clean doesn't fetch anything.
ifneq ($(filter-out clean,$(or $(MAKECMDGOALS),all)),)

ifneq ($(strip $(RBCP_DIR)),)

ifeq ($(RELEASE),1)
$(error RELEASE=1 doesn't allow RBCP_DIR)
endif
ifeq ($(wildcard $(RBCP)/reference/host),)
$(error $(RBCP) isn't a copy of the RBCP repo)
endif

else

# git uses the repository above rbcp/ when rbcp/ isn't one, so the test is for
# .git.  The clone fails if rbcp/ has other files in it.
ifeq ($(wildcard $(RBCP)/.git),)
$(info Cloning the RBCP repo into $(RBCP) ...)
RBCP_CLONED := $(shell git clone --filter=blob:none $(RBCP_URL) $(RBCP) >&2; echo $$?)
ifneq ($(RBCP_CLONED),0)
$(error Failed to clone the RBCP repo - see the git output above)
endif
endif

ifneq ($(shell git -C $(RBCP) status --porcelain),)
RBCP_EDITS := $(shell git -C $(RBCP) status --short >&2)
$(error $(RBCP) has local edits - see the git output above)
endif

# Checking out RBCP_COMMIT would lose a commit that isn't on a branch.
ifeq ($(shell git -C $(RBCP) for-each-ref --count=1 --contains HEAD),)
$(error $(RBCP) has commits that aren't on a branch)
endif

# The fetch is for a clone made before RBCP_COMMIT last changed.
RBCP_CHECKOUT := $(shell cd $(RBCP) && \
    { GIT_NO_LAZY_FETCH=1 git cat-file -e $(RBCP_COMMIT) 2>/dev/null || git fetch --quiet origin; } >&2 && \
    git -c advice.detachedHead=false checkout --quiet $(RBCP_COMMIT) >&2; echo $$?)
ifneq ($(RBCP_CHECKOUT),0)
$(error Failed to check out RBCP commit $(RBCP_COMMIT) - see the git output above)
endif

endif

# --no-optional-locks stops git status writing to the copy's index.  The test
# for .git is in the shell because make remembers that a file was missing before
# the clone.
ifeq ($(shell test -e $(RBCP)/.git && echo yes),yes)
RBCP_HEAD    := commit $(shell git -C $(RBCP) rev-parse --short HEAD)
RBCP_CHANGES := $(if $(shell git --no-optional-locks -C $(RBCP) status --porcelain),uncommitted changes,no uncommitted changes)
else
RBCP_HEAD    := commit unknown
RBCP_CHANGES := not a git repository
endif
RBCP_SOURCE := $(RBCP), $(RBCP_HEAD), $(RBCP_CHANGES)
$(info RBCP repo: $(RBCP_SOURCE))

endif
