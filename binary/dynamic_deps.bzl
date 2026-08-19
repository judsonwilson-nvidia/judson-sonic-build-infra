"""Golden test for what an executable's link kept and dropped.

//toolchains/gcc/args:as_needed makes the linker drop every library no symbol references.
That is necessary -- Bazel builds link lines from Debian -dev packages, whose rules_distroless
umbrella contributes the deb's entire resolved apt closure, hundreds of .so for one binary --
and it is silent: a library present only for a constructor, a dlsym lookup or a weak reference
disappears at rc=0 with no diagnostic.

A DT_NEEDED golden alone cannot catch that. A binary that never linked a library and a binary
that linked it and had it dropped have identical DT_NEEDED. What distinguishes them is the
OFFERED set -- the dynamic libraries the link was given -- so this reports both halves, and
the checked-in golden is reviewed when a library moves from KEPT to DROPPED.
"""

load("@bazel_lib//lib:diff_test.bzl", "diff_test")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("//toolchains/binutils:binutils_toolchain.bzl", "BINUTILS_TOOLCHAIN_TYPE")

OfferedLibsInfo = provider(
    doc = "The dynamic libraries a target's deps offer to its link.",
    fields = {
        "libs": "depset of File, each a shared library reachable through CcInfo.",
    },
)

def _offered_libs_aspect_impl(_target, ctx):
    # cc_binary does not itself expose CcInfo, so read the linking contexts of its deps. No
    # propagation is needed: a linking_context is already transitive.
    libs = []
    for dep in getattr(ctx.rule.attr, "deps", []):
        if CcInfo not in dep:
            continue
        for linker_input in dep[CcInfo].linking_context.linker_inputs.to_list():
            for lib in linker_input.libraries:
                shared = lib.resolved_symlink_dynamic_library or lib.dynamic_library
                if shared:
                    libs.append(shared)
    return [OfferedLibsInfo(libs = depset(libs))]

_offered_libs_aspect = aspect(
    implementation = _offered_libs_aspect_impl,
    doc = "Collects the dynamic libraries a target's deps contribute to its link.",
)

def _exec_path(f):
    return f.path

def _dynamic_deps_impl(ctx):
    binutils = ctx.toolchains[BINUTILS_TOOLCHAIN_TYPE].binutils
    binary = ctx.attr.binary[DefaultInfo].files_to_run.executable
    offered = ctx.attr.binary[OfferedLibsInfo].libs
    tool = ctx.file._tool
    out = ctx.actions.declare_file(ctx.label.name + ".txt")

    # Hundreds of paths overflow a command line, so they go through a file instead.
    paths = ctx.actions.args()
    paths.set_param_file_format("multiline")
    paths.add_all(offered, map_each = _exec_path)
    params = ctx.actions.declare_file(ctx.label.name + ".params")
    ctx.actions.write(output = params, content = paths)

    ctx.actions.run(
        executable = tool,
        arguments = [
            binutils.readelf.executable.path,
            binary.path,
            out.path,
            params.path,
        ],
        inputs = depset([binary, params], transitive = [offered]),
        outputs = [out],
        tools = [tool, binutils.readelf],
        mnemonic = "DynamicDeps",
        progress_message = "Reading the dynamic dependencies of %{label}",
    )
    return [DefaultInfo(files = depset([out]))]

_dynamic_deps = rule(
    implementation = _dynamic_deps_impl,
    doc = "Emit the KEPT and DROPPED dynamic libraries of an executable's link.",
    toolchains = [BINUTILS_TOOLCHAIN_TYPE],
    attrs = {
        "binary": attr.label(
            mandatory = True,
            executable = True,
            cfg = "target",
            aspects = [_offered_libs_aspect],
            doc = "The executable to inspect.",
        ),
        "_tool": attr.label(
            default = "//binary:dynamic_deps.sh",
            allow_single_file = True,
        ),
    },
)

def assert_dynamic_deps(name, binary, expected, **kwargs):
    """Assert that `binary`'s kept and dropped dynamic libraries match a golden.

    Regenerate the golden by building the `<name>_actual` target and copying its output over
    `expected`; read the diff before accepting it, because a library moving from KEPT to
    DROPPED is exactly the silent breakage this guards.

    Args:
        name: name of the test target.
        binary: the executable to inspect.
        expected: label of the checked-in golden.
        **kwargs: passed through to the underlying diff_test (e.g. tags, timeout).
    """
    actual = "{}_actual".format(name)
    _dynamic_deps(
        name = actual,
        binary = binary,
        testonly = True,
    )
    diff_test(
        name = name,
        file1 = actual,
        file2 = expected,
        **kwargs
    )
