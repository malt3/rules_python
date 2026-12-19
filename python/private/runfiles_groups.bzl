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

def _own_files(target, ctx, pyc_collection_enabled, add, *, wheel = False, extra_deps = []):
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
        if shared_pycs:
            direct.extend(info.direct_implicit_pyc_files.to_list())
        else:
            transitive.append(info.direct_implicit_pyc_files)
    else:
        direct.extend([f for f in sources if is_py_source(f)])

    if shared_pycs:
        by_label = {}
        for file in direct:
            by_label.setdefault(shared_pycs.get(file.path), []).append(file)
        direct = by_label.pop(None, [])
        for label, files in by_label.items():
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
        if paths.basename(root) != "site-packages":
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

def _select_pyc(ctx, deps, pyc, add, runtime):
    # The aspect sees the configuration's pyc choice. A binary can override
    # it. Keep every compatible edge, including when only new pycs are needed.
    # RC2 can replace a dependency, but cannot remove a file from its groups.
    # Only re-partition the edges that would otherwise ship unwanted files.
    if pyc == _pyc_collection_enabled(ctx):
        return {}

    covered = {"files": {}}
    projected = {}
    extras = {}
    for dep in deps:
        rf = dep[DefaultInfo].default_runfiles
        selected = depset(transitive = [rf.files] + _py_info_files(dep, pyc))
        normal = depset(transitive = [rf.files] + _py_info_files(dep, not pyc))
        actual = {f: None for f in selected.to_list()}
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
    for dep, actual, rf in projected.values():
        _claim_wheels(ctx, add, covered, actual)
        entry = _claim(ctx, dep, covered, actual, rf)
        if entry:
            add.append(entry)
    return projected

def _merge_python_deps(ctx, add, *, library = False, projected = {}, attr = "deps"):
    """Keep wheel runfiles forwarded by generated libraries in the wheel group.

    A rule such as py_proto_library can expose generated sources through PyInfo
    and forward its runtime's files through DefaultInfo. The same wheel can
    also arrive through a normal py_library edge. Both paths must use the same
    distribution name, even when the generated library is its only consumer.
    """
    generated = {}
    for dep in ctx.rule.attr.deps if attr == "deps" else [getattr(ctx.rule.attr, attr)]:
        # Ordinary Python libraries already describe their dependencies. Avoid
        # expanding their transitive runfiles, including those of wheel wrappers.
        if dep.label in projected or PyLibraryGroupInfo in dep:
            continue
        sources = _dep_sources(dep, _pyc_collection_enabled(ctx), library)
        if not sources:
            continue
        rf = dep[DefaultInfo].default_runfiles
        files = rf.files.to_list()
        wheels = {} if rf.empty_filenames or PyExecutableInfo in dep else _wheel_packages(ctx, files)
        if not wheels:
            # A third-party describer can cover exactly default_runfiles.
            # Supplement it with the additional sources consumed on this edge.
            seen = {f: None for f in files}
            extra = [f for f in depset(transitive = sources).to_list() if f not in seen]
            if extra:
                add.append(describe.entry(name = dep.label, content = depset(extra)))
            continue

        # Some generators forward the wheel's .py files through PyInfo too.
        # Partition the union so the wheel owns each file on both paths.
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
    if not generated and not projected:
        return describe.merge_from(attr, fallback = _dep_fallback)
    return describe.merge_from(
        attr,
        fallback = lambda ctx, dep: None if dep.label in projected else generated.get(dep.label) or _dep_fallback(ctx, dep),
        on_described = lambda ctx, dep: None if dep.label in projected else generated.get(dep.label, "forward"),
    )

def _data_rule_fallback(ctx, dep):
    default_info = dep[DefaultInfo]
    if not default_info.files and _is_empty(default_info.data_runfiles):
        return None
    content = describe.union(ctx, [default_info.files, default_info.data_runfiles])
    return describe.entry(name = dep.label, content = content)

def _wheel_data_fallback(ctx, dep):
    # _own_files already collected the distribution's plain files.
    return None if _is_plain_data_file(dep) else _data_rule_fallback(ctx, dep)

def _same_links(left, right):
    return (
        {(link.path, link.target_file): None for link in left.to_list()} ==
        {(link.path, link.target_file): None for link in right.to_list()}
    )

def _matches_description(dep, files, rf, pyc):
    # A normal Python dependency contributes default runfiles and the
    # selected PyInfo files. Other describers cover default runfiles.
    normal = dep[DefaultInfo].default_runfiles
    if rf != normal and not (
        _same_links(rf.symlinks, normal.symlinks) and
        _same_links(rf.root_symlinks, normal.root_symlinks) and
        sorted(rf.empty_filenames.to_list()) == sorted(normal.empty_filenames.to_list())
    ):
        return False

    # Foreign rules can expose PyInfo while describing only default_runfiles.
    extra = _py_info_files(dep, pyc) if PyLibraryGroupInfo in dep else []
    expected = depset(transitive = [normal.files] + extra)
    return files == {f: None for f in expected.to_list()}

def _claim(ctx, dep, covered, files, rf, *, forward = False):
    # A repeated destination and target have one owner. Keep aliases with
    # different paths even when they all point at the same file.
    seen = covered.setdefault("files", {})
    direct = [f for f in files if f not in seen]
    seen.update({f: None for f in direct})
    symlinks = _new_links(covered, "symlinks", rf.symlinks)
    roots = _new_links(covered, "root_symlinks", rf.root_symlinks)
    if (forward and len(direct) == len(files) and
        len(symlinks.to_list()) == len(rf.symlinks.to_list()) and
        len(roots.to_list()) == len(rf.root_symlinks.to_list())):
        return "forward"
    content = ctx.runfiles(files = direct, symlinks = symlinks, root_symlinks = roots)
    if _is_empty(content):
        return None
    return describe.entry(name = dep.label, content = content)

def _library_edges(target, ctx, pyc, add, own, extra_deps = []):
    # Index a dependency closure at most once, and only when another edge
    # could contribute the same paths. Ordinary source files need no index.
    covered = {}
    data_views = {}
    retained = {}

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

    # Reserve complete Python data views together before projecting any
    # siblings. Two complete libraries can share the same transitive group,
    # e.g. a wheel and its dependency listed in either order.
    if add != None:
        for dep in ctx.rule.attr.data:
            if PyLibraryGroupInfo not in dep:
                continue
            _index_deps()
            default = dep[DefaultInfo]
            rf = default.data_runfiles
            actual = {f: None for f in depset(transitive = [default.files, rf.files]).to_list()}
            complete = _matches_description(dep, actual, rf, _pyc_collection_enabled(ctx))
            if complete and _overlaps(covered, actual, rf):
                complete = False
            data_views[dep.label] = (actual, complete)

        for dep in ctx.rule.attr.data:
            if dep.label not in data_views:
                continue
            actual, complete = data_views[dep.label]
            rf = dep[DefaultInfo].data_runfiles
            if complete:
                covered["files"].update(actual)
                _new_links(covered, "symlinks", rf.symlinks)
                _new_links(covered, "root_symlinks", rf.root_symlinks)
            elif not rf.empty_filenames:
                _claim_wheels(ctx, add, covered, actual)

    def _data_fallback(ctx, dep):
        default = dep[DefaultInfo]
        _index_deps()
        if _is_plain_data_file(dep):
            file = default.files.to_list()[0]
            if file in covered["files"]:
                return None
            covered["files"][file] = None
            return describe.entry(name = dep.label, content = default.files, weight = 1)
        rf = default.data_runfiles
        if rf.empty_filenames:
            return _data_rule_fallback(ctx, dep)
        files = depset(transitive = [default.files, rf.files]).to_list()
        return _claim(ctx, dep, covered, files, rf)

    def _project(ctx, dep, data, described = True):
        # A binary's data runfiles already include its executable and runtime.
        if PyExecutableInfo in dep and described:
            return "forward"
        default = dep[DefaultInfo]
        rf = default.data_runfiles if data else default.default_runfiles
        if not data and not _has_py_info(dep) and _is_empty(rf):
            return None

        _index_deps()
        if data and dep.label in data_views:
            actual, complete = data_views[dep.label]
            if complete:
                return "forward"
        else:
            files = default.files
            if not data:
                # Only the parent's retained Python sources and the child's
                # default runfiles travel through srcs. Non-Python providers'
                # source outputs are already in the parent's own group.
                if pyc and "files" not in retained:
                    retained["files"] = {f: None for f in target[DefaultInfo].files.to_list()}
                files = depset([
                    f
                    for f in default.files.to_list()
                    if is_py_source(f) and (not pyc or f in retained["files"])
                ] if _has_py_info(dep) else [])
            actual = {f: None for f in depset(transitive = [files, rf.files]).to_list()}
            complete = described and _matches_description(dep, actual, rf, _pyc_collection_enabled(ctx))

        if rf.empty_filenames:
            return "forward" if complete else describe.entry(name = dep.label, content = describe.union(ctx, [depset(actual.keys()), rf]))
        return _claim(ctx, dep, covered, actual, rf, forward = complete)

    return struct(
        data = lambda ctx, dep: _project(ctx, dep, True),
        data_fallback = _data_fallback,
        srcs = lambda ctx, dep: _project(ctx, dep, False),
        srcs_fallback = lambda ctx, dep: _project(ctx, dep, False, described = False),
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
    edges = _library_edges(target, ctx, pyc_collection_enabled, None if package else add, content)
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
        for dep in ctx.rule.attr.pyi_deps:
            files = depset(transitive = _py_info_files(dep, pyc_collection_enabled))
            if files:
                add.append(describe.entry(name = dep.label, content = files))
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
    own = _own_files(target, ctx, pyc_collection_enabled, add, extra_deps = extra.values())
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
    deps = ctx.rule.attr.deps + extra.values()
    if venv_runfiles and venv_runfiles.root_symlinks:
        entries, venv_runfiles = _venv_entries(ctx, venv_runfiles, deps)
        add.extend(entries)
    content.extend([rf for rf in (venv_runfiles, info.venv_interpreter_runfiles) if rf])

    expected = target[DefaultInfo].default_runfiles.empty_filenames
    split = _split_inits(ctx, expected, content, runtime_files, deps) if expected else None
    if expected and not split:
        # Starlark cannot assign an arbitrary list of empty paths to a group.
        # Retain Bazel's original supplier, including all the inputs it saw.
        content = [target[DefaultInfo].default_runfiles]
        add = []
        merge_from = []
    else:
        if split:
            binary, runtime_files = split
            content = [binary]
        projected = _select_pyc(ctx, deps, pyc_collection_enabled, add, runtime_files)
        edges = _library_edges(target, ctx, pyc_collection_enabled, add, own, extra.values())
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
