"""Tests for what ends up in which runfiles group."""

load("@bazel_features//:features.bzl", "bazel_features")
load("@rules_runfiles_group//runfiles_group:identity_packager.bzl", "RunfilesGroupIdentityInfo", "runfiles_groups_identity_aspect")
load("@rules_runfiles_group//runfiles_group:packager.bzl", "packager")
load("@rules_runfiles_group//runfiles_group:policy.bzl", "runfiles_group_policy")
load("@rules_runfiles_group//runfiles_group:providers.bzl", "RunfilesGroupBucketInfo")
load("@rules_testing//lib:analysis_test.bzl", "analysis_test")
load("@rules_testing//lib:test_suite.bzl", "test_suite")
load("@rules_testing//lib:truth.bzl", "matching")
load("@rules_testing//lib:util.bzl", rt_util = "util")
load("//python:py_binary.bzl", "py_binary")
load("//python:py_library.bzl", "py_library")
load("//python/private:common_labels.bzl", "labels")  # buildifier: disable=bzl-visibility
load("//tests/support:support.bzl", "CC_TOOLCHAIN", "NOT_WINDOWS")
load(":test_rules.bzl", "ResolvedGroupsInfo", "directory_projection", "resolved_groups")

# Packagers walk the Python toolchain through toolchains_aspects, which takes
# "*" since Bazel 8.8.0 and a propagation filter since Bazel 9.0.0.
WALKS_TOOLCHAINS = [] if (
    bazel_features.rules.aspect_propagation_context or
    bazel_features.rules.supports_toolchains_aspects_star
) else ["@platforms//:incompatible"]

_tests = []

def _test_interpreter_links(name):
    rt_util.helper_target(
        resolved_groups,
        name = name + "_subject",
        binary = ":bin",
    )
    analysis_test(
        name = name,
        impl = _test_interpreter_links_impl,
        target = name + "_subject",
        config_settings = {
            "//command_line_option:extra_toolchains": [
                "//tests/py_runtime_pair:test_interpreter_runfiles_toolchain",
                CC_TOOLCHAIN,
            ],
        },
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS},
    )

def _test_interpreter_links_impl(env, target):
    runtime = target[ResolvedGroupsInfo].groups["rules_python#runtime"]
    env.expect.that_collection(runtime.symlinks).contains("interpreter_link")
    env.expect.that_collection(runtime.root_symlinks).contains("root_interpreter_link")

_tests.append(_test_interpreter_links)

def _test_shared_type_dependency(name):
    deps = [name + "_a", name + "_b"]
    for dep in deps:
        rt_util.helper_target(py_library, name = dep, pyi_deps = [":lib_a"])
    rt_util.helper_target(py_binary, name = name + "_bin", srcs = ["main.py"], main = "main.py", deps = deps)
    rt_util.helper_target(resolved_groups, name = name + "_subject", binary = name + "_bin")
    analysis_test(
        name = name,
        impl = _test_shared_type_dependency_impl,
        target = name + "_subject",
        config_settings = {labels.PYI_DEPS_TO_RUNFILES: "yes"},
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS},
    )

def _test_shared_type_dependency_impl(env, target):
    groups = target[ResolvedGroupsInfo].groups

    # Both type-only edges contribute the same sources, without lib_a's data.
    env.expect.that_collection(groups.keys()).contains("@@//tests/runfiles_groups:lib_a")
    env.expect.that_collection(groups.keys()).not_contains("@@//tests/runfiles_groups:data.txt")

_tests.append(_test_shared_type_dependency)

def _test_unrelated_bytecode_preserves_executable_order(name):
    subjects = []
    for suffix, deps in [("_alone", []), ("_with_dep", [":shared"])]:
        prefix = name + suffix
        rt_util.helper_target(
            py_binary,
            name = prefix + "_bin",
            srcs = ["main.py"],
            main = "main.py",
            legacy_create_init = 0,
            deps = deps,
        )
        rt_util.helper_target(resolved_groups, name = prefix, binary = prefix + "_bin")
        subjects.append(prefix)
    analysis_test(
        name = name,
        impl = _test_unrelated_bytecode_preserves_executable_order_impl,
        target = subjects,
        config_settings = {labels.ADD_SRCS_TO_RUNFILES: "disabled", labels.PRECOMPILE: "enabled"},
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS},
    )

def _test_unrelated_bytecode_preserves_executable_order_impl(env, targets):
    # Even with identical contents, a new order invalidates a tar digest.
    orders = []
    for target in targets:
        files = target[ResolvedGroupsInfo].groups[str(target.label) + "_bin"].files.to_list()
        order = []
        for f in files:
            if f.basename.endswith("_bin"):
                order.append("launcher")
            elif f.basename.startswith("main.") and f.extension == "pyc":
                order.append("bytecode")
        env.expect.that_collection(order).contains_exactly(["bytecode", "launcher"])
        orders.append(",".join(order))
    env.expect.that_str(orders[1]).equals(orders[0])

_tests.append(_test_unrelated_bytecode_preserves_executable_order)

def _test_shared_bytecode(name):
    # Both targets generate bytecode for liba.py at the same path.
    rt_util.helper_target(
        py_binary,
        name = name + "_bin",
        srcs = ["main.py", ":shared_lib"],
        main = "main.py",
        pyc_collection = "include_pyc",
        deps = [":shared_lib"],
    )
    rt_util.helper_target(resolved_groups, name = name + "_subject", binary = name + "_bin")
    analysis_test(
        name = name,
        impl = _test_shared_bytecode_impl,
        target = name + "_subject",
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS},
    )

def _test_shared_bytecode_impl(env, target):
    # The native runfiles contain distinct File identities for a single
    # output path. Require every artifact and one group per destination.
    info = target[ResolvedGroupsInfo]
    owners = {}
    files = {}
    for name, group in info.groups.items():
        for file in group.files.to_list():
            owners.setdefault(file.short_path, {})[name] = None
            files[file] = None
    env.expect.that_collection(files.keys()).contains_exactly(info.files.to_list())
    env.expect.that_collection([path for path, names in owners.items() if len(names) > 1]).contains_exactly([])

_tests.append(_test_shared_bytecode)

def _test_effective_bytecode_initializer(name):
    # Merging the launcher with just the module creates a synthetic init.
    # Adding the bytecode group has to suppress that local empty file again.
    rt_util.helper_target(py_library, name = name + "_member", srcs = ["pkg/member.py"])
    rt_util.helper_target(
        py_library,
        name = name + "_init",
        srcs = ["pkg/__init__.py"],
        precompile = "enabled",
        precompile_source_retention = "omit_source",
    )
    runfiles_group_policy(
        name = name + "_layout",
        groups = {"partial": ["//tests/runfiles_groups:" + name + suffix for suffix in ["_bin", "_member"]]},
        require_match = True,
    )
    rt_util.helper_target(
        py_binary,
        name = name + "_bin",
        srcs = ["main.py"],
        main = "main.py",
        legacy_create_init = 1,
        deps = [name + "_member", name + "_init"],
        aspect_hints = [name + "_layout"],
    )
    rt_util.helper_target(resolved_groups, name = name + "_subject", binary = name + "_bin")
    analysis_test(
        name = name,
        impl = _test_effective_bytecode_initializer_impl,
        target = name + "_subject",
        config_settings = {labels.ADD_SRCS_TO_RUNFILES: "disabled", labels.PRECOMPILE: "enabled"},
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS},
    )

def _test_effective_bytecode_initializer_impl(env, target):
    info = target[ResolvedGroupsInfo]
    init = "tests/runfiles_groups/pkg/__init__.py"
    files = [f.short_path for f in info.files.to_list()]
    env.expect.that_collection(files).contains(init + "c")
    env.expect.that_collection(files).not_contains(init)
    env.expect.that_collection(info.groups["partial"].empty.to_list()).contains(init)
    env.expect.that_collection(info.default_empty.to_list()).not_contains(init)
    env.expect.that_collection(info.effective_empty.to_list()).contains_exactly(info.default_empty.to_list())

_tests.append(_test_effective_bytecode_initializer)

def _test_initializer_from_merged_runfiles(name):
    # The supplier comes from a data dependency. Only the parent sees
    # both that supplier and the module in pkg/.
    rt_util.helper_target(
        py_library,
        name = name + "_lib",
        srcs = ["pkg/member.py"],
        data = [":bin_legacy_init"],
    )
    rt_util.helper_target(resolved_groups, name = name + "_subject", binary = name + "_lib")
    analysis_test(
        name = name,
        impl = _test_initializer_from_merged_runfiles_impl,
        target = name + "_subject",
        config_settings = {labels.ADD_SRCS_TO_RUNFILES: "enabled"},
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS},
    )

def _test_initializer_from_merged_runfiles_impl(env, target):
    info = target[ResolvedGroupsInfo]
    init = "tests/runfiles_groups/pkg/__init__.py"
    for group in info.groups.values():
        env.expect.that_collection(group.empty.to_list()).not_contains(init)
    env.expect.that_collection(info.default_empty.to_list()).contains(init)
    env.expect.that_collection(info.effective_empty.to_list()).contains_exactly(info.default_empty.to_list())

_tests.append(_test_initializer_from_merged_runfiles)

def _test_directory_only_keeps_source_tree(name):
    _check_directory_links(name, member = None)

def _test_late_root_parent_preserves_conflict(name):
    # Root links are overlaid after workspace masking. The packager must
    # see both entries to diagnose this invalid tree, even with legacy init.
    _check_directory_links(name, root_parent = True)

def _test_directory_mask_without_initializer_supplier(name):
    _check_directory_links(name)

def _check_directory_links(name, member = "liba.py", root_parent = False):
    # A packager must apply the ancestor mask even without a legacy
    # initializer supplier. Preserve the raw mapping until it can do so.
    rt_util.helper_target(
        directory_projection,
        name = name + "_links",
        directory = "bin.txt" if root_parent else "pkg",
        member = member,
        root_parent = root_parent,
    )
    rt_util.helper_target(
        py_binary,
        name = name + "_bin",
        srcs = ["main.py"],
        data = [name + "_links"],
        legacy_create_init = 1 if root_parent else 0,
        main = "main.py",
    )
    analysis_test(
        name = name,
        impl = lambda env, target: _check_directory_links_impl(env, target, member, root_parent),
        target = name + "_bin",
        extra_target_under_test_aspects = [runfiles_groups_identity_aspect],
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS},
    )

def _check_directory_links_impl(env, target, member, root_parent):
    default = target[DefaultInfo].default_runfiles
    expected = {link.path: link.target_file for link in default.symlinks.to_list()}
    roots = {link.path: link.target_file for link in default.root_symlinks.to_list()}
    parent = env.ctx.workspace_name + "/view/pkg"
    if member:
        env.expect.that_str(expected["view/pkg/member.py"].basename).equals(member)
    else:
        env.expect.that_collection(expected.keys()).not_contains("view/pkg/member.py")
    if root_parent:
        env.expect.that_str(roots[parent].basename).equals("bin.txt")
        env.expect.that_collection(default.empty_filenames.to_list()).contains("view/pkg/__init__.py")
    else:
        env.expect.that_collection(default.empty_filenames.to_list()).has_size(0)
        env.expect.that_str(expected["view/pkg"].basename).equals("pkg")
    info = target[RunfilesGroupIdentityInfo]
    actual = {}
    actual_roots = {}
    for partial in info.owned.to_list() + info.shared.to_list():
        rf = packager.runfiles(env.ctx, partial.handle)
        for link in rf.symlinks.to_list():
            actual[link.path] = link.target_file
        for link in rf.root_symlinks.to_list():
            actual_roots[link.path] = link.target_file
    env.expect.that_collection(actual_roots.items()).contains_exactly(roots.items())
    env.expect.that_collection(actual.items()).contains_exactly(expected.items())

_tests.append(_test_directory_only_keeps_source_tree)
_tests.append(_test_late_root_parent_preserves_conflict)
_tests.append(_test_directory_mask_without_initializer_supplier)

def _test_legacy_supplier_survives_directory_projection(name):
    _check_directory_projection(name, inherited = False)

def _test_inherited_supplier_survives_directory_projection(name):
    _check_directory_projection(name, inherited = True)

def _check_directory_projection(name, inherited):
    rt_util.helper_target(directory_projection, name = name + "_links", directory = "pkg", member = "pkg/member.py")
    rt_util.helper_target(
        py_binary,
        name = name + "_bin",
        srcs = ["main.py"],
        data = [name + "_links"] + ([":bin_legacy_init"] if inherited else []),
        legacy_create_init = 0 if inherited else 1,
        main = "main.py",
    )
    analysis_test(
        name = name,
        impl = _test_legacy_supplier_survives_directory_projection_impl,
        target = name + "_bin",
        extra_target_under_test_aspects = [runfiles_groups_identity_aspect],
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS},
    )

def _test_legacy_supplier_survives_directory_projection_impl(env, target):
    # Bazel masks the projected member under the directory before generating
    # empty files. A packager needs the supplier without that hidden input.
    info = target[RunfilesGroupIdentityInfo]
    pieces = [packager.runfiles(env.ctx, p.handle) for p in info.owned.to_list() + info.shared.to_list()]
    visible = [rf for rf in pieces if "view/pkg/member.py" not in [link.path for link in rf.symlinks.to_list()]]
    probe = env.ctx.runfiles(symlinks = {"probe/member.py": target[DefaultInfo].files_to_run.executable})
    names = probe.merge_all(visible).empty_filenames.to_list()
    env.expect.that_collection(names).contains("probe/__init__.py")
    env.expect.that_collection(names).not_contains("view/__init__.py")

_tests.append(_test_legacy_supplier_survives_directory_projection)
_tests.append(_test_inherited_supplier_survives_directory_projection)

def _namespace_distributions(name):
    """Defines two distributions that both ship nspkg/__init__.py.

    Like pkgutil-style namespace packages, so the venv can't link nspkg as
    one directory.
    """
    for distribution, module in [("ns_alpha", "alpha"), ("ns_beta", "beta")]:
        rt_util.helper_target(
            py_library,
            name = name + "_" + distribution,
            srcs = [
                "{}/site-packages/nspkg/__init__.py".format(distribution),
                "{}/site-packages/nspkg/{}.py".format(distribution, module),
            ],
            data = ["{0}/site-packages/{0}-1.0.dist-info/METADATA".format(distribution)],
            experimental_venvs_site_packages = "//python/config_settings:venvs_site_packages",
            imports = ["{}/site-packages".format(distribution)],
        )
    return [name + "_ns_alpha", name + "_ns_beta"]

def _test_namespace_package_venv_links(name):
    rt_util.helper_target(
        py_binary,
        name = name + "_bin",
        srcs = ["main.py"],
        main = "main.py",
        deps = _namespace_distributions(name),
    )
    rt_util.helper_target(
        resolved_groups,
        name = name + "_subject",
        binary = name + "_bin",
    )
    analysis_test(
        name = name,
        impl = _test_namespace_package_venv_links_impl,
        target = name + "_subject",
        config_settings = {
            labels.BOOTSTRAP_IMPL: "script",
            labels.VENVS_SITE_PACKAGES: "yes",
        },
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS + NOT_WINDOWS},
    )

def _test_namespace_package_venv_links_impl(env, target):
    groups = target[ResolvedGroupsInfo].groups

    for distribution, module in [("ns_alpha", "alpha"), ("ns_beta", "beta")]:
        env.expect.that_collection(
            groups["rules_python#pypi/" + distribution].root_symlinks,
        ).contains_predicate(matching.str_endswith("site-packages/nspkg/{}.py".format(module)))

    binary = groups[str(target.label).removesuffix("_subject") + "_bin"]
    env.expect.that_collection(binary.root_symlinks).not_contains_predicate(
        matching.str_matches("*site-packages/nspkg/*"),
    )

_tests.append(_test_namespace_package_venv_links)

def _test_configure_with_aspect_hints(name):
    runfiles_group_policy(
        name = name + "_layout",
        groups = {"ml": ["rules_python#pypi/ns_alpha", "rules_python#pypi/ns_beta"]},
        require_match = True,
    )
    rt_util.helper_target(
        py_binary,
        name = name + "_bin",
        srcs = ["main.py"],
        main = "main.py",
        deps = _namespace_distributions(name) + [":foo_pkg"],
        aspect_hints = [name + "_layout"],
    )
    rt_util.helper_target(
        resolved_groups,
        name = name + "_subject",
        binary = name + "_bin",
    )
    analysis_test(
        name = name,
        impl = _test_configure_with_aspect_hints_impl,
        target = name + "_subject",
        attr_values = {"target_compatible_with": WALKS_TOOLCHAINS},
    )

def _test_configure_with_aspect_hints_impl(env, target):
    groups = target[ResolvedGroupsInfo].groups
    env.expect.that_collection(groups.keys()).contains("ml")
    for distribution in ["ns_alpha", "ns_beta"]:
        env.expect.that_collection(groups.keys()).not_contains("rules_python#pypi/" + distribution)
    env.expect.that_str(groups["rules_python#pypi/foo_pkg"].merge_affinity).equals("rules_python")

_tests.append(_test_configure_with_aspect_hints)

def _test_hub_selection(name):
    analysis_test(
        name = name,
        impl = _test_hub_selection_impl,
        target = "@pypi_alpha//:runfiles_group",
    )

def _test_wheel_selection(name):
    analysis_test(
        name = name,
        impl = _test_hub_selection_impl,
        target = "@pypi_alpha//more_itertools:runfiles_group",
    )

def _test_hub_selection_impl(env, target):
    # The lock file spells the distribution more-itertools. Both generated
    # targets must select the same normalized identity as the producer.
    patterns = target[RunfilesGroupBucketInfo].include.to_list()
    env.expect.that_collection(patterns).contains(("named", "rules_python#pypi/more_itertools"))

_tests.append(_test_hub_selection)
_tests.append(_test_wheel_selection)

def runfiles_groups_test_suite(name):
    test_suite(name = name, tests = _tests)
