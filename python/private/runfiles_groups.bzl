"""Runfiles group describers of the Python rules, for rules_runfiles_group.

Packaging rules built on rules_runfiles_group (e.g. rules_img's
`image_from_binary`) split a binary's runfiles into groups, typically one image
layer each. They walk the binary with an aspect and call the describer each
target lists in its `_aspect_rule_hints`, which says what runfiles the target
adds itself and which attributes the aspect merges groups in from.

A `py_binary` or `py_test` gets these groups:

* `rules_python#runtime`: the interpreter and standard library, described by the
  Python toolchain's `py_runtime_pair`. The aspect only walks toolchains on
  Bazel 8.8 or later.
* `rules_python#pypi/<distribution>`: one per PyPI distribution.
* One per `py_library`, and one per ordinary `data` target (including files), named by its label.
* The binary's own: its sources, bootstrap files and venv.

Only `//python/private:BUILD.bazel` loads this file, and the rules refer to the
describers by label: with Bazel 8's autoloads, loading rules_runfiles_group from
the files that define the rules is a load cycle.
"""

load("@bazel_skylib//lib:paths.bzl", "paths")
load("@rules_runfiles_group//runfiles_group:describe.bzl", "describe")
load(":attributes.bzl", "PycCollectionAttr")
load(":common.bzl", "is_py_source", "py_info_runfiles_files", "runfiles_root_path")
load(":flags.bzl", "PyiDepsToRunfilesFlag")
load(":py_executable.bzl", "RUNTIME_GROUP_TOOLCHAIN", "RuntimeGroupInfo", "get_runtime_files")
load(":py_executable_info.bzl", "PyExecutableInfo")
load(":py_info.bzl", "PyInfo")
load(":py_internal.bzl", "py_internal")
load(":py_library.bzl", "get_package_and_version")
load(":reexports.bzl", "BuiltinPyInfo")
load(":sentinel_impl.bzl", "SentinelInfo")
load(":stamp_impl.bzl", "is_stamping_enabled")

# Stamped on every group, so Python groups stay together when a packager has to
# merge groups to fit a layer limit.
_MERGE_AFFINITY = "rules_python"

_RUNTIME_GROUP = "rules_python#runtime"

# Named by distribution rather than by label: whl_library's repository names are
# an implementation detail.
_PYPI_GROUP_PREFIX = "rules_python#pypi/"

_RUNTIME_MERGE_FROM = describe.merge_from(toolchain = RUNTIME_GROUP_TOOLCHAIN)

def _pyc_collection_enabled(ctx, pyc_collection = PycCollectionAttr.INHERIT):
    """Whether a binary includes implicit pyc files instead of their sources.

    Args:
        ctx: {type}`ctx` the aspect ctx.
        pyc_collection: {type}`str` a binary's `pyc_collection` attribute; the
            default gives the configuration's choice.

    Returns:
        {type}`bool`
    """

    # PycCollectionAttr only reads these two attributes.
    return PycCollectionAttr.is_pyc_collection_enabled(struct(attr = struct(
        pyc_collection = pyc_collection,
        _precompile_flag = ctx.rule.attr._precompile_flag,
    )))

def _is_file(target):
    """Whether a target is a single file rather than a rule.

    Args:
        target: {type}`Target` an attribute's dependency.

    Returns:
        {type}`bool`
    """
    files = target[DefaultInfo].files
    if not py_internal.is_singleton_depset(files):
        return False
    file = files.to_list()[0]

    # A source file owns itself and a generated file is owned by the rule that
    # generates it, while a rule's own outputs are owned by the rule.
    return (file.owner == target.label) == file.is_source

def _is_empty(runfiles):
    """Whether a runfiles object holds nothing.

    Args:
        runfiles: {type}`runfiles`

    Returns:
        {type}`bool`
    """
    return not (runfiles and (
        runfiles.files or runfiles.symlinks or
        runfiles.root_symlinks or runfiles.empty_filenames
    ))

def _has_py_info(target):
    """Whether a target provides PyInfo or the builtin PyInfo.

    Args:
        target: {type}`Target`

    Returns:
        {type}`bool`
    """
    return PyInfo in target or (BuiltinPyInfo != None and BuiltinPyInfo in target)

def _py_info_files(target, pyc_collection_enabled):
    """The files a binary takes from a target's PyInfo.

    Args:
        target: {type}`Target`
        pyc_collection_enabled: {type}`bool` whether the binary includes
            implicit pyc files instead of their sources.

    Returns:
        {type}`list[depset[File]]` empty for a target without PyInfo.
    """
    if PyInfo in target:
        return py_info_runfiles_files(target[PyInfo], pyc_collection_enabled)
    if BuiltinPyInfo != None and BuiltinPyInfo in target:
        return py_info_runfiles_files(target[BuiltinPyInfo], pyc_collection_enabled)
    return []

def _kind(label):
    """The `kind` of the group of a target's own files.

    Args:
        label: {type}`Label` the target's label.

    Returns:
        {type}`str` `first_party` for the main repository, else `third_party`.
    """
    return "first_party" if label.repo_name == "" else "third_party"

def _pypi_entry(package, content, weight = None):
    """An entry in the group of a PyPI distribution.

    Args:
        package: {type}`str` the distribution name, as normalized by
            `get_package_and_version`.
        content: {type}`depset[File] | runfiles`
        weight: {type}`int | None` see `describe.entry`.

    Returns:
        {type}`RunfilesGroupInfo`
    """
    return describe.entry(
        name = _PYPI_GROUP_PREFIX + package,
        content = content,
        kind = "third_party",
        rank = describe.RANK_SHARED_DEPS,
        weight = weight,
        merge_affinity = _MERGE_AFFINITY,
    )

def _is_plain_data_file(dep):
    # A filegroup forwarding one generated file can look like a file too.
    # Preserve any runfiles it contributes in addition to that file.
    if not _is_file(dep):
        return False
    runfiles = dep[DefaultInfo].data_runfiles
    return _is_empty(runfiles)

def _own_files(target, ctx, pyc_collection_enabled, *, wheel = False):
    """The files a target itself puts into a binary's runfiles.

    That is its sources (or their implicit pyc files), its other outputs, and
    a wheel's plain data files. Ordinary data targets describe their own groups.

    Args:
        target: {type}`Target` a `py_library`, `py_binary` or `py_test`.
        ctx: {type}`ctx` the aspect ctx.
        pyc_collection_enabled: {type}`bool` whether the binary includes
            implicit pyc files instead of their sources.
        wheel: Whether to collect plain data files into the distribution.

    Returns:
        {type}`depset[File]`
    """
    info = target[PyInfo]

    # A Python target in srcs (whl_library's :pkg wraps its :srcs) describes its
    # own files.
    foreign = {}
    for dep in ctx.rule.attr.srcs:
        if _has_py_info(dep):
            for file in dep[DefaultInfo].files.to_list():
                foreign[file] = None

    # Two binaries can use the same entry point. The nested binary already
    # describes the shared source when it travels through data.
    if PyExecutableInfo in target:
        for dep in ctx.rule.attr.data:
            if PyExecutableInfo in dep:
                foreign[dep[PyExecutableInfo].main] = None

    # Sources that aren't .py files (directories, .pyc files) are outputs, but
    # never runfiles.
    sources = {f: None for f in info.direct_original_sources.to_list() if f not in foreign}
    direct = [
        f
        for f in target[DefaultInfo].files.to_list()
        if f not in foreign and (f not in sources or is_py_source(f))
    ]
    transitive = []
    if pyc_collection_enabled:
        transitive.append(info.direct_implicit_pyc_files)
    else:
        direct.extend([f for f in sources if is_py_source(f)])

    # Avoid constructing a group per file just to fold it back into a wheel.
    if wheel:
        for dep in ctx.rule.attr.data:
            if _is_plain_data_file(dep):
                direct.append(dep[DefaultInfo].files.to_list()[0])
    return depset(direct, transitive = transitive)

def _dep_fallback(ctx, dep, py_outputs):
    """The group of a dependency that doesn't describe its own groups.

    Args:
        ctx: {type}`ctx` the aspect ctx of the merging target.
        dep: {type}`Target` the dependency.
        py_outputs: {type}`bool` whether to include the dependency's .py outputs
            when it has no PyInfo.

    Returns:
        {type}`RunfilesGroupInfo | None` None if it contributes nothing.
    """
    content = _py_info_files(dep, _pyc_collection_enabled(ctx))
    if py_outputs and not content:
        content.append(depset([f for f in dep[DefaultInfo].files.to_list() if is_py_source(f)]))
    runfiles = dep[DefaultInfo].default_runfiles
    if not _is_empty(runfiles):
        content.append(runfiles)
    if not content:
        return None
    return describe.entry(name = dep.label, content = describe.union(ctx, content))

def _wheel_root(file):
    # whl_library puts Python code, data and scripts under one installation
    # root. Unrelated runfiles in the same Bazel package stay with their owner.
    path = "/" + file.short_path
    for directory in ["/site-packages/", "/bin/", "/data/", "/include/", "/scripts/"]:
        root, sep, _ = path.rpartition(directory)
        if sep:
            return root
    return None

def _merge_python_deps(ctx, add, fallback):
    """Keep wheel runfiles forwarded by generated libraries in the wheel group.

    A rule such as py_proto_library can expose generated sources through PyInfo
    and forward its runtime's files through DefaultInfo. The same wheel can
    also arrive through a normal py_library edge. Both paths must use the same
    distribution name, even when the generated library is its only consumer.
    """
    generated = {}
    for dep in ctx.rule.attr.deps:
        if PyInfo not in dep:
            continue
        info = dep[PyInfo]

        # Ordinary Python libraries already describe their dependencies. Avoid
        # expanding their transitive runfiles, including those of wheel wrappers.
        if info.transitive_original_sources or not info.transitive_sources:
            continue
        rf = dep[DefaultInfo].default_runfiles
        if not rf or rf.empty_filenames:
            continue
        files = rf.files.to_list()
        wheels = {}
        for f in files:
            if f.basename.lower() != "metadata":
                continue

            # Ignore metadata vendored inside another distribution.
            path = runfiles_root_path(ctx, f.short_path).partition("/")[2]
            root = paths.dirname(paths.dirname(path))
            if paths.basename(root) != "site-packages":
                continue
            package, _ = get_package_and_version(ctx, [f], root)
            if package:
                key = _wheel_root(f)

                # A shared package with several wheels has ambiguous ownership.
                wheels[key] = package if key not in wheels else None
        if not wheels:
            continue

        # Some generators forward the wheel's .py files through PyInfo too.
        # Partition the union so the wheel owns each file on both paths.
        sources = _py_info_files(dep, _pyc_collection_enabled(ctx))
        own = []
        by_package = {}
        for f in depset(transitive = [rf.files] + sources).to_list():
            package = wheels.get(_wheel_root(f))
            if package:
                by_package.setdefault(package, []).append(f)
            else:
                own.append(f)
        if by_package:
            add.extend([_pypi_entry(package, depset(files)) for package, files in by_package.items()])
            generated[dep.label] = describe.entry(
                name = dep.label,
                content = ctx.runfiles(files = own, symlinks = rf.symlinks, root_symlinks = rf.root_symlinks),
            )

    # A fallback returns one group. Keep the generated files on that edge
    # and add the wheel entries separately so they combine with direct wheels.
    if not generated:
        return describe.merge_from("deps", fallback = fallback)
    return describe.merge_from(
        "deps",
        fallback = lambda ctx, dep: generated.get(dep.label) or fallback(ctx, dep),
    )

def _library_dep_fallback(ctx, dep):
    """`_dep_fallback` for a `py_library`'s `deps`.

    A `py_library` adds the .py outputs of a dependency without PyInfo to its own
    PyInfo, so the dependency's group holds them.

    Args:
        ctx: {type}`ctx` the aspect ctx of the library.
        dep: {type}`Target` the dependency.

    Returns:
        {type}`RunfilesGroupInfo | None`
    """
    return _dep_fallback(ctx, dep, py_outputs = True)

def _executable_dep_fallback(ctx, dep):
    """`_dep_fallback` for a binary's `deps`.

    Args:
        ctx: {type}`ctx` the aspect ctx of the binary.
        dep: {type}`Target` the dependency.

    Returns:
        {type}`RunfilesGroupInfo | None`
    """
    return _dep_fallback(ctx, dep, py_outputs = False)

def _data_fallback(ctx, dep):
    """The group of a target in `data` that doesn't describe its own groups.

    Args:
        ctx: {type}`ctx` the aspect ctx of the merging target.
        dep: {type}`Target` the dependency.

    Returns:
        {type}`RunfilesGroupInfo | None` None for a target that contributes nothing.
    """
    if _is_plain_data_file(dep):
        return describe.entry(name = dep.label, content = dep[DefaultInfo].files, weight = 1)
    return _data_rule_fallback(ctx, dep)

def _data_rule_fallback(ctx, dep):
    default_info = dep[DefaultInfo]
    if not default_info.files and _is_empty(default_info.data_runfiles):
        return None
    content = describe.union(ctx, [default_info.files, default_info.data_runfiles])
    return describe.entry(name = dep.label, content = content)

def _wheel_data_fallback(ctx, dep):
    # _own_files already collected the distribution's plain files.
    return None if _is_plain_data_file(dep) else _data_rule_fallback(ctx, dep)

def _library_edges():
    # A library in srcs or data contributes only part of its normal groups.
    # Index other contributions lazily, and only once per parent, so a diamond
    # keeps shared files and links in the groups reached through deps.
    covered = {}

    def _project(ctx, dep, data):
        if PyInfo not in dep or PyExecutableInfo in dep:
            return "forward"

        # whl_library lists its source library in both srcs and deps.
        # Aspect target objects can differ for the same label.
        if "deps" not in covered:
            covered["deps"] = {edge.label: None for edge in ctx.rule.attr.deps}
        if dep.label in covered["deps"]:
            return "forward"

        default = dep[DefaultInfo]
        rf = default.data_runfiles if data else default.default_runfiles
        files = default.files if data else depset([f for f in default.files.to_list() if is_py_source(f)])
        if rf.empty_filenames:
            return describe.entry(name = dep.label, content = describe.union(ctx, [files, rf]))

        if "files" not in covered:
            transitive = []
            pyc = _pyc_collection_enabled(ctx)
            for edge in ctx.rule.attr.deps:
                transitive.extend(_py_info_files(edge, pyc))
                other = edge[DefaultInfo].default_runfiles
                transitive.append(other.files)
                _new_links(covered, "symlinks", other.symlinks)
                _new_links(covered, "root_symlinks", other.root_symlinks)
            covered["files"] = {f: None for f in depset(transitive = transitive).to_list()}

        seen = covered["files"]
        direct = [f for f in depset(transitive = [files, rf.files]).to_list() if f not in seen]
        seen.update({f: None for f in direct})
        content = ctx.runfiles(
            files = direct,
            symlinks = _new_links(covered, "symlinks", rf.symlinks),
            root_symlinks = _new_links(covered, "root_symlinks", rf.root_symlinks),
        )
        if _is_empty(content):
            return None
        return describe.entry(name = dep.label, content = content)

    return struct(
        data = lambda ctx, dep: _project(ctx, dep, True),
        srcs = lambda ctx, dep: _project(ctx, dep, False),
    )

def _new_links(covered, key, links):
    if not links:
        return depset()
    seen = covered.setdefault(key, {})
    new = [link for link in links.to_list() if (link.path, link.target_file) not in seen]
    seen.update({(link.path, link.target_file): None for link in new})
    return depset(new)

def _srcs_fallback(ctx, dep):
    """The group of a rule target in `srcs` that doesn't describe its own groups.

    Args:
        ctx: {type}`ctx` the aspect ctx of the merging target.
        dep: {type}`Target` the dependency.

    Returns:
        {type}`RunfilesGroupInfo | None` None for a plain file, which is in the
        merging target's own group.
    """

    # Even a filegroup forwarding one generated source can carry runfiles.
    default = dep[DefaultInfo]
    content = [] if _is_empty(default.default_runfiles) else [default.default_runfiles]
    if _has_py_info(dep):
        content.append(depset([f for f in default.files.to_list() if is_py_source(f)]))
    if not content:
        return None
    return describe.entry(name = dep.label, content = describe.union(ctx, content))

def _describe_py_library(target, ctx):
    """Describes a `py_library`: one group for its own files.

    The group is named after the distribution for a library with a
    `.dist-info/METADATA` file in `data` (i.e. one from a wheel), and takes
    everything in its `data` too. Otherwise it's named by the library's label.
    Its weight counts sources and, for wheels only, bundled data files.

    Args:
        target: {type}`Target` the library.
        ctx: {type}`ctx` the aspect ctx.

    Returns:
        {type}`struct` from `describe.node`.
    """
    pyc_collection_enabled = _pyc_collection_enabled(ctx)
    package = None
    for root in ctx.rule.attr.imports:
        package, _ = get_package_and_version(
            ctx,
            ctx.rule.files.data,
            paths.normalize(paths.join(ctx.label.package, root)),
        )
        if package:
            break
    content = _own_files(target, ctx, pyc_collection_enabled, wheel = bool(package))

    edges = _library_edges()
    weight = len(ctx.rule.files.srcs)
    if package:
        weight += len(ctx.rule.files.data)
        entry = _pypi_entry(package, content, weight)

        # whl_library lists a console script in `data` both on its own and in a
        # filegroup, which would put it in two groups.
        data = describe.merge_from(
            "data",
            fallback = _wheel_data_fallback,
            on_described = edges.data,
            into = entry.name,
        )
    else:
        data = describe.merge_from("data", fallback = _data_fallback, on_described = edges.data)
        kind = _kind(ctx.label)
        entry = describe.entry(
            name = ctx.label,
            content = content,
            kind = kind,
            rank = describe.RANK_SHARED_DEPS if kind == "third_party" else describe.RANK_EXECUTABLE,
            weight = weight,
            merge_affinity = _MERGE_AFFINITY,
        )
    add = [entry] if content else []

    # Type-only edges propagate PyInfo files without the dependency's runfiles.
    # Name the piece after the dependency so diamonds and regular deps meet.
    if ctx.rule.attr.pyi_deps and PyiDepsToRunfilesFlag.is_enabled(struct(attr = ctx.rule.attr, var = ctx.var)):
        for dep in ctx.rule.attr.pyi_deps:
            files = depset(transitive = _py_info_files(dep, pyc_collection_enabled))
            if files:
                add.append(describe.entry(name = dep.label, content = files))
    deps = _merge_python_deps(ctx, add, _library_dep_fallback)
    return describe.node(
        add = add,
        merge_from = [
            data,
            deps,
            describe.merge_from("srcs", fallback = _srcs_fallback, on_described = edges.srcs),
        ],
    )

py_library_runfiles_group_describer = describe.make_describer_rule(
    describe = _describe_py_library,
)

def _venv_entries(ctx, venv_runfiles):
    """Moves the venv's links to PyPI distribution files into their groups.

    A packager that stores symlinks as copies of their targets can then keep each
    link next to the file it points to, instead of copying the file (typically a
    shared library) into the binary's group.

    Args:
        ctx: {type}`ctx` the aspect ctx of the binary.
        venv_runfiles: {type}`runfiles` the binary's `PyExecutableInfo.venv_runfiles`.

    Returns:
        {type}`tuple[list[RunfilesGroupInfo], runfiles]` the entries for the
        distributions' groups, and the venv runfiles left for the binary's.
    """

    # Keyed by every file an entry covers, not just the one it links to: where
    # distributions share a directory (namespace packages), the venv links each
    # file in it instead.
    packages = {}
    symlinks = depset(transitive = [
        dep[PyInfo].venv_symlinks
        for dep in ctx.rule.attr.deps
        if PyInfo in dep
    ])
    for entry in symlinks.to_list():
        if entry.package:
            for file in entry.files.to_list():
                packages[file] = entry.package
    by_package = {}
    own_links = {}
    for link in venv_runfiles.root_symlinks.to_list():
        package = packages.get(link.target_file)
        links = by_package.setdefault(package, {}) if package else own_links
        links[link.path] = link.target_file
    entries = [
        _pypi_entry(package, ctx.runfiles(root_symlinks = links))
        for package, links in by_package.items()
    ]
    return entries, ctx.runfiles(transitive_files = venv_runfiles.files, root_symlinks = own_links)

def _describe_py_executable(target, ctx):
    """Describes a `py_binary` or `py_test`.

    Its group holds its own files, bootstrap files and venv, and is the group
    the packager puts the executable in. The runtime and the dependencies'
    groups are merged in.

    Args:
        target: {type}`Target` the binary.
        ctx: {type}`ctx` the aspect ctx.

    Returns:
        {type}`struct` from `describe.node`.
    """
    info = target[PyExecutableInfo]
    pyc_collection_enabled = _pyc_collection_enabled(ctx, ctx.rule.attr.pyc_collection)
    content = [
        _own_files(target, ctx, pyc_collection_enabled),
        depset([f for f in (info.build_data_file, info.stage2_bootstrap) if f]),
    ]

    # _write_build_data stages both workspace status files for stamped builds.
    if is_stamping_enabled(ctx.rule.attr) and not py_internal.is_tool_configuration(ctx):
        content.append(depset([ctx.info_file, ctx.version_file]))
    venv_runfiles = info.venv_runfiles
    add = []

    # Cases where the binary's group takes its dependencies:
    # * Custom coverage replaces the runtime's coverage tool, so neither the
    #   normal deps nor the runtime group represent the effective runfiles.
    # * The legacy __init__.py files: they're generated for every directory in
    #   the runfiles, the runtime's included. Checking for them is cheap unless
    #   they exist.
    # * A pyc selection that differs from the configuration's, which is the one
    #   dependencies describe their files with.
    custom_coverage = (
        ctx.configuration.coverage_enabled and
        SentinelInfo not in ctx.rule.attr._coverage_flag
    )
    if custom_coverage or info.app_runfiles.empty_filenames:
        content.append(info.runfiles_without_exe)
        merge_from = []
    else:
        if pyc_collection_enabled != _pyc_collection_enabled(ctx):
            content.append(info.app_runfiles)
            merge_from = []
        else:
            # Skip indexing every wheel file when there are no links to move.
            if venv_runfiles and venv_runfiles.root_symlinks:
                add, venv_runfiles = _venv_entries(ctx, venv_runfiles)
            edges = _library_edges()
            merge_from = [
                describe.merge_from("_debugger_flag", fallback = _executable_dep_fallback),
                describe.merge_from("data", fallback = _data_fallback, on_described = edges.data),
                _merge_python_deps(ctx, add, _executable_dep_fallback),
                describe.merge_from("srcs", fallback = _srcs_fallback, on_described = edges.srcs),
            ]

        # ToolchainInfo can be forwarded without forwarding the pair's
        # describer. Share the pair's layer only when we can identify it.
        runtime = target[RuntimeGroupInfo]
        toolchains = getattr(ctx.rule, "toolchains", {})
        if (runtime.pair_label and RUNTIME_GROUP_TOOLCHAIN in toolchains and
            getattr(toolchains[RUNTIME_GROUP_TOOLCHAIN], "label", None) == runtime.pair_label):
            merge_from.append(_RUNTIME_MERGE_FROM)
        elif not _is_empty(runtime.runfiles):
            add.append(_runtime_entry(runtime.runfiles))
    content.extend([rf for rf in (venv_runfiles, info.venv_interpreter_runfiles) if rf])

    return describe.node(
        add = [describe.entry(
            name = ctx.label,
            content = describe.union(ctx, content),
            kind = _kind(ctx.label),
            merge_affinity = _MERGE_AFFINITY,
        )] + add,
        merge_from = merge_from,
        executable_group = ctx.label,
    )

py_executable_runfiles_group_describer = describe.make_describer_rule(
    describe = _describe_py_executable,
)

def _runtime_entry(content):
    return describe.entry(
        name = _RUNTIME_GROUP,
        content = content,
        kind = "foundation",
        rank = describe.RANK_FOUNDATION,
        do_not_merge = True,
        merge_affinity = _MERGE_AFFINITY,
    )

def _describe_py_runtime_pair(target, ctx):
    """Describes a Python toolchain: one group for its runtime's files.

    Every binary using the toolchain merges in the same group, so a packager
    builds it once.

    Args:
        target: {type}`Target` the `py_runtime_pair`.
        ctx: {type}`ctx` the aspect ctx.

    Returns:
        {type}`struct` from `describe.node`.
    """
    toolchain = target[platform_common.ToolchainInfo]
    runtime = toolchain.py3_runtime
    files = get_runtime_files(ctx, runtime) if runtime else depset()
    content = files
    if toolchain._py3_runtime_runfiles:
        # PyRuntimeInfo.files alone cannot represent interpreter symlinks.
        content = describe.union(ctx, [files, toolchain._py3_runtime_runfiles])
    return describe.node(add = [_runtime_entry(content)] if files else [])

py_runtime_pair_runfiles_group_describer = describe.make_describer_rule(
    describe = _describe_py_runtime_pair,
)
