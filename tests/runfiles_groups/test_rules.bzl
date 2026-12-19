"""Rules for testing the runfiles group describers."""

load("@rules_runfiles_group//runfiles_group:packager.bzl", "packager")
load("//python:py_info.bzl", "PyInfo")
load("//python:py_runtime_info.bzl", "PyRuntimeInfo")

def _opaque_pair_impl(ctx):
    # A third-party toolchain only needs to provide py3_runtime.
    return [platform_common.ToolchainInfo(py3_runtime = ctx.attr.runtime[PyRuntimeInfo])]

opaque_pair = rule(
    implementation = _opaque_pair_impl,
    attrs = {"runtime": attr.label(mandatory = True)},
)

def _forward_pair_impl(ctx):
    return [ctx.attr.pair[platform_common.ToolchainInfo]]

forward_pair = rule(
    implementation = _forward_pair_impl,
    attrs = {"pair": attr.label(mandatory = True)},
)

def _outputs_only_impl(ctx):
    files = [ctx.actions.declare_file(ctx.label.name + suffix) for suffix in (".a", ".b")]
    for f in files:
        ctx.actions.write(f, "")
    return [DefaultInfo(files = depset(files))]

# Default outputs, no runfiles.
outputs_only = rule(implementation = _outputs_only_impl)

def _outputs_and_runfiles_impl(ctx):
    output = ctx.actions.declare_file(ctx.label.name + ".out")
    runfile = ctx.actions.declare_file(ctx.label.name + ".runfile")
    ctx.actions.write(output, "")
    ctx.actions.write(runfile, "")
    return [DefaultInfo(files = depset([output]), runfiles = ctx.runfiles([runfile]))]

# Default outputs and runfiles that differ.
outputs_and_runfiles = rule(implementation = _outputs_and_runfiles_impl)

ResolvedGroupsInfo = provider(
    doc = "A binary's runfiles groups, as a packager would resolve them.",
    fields = {
        "groups": """
:type: dict[str, struct]

Each group records its merge settings and the paths of its symlinks.
""",
    },
)

def _resolved_groups_impl(ctx):
    plan = packager.plan(ctx, ctx.attr.binary)
    groups = {}
    for output in plan.outputs:
        runfiles = packager.runfiles(ctx, output)
        groups[output.name] = struct(
            # str: affinity used for budget merging.
            merge_affinity = output.merge_affinity,
            # bool: whether this group must stay separate.
            do_not_merge = output.do_not_merge,
            # list[str]: paths relative to the workspace.
            symlinks = [link.path for link in runfiles.symlinks.to_list()],
            # list[str]: paths relative to the runfiles root.
            root_symlinks = [link.path for link in runfiles.root_symlinks.to_list()],
        )
    return [ResolvedGroupsInfo(groups = groups)]

resolved_groups = rule(
    implementation = _resolved_groups_impl,
    attrs = dict(packager.POLICY_ATTRS, binary = attr.label(aspects = [packager.aspect])),
)

def _generated_python_impl(ctx):
    # Like py_proto_library, expose the generated source in PyInfo and forward
    # the runtime's files through DefaultInfo, without a group describer.
    src = ctx.actions.declare_file(ctx.label.name + "_pb2.py")
    ctx.actions.write(src, "")
    files = depset([src])
    runtime = ctx.attr.runtime
    sources = [runtime[PyInfo].transitive_sources] if ctx.attr.forward_sources else []
    return [
        DefaultInfo(
            files = files,
            default_runfiles = ctx.runfiles(
                files = [src],
                transitive_files = runtime[DefaultInfo].default_runfiles.files,
                root_symlinks = {"messages/generated.py": src} if ctx.attr.with_link else {},
            ),
        ),
        PyInfo(transitive_sources = depset([src], transitive = sources)),
    ]

generated_python = rule(
    implementation = _generated_python_impl,
    attrs = {
        "forward_sources": attr.bool(),
        "runtime": attr.label(mandatory = True),
        "with_link": attr.bool(),
    },
)
