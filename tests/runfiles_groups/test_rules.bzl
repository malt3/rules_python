"""Rules for testing the runfiles group describers."""

load("@rules_runfiles_group//runfiles_group:packager.bzl", "packager")
load("//python:py_info.bzl", "PyInfo")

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

By group name: `merge_affinity`, `do_not_merge`, and `root_symlinks`, the paths
of the group's root symlinks.
""",
    },
)

def _resolved_groups_impl(ctx):
    plan = packager.plan(ctx, ctx.attr.binary)
    groups = {}
    for output in plan.outputs:
        runfiles = packager.runfiles(ctx, output)
        groups[output.name] = struct(
            merge_affinity = output.merge_affinity,
            do_not_merge = output.do_not_merge,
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
    return [
        DefaultInfo(
            files = files,
            default_runfiles = ctx.runfiles(
                files = [src],
                transitive_files = ctx.attr.runtime[DefaultInfo].default_runfiles.files,
            ),
        ),
        PyInfo(transitive_sources = files),
    ]

generated_python = rule(
    implementation = _generated_python_impl,
    attrs = {"runtime": attr.label(mandatory = True)},
)
