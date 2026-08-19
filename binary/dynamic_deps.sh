#!/usr/bin/env bash
# Emit which of the dynamic libraries offered to an executable's link its DT_NEEDED kept and
# which it dropped. Called by //binary:dynamic_deps.bzl; see there for why this exists.
#
#   dynamic_deps.sh READELF BINARY OUT PARAMS
#
# PARAMS holds one offered .so path per line. Nothing target-identifying goes into the output:
# the golden's filename names the target, and keeping labels out keeps the golden from
# churning when Bazel changes how it renders them.
set -euo pipefail

readelf="${1:?readelf}"
binary="${2:?binary}"
out="${3:?out}"
params="${4:?params}"

# A library is identified by its SONAME, not its filename: the link line often names a
# development symlink (libfoo.so) whose SONAME is what actually lands in DT_NEEDED
# (libfoo.so.1), so comparing filenames would report every such library as dropped.
#
# Not every path on a link line is an ELF object -- a -dev package's libfoo.so is sometimes a
# linker script -- so a readelf failure has to fall back rather than abort the whole action.
soname() {
  local s
  s="$("$readelf" -d "$1" 2>/dev/null | sed -n 's/.*SONAME.*\[\(.*\)\]/\1/p' | head -1)" || s=""
  echo "${s:-$(basename "$1")}"
}

offered="$(mktemp)"
kept="$(mktemp)"
trap 'rm -f "$offered" "$kept"' EXIT

while IFS= read -r so; do
  [ -n "$so" ] || continue
  soname "$so"
done < "$params" | LC_ALL=C sort -u > "$offered"

"$readelf" -d "$binary" |
  sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' |
  LC_ALL=C sort -u > "$kept"

{
  echo "# The dynamic libraries this executable's link was offered, by what DT_NEEDED did"
  echo "# with them. Regenerate by building the sibling _actual target and copying it here."
  echo "#"
  echo "# KEPT: a symbol was referenced, or --as-needed was not in effect for this link."
  echo "# DROPPED: nothing referenced a symbol. A library that needs to be here only for a"
  echo "# constructor, a dlsym lookup or a weak reference is BROKEN by appearing under DROPPED,"
  echo "# silently and at rc=0 -- which is the whole reason this file is reviewed."
  echo "#"
  echo "# Most of DROPPED is not a judgement call. rules_distroless' umbrella cc_library for a"
  echo "# -dev deb contributes every .so in the deb's resolved apt closure, so glibc's gconv"
  echo "# modules and gnutls' padlock.so arrive as link inputs; those are dlopened by path at"
  echo "# runtime and were never meant to be linked. What a reviewer looks for is a REAL"
  echo "# dependency moving from KEPT to DROPPED."
  echo "[KEPT]"
  # A soname can be kept without being offered by deps: the toolchain itself supplies libc,
  # libstdc++ and friends. Report those too rather than silently dropping them from view.
  cat "$kept"
  echo "[DROPPED]"
  LC_ALL=C comm -23 "$offered" "$kept"
} > "$out"
