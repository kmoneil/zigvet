#!/usr/bin/env bash
# Puts zigdep (github.com/kmoneil/zigdep) on a GitHub Actions runner's PATH,
# for the check `zig build test` runs: a use of a name the Zig building this
# has deprecated or removed. One release, pinned with the checksum of each
# binary a runner here uses, so a new zigdep release cannot fail an
# unchanged commit: moving to one means changing the version and the sums
# here. It needs no pin elsewhere: what is deprecated is read from the Zig
# the build runs, which build.zig.zon's minimum_zig_version names. Locally,
# install zigdep from its release or `brew install kmoneil/tap/zigdep`.
#
#   scripts/install-zigdep.sh
#
# zigdep has no Windows release yet, so build.zig leaves the check out of
# `zig build test` there and CI does not run this on Windows.
#
# Reads RUNNER_OS, RUNNER_ARCH, RUNNER_TEMP and GITHUB_PATH, which every
# runner sets. Exit status: 0 when zigdep is installed and runs, 1 when the
# download does not match its checksum or does not run, 2 on a runner with
# no binary pinned here.
set -euo pipefail

version=v0.2.0

case "${RUNNER_OS}-${RUNNER_ARCH}" in
Linux-X64)
	asset=zigdep-linux-amd64
	sum=deaffbc3ccbac184835af3d839c736aec0bf1a120dbd663e4783dc1e26784ff0
	;;
macOS-ARM64)
	asset=zigdep-darwin-arm64
	sum=ff1c5008988e4062f3cbcfb654793f3a9fab71e753db5fb7bcf00dfaa304694f
	;;
*)
	echo "install-zigdep: no zigdep binary pinned for ${RUNNER_OS}-${RUNNER_ARCH}" >&2
	exit 2
	;;
esac

# Its own directory, so nothing else in RUNNER_TEMP lands on the PATH.
dir="${RUNNER_TEMP}/zigdep"
mkdir -p "$dir"
bin="$dir/zigdep"

# Retried: a release download can fail and then work seconds later (the
# zigvet 0.47.0 release gate's first run got an HTTP 618), and --retry
# alone retries only the errors curl knows as passing. The checksum below
# still decides what is kept.
curl -fsSL --retry 4 --retry-all-errors --retry-delay 3 -o "$bin" "https://github.com/kmoneil/zigdep/releases/download/${version}/${asset}"
if command -v sha256sum >/dev/null; then
	got=$(sha256sum <"$bin")
else
	got=$(shasum -a 256 <"$bin")
fi
got=${got%% *}
if [ "$got" != "$sum" ]; then
	echo "install-zigdep: $asset $version has checksum $got, not $sum" >&2
	exit 1
fi
chmod +x "$bin"
"$bin" --version
echo "$dir" >>"$GITHUB_PATH"
