#!/bin/sh
# scripts/cache_trim.sh against a scratch repo. `zig build test` runs it
# everywhere but Windows. Nothing of this repo is touched: the script is
# copied into a scratch directory and trims the cache there.
#
# The build it must not trim under is faked: a symlink to bash named
# `maker`, run from the scratch repo, which `pgrep -x maker` finds by that
# name as it finds Zig 0.17's. Not a symlink to sleep: where coreutils is
# one program that is told which tool to be by the name it is run as
# (uutils, Ubuntu's since 25.10), run as `maker` it is none of them and
# exits. And a `pgrep` of this test's own goes first
# on the PATH, which finds no `zig` whatever the machine is building: a
# build is between compiles for as long as its tests run, and a trim that
# asks for the maker only after finding a compile empties the cache under
# it.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/zigvet-trim.XXXXXX")" && pwd -P)
maker=
cleanup() {
	[ -z "$maker" ] || kill "$maker" 2>/dev/null || true
	rm -rf "$work"
}
trap cleanup EXIT

fails=0
check() { # what, wanted, got
	if [ "$2" != "$3" ]; then
		echo "cache_trim_test: $1: wanted $2, got $3" >&2
		fails=$((fails + 1))
	fi
}
# The scratch repo's cache, a file in it.
fill() {
	mkdir -p "$work/repo/.zig-cache/o"
	echo built >"$work/repo/.zig-cache/o/a"
}
cached() { # whether the cache is there
	if [ -d "$work/repo/.zig-cache" ]; then echo yes; else echo no; fi
}
trim() { # arguments of cache_trim.sh; prints its exit status
	code=0
	PATH="$work/bin:$PATH" "$work/repo/scripts/cache_trim.sh" "$@" >"$work/out" 2>&1 || code=$?
	echo "$code"
}

mkdir -p "$work/repo/scripts" "$work/bin"
cp "$here/cache_trim.sh" "$work/repo/scripts/"
real_pgrep=$(command -v pgrep)
cat >"$work/bin/pgrep" <<EOF
#!/bin/sh
if [ "\$*" = "-x zig" ]; then exit 1; fi
exec "$real_pgrep" "\$@"
EOF
chmod +x "$work/bin/pgrep"

# Under the cap: kept.
fill
check "under the cap, exit" 0 "$(trim)"
check "under the cap, cache left" yes "$(cached)"
check "ZIG_CACHE_CAP_GB under the cap, exit" 0 "$(ZIG_CACHE_CAP_GB=1 trim)"
check "ZIG_CACHE_CAP_GB under the cap, cache left" yes "$(cached)"

# A cap that is no number: refused, kept.
check "a cap of 'x', exit" 64 "$(trim x)"
check "a cap of 'x', cache left" yes "$(cached)"

# A build running in the repo, between compiles: refused, kept.
ln -s "$(command -v bash)" "$work/repo/maker"
(cd "$work/repo" && exec ./maker -c 'while :; do sleep 1; done') &
maker=$!
seen=no
tries=0
while [ "$tries" -lt 50 ]; do
	if pgrep -x maker | grep -qx "$maker"; then
		seen=yes
		break
	fi
	tries=$((tries + 1))
	sleep 0.1
done
check "the fake build, seen by pgrep -x maker" yes "$seen"
check "a build running, exit" 2 "$(trim 0)"
check "a build running, cache left" yes "$(cached)"
kill "$maker"
wait "$maker" 2>/dev/null || true
maker=

# No build, a cap of 0: emptied.
check "a cap of 0, exit" 0 "$(trim 0)"
check "a cap of 0, cache left" no "$(cached)"

# Nothing to trim.
check "no cache, exit" 0 "$(trim 0)"

# The argument goes before the variable.
fill
check "an argument of 0 over ZIG_CACHE_CAP_GB, exit" 0 "$(ZIG_CACHE_CAP_GB=8 trim 0)"
check "an argument of 0 over ZIG_CACHE_CAP_GB, cache left" no "$(cached)"

if [ "$fails" -ne 0 ]; then
	echo "cache_trim_test: $fails failed; the last run printed: $(cat "$work/out")" >&2
	exit 1
fi
