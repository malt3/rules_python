"""Rules for testing the runfiles group describers."""

load("@rules_runfiles_group//runfiles_group:describe.bzl", "describe")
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
        "default_empty": "Synthetic paths from the original default runfiles.",
        "effective_empty": "Synthetic paths after merging every output.",
        "files": "The original default runfiles' files.",
        "groups": """
:type: dict[str, struct]

Each group records its merge settings and the paths of its symlinks.
""",
    },
)

def _resolved_groups_impl(ctx):
    plan = packager.plan(ctx, ctx.attr.binary)
    groups = {}
    parts = []
    for output in plan.outputs:
        runfiles = packager.runfiles(ctx, output)
        parts.append(runfiles)
        groups[output.name] = struct(
            empty = runfiles.empty_filenames,
            files = runfiles.files,
            # str: affinity used for budget merging.
            merge_affinity = output.merge_affinity,
            # bool: whether this group must stay separate.
            do_not_merge = output.do_not_merge,
            # list[str]: paths relative to the workspace.
            symlinks = [link.path for link in runfiles.symlinks.to_list()],
            # list[str]: paths relative to the runfiles root.
            root_symlinks = [link.path for link in runfiles.root_symlinks.to_list()],
        )
    return [ResolvedGroupsInfo(
        default_empty = ctx.attr.binary[DefaultInfo].default_runfiles.empty_filenames,
        effective_empty = ctx.runfiles().merge_all(parts).empty_filenames,
        files = ctx.attr.binary[DefaultInfo].default_runfiles.files,
        groups = groups,
    )]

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
            runfiles = ctx.runfiles(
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

def _identity_link_impl(ctx):
    file = ctx.file.src
    if ctx.attr.root:
        rf = ctx.runfiles(root_symlinks = {ctx.workspace_name + "/" + file.short_path: file})
    else:
        rf = ctx.runfiles(symlinks = {file.short_path: file})
    return [DefaultInfo(runfiles = rf)]

identity_link = rule(
    implementation = _identity_link_impl,
    attrs = {
        "root": attr.bool(),
        "src": attr.label(allow_single_file = True, mandatory = True),
    },
)

def _shared_data_impl(ctx):
    files = [] if ctx.attr.links_only else [ctx.file.own, ctx.file.shared]
    aliases = {"alias/shared": ctx.file.shared}
    if ctx.attr.links_only:
        aliases["alias/" + ctx.file.own.basename] = ctx.file.own
    return [DefaultInfo(files = depset(files) if ctx.attr.expose_files else depset(), runfiles = ctx.runfiles(
        files = files,
        symlinks = aliases,
        root_symlinks = {"shared-root": ctx.file.shared},
    ))]

shared_data = rule(
    implementation = _shared_data_impl,
    attrs = {
        "expose_files": attr.bool(),
        "links_only": attr.bool(),
        "own": attr.label(allow_single_file = True, mandatory = True),
        "shared": attr.label(allow_single_file = True, mandatory = True),
    },
)

def _split_data_impl(ctx):
    return [DefaultInfo(
        files = depset([ctx.file.output]),
        default_runfiles = ctx.runfiles(
            files = [ctx.file.other],
            root_symlinks = {"default-only": ctx.file.other},
        ),
        data_runfiles = ctx.runfiles(
            files = [ctx.file.actual],
            symlinks = {"alias/actual": ctx.file.actual},
        ),
    )]

def _describe_split_data(target, _ctx):
    return describe.node(add = [
        describe.entry(name = "test#default", content = target[DefaultInfo].default_runfiles),
    ])

split_data_describer = describe.make_describer_rule(describe = _describe_split_data)

split_data = rule(
    implementation = _split_data_impl,
    attrs = {
        "actual": attr.label(allow_single_file = True, mandatory = True),
        "other": attr.label(allow_single_file = True, mandatory = True),
        "output": attr.label(allow_single_file = True, mandatory = True),
        "_aspect_rule_hints": attr.label_list(default = [":split_data_describer"]),
        "_runfiles_group_attrs": attr.string_list(default = []),
    },
)

def _foreign_python_impl(ctx):
    # This rule describes its default runfiles. A Python parent also takes
    # the source from PyInfo (deps) or from default outputs (srcs and data).
    files = depset([ctx.file.source])
    return [
        DefaultInfo(files = files, runfiles = ctx.runfiles([ctx.file.payload])),
        PyInfo(transitive_sources = files),
    ]

foreign_python = rule(
    implementation = _foreign_python_impl,
    attrs = {
        "payload": attr.label(allow_single_file = True, mandatory = True),
        "source": attr.label(allow_single_file = True, mandatory = True),
        "_aspect_rule_hints": attr.label_list(default = [":split_data_describer"]),
        "_runfiles_group_attrs": attr.string_list(default = []),
    },
)

def _relay_impl(ctx):
    # A foreign edge relays a nested binary and contributes a source
    # outside its default runfiles. Only data edges get the extra links.
    files = depset([ctx.file.source])
    normal = ctx.attr.child[DefaultInfo].default_runfiles
    if ctx.attr.forward_only:
        return [DefaultInfo(runfiles = normal)]
    if ctx.attr.generate:
        out = ctx.actions.declare_file(ctx.label.name + ".py")
        ctx.actions.write(out, "")
        return [
            DefaultInfo(files = depset([out]), runfiles = ctx.runfiles([out]).merge(normal)),
            PyInfo(transitive_sources = depset([out], transitive = [files])),
        ]
    return [
        DefaultInfo(
            files = files,
            default_runfiles = normal,
            data_runfiles = normal.merge(ctx.runfiles(
                files = [ctx.file.extra],
                symlinks = {"alias/extra": ctx.file.extra},
                root_symlinks = {"extra-root": ctx.file.extra},
            )),
        ),
        PyInfo(transitive_sources = files),
    ]

def _describe_relay(target, ctx):
    if ctx.rule.attr.whole:
        return describe.node(
            add = [describe.entry(
                name = ctx.rule.attr.vendor_group,
                content = target[DefaultInfo].default_runfiles,
            )],
            merge_from = [],
        )
    return describe.node(
        add = [describe.entry(name = ctx.label, content = target[DefaultInfo].files)] if ctx.rule.attr.generate else [],
        merge_from = [describe.merge_from("child", into = ctx.rule.attr.vendor_group or None)],
    )

relay_describer = describe.make_describer_rule(describe = _describe_relay)

relay = rule(
    implementation = _relay_impl,
    attrs = {
        "child": attr.label(mandatory = True),
        "extra": attr.label(allow_single_file = True),
        "forward_only": attr.bool(),
        "generate": attr.bool(),
        "source": attr.label(allow_single_file = True, mandatory = True),
        "vendor_group": attr.string(),
        "whole": attr.bool(),
        "_aspect_rule_hints": attr.label_list(default = [":relay_describer"]),
        "_runfiles_group_attrs": attr.string_list(default = ["child"]),
    },
)

def _directory_projection_impl(ctx):
    workspace = {}
    roots = {}
    if ctx.attr.root_parent:
        roots[ctx.workspace_name + "/view/pkg"] = ctx.file.directory
    else:
        workspace["view/pkg"] = ctx.file.directory
    if ctx.file.member:
        workspace["view/pkg/member.py"] = ctx.file.member
    return [DefaultInfo(runfiles = ctx.runfiles(symlinks = workspace, root_symlinks = roots))]

directory_projection = rule(
    implementation = _directory_projection_impl,
    attrs = {
        "directory": attr.label(allow_single_file = True),
        "member": attr.label(allow_single_file = True),
        "root_parent": attr.bool(),
    },
)
