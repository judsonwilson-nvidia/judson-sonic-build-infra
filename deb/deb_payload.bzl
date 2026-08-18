"""Consume a pre-built `.deb` (one Make built, or one fetched outside Bazel) as image content.

This is the seam for a **staged** migration: a container can be assembled by Bazel while
one of its payloads is still produced by the legacy Make flow. It is deliberately not a
way to install a deb -- no maintainer scripts run, and nothing touches the dpkg database.
See `dpkg_status`/`dpkg_statusd` in rules_distroless for that half.

Why a genrule and not a repository rule:

  * rules_distroless has no public rule for a *local* prebuilt deb. Its `deb_import`
    (apt/private/deb_import.bzl) is private, is a `repository_rule`, and takes `urls`
    rather than a label -- so it is both fetch-time and impossible to `select()`.
  * A genrule is a regular rule, so its input may be `select()`ed on the target CPU --
    which is necessary, because a deb filename embeds its Debian architecture. (The
    `select()` goes in an `alias` that is passed as `deb`; genrule's `srcs` cannot hold a
    select inside a list.) A repository rule could not be configured this way at all.

Why the output is an uncompressed `.tar`: rules_oci 2.2.6 accepts only
`.tar .tgz .tar.gz .tzst .tar.zst` in `oci_image.tars`, and Debian debs ship
`data.tar.xz`. Emitting plain `.tar` also keeps the payload byte-comparable against the
contents of the equivalent Make-built image.
"""

_TAR_TOOLCHAIN = "@tar.bzl//tar/toolchain:type"

# bsdtar reads `ar` archives natively and decompresses inner members transparently, so
# both halves of a deb are reachable without a separate `ar` or `xz` tool.
#
# The cardinality guard is not decoration. The usual way to name a Make-built deb is a
# glob (the filename embeds a version), and a glob must be declared `allow_empty = True`
# when only one architecture's deb exists in a given build tree. That makes "Make has not
# built it yet" indistinguishable from "no such package" at load time -- and an empty
# `srcs` here would otherwise produce a silently EMPTY layer rather than an error.

# MERGED-/usr REMAP. Debian has shipped /bin, /sbin, /lib* as symlinks into /usr since
# bullseye, and every SONiC base image is built that way. Debhelper still emits legacy
# top-level paths in some debs -- lldpd's data.tar carries `./lib/systemd/system/lldpd.service`.
#
# When dpkg unpacks such a path it follows the existing symlink, so the file lands in
# /usr/lib and the symlink survives. An OCI layer does NOT: extracting a `lib/...` entry
# over a symlinked /lib REPLACES the symlink with a real directory, so everything the base
# had under /usr/lib stops being reachable via /lib. Measured on docker-lldp: /lib became a
# directory containing only `systemd`, and /lib/x86_64-linux-gnu/libc.so.6 vanished. The
# image still ran -- the loader uses /usr/lib and /lib64 -- which is exactly what makes it
# dangerous, since anything with a hardcoded /lib path breaks with no build-time signal.
#
# Rewriting the entries reproduces dpkg's effective placement and leaves the symlink alone.
_MERGED_USR_DIRS = [
    "bin",
    "lib",
    "lib32",
    "lib64",
    "libx32",
    "sbin",
]

# The trailing S means "do not apply this substitution to symlink targets" -- without it
# bsdtar also rewrites a symlink whose target string happens to start with ./lib/, silently
# repointing it. Names and hardlink targets are still remapped, which is what we want.
# (rules_distroless' own mergedusr transform in apt/private/deb_postfix.bzl omits S and so
# carries that latent bug; this is deliberately stricter.)
#
# The BARE legacy directory entry (`./lib/` with nothing after it) is DROPPED rather than
# remapped, by substituting it to the empty string -- libarchive skips an entry whose
# substituted name is empty.
#
# It used to be remapped along with everything else, with a comment claiming the resulting
# duplicate `./usr/lib/` entry was harmless because "the later one simply wins". That claim
# was wrong, and cost a whole-image build: a deb that ships BOTH `./lib/` and `./usr/lib/`
# -- lldpd does -- then produces a layer containing `./usr/lib` twice, and while the host's
# `docker load` accepts it, the docker inside the target rootfs rejects the image outright
# with "duplicates of file paths not supported". That aborts
# `make target/sonic-aspeed-arm64.bin` at the point it loads the container.
#
# Dropping only the bare legacy entry is deliberately surgical:
#   * the legacy directory must not survive under its own name, or it recreates the
#     symlink-clobbering entry this whole transform exists to prevent;
#   * its CONTENTS still remap into ./usr/, because the delete pattern is anchored with `$`
#     and so cannot match `./lib/systemd/...`;
#   * the deb's own `./usr/lib/` entry is left alone, so a deb with no legacy directories --
#     bmcweb and sonic-dbus-bridge, verified byte-identical before and after -- is completely
#     unaffected.
#
# Order matters: the delete rules come first, and bsdtar applies -s rules in order with the
# first match winning, so the bare entry is deleted instead of being remapped.
_DELETE_LEGACY_DIR_FLAGS = " ".join([
    r"-s ',^\./{d}/$$,,'".format(d = d)
    for d in _MERGED_USR_DIRS
])

_REMAP_FLAGS = _DELETE_LEGACY_DIR_FLAGS + " " + " ".join([
    r"-s ',^\./{d}/,./usr/{d}/,S'".format(d = d)
    for d in _MERGED_USR_DIRS
])

# `pipefail` is load-bearing: the extraction is a pipeline, and without it a first-stage
# failure (a corrupt deb, or a deb with no such inner member) is masked by the second
# stage's exit 0 -- producing a valid but EMPTY 1024-byte tar, i.e. a silently empty image
# layer. The cardinality guard below only covers the wrong number of input FILES.
_EXTRACT_CMD = """set -euo pipefail
n=$$(set -- $(SRCS); echo $$#)
if [ "$$n" != 1 ]; then
  echo "{rule}: expected exactly 1 .deb, got $$n: $(SRCS)" >&2
  echo "  0 means Make has not built it yet -- the consuming .mk must list the deb in" >&2
  echo "  its _BAZEL_DEBS so slave.mk orders it before Bazel runs." >&2
  echo "  >1 means a stale deb from an older version is still in target/debs/." >&2
  exit 1
fi
$(BSDTAR_BIN) -xOf $(SRCS) '{member}' \
  | $(BSDTAR_BIN) --format gnutar --numeric-owner {remap} -cf $@ @-
"""

def deb_payload(name, deb, **kwargs):
    """Extract a `.deb`'s `data.tar.*` as an uncompressed `.tar` suitable for `oci_image.tars`.

    Entry metadata (ownership, modes, setuid bits, symlinks) is copied through as-is by
    bsdtar's `@archive` form, so the payload lands in the image exactly as `dpkg` would
    have unpacked it.

    Args:
        name: name of the resulting target; the output is `<name>.tar`.
        deb: label of a single `.deb`, or of a `filegroup`/`alias` resolving to exactly one
            file; anything else is a build-time error. This must be a LABEL, not a bare
            `select()` -- genrule's `srcs` cannot hold a select inside a list. To vary the
            deb by architecture, put the `select()` in an `alias` and pass that alias here,
            which is what makes the select legal (a repository rule could not do this at
            all).
        **kwargs: additional arguments forwarded to the underlying `genrule`.
    """
    native.genrule(
        name = name,
        srcs = [deb],
        outs = [name + ".tar"],
        cmd = _EXTRACT_CMD.format(
            rule = name,
            member = "data.tar*",
            remap = _REMAP_FLAGS,
        ),
        toolchains = [_TAR_TOOLCHAIN],
        **kwargs
    )

def deb_control(name, deb, **kwargs):
    """Extract a `.deb`'s `control.tar.*` as an uncompressed `.tar`.

    This is what `dpkg_status`/`dpkg_statusd` consume to synthesise dpkg database state,
    so a Make-built deb can be recorded in the image's package list just like an
    apt-resolved one.

    Args:
        name: name of the resulting target; the output is `<name>.tar`.
        deb: label of a single `.deb`; same constraints as `deb_payload`, including that a
            `select()` must be wrapped in an `alias`.
        **kwargs: additional arguments forwarded to the underlying `genrule`.
    """
    native.genrule(
        name = name,
        srcs = [deb],
        outs = [name + ".tar"],
        # No merged-/usr remap: a control archive holds ./control, ./md5sums and the
        # maintainer scripts, not filesystem paths.
        cmd = _EXTRACT_CMD.format(
            rule = name,
            member = "control.tar*",
            remap = "",
        ),
        toolchains = [_TAR_TOOLCHAIN],
        **kwargs
    )
