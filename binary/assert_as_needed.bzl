"""Assertion rule for what an executable's link kept and dropped.

This exists to guard //toolchains/gcc/args:as_needed, whose failure mode is silent: a
library the linker drops because no symbol referenced it takes its constructor side effects
with it, at rc=0 and with no diagnostic. Nothing short of running the binary detects that.
"""

load("//toolchains/binutils:binutils_toolchain.bzl", "BINUTILS_TOOLCHAIN_TYPE")

def _assert_as_needed_test_impl(ctx):
    binutils = ctx.toolchains[BINUTILS_TOOLCHAIN_TYPE].binutils
    readelf = binutils.readelf.executable

    binary = ctx.attr.binary[DefaultInfo].files_to_run.executable
    test_script = ctx.file._test_script

    exe = ctx.actions.declare_file(ctx.label.name + ".sh")
    ctx.actions.symlink(output = exe, target_file = test_script, is_executable = True)

    # Paths are runfiles-relative: cwd at test time is the runfiles root. The binary under
    # test needs its own runfiles too -- a kept .so is reached through them.
    env = {
        "BINARY_UNDER_TEST": binary.short_path,
        "EXPECT_NEEDED": " ".join(ctx.attr.expect_needed),
        "EXPECT_STDOUT": "\n".join(ctx.attr.expect_stdout),
        "FORBID_NEEDED": " ".join(ctx.attr.forbid_needed),
        "READELF": readelf.short_path,
    }
    return [
        DefaultInfo(
            executable = exe,
            runfiles = ctx.runfiles(files = [binary, readelf])
                .merge(ctx.attr.binary[DefaultInfo].default_runfiles),
        ),
        RunEnvironmentInfo(environment = env),
    ]

assert_as_needed_test = rule(
    implementation = _assert_as_needed_test_impl,
    doc = "Assert an executable's stdout and its DT_NEEDED set.",
    test = True,
    toolchains = [BINUTILS_TOOLCHAIN_TYPE],
    attrs = {
        "binary": attr.label(
            mandatory = True,
            executable = True,
            cfg = "target",
            doc = "The executable to run and inspect.",
        ),
        "expect_needed": attr.string_list(
            doc = "Sonames DT_NEEDED must record.",
        ),
        "expect_stdout": attr.string_list(
            mandatory = True,
            doc = "The exact lines the executable must print, in order. May be empty.",
        ),
        "forbid_needed": attr.string_list(
            doc = "Sonames DT_NEEDED must not record, i.e. ones the link was meant to drop.",
        ),
        "_test_script": attr.label(
            default = "//binary:test_as_needed.sh",
            allow_single_file = True,
            doc = "The shell script holding the actual assertions.",
        ),
    },
)
