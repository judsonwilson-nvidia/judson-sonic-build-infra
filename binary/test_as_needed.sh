#!/usr/bin/env bash
# Assert what an executable's link kept and what it dropped: in observable behaviour first,
# in DT_NEEDED second.
#
# The behavioural half is the one that matters. A DT_NEEDED comparison cannot tell
# "linked the library and kept it" apart from "never linked the library at all" -- both
# produce the same output -- so only running the binary proves a constructor survived.
set -uo pipefail

readelf="${READELF:?"READELF must be set"}"
binary_under_test="${BINARY_UNDER_TEST:?"BINARY_UNDER_TEST must be set"}"
expect_stdout="${EXPECT_STDOUT?"EXPECT_STDOUT must be set"}"
expect_needed="${EXPECT_NEEDED:-}"
forbid_needed="${FORBID_NEEDED:-}"

rc=0
fail() {
  echo "ASSERT FAILED: $*" >&2
  rc=1
}

assert_behaviour() {
  local out status
  out="$("$binary_under_test")"
  status=$?
  if [[ "$status" -ne 0 ]]; then
    fail "$binary_under_test exited $status; ld.so or the program itself refused to run"
    return
  fi
  if [[ "$out" != "$expect_stdout" ]]; then
    fail "stdout was $(printf '%q' "$out"), expected $(printf '%q' "$expect_stdout")"
  fi
}

# The DT_NEEDED entries, one soname per line. -d over --dynamic for the older readelf in
# some sysroots; the "Shared library: [name]" spelling is stable across both.
needed() {
  "$readelf" -d "$binary_under_test" |
    sed -n 's/.*Shared library: \[\(.*\)\]/\1/p'
}

assert_dt_needed() {
  local have soname
  have="$(needed)"
  for soname in $expect_needed; do
    grep -qxF "$soname" <<<"$have" ||
      fail "DT_NEEDED lacks $soname; it has: $(tr '\n' ' ' <<<"$have")"
  done
  for soname in $forbid_needed; do
    grep -qxF "$soname" <<<"$have" &&
      fail "DT_NEEDED still records $soname, which this link was expected to drop"
  done
  return 0
}

run_test() {
  echo "Testing ${1} ..."
  "${1}"
  echo "  done"
}

run_test assert_behaviour
run_test assert_dt_needed

if [[ "$rc" -eq 0 ]]; then
  echo OK
fi
exit "$rc"
