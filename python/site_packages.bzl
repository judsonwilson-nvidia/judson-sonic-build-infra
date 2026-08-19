"""Extensions to tar.bzl to handle site_packages."""

load("@bazel_skylib//rules:write_file.bzl", "write_file")
load("@rules_python//python:defs.bzl", "PyInfo")
load("@tar.bzl", "tar", _mutate = "mutate")

def _export_pyinfo(ctx):
    files = []
    for dep in ctx.attr.srcs:
        files.append(dep[PyInfo].transitive_sources)
    return DefaultInfo(files = depset([], transitive = files))

export_py_info = rule(
    implementation = _export_pyinfo,
    doc = "Export `PyInfo.transitive_sources` as DefaultInfo.",
    attrs = {
        "srcs": attr.label_list(
            providers = [PyInfo],
        ),
    },
)

def site_packages(name, srcs, mutate = None, strip_prefix = None, **kwargs):
    """Conveninece macro to create a tar with a bunch of python dependencies.

    srcs must export the required files with `PyInfo`.

    Args:
        name: Target name (also used as the name of the tar).
        srcs: List of targets that export `PyInfo` (e.g. `py_library` targets).
        mutate: Not allowed. If you want to use `mutate`, chances are you're better off using `export_py_info` and `tar` directly.
        strip_prefix: Path prefix to strip before the `dist-packages` prefix is applied.

            tar.bzl derives mtree paths with `to_repository_relative_path`, i.e. relative
            to the root of the repository owning the file -- NOT relative to the package
            that declares the `py_library`. So a project whose importable packages live
            under a subdirectory (e.g. sonic-dbsyncd, whose `setup.py` sets
            `package_dir={'lldp_syncd': 'src/lldp_syncd'}`) would otherwise land at
            `/usr/lib/python3/dist-packages/src/lldp_syncd/...`, which is importable as
            nothing. Pass `strip_prefix = "src"` for those.

            Boundary semantics come from tar.bzl's default.awk, which tests
            `index($1, strip_prefix) == 1` -- a STRING prefix, not a path component. So
            `strip_prefix = "src"` strips `src/foo.py`, drops a path that shares no prefix
            at all, and passes `srcother/foo.py` through UNSTRIPPED. Prefer a value that
            cannot collide with a sibling directory name.
        **kwargs: Additional keyword arguments forwarded to the underlying `tar` rule.
    """
    if mutate != None:
        fail("mutate is not allowed in site_packages. If you want to use `mutate`, chances are you're better off using `export_py_info` and `tar` directly.")

    export_py_info(
        name = name + "_info",
        srcs = srcs,
    )
    script_name = name + "_awk"
    write_file(
        name = script_name,
        out = name + ".awk",
        content = """
@include "default"

# Skip install directories that we don't need.
# Keeping these in causes duplicate path conflicts in several versions of docker.
/^(install\\/|install\\/lib\\/|install\\/lib\\/python3.11\\/) uid/ {
  next
}

# Skip the install/bin/ directory entry itself.
/^install\\/bin\\/ / {
  next
}

{
  # Place binaries from install/bin/ under ./usr/bin/.
  if (sub("install/bin/", "./usr/bin/")) {
    # matched and replaced, done
  } else {
    # Remove prefixes for third party dependencies.
    sub("install/lib/python3.11/site-packages/", "");

    # Add everything, first and third party code, into ./usr/lib/python3/dist-packages.
    # We sohuld abstract this into the interface of site_packages when we have the need to.
    sub(/^/, "./usr/lib/python3/dist-packages/")
  }
}
""".split("\n"),
    )

    # strip_prefix is consumed by tar.bzl's default.awk, which the awk script above
    # pulls in via `@include "default"`; default's rules run first, so the prefix is
    # already gone by the time the dist-packages prefix is prepended.
    mutate_kwargs = {}
    if strip_prefix:
        mutate_kwargs["strip_prefix"] = strip_prefix

    tar(
        name = name,
        srcs = [":" + name + "_info"],
        mutate = _mutate(
            awk_script = script_name,
            **mutate_kwargs
        ),
        **kwargs
    )
