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
load(":py_library.bzl", "PyLibraryGroupInfo", "get_package_and_version")
load(":py_runtime_info.bzl", "PyRuntimeInfo")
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

def _own_files(target, ctx, pyc_collection_enabled, add, *, wheel = False, extra_deps = [], shared = None):
    """The files a target itself puts into a binary's runfiles.

    That is its sources (or their implicit pyc files), its other outputs, and
    a wheel's plain data files. Ordinary data targets describe their own groups.

    Args:
        target: {type}`Target` a `py_library`, `py_binary` or `py_test`.
        ctx: {type}`ctx` the aspect ctx.
        pyc_collection_enabled: {type}`bool` whether the binary includes
            implicit pyc files instead of their sources.
        add: Entries for bytecode shared with a source library.
        wheel: Whether to collect plain data files into the distribution.
        extra_deps: Tools whose Python sources the executable also consumes.
        shared: Ownership of sources compiled by multiple libraries.

    Returns:
        {type}`depset[File]`
    """
    info = target[PyInfo]

    # A Python target in srcs (whl_library's :pkg wraps its :srcs) describes its
    # own files.
    foreign = {}
    shared_pycs = {}

    # The coverage or debugger library may include the same source as the
    # binary. Give these files the same owner as in other binaries using it.
    for dep in extra_deps:
        if not _has_py_info(dep):
            continue
        inputs = [dep[DefaultInfo].default_runfiles.files] + _py_info_files(dep, pyc_collection_enabled)
        for file in depset(transitive = inputs).to_list():
            foreign[file] = None
            if file.extension == "pyc":
                shared_pycs[file.path] = dep.label

    for dep in ctx.rule.attr.srcs:
        if _has_py_info(dep):
            for file in dep[DefaultInfo].files.to_list():
                foreign[file] = None

            # Compiling a library's sources in the same package can produce
            # distinct File objects with the same output path. Keep both
            # artifacts under the library's name when it is also a dependency.
            if PyInfo in dep and dep.label in [edge.label for edge in ctx.rule.attr.deps]:
                for file in dep[PyInfo].direct_pyc_files.to_list():
                    shared_pycs[file.path] = dep.label
                if pyc_collection_enabled:
                    for file in dep[PyInfo].direct_implicit_pyc_files.to_list():
                        shared_pycs[file.path] = dep.label

    # A source can also arrive through a library in deps, or through a
    # nested binary (including one behind a non-Python data target).
    if PyExecutableInfo in target:
        direct_sources = {f: None for f in info.direct_original_sources.to_list()}

        # The same source may be several libraries down a dependency edge.
        # Walk their union once. A shared compilation belongs to the producing
        # library, not its nearest wrapper.
        # Unrelated transitive bytecode must not move implicit pycs
        # from a depset into the executable's direct file sequence.
        direct_pycs = {f.path: None for f in info.direct_pyc_files.to_list()}
        if pyc_collection_enabled:
            direct_pycs.update({f.path: None for f in info.direct_implicit_pyc_files.to_list()})
        selected = depset(transitive = [
            files
            for dep in ctx.rule.attr.deps
            for files in [dep[DefaultInfo].default_runfiles.files] + _py_info_files(dep, pyc_collection_enabled)
        ])
        for file in selected.to_list():
            if file in direct_sources:
                foreign[file] = None
            if file.extension == "pyc" and file.path in direct_pycs:
                shared_pycs[file.path] = shared.bytecode.get(file.path, file.owner) if shared else file.owner
        for dep in ctx.rule.attr.data:
            if _is_plain_data_file(dep):
                continue
            for file in dep[DefaultInfo].data_runfiles.files.to_list():
                if file in direct_sources:
                    foreign[file] = None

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
        if shared_pycs:
            direct.extend(info.direct_implicit_pyc_files.to_list())
        else:
            transitive.append(info.direct_implicit_pyc_files)
    else:
        direct.extend([f for f in sources if is_py_source(f)])

    if shared_pycs:
        # A wheel is named after its distribution, even when the source
        # and an equivalent compilation arrive through different edges.
        wheels = None
        by_owner = {}
        for file in direct:
            label = shared_pycs.get(file.path)
            root = _wheel_root(file) if label else None
            if root != None and wheels == None:
                wheels = _wheel_packages(ctx, target[DefaultInfo].default_runfiles.files.to_list())
            package = wheels.get(root) if root != None else None
            by_owner.setdefault((package, None if package else label), []).append(file)
        direct = by_owner.pop((None, None), [])
        for (package, label), files in by_owner.items():
            if package:
                add.append(_pypi_entry(package, depset(files)))
            else:
                add.append(describe.entry(name = label, content = depset(files)))

    # Avoid constructing a group per file just to fold it back into a wheel.
    if wheel:
        for dep in ctx.rule.attr.data:
            if _is_plain_data_file(dep):
                direct.append(dep[DefaultInfo].files.to_list()[0])
    return depset(direct, transitive = transitive)

def _dep_sources(dep, pyc, library):
    # A py_library propagates the Python outputs of a dependency without
    # PyInfo. Executables only take the dependency's default runfiles.
    sources = _py_info_files(dep, pyc)
    if library and not sources:
        files = [f for f in dep[DefaultInfo].files.to_list() if is_py_source(f)]
        if files:
            sources = [depset(files)]
    return sources

def _dep_fallback(ctx, dep):
    # _merge_python_deps already added files consumed through PyInfo.
    rf = dep[DefaultInfo].default_runfiles
    if PyLibraryGroupInfo in dep:
        return describe.entry(name = dep.label, content = describe.union(ctx, [rf] + _py_info_files(dep, _pyc_collection_enabled(ctx))))
    return None if _is_empty(rf) else describe.entry(name = dep.label, content = rf)

def _wheel_root(file):
    # whl_library puts Python code, data and scripts under one installation
    # root. Unrelated runfiles in the same Bazel package stay with their owner.
    path = "/" + file.short_path
    for directory in ["/site-packages/", "/bin/", "/data/", "/include/", "/scripts/"]:
        root, sep, _ = path.rpartition(directory)
        if sep:
            return root
    return None

def _wheel_packages(ctx, files):
    wheels = {}
    for f in files:
        if f.basename.lower() != "metadata":
            continue

        # Ignore metadata vendored inside another distribution.
        path = runfiles_root_path(ctx, f.short_path).partition("/")[2]
        root = paths.dirname(paths.dirname(path))

        # A hermetic interpreter ships its own pip metadata under
        # lib/pythonX.Y/site-packages. It is part of the runtime.
        if paths.basename(root) != "site-packages" or root.startswith("lib/python"):
            continue
        package, _ = get_package_and_version(ctx, [f], root)
        if package:
            key = _wheel_root(f)

            # A shared package with several wheels has ambiguous ownership.
            wheels[key] = package if key not in wheels else None
    return wheels

def _claim_wheels(ctx, add, covered, files):
    # A projected edge can contribute several wheels, while on_described
    # can return only one replacement. Emit the wheel pieces first and
    # leave the remaining files and links for the dependency's own group.
    wheels = _wheel_packages(ctx, files)
    if not wheels:
        return
    seen = covered.setdefault("files", {})
    by_package = {}
    for f in files:
        if f in seen:
            continue
        package = wheels.get(_wheel_root(f))
        if package:
            by_package.setdefault(package, []).append(f)
            seen[f] = None
    add.extend([_pypi_entry(package, depset(files)) for package, files in by_package.items()])

def _link_key(ctx, key, link):
    # Workspace and root links can also coincide with the file itself.
    # Do not merge different targets of a conflicting mapping.
    path = ctx.workspace_name + "/" + link.path if key == "symlinks" else link.path
    path = paths.normalize(path)
    f = link.target_file
    return f if path == runfiles_root_path(ctx, f.short_path) else (path, f)

def _data_members(ctx, edge, interpreter):
    rf = edge.runfiles
    if _is_empty(rf):
        return edge.files.to_list()
    files = rf.files.to_list()

    # Foreign rules can carry independently described Python applications.
    # A shared interpreter does not make their private groups overlap. Only
    # their own outputs are attributable to these edges.
    if interpreter and interpreter in files:
        return edge.files.to_list()
    members = edge.files.to_list() + files
    for key in ["symlinks", "root_symlinks"]:
        members.extend([_link_key(ctx, key, link) for link in getattr(rf, key).to_list()])
    return members

def _shared_inputs(ctx, target, deps, pyc, reserved = []):
    # Index the union once at the executable. Walking the closure in
    # each library's aspect would be quadratic on a chain of libraries.
    inputs = [dep[PyLibraryGroupInfo] for dep in deps + reserved if PyLibraryGroupInfo in dep]
    libraries = depset(transitive = [i.libraries for i in inputs]).to_list()
    if len(libraries) < 2:
        return None
    owners = {}
    conflicts = {}
    for lib in libraries:
        for f in lib.sources.to_list():
            if is_py_source(f) and owners.setdefault(f, lib.label) != lib.label:
                conflicts[f] = None

    # Repeated paths under the same data label already have one group.
    # Within a single library _library_edges assigns its data directly.
    interpreter = target[PyRuntimeInfo].interpreter if PyRuntimeInfo in target else None
    data = {}
    contested = {}
    project = {}
    shared_sources = {}
    for lib in libraries:
        for edge in lib.data:
            origin = (lib.label, edge.label)
            for member in _data_members(ctx, edge, interpreter):
                if member in owners and owners[member] != lib.label:
                    project[lib.label] = True
                    shared_sources[member] = None
                first = data.setdefault(member, origin)
                if first[0] != lib.label and first[1] != edge.label:
                    contested.setdefault(first[0], {})[member] = first[1]
                    contested.setdefault(lib.label, {})[member] = edge.label
    if not conflicts and not project and not contested:
        return None

    # Prefer forwarding an edge that carries its own nested groups (such
    # as a binary's runtime and wheels). Break ties independently of deps
    # order. Only the losing edge needs to be partitioned again.
    preferred = {}
    for info in inputs:
        pieces = info.libraries.to_list()
        preserve = bool(info.foreign)
        for lib in pieces:
            if any([not _projectable_data(edge) for edge in lib.data]):
                preserve = True
                break
        if preserve:
            for lib in pieces:
                preferred[lib.label] = True

    # A deps edge has already been assigned when processing data.
    fixed = {}
    for dep in reserved:
        if PyLibraryGroupInfo in dep:
            for lib in dep[PyLibraryGroupInfo].libraries.to_list():
                fixed[lib.label] = True
    ordered = sorted(libraries, key = lambda lib: (
        lib.label not in fixed,
        lib.label not in preferred,
        str(lib.label),
    ))

    # Bazel can create multiple File objects for the same compilation.
    # Keep every artifact under one label. Different exec paths stay distinct.
    bytecode = {}
    for f in conflicts:
        owners.pop(f)
    assigned = {}
    for lib in ordered:
        for member, label in contested.get(lib.label, {}).items():
            if assigned.setdefault(member, label) != label:
                project[lib.label] = True
        for f in lib.sources.to_list():
            if f in conflicts and owners.setdefault(f, lib.label) != lib.label:
                project[lib.label] = True
        for f in lib.required.to_list() + (lib.implicit.to_list() if pyc else []):
            bytecode.setdefault(f.path, lib.label)

    for f in shared_sources:
        assigned[f] = owners[f]
    return struct(project = project, owners = owners, bytecode = bytecode, assigned = assigned)

def _needs_projection(dep, shared):
    if shared and PyLibraryGroupInfo in dep:
        for lib in dep[PyLibraryGroupInfo].libraries.to_list():
            if lib.label in shared.project:
                return True
    return False

def _claim_library_inputs(ctx, add, covered, dep, actual, shared):
    # The protocol replaces a whole edge. Restore the independent owners
    # inside that edge, using only files that this binary actually ships.
    by_label = {}
    for f in actual:
        if f in covered["files"]:
            continue
        label = shared.bytecode.get(f.path) if f.extension == "pyc" else shared.owners.get(f)
        if label:
            by_label.setdefault(label, []).append(f)
            covered["files"][f] = None
    for label, files in by_label.items():
        add.append(describe.entry(
            name = label,
            content = depset(files),
            kind = _kind(label),
            rank = describe.RANK_EXECUTABLE if label.repo_name == "" else describe.RANK_SHARED_DEPS,
            merge_affinity = _MERGE_AFFINITY,
        ))
    for lib in dep[PyLibraryGroupInfo].libraries.to_list():
        for edge in lib.data:
            # Reserve forwarded siblings, runtime and wheels first. A
            # projected data rule keeps its remaining files and aliases
            # under its own label, including runfiles-only contributions.
            rf = edge.runfiles or ctx.runfiles()
            members = depset(transitive = [edge.files, rf.files])
            files = [f for f in members.to_list() if f in actual]
            piece = _claim_data(ctx, add, edge, covered, files, rf, shared.assigned)
            if piece:
                add.append(piece)

def _select_deps(ctx, deps, pyc, add, runtime, shared):
    # The aspect sees the configuration's pyc choice. A binary can override
    # it. Keep every compatible edge, including when only new pycs are needed.
    # The protocol can replace a dependency, but cannot remove a file
    # from its groups. Repartition only an incompatible view or an edge
    # that would otherwise duplicate a source in another group.
    configured = _pyc_collection_enabled(ctx)
    if not shared and pyc == configured:
        return {}

    covered = {"files": {}}
    projected = {}
    extras = {}
    for dep in deps:
        rf = dep[DefaultInfo].default_runfiles
        selected = depset(transitive = [rf.files] + _py_info_files(dep, pyc))
        actual = {f: None for f in selected.to_list()}
        if _needs_projection(dep, shared) and not rf.empty_filenames:
            projected[dep.label] = (dep, actual, rf)
            continue
        offered = actual
        if pyc != configured:
            normal = depset(transitive = [rf.files] + _py_info_files(dep, configured))
            offered = {f: None for f in normal.to_list()}
        if any([f not in actual for f in offered]):
            projected[dep.label] = (dep, actual, rf)
            continue
        covered["files"].update(actual)
        _new_links(covered, "symlinks", rf.symlinks)
        _new_links(covered, "root_symlinks", rf.root_symlinks)
        if actual != offered:
            wheels = _wheel_packages(ctx, rf.files.to_list())
            for f in actual:
                if f not in offered:
                    package = wheels.get(_wheel_root(f))
                    owner = (f.owner or dep.label) if f.extension == "pyc" else dep.label
                    extras.setdefault((package, None if package else owner), {})[f] = None

    for (package, label), files in extras.items():
        content = depset(files.keys())
        if package:
            add.append(_pypi_entry(package, content))
        else:
            add.append(describe.entry(name = label, content = content))

    # An unaffected sibling or the interpreter can already provide part of
    # a changed closure, e.g. a nested binary using the same runtime.
    if projected:
        covered["files"].update({f: None for f in runtime.files.to_list()})
        _new_links(covered, "symlinks", runtime.symlinks)
        _new_links(covered, "root_symlinks", runtime.root_symlinks)

    # Record only what each replacement actually contributes. A generator
    # sharing the same wheel may be the sole owner of its native payload.
    claimed = {}
    for dep, actual, rf in projected.values():
        claimed[dep.label] = [f for f in actual if f not in covered["files"]]
        _claim_wheels(ctx, add, covered, actual)
        if shared and PyLibraryGroupInfo in dep:
            _claim_library_inputs(ctx, add, covered, dep, actual, shared)
        entry = _claim(ctx, dep, covered, actual, rf)
        if entry:
            add.append(entry)
    return claimed

def _generator_wheels(ctx, rf, outputs):
    # A generated source can also relay an entire binary. Infer wheels only
    # when everything else in runfiles belongs to an installed distribution.
    if not rf or rf.empty_filenames:
        return []
    generated = {f: None for f in outputs.to_list() if not f.is_source and is_py_source(f)}
    if not generated:
        return []
    files = rf.files.to_list()
    wheels = _wheel_packages(ctx, files)
    if not wheels:
        return []
    members = [f for f in files if f not in generated]
    if len(members) == len(files) or not all([wheels.get(_wheel_root(f)) for f in members]):
        return []
    return members

def _wrapped_generators(ctx, dep):
    # Do not steal a nested executable's wheels: that edge already owns them.
    candidates = []
    owned = []
    for edge in dep[PyLibraryGroupInfo].foreign.to_list():
        members = _generator_wheels(ctx, edge.runfiles, edge.outputs)
        if members:
            candidates.append((edge, members))
        elif edge.runfiles:
            owned.append(edge.runfiles.files)
    if not candidates:
        return []
    seen = {f: None for f in depset(transitive = owned).to_list()}
    return [(edge, [f for f in members if f not in seen]) for edge, members in candidates]

def _projectable_data(edge):
    # A plain file or a bundle with aliases of its own outputs can be
    # projected by label. Other runfiles may carry nested groups.
    rf = edge.runfiles
    if _is_empty(rf):
        return True
    if rf.empty_filenames or not edge.files:
        return False
    outputs = {f: None for f in edge.files.to_list()}
    return (all([f in outputs for f in rf.files.to_list()]) and
            all([link.target_file in outputs for links in [rf.symlinks, rf.root_symlinks] for link in links.to_list()]))

def _reserve_deps(ctx, deps, generators, wrappers, pyc, library, add, replaced):
    # Prefer explicit owners regardless of the order of the deps attribute.
    covered = {"files": {}}
    protected = {}
    wrapper_data = {}
    for dep in deps:
        candidates = wrappers.get(dep.label)
        if not candidates:
            continue

        # Replacing a mixed library would also replace the groups of its
        # nested binaries, data and ordinary deps. Keep it intact and project
        # the competing wheel instead. In particular, never materialize an
        # entire second interpreter in the wrapper's group.
        known = [dep[PyInfo].direct_original_sources] + [edge.runfiles.files for edge, _ in candidates]
        wrapper_data[dep.label] = [
            edge
            for edge in dep[PyLibraryGroupInfo].data.to_list()
            if _projectable_data(edge)
        ]
        known.extend([edge.files for edge in wrapper_data[dep.label]])
        known = {f: None for f in depset(transitive = known).to_list()}
        if any([f not in known for f in dep[DefaultInfo].default_runfiles.files.to_list()]):
            protected.update({f: None for _, members in candidates for f in members})
            wrappers.pop(dep.label)

    siblings = []
    for dep in deps:
        if dep.label in replaced:
            covered["files"].update({f: None for f in replaced[dep.label]})
            continue
        if dep.label in generators or dep.label in wrappers:
            continue
        rf = dep[DefaultInfo].default_runfiles
        files = depset(transitive = [rf.files] + _dep_sources(dep, pyc, library)).to_list()
        if protected and PyLibraryGroupInfo in dep and not dep[PyLibraryGroupInfo].foreign and not rf.empty_filenames:
            if any([f in protected for f in files]):
                siblings.append((dep, files, rf))
                continue
        covered["files"].update({f: None for f in files})
        _new_links(covered, "symlinks", rf.symlinks)
        _new_links(covered, "root_symlinks", rf.root_symlinks)

    for dep, files, rf in siblings:
        replaced[dep.label] = True
        _claim_wheels(ctx, add, covered, files)
        piece = _claim(ctx, dep, covered, files, rf)
        if piece:
            add.append(piece)

    # When two wrappers relay the same wheel, project both. Otherwise
    # reversing deps would move the entire wheel between generator groups.
    owner = {}
    shared = {}
    for label, candidates in wrappers.items():
        for _, members in candidates:
            for f in members:
                other = owner.setdefault(f, label)
                if other != label:
                    shared[other] = True
                    shared[label] = True

    # Only project a wrapper where a generator and a sibling really share
    # files. Claim the wheel, generated source and remaining library inputs
    # separately, including the generator's aliases.
    for dep in deps:
        candidates = wrappers.get(dep.label)
        if not candidates:
            continue
        rf = dep[DefaultInfo].default_runfiles
        files = depset(transitive = [rf.files] + _py_info_files(dep, pyc)).to_list()
        if dep.label not in shared and not any([f in covered["files"] for _, members in candidates for f in members]):
            covered["files"].update({f: None for f in files})
            _new_links(covered, "symlinks", rf.symlinks)
            _new_links(covered, "root_symlinks", rf.root_symlinks)
            continue
        replaced[dep.label] = True
        _claim_wheels(ctx, add, covered, files)
        for edge in wrapper_data[dep.label]:
            piece = _claim(ctx, edge, covered, edge.files.to_list(), edge.runfiles or ctx.runfiles())
            if piece:
                add.append(piece)
        for edge, _ in candidates:
            piece = _claim(ctx, edge, covered, edge.runfiles.files.to_list(), edge.runfiles)
            if piece:
                add.append(piece)
        piece = _claim(ctx, dep, covered, files, rf)
        if piece:
            add.append(piece)
    return covered

def _merge_python_deps(ctx, add, *, library = False, projected = {}, attr = "deps"):
    """Forward explicit groups and claim only unowned opaque generator inputs."""
    pyc = _pyc_collection_enabled(ctx)
    deps = ctx.rule.attr.deps if attr == "deps" else [getattr(ctx.rule.attr, attr)]
    generators = {}
    wrappers = {}
    extra = {}
    for dep in deps:
        if dep.label in projected:
            continue
        rf = dep[DefaultInfo].default_runfiles
        if PyLibraryGroupInfo in dep:
            if len(deps) > 1 and dep[PyLibraryGroupInfo].foreign and not rf.empty_filenames:
                candidates = _wrapped_generators(ctx, dep)
                if candidates:
                    wrappers[dep.label] = candidates
            continue
        sources = _dep_sources(dep, pyc, library)
        if not sources:
            continue
        seen = {f: None for f in rf.files.to_list()}
        missing = [f for f in depset(transitive = sources).to_list() if f not in seen]
        if missing:
            extra[dep.label] = missing
        if PyExecutableInfo not in dep and _generator_wheels(ctx, rf, dep[DefaultInfo].files):
            generators[dep.label] = rf

    # A fallback can only return one entry. Keep the generated outputs, links
    # and any unclaimed wheel payload together, but only for opaque edges.
    # node.add would duplicate files that a vendor has explicitly grouped.
    covered = {"files": {}}
    replaced = dict(projected)
    if generators or wrappers:
        covered = _reserve_deps(ctx, deps, generators, wrappers, pyc, library, add, replaced)

    for label, files in extra.items():
        if label in generators:
            files = [f for f in files if f not in covered["files"]]
            covered["files"].update({f: None for f in files})
        if files:
            add.append(describe.entry(name = label, content = depset(files)))

    if not generators and not replaced:
        return describe.merge_from(attr, fallback = _dep_fallback)

    def _fallback(ctx, dep):
        if dep.label in replaced:
            return None
        rf = generators.get(dep.label)
        if rf != None:
            return _claim(ctx, dep, covered, rf.files.to_list(), rf)
        return _dep_fallback(ctx, dep)

    def _described(ctx, dep):
        if dep.label in replaced:
            return None
        rf = generators.get(dep.label)
        if rf != None:
            files = rf.files.to_list()

            # Preserve a vendor's own grouping whenever its entire view
            # fits. A partial overlap requires replacing this edge.
            overlaps = _overlaps(covered, files, rf)
            piece = _claim(ctx, dep, covered, files, rf)
            if overlaps:
                return piece
        return "forward"

    return describe.merge_from(attr, fallback = _fallback, on_described = _described)

def _data_rule_fallback(ctx, dep):
    default_info = dep[DefaultInfo]
    if not default_info.files and _is_empty(default_info.data_runfiles):
        return None
    content = describe.union(ctx, [default_info.files, default_info.data_runfiles])
    return describe.entry(name = dep.label, content = content)

def _wheel_data_fallback(ctx, dep):
    # _own_files already collected the distribution's plain files.
    return None if _is_plain_data_file(dep) else _data_rule_fallback(ctx, dep)

def _includes_links(actual, normal):
    if not normal:
        return True
    links = {(link.path, link.target_file): None for link in actual.to_list()}
    for link in normal.to_list():
        if (link.path, link.target_file) not in links:
            return False
    return True

def _offered(dep, actual, rf, pyc):
    # Only Python libraries describe their PyInfo in addition to the
    # default runfiles. A foreign provider can describe a much smaller tree.
    default = dep[DefaultInfo].default_runfiles
    if rf != default and not (
        _includes_links(rf.symlinks, default.symlinks) and
        _includes_links(rf.root_symlinks, default.root_symlinks) and
        sorted(rf.empty_filenames.to_list()) == sorted(default.empty_filenames.to_list())
    ):
        return None
    extra = _py_info_files(dep, pyc) if PyLibraryGroupInfo in dep else []
    files = {f: None for f in depset(transitive = [default.files] + extra).to_list()}
    for f in files:
        if f not in actual:
            return None
    return files

def _claim(ctx, dep, covered, files, rf):
    # A repeated destination and target have one owner. Keep aliases with
    # different paths even when they all point at the same file.
    seen = covered.setdefault("files", {})
    direct = [f for f in files if f not in seen]
    seen.update({f: None for f in direct})
    symlinks = _new_links(covered, "symlinks", rf.symlinks)
    roots = _new_links(covered, "root_symlinks", rf.root_symlinks)
    content = ctx.runfiles(files = direct, symlinks = symlinks, root_symlinks = roots)
    if _is_empty(content):
        return None
    return describe.entry(name = dep.label, content = content)

def _claim_data(ctx, add, dep, covered, files, rf, assigned):
    # Retain all of Bazel's raw components. If a file, workspace alias
    # and root alias resolve to the same destination and target, attach
    # the remaining representations to the owner we already selected.
    if not assigned:
        return _claim(ctx, dep, covered, files, rf)
    extras = {}
    for f in files:
        owner = assigned.get(f)
        if owner and owner != dep.label and f not in covered["files"]:
            covered["files"][f] = None
            extras.setdefault(owner, {}).setdefault("files", []).append(f)
    for key in ["symlinks", "root_symlinks"]:
        seen = covered.setdefault(key, {})
        for link in getattr(rf, key).to_list():
            owner = assigned.get(_link_key(ctx, key, link))
            raw = (link.path, link.target_file)
            if owner and owner != dep.label and raw not in seen:
                seen[raw] = None
                extras.setdefault(owner, {}).setdefault(key, []).append(link)
    for label, parts in extras.items():
        add.append(describe.entry(name = label, content = ctx.runfiles(
            files = parts.get("files", []),
            symlinks = depset(parts.get("symlinks", [])),
            root_symlinks = depset(parts.get("root_symlinks", [])),
        )))
    return _claim(ctx, dep, covered, files, rf)

def _direct_link_owners(ctx, views, own, covered):
    # Check only direct data aliases. Reserve files before links so that
    # reversing a filegroup and its alias does not change their owner.
    aliases = {}
    for key, (dep, _, rf, _) in views.items():
        if not key[0] or _has_py_info(dep) or rf.empty_filenames:
            continue
        for kind in ["symlinks", "root_symlinks"]:
            for link in getattr(rf, kind).to_list():
                member = _link_key(ctx, kind, link)
                aliases.setdefault(member, []).append((key, kind))
    if not aliases:
        return {}

    # A link at its target's own path may also coincide with a source
    # selected through PyInfo. Only the actual runfiles view counts.
    owners = {}
    if any([f in covered["files"] for f in aliases]):
        owners.update({f: ctx.label for f in own.to_list() if f in aliases})
        for dep in ctx.rule.attr.deps:
            if PyLibraryGroupInfo in dep:
                for lib in dep[PyLibraryGroupInfo].libraries.to_list():
                    for f in lib.sources.to_list():
                        if f in aliases and f in covered["files"]:
                            owners.setdefault(f, lib.label)
    for dep in ctx.rule.attr.data:
        if _is_plain_data_file(dep):
            f = dep[DefaultInfo].files.to_list()[0]
            if f in aliases:
                owners.setdefault(f, dep.label)
    for key, (dep, actual, _, _) in views.items():
        if key[0] and not _has_py_info(dep):
            for f in actual:
                if f in aliases:
                    owners.setdefault(f, dep.label)
    for member, links in aliases.items():
        # Equal raw aliases already go through _new_links. Do not replace
        # a forwarded binary just because it shares a transitive mapping.
        if member not in owners and all([kind == links[0][1] for _, kind in links]):
            continue
        for key, _ in links:
            dep, actual, rf, _ = views[key]
            if owners.setdefault(member, dep.label) != dep.label:
                views[key] = (dep, actual, rf, None)
    return owners

def _library_edges(target, ctx, pyc, add, own, extra_deps = [], runtime = None, wheel = False):
    # Reserve dependency closures before assigning plain files or projecting
    # partial views. The order of sibling attributes must not decide whether
    # a complete nested binary can keep its groups.
    covered = {}
    views = {}
    configured = _pyc_collection_enabled(ctx)

    def _index_deps():
        if "files" in covered:
            return
        transitive = [own]
        for edge in ctx.rule.attr.deps + extra_deps:
            transitive.extend(_dep_sources(edge, pyc, PyLibraryGroupInfo in target))
            other = edge[DefaultInfo].default_runfiles
            transitive.append(other.files)
            _new_links(covered, "symlinks", other.symlinks)
            _new_links(covered, "root_symlinks", other.root_symlinks)
        covered["files"] = {f: None for f in depset(transitive = transitive).to_list()}

    def _plan(dep, data, files, rf):
        _index_deps()
        actual = {f: None for f in depset(transitive = [files, rf.files]).to_list()}
        offered = _offered(dep, actual, rf, configured)
        normal = dep[DefaultInfo].default_runfiles

        # Sharing transitive runfiles with a foreign binary is normal.
        # Its runtime, dependencies and their aliases already have owners.
        # Project a repeated direct output, but leave transitive groups
        # intact even in a py_library that knows nothing about the runtime.
        if offered != None and PyExecutableInfo not in dep:
            # Non-Python srcs contribute only their default runfiles here.
            # A regular or coverage dependency may already own part of them.
            if PyLibraryGroupInfo in dep or (not data and not _has_py_info(dep)):
                if _overlaps(covered, offered, normal):
                    offered = None
            elif any([f in covered["files"] and f in offered for f in dep[DefaultInfo].files.to_list()]):
                offered = None
        views[(data, dep.label)] = (dep, actual, rf, offered)

    for dep in [] if wheel else ctx.rule.attr.data:
        if not _is_plain_data_file(dep):
            default = dep[DefaultInfo]
            _plan(dep, True, default.files, default.data_runfiles)
    retained = None
    for dep in ctx.rule.attr.srcs:
        default = dep[DefaultInfo]
        rf = default.default_runfiles
        if not _has_py_info(dep):
            # The parent's group already contains the source outputs.
            if not _is_empty(rf):
                _plan(dep, False, depset(), rf)
            continue
        if pyc and retained == None:
            retained = {f: None for f in target[DefaultInfo].files.to_list()}
        files = depset([
            f
            for f in default.files.to_list()
            if is_py_source(f) and (not pyc or f in retained)
        ])
        _plan(dep, False, files, rf)

    assigned = _direct_link_owners(ctx, views, own, covered)

    # All views were planned against the same reserved inputs. Two data
    # edges can therefore both offer a library source neither one owns
    # exclusively. Decide which to forward before claiming any extras.
    libraries = [dep for dep, _, _, _ in views.values() if PyLibraryGroupInfo in dep]
    shared = _shared_inputs(ctx, target, libraries, pyc, ctx.rule.attr.deps + extra_deps) if libraries else None
    if shared:
        for key in views.keys():
            dep, actual, rf, offered = views[key]
            if offered != None and not rf.empty_filenames and _needs_projection(dep, shared):
                views[key] = (dep, actual, rf, None)

    if runtime and views:
        covered["files"].update({f: None for f in runtime.files.to_list()})
        _new_links(covered, "symlinks", runtime.symlinks)
        _new_links(covered, "root_symlinks", runtime.root_symlinks)

    # on_described can only forward or replace. Add any extra outputs and
    # links separately, so a superset edge can still forward all the groups.
    fallback = {}
    for key, (dep, actual, rf, offered) in views.items():
        if offered == None:
            continue
        normal = dep[DefaultInfo].default_runfiles
        piece = _claim(ctx, dep, covered, offered, normal)
        fallback[key] = describe.entry(name = dep.label, content = normal) if normal.empty_filenames else piece

    described = {}
    for key, (dep, actual, rf, offered) in views.items():
        if offered != None:
            described[key] = "forward"
            extra = _claim(ctx, dep, covered, actual, rf)
            if extra:
                add.append(extra)
        elif rf.empty_filenames:
            fallback[key] = describe.entry(name = dep.label, content = describe.union(ctx, [depset(actual.keys()), rf]))
            described[key] = fallback[key]
        else:
            if PyLibraryGroupInfo in dep:
                _claim_wheels(ctx, add, covered, actual)
                if shared:
                    _claim_library_inputs(ctx, add, covered, dep, actual, shared)
            fallback[key] = _claim_data(ctx, add, dep, covered, actual, rf, assigned if key[0] else {})
            described[key] = fallback[key]

    def _data(dep, entries):
        if (True, dep.label) in entries:
            return entries[(True, dep.label)]
        _index_deps()
        files = dep[DefaultInfo].files
        file = files.to_list()[0]
        if file in covered["files"]:
            return None
        covered["files"][file] = None
        return describe.entry(name = dep.label, content = files, weight = 1)

    return struct(
        data = lambda ctx, dep: _data(dep, described),
        data_fallback = lambda ctx, dep: _data(dep, fallback),
        srcs = lambda ctx, dep: described.get((False, dep.label)),
        srcs_fallback = lambda ctx, dep: fallback.get((False, dep.label)),
    )

def _overlaps(covered, files, rf):
    for f in files:
        if f in covered["files"]:
            return True
    for key in ["symlinks", "root_symlinks"]:
        seen = covered.get(key, {})
        for link in getattr(rf, key).to_list():
            if (link.path, link.target_file) in seen:
                return True
    return False

def _new_links(covered, key, links):
    if not links:
        return depset()
    seen = covered.setdefault(key, {})
    new = [link for link in links.to_list() if (link.path, link.target_file) not in seen]
    seen.update({(link.path, link.target_file): None for link in new})
    return depset(new)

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
    add = []
    content = _own_files(target, ctx, pyc_collection_enabled, add, wheel = bool(package))
    edges = _library_edges(target, ctx, pyc_collection_enabled, add, content, wheel = bool(package))
    weight = len(ctx.rule.files.srcs)
    if package:
        weight += len(ctx.rule.files.data)
        entry = _pypi_entry(package, content, weight)

        # whl_library lists a console script in `data` both on its own and in a
        # filegroup, which would put it in two groups.
        data = describe.merge_from(
            "data",
            fallback = _wheel_data_fallback,
            on_described = _wheel_data_fallback,
            into = entry.name,
        )
    else:
        data = describe.merge_from("data", fallback = edges.data_fallback, on_described = edges.data)
        kind = _kind(ctx.label)
        entry = describe.entry(
            name = ctx.label,
            content = content,
            kind = kind,
            rank = describe.RANK_SHARED_DEPS if kind == "third_party" else describe.RANK_EXECUTABLE,
            weight = weight,
            merge_affinity = _MERGE_AFFINITY,
        )
    if content:
        add.append(entry)

    # Type-only edges propagate PyInfo files without the dependency's runfiles.
    # Name the piece after the dependency so diamonds and regular deps meet.
    if ctx.rule.attr.pyi_deps and PyiDepsToRunfilesFlag.is_enabled(struct(attr = ctx.rule.attr, var = ctx.var)):
        regular = [content]
        for dep in ctx.rule.attr.deps:
            regular.extend(_dep_sources(dep, pyc_collection_enabled, True))
            regular.append(dep[DefaultInfo].default_runfiles.files)
        seen = {f: None for f in depset(transitive = regular).to_list()}
        for dep in ctx.rule.attr.pyi_deps:
            selected = depset(transitive = _py_info_files(dep, pyc_collection_enabled))
            files = [f for f in selected.to_list() if f not in seen]
            if files:
                seen.update({f: None for f in files})
                add.append(describe.entry(name = dep.label, content = depset(files)))
    deps = _merge_python_deps(ctx, add, library = True)
    return describe.node(
        add = add,
        merge_from = [
            data,
            deps,
            describe.merge_from("srcs", fallback = edges.srcs_fallback, on_described = edges.srcs),
        ],
    )

py_library_runfiles_group_describer = describe.make_describer_rule(
    describe = _describe_py_library,
)

def _venv_entries(ctx, venv_runfiles, deps):
    """Moves the venv's links to PyPI distribution files into their groups.

    A packager that stores symlinks as copies of their targets can then keep each
    link next to the file it points to, instead of copying the file (typically a
    shared library) into the binary's group.

    Args:
        ctx: {type}`ctx` the aspect ctx of the binary.
        venv_runfiles: {type}`runfiles` the binary's `PyExecutableInfo.venv_runfiles`.
        deps: {type}`list[Target]` the dependencies contributing venv links.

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
        for dep in deps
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

def _split_inits(ctx, expected, content, runtime, deps):
    # Bazel computes legacy __init__.py names from the entire merged tree,
    # including the toolchain and venv. Try the two natural owners first.
    # Accept only an exact, disjoint partition. For example, two external
    # repositories can both generate ../__init__.py, and a real __init__.py
    # in a dependency can suppress a file that would otherwise be generated.
    for dep in ctx.rule.attr.data:
        if dep[DefaultInfo].data_runfiles.empty_filenames:
            return None
    for dep in ctx.rule.attr.srcs + deps:
        if dep[DefaultInfo].default_runfiles.empty_filenames:
            return None
    binary = py_internal.merge_runfiles_with_generated_inits_empty_files_supplier(
        ctx = ctx,
        runfiles = describe.union(ctx, content + [ctx.runfiles()]),
    )
    interpreter = py_internal.merge_runfiles_with_generated_inits_empty_files_supplier(
        ctx = ctx,
        runfiles = runtime,
    )
    actual = binary.empty_filenames.to_list() + interpreter.empty_filenames.to_list()
    if sorted(actual) == sorted(expected.to_list()):
        return binary, interpreter
    return None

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

    # Match _get_base_runfiles_for_binary. Coverage replaces the toolchain's
    # coverage files and otherwise contributes like a normal Python dependency.
    tool_config = py_internal.is_tool_configuration(ctx)
    custom_coverage = (
        ctx.configuration.coverage_enabled and
        not tool_config and
        SentinelInfo not in ctx.rule.attr._coverage_flag
    )
    extra = {}
    if not tool_config:
        extra["_debugger_flag"] = ctx.rule.attr._debugger_flag
    if custom_coverage:
        extra["_coverage_flag"] = ctx.rule.attr._coverage_flag

    add = []
    deps = ctx.rule.attr.deps + extra.values()
    shared = _shared_inputs(ctx, target, deps, pyc_collection_enabled)
    own = _own_files(target, ctx, pyc_collection_enabled, add, extra_deps = extra.values(), shared = shared)
    content = [
        own,
        depset([f for f in (info.build_data_file, info.stage2_bootstrap) if f]),
    ]

    # _write_build_data stages both workspace status files for stamped builds.
    if is_stamping_enabled(ctx.rule.attr) and not tool_config:
        content.append(depset([ctx.info_file, ctx.version_file]))
    venv_runfiles = info.venv_runfiles
    runtime = target[RuntimeGroupInfo]
    runtime_files = runtime.runfiles
    if venv_runfiles and venv_runfiles.root_symlinks:
        entries, venv_runfiles = _venv_entries(ctx, venv_runfiles, deps)
        add.extend(entries)
    content.extend([rf for rf in (venv_runfiles, info.venv_interpreter_runfiles) if rf])

    expected = target[DefaultInfo].default_runfiles.empty_filenames
    split = _split_inits(ctx, expected, content, runtime_files, deps) if expected else None
    if expected and not split:
        # Starlark cannot assign an arbitrary list of empty paths to a group.
        # Retain Bazel's original supplier, including all the inputs it saw.
        original = target[DefaultInfo].default_runfiles
        content = [original]
        add = []

        # A directory may hide a projected module before Bazel generates
        # initializers. Give packagers a supplier they can merge with just
        # the visible inputs. The supplier may come from a nested binary
        # even if this target opted out. Verify it against the original.
        seed = py_internal.merge_runfiles_with_generated_inits_empty_files_supplier(
            ctx = ctx,
            runfiles = ctx.runfiles(files = [target[DefaultInfo].files_to_run.executable]),
        )
        inputs = ctx.runfiles(
            transitive_files = original.files,
            symlinks = original.symlinks,
            root_symlinks = original.root_symlinks,
        )
        if sorted(seed.merge(inputs).empty_filenames.to_list()) == sorted(expected.to_list()):
            add.append(describe.entry(name = ctx.label, content = seed))
        merge_from = []
    else:
        if split:
            binary, runtime_files = split
            content = [binary]
        projected = _select_deps(ctx, deps, pyc_collection_enabled, add, runtime_files, shared)
        edges = _library_edges(target, ctx, pyc_collection_enabled, add, own, extra.values(), runtime_files)
        merge_from = [
            _merge_python_deps(ctx, add, projected = projected, attr = attr)
            for attr in extra
        ] + [
            describe.merge_from("data", fallback = edges.data_fallback, on_described = edges.data),
            _merge_python_deps(ctx, add, projected = projected),
            describe.merge_from("srcs", fallback = edges.srcs_fallback, on_described = edges.srcs),
        ]

        # ToolchainInfo can be forwarded without forwarding the pair's
        # describer. Share the pair's layer only when we can identify it.
        toolchains = getattr(ctx.rule, "toolchains", {})
        if (not split and not custom_coverage and runtime.pair_label and RUNTIME_GROUP_TOOLCHAIN in toolchains and
            getattr(toolchains[RUNTIME_GROUP_TOOLCHAIN], "label", None) == runtime.pair_label):
            merge_from.append(_RUNTIME_MERGE_FROM)
        elif not _is_empty(runtime_files):
            add.append(_runtime_entry(runtime_files))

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
