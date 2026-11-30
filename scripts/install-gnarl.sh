#!/usr/bin/env bash
# Puts gnarl (github.com/kmoneil/gnarl) on a GitHub Actions runner's PATH,
# for the complexity check `zig build test` runs. One release, pinned with
# the checksum of each binary a runner here uses, so a new gnarl release
# cannot fail an unchanged commit: moving to one means changing the version
# and the sums here, the release complexity.zon's .gnarl names, and
# complexity.baseline if its counting changed. gnarl --check refuses to run,
# naming both releases, when the gnarl on the PATH counts otherwise than the
# one .gnarl names, or is newer. Locally, install gnarl from its release or
# `brew install kmoneil/tap/gnarl`.
#
#   scripts/install-gnarl.sh
#
# Reads RUNNER_OS, RUNNER_ARCH, RUNNER_TEMP and GITHUB_PATH, which every
# runner sets. Exit status: 0 when gnarl is installed and runs, 1 when the
# download does not match its checksum or does not run, 2 on a runner with
# no binary pinned here.
set -euo pipefail

version=v0.10.0

case "${RUNNER_OS}-${RUNNER_ARCH}" in
Linux-X64)
	asset=gnarl-linux-amd64
	sum=7e3fa887e7ca6959a5c7667f832a3bbda9e91b3267aab2aa60ef2b906cb97078
	;;
macOS-ARM64)
	asset=gnarl-darwin-arm64
	sum=592ebe8ca81df21aa6cc36fb3f9f823320578ebaf34f42456611f5e0b84db3ba
	;;
Windows-X64)
	asset=gnarl-windows-amd64.exe
	sum=daccd45da45ebdbd17f084dbc0d857c283c3cf148339ec69ccd61d54f9f1bcad
	;;
*)
	echo "install-gnarl: no gnarl binary pinned for ${RUNNER_OS}-${RUNNER_ARCH}" >&2
	exit 2
	;;
esac

# Its own directory, so nothing else in RUNNER_TEMP lands on the PATH.
dir="${RUNNER_TEMP}/gnarl"
mkdir -p "$dir"
bin="$dir/gnarl"
if [ "$RUNNER_OS" = Windows ]; then bin="$bin.exe"; fi

# Retried: a release download can fail and then work seconds later (the
# zigvet 0.47.0 release gate's first run got an HTTP 618), and --retry
# alone retries only the errors curl knows as passing. The checksum below
# still decides what is kept.
curl -fsSL --retry 4 --retry-all-errors --retry-delay 3 -o "$bin" "https://github.com/kmoneil/gnarl/releases/download/${version}/${asset}"
# Hashed from stdin: given a path with a backslash in it, as RUNNER_TEMP is
# on Windows, sha256sum escapes the name and starts its line with a `\`.
if command -v sha256sum >/dev/null; then
	got=$(sha256sum <"$bin")
else
	got=$(shasum -a 256 <"$bin")
fi
got=${got%% *}
if [ "$got" != "$sum" ]; then
	echo "install-gnarl: $asset $version has checksum $got, not $sum" >&2
	exit 1
fi
chmod +x "$bin"
"$bin" --version
echo "$dir" >>"$GITHUB_PATH"
