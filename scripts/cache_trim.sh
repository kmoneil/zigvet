#!/bin/sh
# Zig keeps every build it has made in .zig-cache and lets none go: a
# build leaves tens of MB there and a run of the tests hundreds, so a
# few days of work can come to tens of GB. This empties the cache once
# it is over a cap. That costs the next build its full time and nothing
# else: the cache holds nothing a build cannot make again.
#
#   scripts/cache_trim.sh        empty .zig-cache when it is over 8 GB
#   scripts/cache_trim.sh 2      ... when it is over 2 GB
#   scripts/cache_trim.sh 0      empty it now
#
# ZIG_CACHE_CAP_GB sets the cap too. scripts/guardcheck.sh and
# scripts/corpus-diff.sh, which build here, run this first; before
# `zig build test` it is run by hand. Not while a build is running.
#
# The whole cache goes and not a part of it: which entries a later build
# still needs is Zig's to know, and it has no command that lets the
# others go.
#
# Exit status: 0 when the cache is kept or emptied, 64 when the cap is
# not a whole number.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cap=${1:-${ZIG_CACHE_CAP_GB:-8}}
case $cap in
'' | *[!0-9]*)
	echo "cache_trim: the cap is a whole number of gigabytes, not '$cap'" >&2
	exit 64
	;;
esac

cache=$root/.zig-cache
if [ ! -d "$cache" ]; then
	echo "cache_trim: no .zig-cache to trim"
	exit 0
fi

kb=$(du -sk "$cache" | cut -f1)
gb=$((kb / 1048576))
if [ "$kb" -le $((cap * 1048576)) ]; then
	echo "cache_trim: .zig-cache is $gb GB, not over the cap of $cap GB: kept"
	exit 0
fi

rm -rf "$cache"
echo "cache_trim: .zig-cache was $gb GB, over the cap of $cap GB: emptied, and the next build is a full one"
