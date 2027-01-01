#!/bin/sh
# ran.sh — prints the sha256 of each image that a test is about to run.
#
# usage: ran.sh <image>...
#
# A2_SHA256 is the sha256 that each has to have, in the same order with a space between, or its first 12 or more
# characters.  It stops if one is different.  Without A2_SHA256 it only prints them.
#
# Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

bad=0
want=$A2_SHA256
for image in "$@"; do
    sum=$(shasum -a 256 "$image" | cut -d ' ' -f 1)
    echo "sha256: $sum $(basename "$image")"
    [ -n "$A2_SHA256" ] || continue
    first=${want%% *}
    want=${want#"$first"}
    want=${want# }
    case $sum in
    "$first"*) [ ${#first} -ge 12 ] || { echo "12 characters or more are required" >&2; bad=1; } ;;
    *) echo "$(basename "$image") isn't $first" >&2; bad=1 ;;
    esac
done
[ -z "$want" ] || { echo "A2_SHA256 has more than the images" >&2; bad=1; }
exit $bad
