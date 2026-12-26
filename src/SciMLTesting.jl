"""
    SciMLTesting

Shared test-harness helpers for SciML packages.

The SciML test suites (both single packages and monorepos like OrdinaryDiffEq.jl
and Corleone.jl) repeat the same boilerplate in every `test/runtests.jl` and every
`lib/<Sub>/test/runtests.jl`:

  * reading the `GROUP` environment variable to select which test group to run,
  * activating a per-group `test/<Group>/Project.toml`, `Pkg.develop`-ing the
    package under test by path (so CI tests the PR-branch code rather than a
    registered version), and `Pkg.instantiate`-ing,
  * a standard QA group body that runs Aqua and JET, and
  * a monorepo root dispatcher that maps a `GROUP` value to a `(sublibrary, group)`
    pair so the bare sublibrary name selects its `Core` group and
    `"<sublibrary>_<group>"` selects a named group.

This package factors those pieces into documented helpers so each repo's
`runtests.jl` becomes `using SciMLTesting` plus a few calls instead of copy-pasted
setup. The top-level [`run_tests`](@ref) dispatcher owns the whole `runtests.jl`
control flow, so a repo replaces its hand-written `if GROUP == ...` ladder with a
single declarative call. The reserved `"All"` group is the curated subset a bare
`Pkg.test` runs; [`run_everything`](@ref) / `GROUP=Everything` runs the uncurated
full suite (including QA and `in_all = false` groups) for agents and long local runs.

The same QA aggregator also owns the public-API *documentation* check: [`run_api_docs`](@ref)
asserts every exported/`public` name has a docstring and is rendered in the manual.
It runs by default inside [`run_qa`](@ref) (`api_docs = true`), so repos drop
their hand-rolled `test/QA/public_api_docs.jl` and get the check for free from a plain
`run_qa(MyPkg)`.

It stays light: beyond the standard libraries `Pkg`, `TOML`, `Test`, and `REPL` and the
tiny `SafeTestsets` package (whose `@safetestset` macro runs each file-path group
body in its own isolated module), it depends only on the lightweight, broad-compat
QA tools `Aqua` and `ExplicitImports`, so [`run_qa`](@ref) runs them without the
caller threading the modules in or even listing them as test dependencies. The
heavier, compiler-version-pinned `JET` is kept a *weak* dependency (loaded via a
package extension) so it can never constrain or break `SciMLTesting`'s own load on a
Julia version JET does not yet support: `using JET` in a repo's `test/qa/qa.jl`
auto-registers it and turns the JET check on.
"""
module SciMLTesting

using Pkg: Pkg
using PrecompileTools: @compile_workload, @setup_workload
using TOML: TOML
using Test: Test, @testset, @test, @test_broken
using SafeTestsets: SafeTestsets
using Aqua: Aqua
using ExplicitImports: ExplicitImports
# REPL provides the public `@doc` lookup used on Julia 1.10, before `Docs.hasdoc`
# became available.
import REPL

export current_group, activate_group_env, run_qa, run_explicit_imports, detect_sublibrary_group,
    develop_sources!, run_tests, run_everything, read_test_groups,
    with_clean_persistent_tasks_sources, run_api_docs, public_api_names, public_reexports

# Group names that are never sublibraries and never named functional groups: the
# routing keywords `run_tests` and `detect_sublibrary_group` reserve.
# "Everything" is the uncurated full-suite aggregate (see `run_tests` / `run_everything`).
const RESERVED_GROUPS = ("All", "Core", "QA", "Everything")

# Registry of optional (weakdep) QA tool modules, populated by a package extension
# in `__init__` when the user `using`s the tool. Only `JET` is registered this way;
# `Aqua` and `ExplicitImports` are direct deps and always available, so they need no
# registry. `run_qa` reads `_qa_tool(:JET)`, so `using JET` is enough to turn the JET
# check on. Internal, not exported; the extension calls `_register_qa_tool!`.
const _QA_MODULES = Dict{Symbol, Module}()
_register_qa_tool!(name::Symbol, mod::Module) = (_QA_MODULES[name] = mod; nothing)
_qa_tool(name::Symbol) = get(_QA_MODULES, name, nothing)

"""
    read_test_groups(test_dir) -> Dict{String, Dict{String, Any}}

Read a repo's `test/test_groups.toml` and return the declared groups as an ordered
mapping from group name to that group's option table.

`test_dir` is the directory holding `runtests.jl` (the dir of the calling file). The
file at `joinpath(test_dir, "test_groups.toml")` is the single source of truth for
both the CI test matrix (the group *names*) and per-group configuration consumed by
the folder-discovery mode of [`run_tests`](@ref). Two TOML layouts are accepted:

  * A `[groups]` table whose subtables name the groups:

    ```toml
    [groups.Interface]
    in_all = true

    [groups.QA]
    in_all = false
    ```

  * A bare top-level layout where each group is its own table (no `groups` wrapper):

    ```toml
    [Interface]
    [QA]
    in_all = false
    ```

A group whose value is an empty table (or `true`) declares the group with default
options. Recognized per-group options:

  * `in_all` (`Bool`, default `true`) — whether the group runs as part of the `"All"`
    aggregate. `"QA"` is always excluded from `"All"` regardless of this flag (set it
    explicitly to `false` for documentation/clarity). Set `in_all = false` on any
    heavy or environment-specific group to curate `"All"`. The reserved `"Everything"`
    group ignores `in_all` and runs every declared group (including `"QA"`).
  * `group` (`String`) — marks the section as a CI-matrix-only *alias* for the named
    group: it runs that group's body under a different matrix cell (e.g. a 32-bit lane
    `["Core 32-bit"] group = "Core"` that the CI matrix runs with `arch = "x86"`) and
    has no test folder of its own. Folder-discovery mode skips such a section under
    `"All"`/`"Everything"` (the target group already runs) and, if it is selected by
    its own name, runs the target group rather than demanding a `test/<section>/` folder.

The returned dict preserves declaration order (insertion-ordered), and group names
are returned verbatim (SciML group names are capitalized: `Core`, `QA`, `Interface`,
...). Missing file is an error: folder-discovery mode requires the group list.

# Examples

```julia
groups = read_test_groups(@__DIR__)            # in test/runtests.jl
for (name, opts) in groups
    @info name get(opts, "in_all", true)
end
```
"""
function read_test_groups(test_dir::AbstractString)
    file = joinpath(test_dir, "test_groups.toml")
    isfile(file) ||
        throw(ArgumentError("read_test_groups: no test_groups.toml found at $(file). Folder-discovery mode requires a test_groups.toml listing the test groups."))
    parsed = TOML.parsefile(file)
    raw = get(parsed, "groups", nothing)
    raw isa AbstractDict || (raw = parsed)
    # Preserve declaration order: TOML.parsefile returns a plain Dict (unordered), so
    # re-key into an order-preserving structure keyed by first appearance in the file
    # text would require a streaming parser. The group set is what matters for
    # discovery, and "All" iterates a *sorted* group list (deterministic) regardless,
    # so a plain Dict suffices; sorting at the call site gives the determinism.
    out = Dict{String, Dict{String, Any}}()
    for (name, val) in raw
        name == "groups" && continue   # in the bare layout, ignore a stray wrapper key
        opts = if val isa AbstractDict
            Dict{String, Any}(string(k) => v for (k, v) in val)
        elseif val === true
            Dict{String, Any}()
        else
            throw(ArgumentError("read_test_groups: group \"$name\" must map to a table (or `true`); got $(typeof(val)) in $(file)"))
        end
        out[string(name)] = opts
    end
    return out
end

# Whether a declared group runs as part of "All". QA is always excluded from "All"
# (it is its own CI lane); any group with `in_all = false` opts out (curated All).
_group_in_all(name::AbstractString, opts::AbstractDict) =
    name != "QA" && get(opts, "in_all", true) == true

# A test_groups.toml section with a `group` key pointing at another group is a
# CI-matrix-only alias: it runs that group's body under a different arch/os cell
# (e.g. a 32-bit lane `["Core 32-bit"] group = "Core" arch = "x86"`) and has no
# test folder of its own. The CI matrix dispatches GROUP=<target>, so such a
# section is never selected by its own name in practice; folder discovery skips
# it under All/Everything (the target group already runs) and, if it is selected
# directly, redirects to the target rather than demanding a `test/<section>/` folder.
_group_alias_target(name::AbstractString, opts::AbstractDict) =
    (g = get(opts, "group", nothing); (g isa AbstractString && g != name) ? g : nothing)

# Resolve a group name to its folder under `test_dir`, trying an exact match first
# then a case-insensitive match (so group "Interface" finds test/Interface or
# test/interface, and "QA" finds test/qa or test/QA). Returns the absolute folder
# path, or `nothing` if no matching directory exists.
function _group_folder(test_dir::AbstractString, name::AbstractString)
    exact = joinpath(test_dir, name)
    isdir(exact) && return abspath(exact)
    lname = lowercase(name)
    for entry in readdir(test_dir)
        isdir(joinpath(test_dir, entry)) || continue
        lowercase(entry) == lname && return abspath(joinpath(test_dir, entry))
    end
    return nothing
end

# Top-level `*.jl` test files directly in `test_dir`, excluding `runtests.jl`, NOT
# recursing into subdirectories. This is the Core group's file set (the normal SciML
# layout where the main test folder *is* Core). Returned sorted (deterministic run
# order).
function _core_files(test_dir::AbstractString)
    files = String[]
    for entry in readdir(test_dir)
        endswith(entry, ".jl") || continue
        entry == "runtests.jl" && continue
        path = joinpath(test_dir, entry)
        isfile(path) || continue
        push!(files, abspath(path))
    end
    sort!(files)
    return files
end

# All `*.jl` files directly inside a group's folder, sorted. Does not recurse: a
# group folder's own subfolders (if any) are not auto-discovered.
function _folder_files(folder::AbstractString)
    files = String[]
    for entry in readdir(folder)
        endswith(entry, ".jl") || continue
        path = joinpath(folder, entry)
        isfile(path) || continue
        push!(files, abspath(path))
    end
    sort!(files)
    return files
end

"""
    current_group(; env = "GROUP", default = "All")

Return the requested test group, read from the environment variable named `env`
(default `"GROUP"`), falling back to `default` (default `"All"`) when that
variable is unset *or set to the empty string*.

This replaces the `const GROUP = get(ENV, "GROUP", "All")` line copied into every
SciML `test/runtests.jl`. SciML group names are capitalized (`All`, `Core`, `QA`,
...); a non-empty value is returned verbatim with no case normalization. An empty
`ENV[env]` (which some CI setups produce for an unselected matrix entry) is treated
the same as unset and yields `default`.

# Examples

```julia
using SciMLTesting
const GROUP = current_group()                       # ENV["GROUP"] or "All"
const SUBGROUP = current_group(env = "ODE_TEST_GROUP", default = "Core")
```
"""
function current_group(; env::AbstractString = "GROUP", default::AbstractString = "All")
    value = get(ENV, env, default)
    return isempty(value) ? default : value
end

"""
    develop_sources!(group_dir; parent = dirname(group_dir))

On Julia < 1.11, `Pkg.develop` every path dependency declared in the `[sources]`
table of the environment at `group_dir`, recursively following each developed
dependency's own `[sources]`. On Julia >= 1.11 this is a no-op.

Julia 1.11 added native support for the `[sources]` table in a `Project.toml`: when
the environment is instantiated, listed `path =`/`url =` sources are used directly.
Julia 1.10 (the SciML LTS) ignores `[sources]` entirely, so a monorepo group env
that relies on `[sources]` to pin its in-repo siblings resolves them as registered
releases instead of the local PR-branch code. This helper reproduces 1.11's
behavior on 1.10 by walking the `[sources]` graph and `Pkg.develop`-ing each `path`
entry.

`group_dir` is the directory holding the env's `Project.toml`. Each `[sources]`
`path` is resolved relative to the directory of the `Project.toml` that declares it
(so the walk is correct even as it recurses into siblings). `parent` is accepted
for symmetry with [`activate_group_env`](@ref) but is unused here — the set of paths
to develop comes entirely from the `[sources]` graph. The active project is assumed
to already be `group_dir` (call after `Pkg.activate(group_dir)`); this function does
not change the active project.

Only `path` sources are developed; `url`/`rev` git sources are left to `Pkg` (a git
source resolves identically on 1.10 and 1.11, so it needs no backport). Cycles and
diamonds in the `[sources]` graph are handled by visiting each resolved path once.

# Examples

```julia
# Julia <1.11: develop the in-repo siblings that test/Foo/Project.toml's
# [sources] table points at, plus anything *their* [sources] point at.
Pkg.activate(joinpath(@__DIR__, "Foo"))
develop_sources!(joinpath(@__DIR__, "Foo"))
Pkg.instantiate()
```
"""
function develop_sources!(group_dir::AbstractString; parent = dirname(group_dir))
    # Julia >= 1.11 honors [sources] natively; nothing to backport.
    VERSION >= v"1.11" && return nothing

    paths = _collect_source_paths(group_dir)
    isempty(paths) || Pkg.develop([Pkg.PackageSpec(path = p) for p in paths])
    return nothing
end

# Walk the `[sources]` graph starting at `group_dir`, returning the ordered list of
# absolute `path` sources to develop. Each `path` is resolved relative to the
# directory of the `Project.toml` that declares it, and the walk recurses into each
# developed dependency's own `[sources]`. Visiting each resolved path once handles
# cycles and diamonds. This is version-independent (no `VERSION` gate) so the
# resolution/recursion logic is unit-testable regardless of the running Julia.
#
# When recursing into an already-developed dependency, only `[sources]` that are
# also that dependency's *runtime* `[deps]` are followed. A dependency's `[sources]`
# table may contain entries that exist purely for that dependency's own test suite
# (their names live in `[extras]`/`[targets].test`, not `[deps]`). Developing those
# would inject phantom direct deps into the active environment, which then trips
# Aqua's stale-deps / deps-compat checks (SciML/Optimization.jl#1228). The group env
# itself (the root of the walk) is exempt: its `[sources]` legitimately pin the
# package under test (and any siblings its own group needs).
function _collect_source_paths(group_dir::AbstractString)
    visited = Set{String}()
    paths = String[]
    root = abspath(group_dir)
    _walk_sources!(paths, visited, root, root)
    return paths
end

function _walk_sources!(
        paths::Vector{String}, visited::Set{String},
        project_dir::AbstractString, root::AbstractString,
    )
    project_file = _project_file(project_dir)
    project_file === nothing && return nothing
    parsed = TOML.parsefile(project_file)
    sources = get(parsed, "sources", nothing)
    sources isa AbstractDict || return nothing
    env_dir = dirname(project_file)
    isroot = abspath(project_dir) == root
    runtimedeps = keys(get(parsed, "deps", Dict{String, Any}()))
    for (name, spec) in sources
        # For dependencies (not the group env at the root of the walk), skip
        # [sources] that are not runtime deps -- those are the dep's test-only
        # sources and must not leak into the active environment.
        isroot || name in runtimedeps || continue
        spec isa AbstractDict || continue
        haskey(spec, "path") || continue       # leave url/rev git sources to Pkg
        resolved = abspath(joinpath(env_dir, spec["path"]))
        resolved in visited && continue
        push!(visited, resolved)
        push!(paths, resolved)
        _walk_sources!(paths, visited, resolved, root)   # recurse into the dep's own [sources]
    end
    return nothing
end

# Locate the Project.toml (or JuliaProject.toml) for an env directory, or return
# the path itself if it already points at a project file.
function _project_file(dir::AbstractString)
    if isfile(dir) && (basename(dir) == "Project.toml" || basename(dir) == "JuliaProject.toml")
        return dir
    end
    for name in ("Project.toml", "JuliaProject.toml")
        candidate = joinpath(dir, name)
        isfile(candidate) && return candidate
    end
    return nothing
end

"""
    activate_group_env(group_dir; parent = dirname(dirname(abspath(group_dir))),
                        develop = true, instantiate = true, develop_sources = true,
                        sandbox = true)

Activate the per-group test environment at `group_dir` and prepare it for testing
the in-repo package.

`group_dir` is the directory holding the group's own `Project.toml` (for example
`joinpath(@__DIR__, "qa")` or `joinpath(@__DIR__, "downstream")`). The steps are:

  1. `Pkg.activate` the env (a scratch copy of `group_dir` unless `sandbox` is
     `false`, see below),
  2. when `develop` is `true`, `Pkg.develop` each path in `parent` so the
     activated environment uses the local (PR-branch) source of the package under
     test instead of a registered release,
  3. when `develop_sources` is `true`, [`develop_sources!`](@ref) the env's
     `[sources]` graph (a no-op on Julia >= 1.11, the 1.10 `[sources]` backport),
     and
  4. when `instantiate` is `true`, `Pkg.instantiate()`.

`parent` may be a single path or an iterable of paths (a monorepo sublibrary group
typically develops both the sublibrary and the monorepo root). It defaults to the
repository root inferred from `group_dir` as `test/<Group>` ⇒ repo root, i.e.
`dirname(dirname(group_dir))`.

## The sandbox copy

`Pkg.develop` and `Pkg.instantiate` write to the environment they act on, and
`group_dir` is a git-tracked directory of the repo under test: activating it
directly leaves the working tree dirty on every run (`Pkg.develop` adds each
`parent` to `[deps]`, and Pkg normalizes the rest of the TOML while writing).
Worse, a developed `parent` is recorded in `[deps]` with no matching `[sources]`
entry — committing that churn makes the group env depend on the *registered*
release of the package the repo is testing.

So with `sandbox = true` (the default) the env's `Project.toml`, `Manifest.toml`
and `LocalPreferences.toml` are copied into a temporary directory and that copy
is activated; nothing under `group_dir` is written. Relative `path` entries (the
`[sources]` table, developed manifest entries) are rewritten to absolute paths in
the copy, since it no longer sits at the env's original depth in the repo. The
copy is per `group_dir` and per process: re-activating the same group env reuses
it, and it is removed when the process exits.

Because the activated project is the copy, `dirname(Base.active_project())` is a
temporary directory rather than `group_dir`. Test code should locate files with
`@__DIR__`, not relative to the active project. Pass `sandbox = false` for the
old in-place behavior.

This replaces the `activate_qa_env` / `activate_downstream_env` /
`activate_examples_env` helpers copied into every SciML `runtests.jl`, which all
do `Pkg.activate(...)`, `Pkg.develop(path = ...)`, `Pkg.instantiate()`.

# Examples

```julia
# single-package QA group: test/qa/Project.toml, develop the repo root
activate_group_env(joinpath(@__DIR__, "qa"))

# monorepo sublibrary group: develop both the sublibrary and the monorepo root
activate_group_env(
    joinpath(@__DIR__, "qa");
    parent = [joinpath(@__DIR__, ".."), joinpath(@__DIR__, "..", "..", "..")],
)
```
"""
function activate_group_env(
        group_dir::AbstractString;
        parent = dirname(dirname(abspath(group_dir))),
        develop::Bool = true,
        instantiate::Bool = true,
        develop_sources::Bool = true,
        sandbox::Bool = true,
    )
    Pkg.activate(sandbox ? _sandbox_group_env(group_dir) : abspath(group_dir))
    parents = parent isa AbstractString ? (parent,) : parent
    # On Julia < 1.11 `[sources]` is ignored, so develop the parent(s) (the
    # package(s) under test) AND the env's `[sources]` path graph in a *single*
    # `Pkg.develop` call. Developing the parent alone would make Pkg resolve the
    # parent's own `[deps]` against the registry; in a monorepo those deps are
    # unregistered in-repo siblings reachable only via `[sources]`, so that
    # resolution fails with "expected package <Sibling> to be registered". Adding
    # every source path in the same call lets Pkg satisfy them all by path at
    # once. Paths are deduplicated by package UUID because a `[sources]` entry
    # may point at the same package as a `parent` (e.g. a QA env that lists the
    # package under test in both), which `Pkg.develop` rejects as "multiple
    # packages with the same UUID". On Julia >= 1.11 `[sources]` is honored
    # natively, so only the parent(s) are developed (develop_sources! is a no-op).
    if develop
        paths = collect(AbstractString, parents)
        if develop_sources && VERSION < v"1.11"
            append!(paths, _collect_source_paths(group_dir))
        end
        specs = _dedup_path_specs(paths)
        isempty(specs) || Pkg.develop(specs)
    elseif develop_sources
        develop_sources!(group_dir; parent = parent)
    end
    instantiate && Pkg.instantiate()
    return nothing
end

const SANDBOX_PROJECT_FILES = ("Project.toml", "JuliaProject.toml", "Manifest.toml", "JuliaManifest.toml")
const SANDBOX_VERBATIM_FILES = ("LocalPreferences.toml", "JuliaLocalPreferences.toml")

# One scratch env per group dir per process, so re-activating a group env within a
# run reuses its (already resolved) copy instead of resolving from scratch.
const SANDBOX_ENVS = Dict{String, String}()

# Copy a group env into a scratch directory, so that the `Pkg.develop`/`Pkg.instantiate`
# done by `activate_group_env` never writes to the git-tracked env in the repo under test.
function _sandbox_group_env(group_dir::AbstractString)
    src = abspath(group_dir)
    dest = get!(() -> mktempdir(; prefix = "jl_sciml_group_env_", cleanup = true), SANDBOX_ENVS, src)
    for name in SANDBOX_PROJECT_FILES
        _sync_env_file(src, dest, name; rewrite_paths = true)
    end
    for name in SANDBOX_VERBATIM_FILES
        _sync_env_file(src, dest, name; rewrite_paths = false)
    end
    return dest
end

# `rewrite_paths` resolves every relative `path` value (a `[sources]` table, a manifest's
# developed entries) against the group env: the copy does not sit at the env's original
# depth in the repo, so "../../../Sibling" would otherwise resolve outside the repo.
function _sync_env_file(src::AbstractString, dest::AbstractString, name::AbstractString; rewrite_paths::Bool)
    file = joinpath(src, name)
    target = joinpath(dest, name)
    if !isfile(file)
        isfile(target) && rm(target)
    elseif rewrite_paths
        parsed = _absolutize_paths!(TOML.parsefile(file), src)
        open(target, "w") do io
            TOML.print(io, parsed; sorted = true)
        end
    else
        cp(file, target; force = true)
    end
    return nothing
end

function _absolutize_paths!(value, base::AbstractString)
    if value isa AbstractDict
        path = get(value, "path", nothing)
        if path isa AbstractString && !isabspath(path)
            value["path"] = abspath(joinpath(base, path))
        end
        for v in values(value)
            _absolutize_paths!(v, base)
        end
    elseif value isa AbstractVector
        for v in value
            _absolutize_paths!(v, base)
        end
    end
    return value
end

# Build `Pkg.develop` specs for a list of project directories, dropping duplicate
# paths and any two paths that resolve to the same package UUID (Pkg.develop
# errors on "multiple packages with the same UUID"). A path with no readable
# Project.toml uuid is kept and deduplicated by its absolute path alone. The
# first occurrence of each UUID/path wins, preserving caller order.
function _dedup_path_specs(paths)
    seen_uuid = Set{String}()
    seen_path = Set{String}()
    specs = Pkg.PackageSpec[]
    for p in paths
        ap = abspath(p)
        ap in seen_path && continue
        push!(seen_path, ap)
        project_file = _project_file(ap)
        uuid = project_file === nothing ? nothing :
            get(TOML.parsefile(project_file), "uuid", nothing)
        if uuid !== nothing
            uuid in seen_uuid && continue
            push!(seen_uuid, uuid)
        end
        push!(specs, Pkg.PackageSpec(path = ap))
    end
    return specs
end

"""
    with_clean_persistent_tasks_sources(f; verbose = false)

Run `f()` with every *installed* (depot) package's `[sources]` table temporarily
purged of **broken path entries**, then restore every modified `Project.toml`
verbatim (even if `f` throws). Returns whatever `f()` returns.

This works around an upstream Pkg bug that breaks Aqua's persistent-tasks check on
Julia >= 1.11. `Aqua.test_persistent_tasks` / `Aqua.find_persistent_tasks_deps`
verify that loading a package (or each of its dependencies) does not spawn a
persistent `Task` by `Pkg.develop`-ing the package **by its installed path** into a
throwaway wrapper environment and precompiling it. On Julia >= 1.11, `Pkg.develop`
honors a path-`[sources]` table baked into that installed `Project.toml`. Many
registered SciML packages (e.g. `OptimizationBBO` 0.4.4-0.4.7 and most
OrdinaryDiffEq / StochasticDiffEq / NonlinearSolve sublibraries) ship a leaked
monorepo-relative `[sources]` such as

```toml
[sources]
OptimizationBase = {path = "../OptimizationBase"}
```

In the registry-installed copy that sibling path does **not** exist
(`.../packages/OptimizationBBO/<hash>/../OptimizationBase`), so `Pkg.develop` hard
errors before the genuine check can run:

```
expected package `OptimizationBase [bca83a33]` to exist at path
  `.../packages/OptimizationBBO/OptimizationBase`
```

honoring a `[sources]` entry for a package being *used as a dependency* is against
Pkg's documented contract; the true fix is upstream in Pkg. Until that lands, this
helper lets the SciML QA lane go green on Julia >= 1.11 **without weakening the
check**: it removes only the spurious, unresolvable `[sources]` entries that Pkg
should never have honored, so the genuine persistent-tasks precompile still runs and
still fails on a real persistent task. A `[sources]` entry whose path *does* resolve
is left untouched (it may be load-bearing), and a `[sources]` table is irrelevant to
whether loading a package spawns a `Task`, so removing the broken entries cannot mask
a genuine persistent task.

The set of `Project.toml` files considered is taken from `Pkg.dependencies()` of the
*active* environment (call after the QA env is activated/instantiated). Each file is
made writable, rewritten with `TOML.print`, and on exit restored to its exact
original bytes and original file mode. Files with no `[sources]`, or whose
`[sources]` paths all resolve, are never touched.

`verbose = true` logs each sanitized package and the removed source names via
`@info`.

# Examples

```julia
# Direct-call QA body (e.g. test/qa/qa.jl) that runs the persistent-tasks check:
using SciMLTesting, Aqua, MyPackage
with_clean_persistent_tasks_sources() do
    Aqua.find_persistent_tasks_deps(MyPackage)
end

# Or wrap a full Aqua.test_all (run_qa does this for you by default):
with_clean_persistent_tasks_sources() do
    Aqua.test_all(MyPackage)
end
```

See also [`run_qa`](@ref), which wraps its `Aqua.test_all` call in this helper by
default (`clean_sources = true`).
"""
function with_clean_persistent_tasks_sources(f; verbose::Bool = false)
    backups = _strip_broken_sources!(; verbose = verbose)
    try
        return f()
    finally
        _restore_sources!(backups)
    end
end

# Aqua runs its ambiguity detector in a clean Julia process. Preserve a caller's QA
# environment when it declares Aqua directly; otherwise give the child an isolated
# environment whose manifest resolves SciMLTesting's installed Aqua dependency.
function _with_aqua_dependency_load_path(f)
    _active_project_declares_dependency(:Aqua) && return f()

    aqua_root = pkgdir(Aqua)
    aqua_root === nothing && return f()
    original_load_path = copy(LOAD_PATH)
    original_project = Base.active_project()
    return mktempdir() do environment
        try
            Pkg.activate(environment; io = devnull)
            Pkg.develop(path = aqua_root; io = devnull)
        finally
            original_project === nothing ? Pkg.activate(; io = devnull) :
                Pkg.activate(original_project; io = devnull)
        end

        pushfirst!(LOAD_PATH, environment)
        try
            return f()
        finally
            empty!(LOAD_PATH)
            append!(LOAD_PATH, original_load_path)
        end
    end
end

function _active_project_declares_dependency(name::Symbol)
    project_file = Base.active_project()
    (project_file === nothing || !isfile(project_file)) && return false
    project = TOML.parsefile(project_file)
    deps = get(project, "deps", nothing)
    return deps isa AbstractDict && haskey(deps, string(name))
end

# For every dep of the active environment whose installed Project.toml declares a
# `[sources]` table with at least one *broken* path entry (a `path =` whose resolved
# location does not exist), back up the file (bytes + mode) and rewrite it with only
# the broken entries removed. Returns the backup table `path => (bytes, mode)` so the
# files can be restored verbatim. A non-path source (url/rev) and a path source that
# resolves are both left untouched. The active env is read via `Pkg.dependencies()`,
# so call after the env is activated and instantiated.
function _strip_broken_sources!(; verbose::Bool = false)
    backups = Dict{String, Tuple{String, Union{UInt16, Nothing}}}()
    for (_uuid, info) in Pkg.dependencies()
        info.source === nothing && continue
        project_file = _project_file(info.source)
        project_file === nothing && continue
        parsed = try
            TOML.parsefile(project_file)
        catch
            continue                      # unreadable/odd project file: leave it alone
        end
        sources = get(parsed, "sources", nothing)
        sources isa AbstractDict || continue
        env_dir = dirname(project_file)
        removed = String[]
        for (name, spec) in collect(sources)   # collect: mutating while iterating
            spec isa AbstractDict || continue
            haskey(spec, "path") || continue    # url/rev git sources resolve identically
            resolved = abspath(joinpath(env_dir, spec["path"]))
            if !ispath(resolved)
                delete!(sources, name)
                push!(removed, name)
            end
        end
        isempty(removed) && continue
        original = read(project_file, String)
        mode = try
            filemode(project_file) % UInt16
        catch
            nothing
        end
        backups[project_file] = (original, mode)
        isempty(sources) && delete!(parsed, "sources")
        _make_writable(project_file)
        open(project_file, "w") do io
            TOML.print(io, parsed)
        end
        verbose && @info "SciMLTesting: stripped broken [sources]" package = info.name removed
    end
    return backups
end

function _restore_sources!(backups::AbstractDict)
    for (project_file, (bytes, mode)) in backups
        _make_writable(project_file)
        open(project_file, "w") do io
            write(io, bytes)
        end
        mode === nothing || (
            try
                chmod(project_file, mode)
            catch
            end
        )
    end
    return nothing
end

# Ensure the owner can write `path` (installed depot copies are read-only). Best
# effort: a chmod failure should not abort sanitize/restore.
function _make_writable(path::AbstractString)
    try
        chmod(path, (filemode(path) | 0o200) % UInt16)
    catch
    end
    return nothing
end

"""
    run_qa(pkg; Aqua = Aqua, JET = ..., ExplicitImports = ExplicitImports,
           aqua = Aqua !== nothing, jet = JET !== nothing,
           explicit_imports = true, api_docs = true, check_reexports = true,
           clean_sources = true,
           aqua_kwargs = (;), jet_kwargs = (;),
           ei_kwargs = (;), api_docs_kwargs = (;), reexports_allow = (),
           aqua_broken = (), jet_broken = false, ei_broken = (),
           testset = "Quality Assurance")

Run the standard SciML quality-assurance body for module `pkg`.

`Aqua` and `ExplicitImports` are direct (lightweight, broad-compat) dependencies of
`SciMLTesting`, so `run_qa` always has them — you do not pass them, `using` them, or
list them as test dependencies. `JET` is the exception: it is compiler-version-pinned
and so is kept a *weak* dependency, loaded only on demand. `using JET` in your
`test/qa/qa.jl` triggers `SciMLTesting`'s JET extension, which auto-registers the
module; `run_qa` then picks it up. The typical call collapses to just
`run_qa(MyPkg; ei_kwargs = ...)`.

Each tool runs if it is both available and enabled:

  * `Aqua` + `aqua` ⇒ `Aqua.test_all(pkg; aqua_kwargs...)`,
  * `JET` + `jet` ⇒ `JET.test_package(pkg; jet_kwargs...)`, where `jet_kwargs` is merged
    over the standard `(; target_modules = (pkg,), mode = :typo)` rather than replacing
    it, so a partial override keeps the standard setting for every key it omits.
    `target_defined_modules = true` asks JET to derive its target modules and replaces
    the default target; `false` leaves the default `target_modules` filter in place.
    Newer JET versions have removed this deprecated option, so callers should prefer
    `target_modules` when configuring JET directly.
  * `ExplicitImports` + `explicit_imports` ⇒ ExplicitImports' standard + public-API
    checks (see [`run_explicit_imports`](@ref)).
  * `api_docs` ⇒ the public-API documentation check (see [`run_api_docs`](@ref)): every
    package-owned exported/`public` name has a docstring and every locally rendered name
    appears in the manual unless `api_docs_kwargs` explicitly sets `rendered = false`.
    Names approved through `reexports_allow` are excluded from the facade's docstring
    and rendered checks; their defining packages remain responsible for documenting them.
  * `check_reexports` ⇒ fail when the package publicly exposes a binding or alias
    owned outside its module hierarchy, except names listed in `reexports_allow`.

Enable-flag defaults: `aqua` defaults to `Aqua !== nothing` (on — Aqua is always
available; pass `Aqua = nothing` or `aqua = false` to skip it), and `jet` defaults to
`JET !== nothing` (on exactly when `JET` has been loaded/registered). `api_docs` defaults
to **`true`**: the public-API docstring check needs no extra dependency and is a baseline
QA expectation across the fleet, so it runs for every `run_qa` caller by default —
document a repo's public API, or curate exceptions via `api_docs_kwargs` (`ignore`,
`docstrings_broken`), or pass `api_docs = false` to skip it. `api_docs_kwargs` is
forwarded to [`run_api_docs`](@ref) (e.g. `rendered`, `ignore`, `docstrings_broken`).
`explicit_imports` and `check_reexports` default to **`true`**. Packages with unavoidable
dependency exceptions provide their per-check ignore-lists through `ei_kwargs`, while
facade packages list intentional public reexports in `reexports_allow`. Approval excludes
the external binding from the facade's documentation checks without exempting a local name
that merely appears in the allow-list.
Setting an enable flag `true` while its module is unavailable is a configuration error
and throws an `ArgumentError`. The whole thing runs inside a `@testset` named `testset`.

`clean_sources` (default `true`) wraps the `Aqua.test_all` call in
[`with_clean_persistent_tasks_sources`](@ref), which strips *broken* path-`[sources]`
entries from installed dependencies' `Project.toml` for the duration of the call (and
restores them after). This works around an upstream Pkg >= 1.11 bug that otherwise
makes Aqua's persistent-tasks check hard-error on any repo depending on a registered
package that ships a leaked monorepo-relative `[sources]` (e.g. OptimizationBBO
0.4.4-0.4.7, many OrdinaryDiffEq / StochasticDiffEq / NonlinearSolve sublibraries).
The genuine persistent-tasks check still runs and can still fail on a real persistent
task — only the spurious unresolvable `[sources]` Pkg should never have honored are
removed. Set `clean_sources = false` to opt out (e.g. on Julia < 1.11, where the bug
does not apply; the wrap is a cheap no-op there since no installed `[sources]` paths
are broken in a single-package checkout, but the flag makes the intent explicit).

The persistent-task check remains enabled by default with a 60-second allowance.
This distinguishes a real persistent task from cold precompilation of a large package
graph, while callers may pass `aqua_kwargs = (; persistent_tasks = (; tmax = ...))`
to use a different allowance.

This replaces the per-repo `qa.jl`/`jet.jl` bodies that all call
`Aqua.test_all(pkg)` and `JET.test_package(pkg; target_modules = (pkg,), mode = :typo)`.

# Known-broken findings (`aqua_broken`, `jet_broken`, `ei_broken`)

When the fleet-wide conversion of a hand-rolled `qa.jl` to `run_qa` would re-red a
repo with a *known* Aqua/JET/ExplicitImports finding that is tracked in a GitHub
issue, the broken-marker kwargs preserve that repo's existing `@test_broken`
suppressions instead of either failing the QA lane or silently dropping a check.
Each marks its check as `@test_broken` so a green CI lane records `Broken`, not
`Fail`. Defaults are empty/`false`, so omitting all three is byte-for-byte the
pre-1.6 behavior.

  * `aqua_broken` — a collection of `Aqua.test_all` sub-check names (`Symbol`s:
    `:ambiguities`, `:unbound_args`, `:undefined_exports`, `:project_extras`,
    `:stale_deps`, `:deps_compat`, `:piracies`, `:persistent_tasks`). For each name,
    `run_qa` (a) **disables** that sub-check in the `Aqua.test_all` call by merging
    `name => false` over `aqua_kwargs` (the broken-disable wins over any `aqua_kwargs`
    entry, so you need not also pass `name = false` yourself), and (b) emits one
    `@test_broken false` inside a nested `@testset "aqua: <name> (broken)"` so the
    suppression is visible and counted in the summary. **This is a tracked
    placeholder, not an auto-detector**: a fixed sub-check is *not* flagged
    automatically — the caller removes the name from `aqua_broken` when the tracking
    issue is closed. (Reliable per-sub-check auto-flagging is not robust across Aqua
    versions, so this mirrors the documented-suppression pattern the fleet already
    uses with `Aqua.test_all(pkg; <check> = false)` plus a manual `@test_broken`.)
  * `jet_broken::Bool` — when the JET check runs (`jet`) and `jet_broken` is `true`,
    instead of the hard `JET.test_package(pkg; jet_kwargs...)`, `run_qa` runs
    `rep = JET.report_package(pkg; <report kwargs>)` and asserts
    `@test_broken isempty(JET.get_reports(rep))`. This **auto-flags**: while reports
    remain it records `Broken`; once JET is clean (`isempty` is `true`) the
    `@test_broken` becomes an `Unexpected Pass` (an `Error`), prompting the caller to
    drop `jet_broken`. `report_package` is report-only, so the `mode` key in
    `jet_kwargs` (a `test_package`-only pass/fail config) is dropped for the report
    call; the JET config keys `report_package` honors (`target_modules`,
    `target_defined_modules`, `ignored_modules`, ...) are passed through unchanged.
  * `ei_broken` — a collection of ExplicitImports check short-names (the part after
    `check_`, e.g. `:no_implicit_imports`, `:all_explicit_imports_are_public`),
    threaded into [`run_explicit_imports`](@ref). A named check runs as
    `@test_broken check(pkg; ...) === nothing` instead of `@test ... === nothing`.
    This **auto-flags** like `jet_broken`: once the check passes, the `@test_broken`
    becomes an `Unexpected Pass`.

# Examples

```julia
# in test/qa/qa.jl: Aqua + ExplicitImports come from SciMLTesting's own deps, so the
# per-repo qa.jl collapses to `explicit_imports = true` plus the genuinely per-repo
# kwargs (the ignore-lists). Aqua + ExplicitImports both run here:
using SciMLTesting, MyPackage
run_qa(
    MyPackage;
    ei_kwargs = (; all_qualified_accesses_are_public = (; ignore = (:internal_dep_name,)))
)

# Add the JET check by `using JET` (its weakdep extension auto-registers it):
using SciMLTesting, JET, MyPackage
run_qa(MyPackage)

# Aqua only — leave `explicit_imports` at its default and don't load JET:
using SciMLTesting, MyPackage
run_qa(MyPackage)

# Public reexports are rejected by default. Facade packages allow intentional names:
run_qa(MyFacade; reexports_allow = (:solve, :remake))

# Explicitly threading the modules in still works (backward-compatible):
using SciMLTesting, Aqua, JET
run_qa(MyPackage; Aqua = Aqua, JET = JET, jet = true)

# A repo with a tracked Aqua ambiguities finding, JET known-broken, and one EI check
# known-broken — preserve the suppressions while converting its hand-rolled qa.jl:
using SciMLTesting, JET, MyPackage
run_qa(
    MyPackage;
    aqua_broken = (:ambiguities,),   # placeholder: remove when the issue closes
    jet_broken = true,               # auto-flags Unexpected Pass once JET is clean
    ei_broken = (:no_implicit_imports,)
)  # auto-flags once the check passes
```
"""
function run_qa(
        pkg::Module;
        Aqua = Aqua,
        JET = _qa_tool(:JET),
        ExplicitImports = ExplicitImports,
        aqua::Bool = Aqua !== nothing,
        jet::Bool = JET !== nothing,
        explicit_imports::Bool = true,
        api_docs::Bool = true,
        check_reexports::Bool = true,
        reexports_allow = (),
        clean_sources::Bool = true,
        aqua_kwargs = (;),
        jet_kwargs = (;),
        ei_kwargs = (;),
        api_docs_kwargs = (;),
        aqua_broken = (),
        jet_broken::Bool = false,
        ei_broken = (),
        testset::AbstractString = "Quality Assurance",
    )
    # Validate before entering the @testset: a `throw` inside a testset is
    # recorded as an errored test result rather than propagating, which would
    # make these misconfiguration errors impossible to `@test_throws`-catch.
    aqua && Aqua === nothing &&
        throw(ArgumentError("run_qa: `aqua = true` but the `Aqua` module is `nothing`; Aqua is a SciMLTesting dependency, so omit the `Aqua` keyword (or pass `aqua = false` to skip it)"))
    jet && JET === nothing &&
        throw(ArgumentError("run_qa: `jet = true` but the `JET` module is unavailable; `using JET` (its weakdep extension auto-registers it) or pass `run_qa(pkg; JET = JET, jet = true)`"))
    explicit_imports && ExplicitImports === nothing &&
        throw(ArgumentError("run_qa: `explicit_imports = true` but the `ExplicitImports` module is `nothing`; ExplicitImports is a SciMLTesting dependency, so omit the `ExplicitImports` keyword (or pass `explicit_imports = false` to skip it)"))
    @testset "$testset" begin
        if aqua
            # Disable each known-broken sub-check in the Aqua.test_all call (the
            # broken-disable wins over any aqua_kwargs entry) and emit a tracked
            # placeholder per name. Merge order puts the `name => false` pairs last so
            # they override a same-named aqua_kwargs entry.
            effective_aqua_kwargs = _standard_aqua_kwargs(aqua_kwargs)
            effective_aqua_kwargs = isempty(aqua_broken) ? effective_aqua_kwargs :
                merge(effective_aqua_kwargs, _aqua_broken_disable(aqua_broken))
            run_aqua = () -> begin
                Aqua.test_all(pkg; effective_aqua_kwargs...)
                for name in aqua_broken
                    @testset "aqua: $(name) (broken)" begin
                        @test_broken false
                    end
                end
                nothing
            end
            run_aqua_with_dependencies = () -> _with_aqua_dependency_load_path(run_aqua)
            clean_sources ?
                with_clean_persistent_tasks_sources(run_aqua_with_dependencies) :
                run_aqua_with_dependencies()
        end
        if jet
            effective_jet_kwargs = _standard_jet_kwargs(pkg, jet_kwargs)
            if jet_broken
                rep = JET.report_package(pkg; _jet_report_kwargs(effective_jet_kwargs)...)
                @test_broken isempty(JET.get_reports(rep))
            else
                JET.test_package(pkg; effective_jet_kwargs...)
            end
        end
        explicit_imports && run_explicit_imports(pkg, ExplicitImports; ei_kwargs, ei_broken)
        if api_docs
            allowed_reexports = Set(Symbol.(reexports_allow))
            approved_reexports = filter(
                name -> name in allowed_reexports, public_reexports(pkg)
            )
            effective_api_docs_kwargs = merge(
                api_docs_kwargs,
                (;
                    ignore = (get(api_docs_kwargs, :ignore, ())..., approved_reexports...),
                    rendered_ignore = (
                        get(api_docs_kwargs, :rendered_ignore, ())..., approved_reexports...,
                    ),
                ),
            )
            run_api_docs(pkg; effective_api_docs_kwargs...)
        end
        if check_reexports
            reexported = public_reexports(pkg; allow = reexports_allow)
            @testset "No unapproved public reexports" begin
                @test isempty(reexported)
                isempty(reexported) ||
                    @info "run_qa: unapproved public reexports" pkg reexported
            end
        end
    end
    return nothing
end

# Build the `(; name => false, ...)` NamedTuple that disables each named Aqua
# sub-check when merged over `aqua_kwargs`.
_aqua_broken_disable(names) = NamedTuple{Tuple(Symbol.(names))}(ntuple(_ -> false, length(names)))

function _solver_extension_functions()
    functions = Function[]
    for module_name in (:SciMLBase, :CommonSolve)
        for mod in values(Base.loaded_modules)
            nameof(mod) === module_name || continue
            for name in (:__init, :__solve, :init, :solve, :solve!)
                isdefined(mod, name) || continue
                candidate = getfield(mod, name)
                candidate isa Function && push!(functions, candidate)
            end
        end
    end
    return unique(functions)
end

const DEFAULT_PERSISTENT_TASKS_KWARGS = (; tmax = 60)

function _standard_persistent_tasks_kwargs(aqua_kwargs)
    kwargs = NamedTuple(aqua_kwargs)
    persistent_tasks = get(kwargs, :persistent_tasks, (;))
    persistent_tasks === false && return kwargs
    persistent_tasks isa NamedTuple || return kwargs
    return merge(
        kwargs,
        (; persistent_tasks = merge(DEFAULT_PERSISTENT_TASKS_KWARGS, persistent_tasks)),
    )
end

function _standard_aqua_kwargs(aqua_kwargs, extension_functions = _solver_extension_functions())
    kwargs = _standard_persistent_tasks_kwargs(aqua_kwargs)
    isempty(extension_functions) && return kwargs
    piracies = get(kwargs, :piracies, (;))
    piracies === false && return kwargs
    piracies = piracies === true ? (;) : NamedTuple(piracies)
    treat_as_own = Union{Function, Type}[]
    existing = get(piracies, :treat_as_own, ())
    existing === nothing || append!(treat_as_own, existing)
    append!(treat_as_own, extension_functions)
    return merge(kwargs, (; piracies = merge(piracies, (; treat_as_own = unique(treat_as_own)))))
end

# Fill in the standard JET configuration for every key the caller did not mention. This
# must merge rather than replace: as a whole-NamedTuple default, any `jet_kwargs` at all
# dropped `mode = :typo` and silently reverted JET to its far more expensive `BasicPass`.
# `target_defined_modules` is a separate JET configuration: when true, JET derives its
# report target modules from the modules it analyzed. It therefore replaces the default
# target only in that case; `false` still leaves the standard target_modules filter active.
function _standard_jet_kwargs(pkg::Module, jet_kwargs)
    nt = NamedTuple(jet_kwargs)
    defaults = get(nt, :target_defined_modules, false) === true && !haskey(nt, :target_modules) ?
        (; mode = :typo) :
        (; target_modules = (pkg,), mode = :typo)
    return merge(defaults, nt)
end

# `JET.report_package` is report-only and takes JET config keys via `jetconfigs...`
# (target_modules / target_defined_modules / ignored_modules / ...). It does NOT have
# a pass/fail `mode`, which is a `JET.test_package`-only config; drop it for the
# report call. All other jet_kwargs pass through unchanged.
function _jet_report_kwargs(jet_kwargs)
    nt = NamedTuple(jet_kwargs)
    haskey(nt, :mode) || return nt
    kept = filter(k -> k !== :mode, keys(nt))
    return NamedTuple{kept}(nt)
end

function _generated_enum_modules(pkg::Module)
    modules = Module[]
    for name in names(pkg; all = true, imported = false)
        isdefined(pkg, name) || continue
        child = getfield(pkg, name)
        child isa Module && parentmodule(child) === pkg || continue
        isdefined(child, :T) || continue
        T = getfield(child, :T)
        T isa DataType && T <: Enum || continue
        push!(modules, child)
    end
    return Tuple(modules)
end

const BASE_BROADCAST_EXTENSION_HOOKS = (
    :Broadcasted, :broadcastable, :dotview, :materialize!,
)

function _explicit_imports_kwargs(pkg::Module, name::Symbol, ei_kwargs)
    kwargs = NamedTuple(get(ei_kwargs, name, (;)))
    if name === :all_qualified_accesses_are_public
        # Julia's broadcast-extension protocol has no public spelling: packages must
        # dispatch on these Base hooks to support dotted assignment and broadcasting.
        # Keep that language-level exception here, rather than requiring every package
        # to carry the same per-repository ExplicitImports ignore list.
        kwargs = merge(
            kwargs,
            (; ignore = (get(kwargs, :ignore, ())..., BASE_BROADCAST_EXTENSION_HOOKS...)),
        )
    end
    name in (:no_implicit_imports, :no_stale_explicit_imports) || return kwargs
    generated_enums = _generated_enum_modules(pkg)
    isempty(generated_enums) && return kwargs
    allowed = get(kwargs, :allow_unanalyzable, ())
    return merge(kwargs, (; allow_unanalyzable = (allowed..., generated_enums...)))
end

"""
    run_explicit_imports(pkg, ExplicitImports; ei_kwargs = (;), ei_broken = ())

Run ExplicitImports.jl's standard checks (no-implicit-imports, no-stale-explicit-
imports, all-explicit-imports-via-owners, all-qualified-accesses-via-owners) plus
the public-API checks (all-qualified-accesses-are-public,
all-explicit-imports-are-public) as a nested `@testset`. The two public-API checks
run **only on Julia >= 1.11** -- the `public` keyword and `Base.ispublic` they rely on
do not exist on the 1.10 LTS, where a `public`-backported name is not seen as public;
they are silently skipped on < 1.11. The `ExplicitImports`
module is taken as an argument (`run_qa` passes its own `ExplicitImports` dependency)
so this helper stays usable with any compatible module. `ei_kwargs`
is a `NamedTuple` keyed by each check's short name (the part after `check_`); its
value is that check's keyword arguments, so callers curate per-check ignore-lists,
e.g. `ei_kwargs = (; all_qualified_accesses_are_public = (; ignore = (:foo,)))`.
SciMLTesting itself ignores Base's `Broadcasted`, `broadcastable`, `dotview`, and
`materialize!` for the public-access check: they are required Julia broadcast
extension hooks but Base does not declare them public. This global exception does not
cover dependency-owned names.
EnumX-generated child modules are automatically excluded from the two source-analysis
checks: they contain macro-generated enum bindings but no package-authored imports to
analyze.

`ei_broken` is a collection of those same short-names whose checks are *known-broken*
(tracked in a GitHub issue). A check whose name is in `ei_broken` runs as
`@test_broken check(pkg; ...) === nothing` instead of `@test ... === nothing`, so a
green lane records `Broken` while the finding stands and an `Unexpected Pass` once
the check passes (prompting the caller to drop the name).
"""
function run_explicit_imports(pkg::Module, ExplicitImports; ei_kwargs = (;), ei_broken = ())
    checks = (
        :no_implicit_imports, :no_stale_explicit_imports,
        :all_explicit_imports_via_owners, :all_qualified_accesses_via_owners,
        :all_qualified_accesses_are_public, :all_explicit_imports_are_public,
    )
    # The two public-API checks rely on `Base.ispublic` and the `public` keyword,
    # which exist only on Julia >= 1.11. On the LTS (1.10) a name marked public via
    # the `eval(Expr(:public, ...))` / `@public` backport is NOT seen as public, so
    # these checks spuriously flag genuinely-public names there. Run them only on
    # >= 1.11 -- this lets consumer qa.jl files drop their per-repo
    # `if VERSION < v"1.11"` public-API ignore blocks (the simple form just works).
    public_checks = (:all_qualified_accesses_are_public, :all_explicit_imports_are_public)
    @testset "ExplicitImports" begin
        for name in checks
            name in public_checks && VERSION < v"1.11" && continue
            check = getproperty(ExplicitImports, Symbol("check_", name))
            @testset "$(name)" begin
                if name in ei_broken
                    @test_broken check(pkg; _explicit_imports_kwargs(pkg, name, ei_kwargs)...) === nothing
                else
                    @test check(pkg; _explicit_imports_kwargs(pkg, name, ei_kwargs)...) === nothing
                end
            end
        end
    end
    return nothing
end

"""
    public_api_names(pkg::Module) -> Vector{Symbol}

Return `pkg`'s public API: every exported name plus, on Julia >= 1.11, every name
declared with the `public` keyword — the exact set `names(pkg; all = false,
imported = false)` yields — with the module's own name dropped and the result sorted.

This is the set [`run_api_docs`](@ref) requires documentation for. On the Julia 1.10
LTS the `public` keyword does not exist, so a name made public only via a `public`
backport is *not* reported here (Base's `names` does not see it); on 1.10 the set is
therefore the exported names alone. Re-exported names (e.g. via `Reexport`) are
included when they are re-exported with `export`, since `names` reports them.

# Examples

```julia
julia> public_api_names(SciMLTesting)
13-element Vector{Symbol}:
 :activate_group_env
 ⋮
```
"""
function public_api_names(pkg::Module)
    api = filter!(!=(nameof(pkg)), names(pkg; all = false, imported = false))
    return sort!(api)
end

"""
    public_reexports(pkg; allow = ()) -> Vector{Symbol}

Return public names imported from, or aliased to API owned outside, `pkg`'s module
hierarchy. [`run_qa`](@ref) runs this audit by default: facade packages allow deliberate
reexports, while ordinary packages should expose only their own API.

`allow` is a collection of public names that are intentional reexports. Imported
bindings are detected regardless of value kind. Local aliases are also detected when
their values expose module ownership, including ordinary functions, declared types,
and modules. Julia does not retain source-binding provenance for assigned scalar or
enum values, callable objects, or constructed `Union` types; import those bindings
directly when they must be covered by this audit.

# Examples

```julia
public_reexports(MyPackage)
public_reexports(MyFacade; allow = (:solve, :remake))
```
"""
function public_reexports(pkg::Module; allow = ())
    allowed = Set(Symbol.(allow))
    reexported = filter(public_api_names(pkg)) do name
        name in allowed && return false
        isdefined(pkg, name) || return false
        binding_owner = try
            which(pkg, name)
        catch
            return true
        end
        !_is_within_module(binding_owner, pkg) && return true
        value_owner = try
            parentmodule(getfield(pkg, name))
        catch
            pkg
        end
        return !_is_within_module(value_owner, pkg)
    end
    return sort!(reexported)
end

function _is_within_module(candidate::Module, root::Module)
    while candidate !== root
        parent = parentmodule(candidate)
        parent === candidate && return false
        candidate = parent
    end
    return true
end

# Whether `pkg.name` resolves to a docstring. Binding lookup follows imported names
# to their defining modules. A binding with no unique owner is not documentable.
@static if VERSION >= v"1.11"
    function _binding_has_docstring(pkg::Module, name::Symbol)
        return try
            Base.Docs.hasdoc(pkg, name)
        catch
            false
        end
    end
else
    function _binding_has_docstring(pkg::Module, name::Symbol)
        ref = Expr(:., pkg, QuoteNode(name))
        call = Expr(
            :macrocall, GlobalRef(Base.Docs, Symbol("@doc")), LineNumberNode(0), ref
        )
        doc = eval(call)
        return !occursin("No documentation found", sprint(show, MIME"text/plain"(), doc))
    end
end

# A module name that is public only because the module itself was reexported. Julia
# exports a module's own name, so `using Dep` inside a facade puts `:Dep` into the
# facade's public API; the docstring obligation for it belongs to the package that
# defines the module, not to every reexporter. Deliberately restricted to `Module`
# values: a reexported function, type or constant still owes a docstring, since that
# one resolves through the binding to the defining package's docs.
function _is_external_module_reexport(pkg::Module, name::Symbol)
    isdefined(pkg, name) || return false
    value = try
        getfield(pkg, name)
    catch
        return false
    end
    value isa Module || return false
    return !_is_within_module(value, pkg)
end

function _has_docstring(pkg::Module, name::Symbol)
    isdefined(pkg, name) || return false
    _binding_has_docstring(pkg, name) && return true
    owner = try
        which(pkg, name)
    catch
        return false
    end
    return owner !== pkg && _binding_has_docstring(owner, name)
end

# Only names owned by this package's module hierarchy require a local rendered API
# entry. External public reexports are audited separately by `public_reexports`.
function _requires_local_rendering(pkg::Module, name::Symbol)
    isdefined(pkg, name) || return true
    binding_owner = try
        which(pkg, name)
    catch
        pkg
    end
    _is_within_module(binding_owner, pkg) || return false
    value = getfield(pkg, name)
    owner = try
        value isa Module ? value : parentmodule(value)
    catch
        pkg
    end
    return _is_within_module(owner, pkg)
end

# The bare name referenced by one line inside a ```@docs``` fenced block. A `@docs`
# entry is a name, optionally module-qualified and/or with a call signature, e.g.
# `foo`, `MyPkg.foo`, `foo(x::Int)`, `MyPkg.@mac`. Take the first whitespace token,
# drop a call-signature suffix, then drop a leading module qualifier (the text after
# the last dot), preserving a leading `@` for macros. Julia permits qualified
# operator bindings in both `MyPkg.:op` and `MyPkg.:(op)` forms; normalize those
# delimiters so the result matches the operator's binding name.
function _doc_entry_name(line::AbstractString)
    tok = String(first(split(line)))
    # Parentheses in `:(op)` are part of the qualified operator syntax, not a
    # call signature. All other parentheses begin a signature that should be
    # ignored for the rendered-name comparison.
    occursin(":(", tok) || (tok = String(first(split(tok, '('))))
    dot = findlast('.', tok)
    dot === nothing || (tok = tok[nextind(tok, dot):end])
    if startswith(tok, ":(") && endswith(tok, ")")
        tok = tok[3:(end - 1)]
    elseif startswith(tok, ":")
        tok = tok[nextind(tok, firstindex(tok)):end]
    end
    return Symbol(tok)
end

# The scope of one ```@autodocs``` block, mirroring what Documenter's `AutoDocsBlocks`
# expander does with the same settings. An unknown scope is represented by `nothing` and
# never credits a name: the QA check must fail closed when it cannot prove that a name is
# rendered. `modules` holds each `Modules` entry split into its dotted components.
struct _AutoDocsBlock
    modules::Union{Nothing, Vector{Vector{String}}}
    pages::Union{Nothing, Vector{String}}
    public::Union{Nothing, Bool}
    private::Union{Nothing, Bool}
    order::Union{Nothing, Vector{Symbol}}
    unfiltered::Bool
end

_AutoDocsBlock() = _AutoDocsBlock(nothing, nothing, nothing, nothing, nothing, false)

const _AUTODOCS_DEFAULT_ORDER = Symbol[:module, :constant, :type, :function, :macro]

_normalize_doc_path(path::AbstractString) =
    replace(String(path), '\\' => '/', "./" => "")

# `A` -> ["A"], `A.B` -> ["A", "B"]; anything else is not a module path.
_module_path(sym::Symbol) = [String(sym)]
function _module_path(ex::Expr)
    (ex.head === :. && length(ex.args) == 2 && ex.args[2] isa QuoteNode) || return nothing
    parent = _module_path(ex.args[1])
    parent === nothing && return nothing
    field = ex.args[2].value
    field isa Symbol || return nothing
    return push!(parent, String(field))
end
_module_path(::Any) = nothing

# The elements of a `[...]` literal, or `nothing` if the value is not one.
_autodocs_list(value) =
    (value isa Expr && value.head === :vect) ? value.args : nothing

function _autodocs_modules(value)
    entries = _autodocs_list(value)
    entries === nothing && return nothing
    paths = Vector{String}[]
    for entry in entries
        path = _module_path(entry)
        path === nothing && return nothing
        push!(paths, _strip_main(path))
    end
    return paths
end

# A module defined at the REPL or in a test file sits under `Main`, which a manual
# naming that module does not write.
_strip_main(components::Vector{String}) =
    (length(components) > 1 && first(components) == "Main") ? components[2:end] : components

function _autodocs_pages(value)
    entries = _autodocs_list(value)
    entries === nothing && return nothing
    all(entry -> entry isa AbstractString, entries) || return nothing
    return String[_normalize_doc_path(entry) for entry in entries]
end

function _autodocs_order(value)
    entries = _autodocs_list(value)
    entries === nothing && return nothing
    all(entry -> entry isa QuoteNode && entry.value isa Symbol, entries) || return nothing
    return Symbol[entry.value for entry in entries]
end

# The scope declared by a ```@autodocs``` block body (Julia `Key = value` assignments),
# or `nothing` for a block that renders nothing: Documenter refuses a block with no
# `Modules` (`'@autodocs' missing 'Modules = ...'`). Anything not decidable from the text
# — a body that does not parse, a non-literal `Modules`/`Pages`/`Order`/`Public`/`Private`
# entry, or any `Filter` — is treated as rendering no names. This deliberately fails
# closed rather than allowing a partial parser to hide undocumented public API.
function _parse_autodocs_block(body::AbstractString)
    # Iterate the public positional `Meta.parse` API over the original body so
    # top-level expression boundaries match `Meta.parseall` / Documenter: a line
    # with `;` is one `Expr(:toplevel, ...)` and is not flattened into assignments.
    has_modules = false
    modules = nothing
    pages = String[]
    public = true
    private = true
    order = _AUTODOCS_DEFAULT_ORDER
    unfiltered = true
    pos = firstindex(body)
    try
        while pos <= lastindex(body)
            ex, next = Meta.parse(body, pos; greedy = true, raise = true)
            next > pos || break
            pos = next
            (ex isa Expr && ex.head === :(=) && ex.args[1] isa Symbol) || continue
            key = ex.args[1]::Symbol
            value = ex.args[2]
            if key === :Modules
                has_modules = true
                modules = _autodocs_modules(value)
            elseif key === :Pages
                pages = _autodocs_pages(value)
            elseif key === :Order
                order = _autodocs_order(value)
            elseif key === :Public
                public = value isa Bool ? value : nothing
            elseif key === :Private
                private = value isa Bool ? value : nothing
            elseif key === :Filter
                unfiltered = false
            end
        end
    catch
        return _AutoDocsBlock()
    end
    has_modules || return nothing
    return _AutoDocsBlock(modules, pages, public, private, order, unfiltered)
end

function _push_autodocs_block!(blocks::Vector{_AutoDocsBlock}, body::AbstractString)
    block = _parse_autodocs_block(body)
    block === nothing || push!(blocks, block)
    return blocks
end

# Scan every `*.md` file under `docs_src` and collect the set of names that appear
# inside a ```@docs``` fenced block, plus the scope of every ```@autodocs``` block.
# An `@autodocs` block renders the docstrings its `Modules`/`Pages` settings select,
# which may be a small corner of the package rather than all of it, so the caller
# matches each public name against those scopes instead of taking any block as
# whole-package coverage. A missing `docs_src` yields an empty set and no blocks.
function _rendered_doc_names(docs_src::AbstractString)
    rendered = Set{Symbol}()
    autodocs = _AutoDocsBlock[]
    isdir(docs_src) || return (rendered, autodocs)
    for (dir, _, files) in walkdir(docs_src)
        for file in files
            endswith(file, ".md") || continue
            in_docs = false
            body = IOBuffer()
            in_autodocs = false
            for raw in eachline(joinpath(dir, file))
                line = strip(raw)
                if in_autodocs
                    if startswith(line, "```")
                        _push_autodocs_block!(autodocs, String(take!(body)))
                        in_autodocs = false
                    else
                        println(body, raw)
                    end
                    continue
                end
                if startswith(line, "```@docs")
                    in_docs = true
                    continue
                elseif startswith(line, "```@autodocs")
                    in_autodocs = true
                    in_docs = false
                    continue
                elseif in_docs && startswith(line, "```")
                    in_docs = false
                    continue
                end
                in_docs || continue
                (isempty(line) || startswith(line, "#")) && continue
                push!(rendered, _doc_entry_name(line))
            end
            in_autodocs && _push_autodocs_block!(autodocs, String(take!(body)))
        end
    end
    return (rendered, autodocs)
end

function _doc_binding(pkg::Module, name::Symbol)
    isdefined(pkg, name) || return nothing
    return try
        Base.Docs.Binding(pkg, name)
    catch
        nothing
    end
end

function _doc_category(binding)
    startswith(String(binding.var), "@") && return :macro
    value = try
        getfield(binding.mod, binding.var)
    catch
        return nothing
    end
    value isa Function && return :function
    value isa DataType && return :type
    value isa UnionAll && return :type
    value isa Module && return :module
    return :constant
end

# Documenter decides `Public`/`Private` membership with `Base.ispublic` where it exists
# and `Base.isexported` before that (`DocSystem.APIStatus`), against the module whose
# docstring table the entry came from.
@static if VERSION >= v"1.11"
    _doc_is_public(mod::Module, name::Symbol) = Base.ispublic(mod, name)
else
    _doc_is_public(mod::Module, name::Symbol) = Base.isexported(mod, name)
end

# Where `pkg.name`'s docstrings live, as `(storage module, source path)` pairs — the two
# coordinates an `@autodocs` block selects on. Documenter reads exactly this table
# (`DocSystem.getmeta(mod) = Docs.meta(mod)`), which has no public equivalent, so every
# step is guarded. The fallback for an unreachable docstring — `pkg` with no source path
# — still lets a `Modules`-scoped block credit the name, while a `Pages`-scoped block,
# which needs a real path to match, does not.
function _docstring_entries(pkg::Module, name::Symbol)
    entries = Tuple{Module, String, Union{Nothing, Symbol}}[]
    binding = _doc_binding(pkg, name)
    if binding !== nothing
        owner = binding.mod
        for mod in (owner === pkg ? (pkg,) : (owner, pkg))
            meta = try
                Base.Docs.meta(mod; autoinit = false)
            catch
                nothing
            end
            meta === nothing && continue
            multidoc = get(meta, binding, nothing)
            multidoc === nothing && continue
            category = _doc_category(binding)
            for docstr in values(multidoc.docs)
                path = get(docstr.data, :path, nothing)
                push!(
                    entries,
                    (mod, path === nothing ? "" : _normalize_doc_path(string(path)), category),
                )
            end
        end
    end
    isempty(entries) && push!(
        entries, (pkg, "", binding === nothing ? nothing : _doc_category(binding))
    )
    return entries
end

# A module's dotted name as the manual would write it. Comparison is by name, so a
# `Modules` entry written through an import alias is not recognized as that module.
_module_components(mod::Module) = _strip_main(String[String(c) for c in fullname(mod)])

function _autodocs_renders(
        block::_AutoDocsBlock,
        entry::Tuple{Module, String, Union{Nothing, Symbol}},
        name::Symbol,
    )
    (mod, path, category) = entry
    block.modules === nothing && return false
    block.pages === nothing && return false
    block.order === nothing && return false
    block.unfiltered || return false
    included = _doc_is_public(mod, name) ? block.public : block.private
    included === true || return false
    category === nothing && return false
    category in block.order || return false
    # Documenter collects docstrings from the listed modules themselves, so a submodule
    # of a listed module is not covered unless it is listed too.
    components = _module_components(mod)
    any(==(components), block.modules) || return false
    if !isempty(block.pages)
        (!isempty(path) && any(page -> endswith(path, page), block.pages)) || return false
    end
    return true
end

_rendered_by_autodocs(pkg::Module, name::Symbol, blocks::Vector{_AutoDocsBlock}) =
    !isempty(blocks) && any(
    entry -> any(block -> _autodocs_renders(block, entry, name), blocks),
    _docstring_entries(pkg, name),
)

function _docs_project_declares(docs_src, package_name)
    project_file = joinpath(dirname(docs_src), "Project.toml")
    isfile(project_file) || return nothing
    project = try
        TOML.parsefile(project_file)
    catch
        return false
    end
    return haskey(get(project, "deps", Dict{String, Any}()), package_name)
end

function _workspace_root_for_package(package_root)
    package_root = normpath(package_root)
    current = dirname(package_root)
    while true
        project_file = joinpath(current, "Project.toml")
        if isfile(project_file)
            project = try
                TOML.parsefile(project_file)
            catch
                nothing
            end
            if project !== nothing
                workspace = get(project, "workspace", nothing)
                projects = workspace isa AbstractDict ? get(workspace, "projects", ()) : ()
                any(
                    normpath(joinpath(current, String(path))) == package_root
                        for path in projects
                ) && return current
            end
        end
        parent = dirname(current)
        parent == current && return nothing
        current = parent
    end
    return
end

function _find_docs_src(package_root, package_name)
    local_docs = joinpath(package_root, "docs", "src")
    isdir(local_docs) && return local_docs

    library_dir = dirname(package_root)
    lib_repository_root = dirname(library_dir)
    is_monorepo_package = basename(library_dir) == "lib" &&
        basename(package_root) == package_name &&
        isfile(joinpath(lib_repository_root, "Project.toml"))
    workspace_root = _workspace_root_for_package(package_root)
    repository_root = is_monorepo_package ? lib_repository_root : workspace_root
    repository_root === nothing && return local_docs
    repository_docs = joinpath(repository_root, "docs", "src")

    repository_docs_declares = isdir(repository_docs) ?
        _docs_project_declares(repository_docs, package_name) : nothing
    (repository_docs_declares === true || repository_docs_declares === nothing) &&
        isdir(repository_docs) && return repository_docs

    documented_by = String[]
    for sibling in readdir(library_dir)
        sibling_docs = joinpath(library_dir, sibling, "docs", "src")
        isdir(sibling_docs) || continue
        _docs_project_declares(sibling_docs, package_name) === true &&
            push!(documented_by, sibling_docs)
    end
    length(documented_by) == 1 && return only(documented_by)

    return isdir(repository_docs) ? repository_docs : local_docs
end

# Default docs source dir for a package. Packages normally use <pkgroot>/docs/src. A
# conventional monorepo subpackage at `lib/<PackageName>` instead uses the repository
# manual, or the unique sibling manual whose docs project declares that package. This
# makes plain run_qa(package) work without package-specific paths or `[sources]`
# declarations, while refusing unrelated ancestor manuals.
_default_docs_src(pkg::Module) =
    (root = pkgdir(pkg); root === nothing ? "" : _find_docs_src(root, String(nameof(pkg))))

"""
    run_api_docs(pkg::Module; docstrings = true, rendered = true,
                 docs_src = <pkgroot>/docs/src,
                 ignore = (), rendered_ignore = (),
                 docstrings_broken = false, rendered_broken = false,
                 testset = "Public API documentation")

Assert that `pkg`'s public API (see [`public_api_names`](@ref)) is documented.

This is the shared, per-repo-free replacement for the hand-rolled
`test/QA/public_api_docs.jl` files that were copied into individual SciML repos.
[`run_qa`](@ref) runs it by default (`api_docs = true`), so a plain `run_qa(MyPkg)`
already covers both checks; call `run_api_docs` directly only to run it outside
`run_qa` or to configure either check independently.

Two checks, each its own nested `@testset`:

  * **docstrings** (`docstrings = true`, on by default): every public API name has a
    docstring. A re-exported name documented in its defining package counts as
    documented (the check follows the binding, not a local docstring), so a repo is
    not forced to redocument names it re-exports from a dependency. A re-exported
    *module* name — public only because `using Dep` exports `Dep` itself — is exempt
    entirely, mirroring the rendered check; the obligation to document `Dep` belongs
    to `Dep`. Re-exported functions, types and constants are not exempt.
  * **rendered** (`rendered = true`, on by default): every public API name appears inside a
    ```` ```@docs ```` block somewhere under `docs_src`, so it is rendered in the
    manual. Re-exported modules inherit the defining package's rendered module
    documentation, while re-exported functions and types still require a local entry.
    Packages without a resolvable local manual must explicitly set `rendered = false`. A
    name also counts as rendered when a ```` ```@autodocs ```` block covers one of its
    docstrings, decided per name from that block's `Modules`, `Pages`, `Public` and
    `Private` settings rather than treating any block as whole-package coverage: a block
    scoped to one source file renders that file and nothing else. The settings are read
    as literals, never evaluated, and follow Documenter: a block with no `Modules` renders
    nothing, `Modules` entries name the modules whose docstrings are collected and do not
    extend to their submodules, and `Pages` entries match a docstring's source file by
    suffix. A setting that cannot be read as a literal, or a `Filter`/`Order` setting that
    the check cannot prove to include a name, credits no names. Names a block does not
    cover, e.g. because the manual writes a module under an import alias, go in
    `rendered_ignore`.

`docs_src` defaults to `<pkgroot>/docs/src` located via `pkgdir(pkg)`. For a
subpackage listed in an ancestor Julia `[workspace].projects` array, including
conventional `lib/<PackageName>` and `<PackageName>.jl` layouts, it also discovers
the repository-level `docs/src`. These layouts therefore use plain
`run_qa(MyPackage)` without repository-specific paths or `[sources]` declarations.

`ignore` (for the docstring check) and `rendered_ignore` (for the rendered check) are
collections of names (`Symbol`s) to exclude — use them for names that legitimately
have no local documentation obligation, e.g. a re-export you cannot document at the
source, with a comment pointing at the tracking issue.

`docstrings_broken` / `rendered_broken` mark the respective check `@test_broken` (for a
repo mid-migration with many undocumented names): a green lane records `Broken` while
names remain undocumented, and the `@test_broken` flips to an `Unexpected Pass` (an
`Error`) once the API is fully documented, prompting the caller to drop the flag.

On Julia 1.10, `public_api_names` returns only the exported names (the `public` keyword
is 1.11+), so the checks cover exactly the names Base reports as public on the running
version — no per-repo `if VERSION` guards needed.

# Examples

```julia
# In test/qa/qa.jl — the whole per-repo public-API-docs check:
using SciMLTesting, MyPackage
run_api_docs(MyPackage)                       # docstrings and rendering in docs/src
run_api_docs(MyPackage; rendered = false)     # docstrings only

# It runs by default inside run_qa; use api_docs_kwargs to configure it, or
# api_docs = false to skip it:
run_qa(MyPackage; api_docs_kwargs = (; ignore = (:reexported_from_dep,)))
```

See also [`run_qa`](@ref), whose `api_docs`/`api_docs_kwargs` keywords call this.
"""
function run_api_docs(
        pkg::Module;
        docstrings::Bool = true,
        rendered::Bool = true,
        docs_src::AbstractString = _default_docs_src(pkg),
        ignore = (),
        rendered_ignore = (),
        docstrings_broken::Bool = false,
        rendered_broken::Bool = false,
        testset::AbstractString = "Public API documentation",
    )
    api = public_api_names(pkg)
    @testset "$testset" begin
        if docstrings
            skip = Set{Symbol}(Symbol.(ignore))
            undocumented = sort!(
                filter(
                    n -> !(n in skip) && !_is_external_module_reexport(pkg, n) &&
                        !_has_docstring(pkg, n),
                    api,
                )
            )
            @testset "public API has docstrings" begin
                docstrings_broken ? (@test_broken isempty(undocumented)) :
                    (@test isempty(undocumented))
                isempty(undocumented) ||
                    @info "run_api_docs: public API names missing a docstring" pkg undocumented
            end
        end
        if rendered
            (rendered_names, autodocs) = _rendered_doc_names(docs_src)
            skip = Set{Symbol}(Symbol.(rendered_ignore))
            unrendered = sort!(
                filter(
                    n -> _requires_local_rendering(pkg, n) && !(n in skip) &&
                        !(n in rendered_names) && !_rendered_by_autodocs(pkg, n, autodocs),
                    api,
                )
            )
            @testset "public API is rendered in docs" begin
                rendered_broken ? (@test_broken isempty(unrendered)) :
                    (@test isempty(unrendered))
                isempty(unrendered) ||
                    @info "run_api_docs: public API names not rendered in a @docs block" pkg docs_src unrendered
            end
        end
    end
    return nothing
end

"""
    detect_sublibrary_group(group, lib_dir; default_group = "Core") -> (sublibrary, test_group)

Map a `GROUP` value to a `(sublibrary, test_group)` pair for a monorepo whose
sublibraries live under `lib_dir`.

The convention, shared by OrdinaryDiffEq.jl and Corleone.jl, is:

  * a bare sublibrary name (e.g. `"OrdinaryDiffEqTsit5"`) selects that sublibrary's
    `default_group` (`"Core"`), and
  * `"<sublibrary>_<group>"` (e.g. `"OrdinaryDiffEqTsit5_QA"`) selects the named
    group of that sublibrary.

Underscores are scanned right-to-left so that the longest existing-directory
prefix wins (sublibrary names themselves may contain underscores). If no
sublibrary directory matches, `(group, default_group)` is returned so the caller
can fall through to its root-package dispatch.

An empty `group` is never treated as a sublibrary even though
`isdir(joinpath(lib_dir, ""))` is true: it returns `("", default_group)` so the
caller falls through to its root dispatch. (Guarding this case is the
responsibility of the caller via `isdir(joinpath(lib_dir, sublibrary)) &&
!isempty(sublibrary)`; [`run_tests`](@ref) does exactly that.)

This replaces the `_detect_sublibrary_group` closure copied into the root
`test/runtests.jl` of each SciML monorepo. Use `isdir(joinpath(lib_dir, sublib))`
on the returned `sublibrary` to decide whether to route to a sublibrary.

# Examples

```julia
lib_dir = joinpath(@__DIR__, "..", "lib")
sublib, grp = detect_sublibrary_group(current_group(), lib_dir)
if !isempty(sublib) && isdir(joinpath(lib_dir, sublib))
    Pkg.activate(joinpath(lib_dir, sublib))
    withenv("MYPKG_TEST_GROUP" => grp) do
        Pkg.test(sublib; allow_reresolve = true)
    end
else
    # root-package dispatch on `grp`
end
```
"""
function detect_sublibrary_group(
        group::AbstractString,
        lib_dir::AbstractString;
        default_group::AbstractString = "Core",
    )
    # An empty group must never match a sublibrary even though
    # `joinpath(lib_dir, "")` is a directory: fall through to root dispatch.
    isempty(group) && return (group, default_group)
    isdir(joinpath(lib_dir, group)) && return (group, default_group)
    for i in lastindex(group):-1:firstindex(group)
        if group[i] == '_' && isdir(joinpath(lib_dir, group[firstindex(group):prevind(group, i)]))
            return (group[firstindex(group):prevind(group, i)], group[nextind(group, i):end])
        end
    end
    return (group, default_group)
end

# A group's "body" is either a file path to `include`, or a 0-argument thunk to
# call. A group entry may also be a NamedTuple/Dict carrying both the body and a
# sub-env dir to activate; this normalizes any of those to (body, env, parent).
struct GroupSpec
    body::Any            # AbstractString (file path) or callable thunk
    env::Any             # nothing, or a directory to activate_group_env
    parent::Any          # nothing, or parent override for activate_group_env
end

function _group_spec(entry)
    if entry isa GroupSpec
        return entry
    elseif entry isa AbstractString
        return GroupSpec(entry, nothing, nothing)
    elseif entry isa NamedTuple || entry isa AbstractDict
        d = _as_symbol_dict(entry)
        haskey(d, :body) ||
            throw(ArgumentError("run_tests: group entry table must have a `body` (file path or thunk) key"))
        return GroupSpec(d[:body], get(d, :env, nothing), get(d, :parent, nothing))
    elseif _callable(entry)
        return GroupSpec(entry, nothing, nothing)
    else
        throw(ArgumentError("run_tests: group entry must be a file path, a 0-arg thunk, or a NamedTuple/Dict with a `body` key; got $(typeof(entry))"))
    end
end

_callable(x) = x isa Function || !isempty(methods(x))
_as_symbol_dict(nt::NamedTuple) = Dict{Symbol, Any}(pairs(nt))
_as_symbol_dict(d::AbstractDict) = Dict{Symbol, Any}(Symbol(k) => v for (k, v) in d)

# Run a group body. A file path is `include`d inside its own `@safetestset` — a
# fresh isolated module — exactly as OrdinaryDiffEq.jl's canonical
# `@safetestset "X" begin include("x.jl") end` structure does. This is the
# preferred, world-age-safe, isolated form for `core`/groups:
#
#   * World-age safe: a module body advances world age per top-level statement, so a
#     file that defines a method via a nested `include(mapexpr, file)` (or plain
#     `include`) and then *calls* that method in the same `@testset`/expression
#     works. Under the old fresh `Module(gensym())` `Base.include` this raised a
#     world-age `MethodError` ("method too new to be called from this world
#     context").
#   * Isolated: each file body runs in its own module, so globals/consts/methods one
#     group defines are invisible to another group (no cross-group leakage).
#   * `Test` is in scope automatically: `@safetestset` brings the full Test API
#     (`@testset`/`@test`/`@test_throws`/...) into the generated module, so an
#     included file needs no `using Test` of its own (the missing-`using Test` bug
#     class).
#
# The `@safetestset` macro expands to a fresh module that CANNOT see any local
# variable, so the file path is interpolated as a *literal* into the quoted
# expression (and `@safetestset`'s own label argument is a string literal). `label`
# is the group/core name, used for the testset summary.
#
# A thunk (`() -> ...`) is invoked as-is via `invokelatest` in the caller's scope —
# it is NOT isolated and NOT world-age-safe, because a runtime closure cannot be
# cleanly `@safetestset`-wrapped with a literal `include`. Its world age does not
# advance mid-body, so a thunk cannot host a define-via-nested-`include`-then-call
# pattern. Use thunks only for simple inline testsets that are already
# self-contained; use a file-path body for anything that defines-then-calls across a
# nested `include` or that should be isolated from other groups.
function _run_body(body; label::AbstractString = "Group")
    if body isa AbstractString
        path = abspath(body)
        # Build `@safetestset "<label>" begin include("<path>") end` and eval it in
        # `Main`. The macro name is a `GlobalRef` into `SafeTestsets` so it resolves
        # even though `Main` (the `Pkg.test` runtests scope) has not `using
        # SafeTestsets` — `SciMLTesting` owns the dependency. Both the label and the
        # path are literals because `@safetestset`'s generated module cannot capture
        # any local variable of this function.
        expr = Expr(
            :macrocall,
            GlobalRef(SafeTestsets, Symbol("@safetestset")),
            LineNumberNode(@__LINE__, @__FILE__),
            string(label),
            Expr(:block, Expr(:call, :include, path)),
        )
        @eval Main $expr
    elseif _callable(body)
        Base.invokelatest(body)
    else
        throw(ArgumentError("run_tests: group body must be a file path or a 0-arg thunk; got $(typeof(body))"))
    end
    return nothing
end

# Sentinel marking an unsupplied explicit-mode argument. When all of `core`,
# `groups`, and `qa` are still the sentinel, `run_tests` runs in folder-discovery
# mode; supplying any one of them selects the legacy explicit-args mode.
struct _Unset end
const _UNSET = _Unset()

# Directory of the file that called `run_tests` (the repo's test/runtests.jl), used
# as the default `test_dir` in folder-discovery mode. Walks the backtrace outward
# from `run_tests`, skipping frames inside this module's own source file, and returns
# the directory of the first external frame with a real file. This lets a repo write
# a bare `run_tests()` in test/runtests.jl with no `@__DIR__` plumbing. If no external
# file frame is found (e.g. called from the REPL), errors with guidance to pass
# `test_dir` explicitly.
function _caller_test_dir()
    self = @__FILE__
    for frame in stacktrace()
        file = string(frame.file)
        isempty(file) && continue
        # Skip frames in SciMLTesting's own source and synthetic/REPL frames.
        (file == self || abspath(file) == abspath(self)) && continue
        startswith(file, "./") && continue
        occursin("REPL", file) && continue
        path = abspath(file)
        isfile(path) && return dirname(path)
    end
    throw(ArgumentError("run_tests (folder mode): could not determine the test directory from the call site; pass `test_dir = @__DIR__` explicitly (e.g. `run_tests(; test_dir = @__DIR__)`)."))
end

# ---------------------------------------------------------------------------
# Folder-discovery mode
#
# Triggered when `run_tests` is called with no `core`/`groups`/`qa`. The test
# directory's `test_groups.toml` is the group list + per-group config; each group
# maps to a folder of `.jl` files that are discovered and run (enforced — every file
# in the selected group's folder runs). Mapping:
#   * "Core" -> top-level test/*.jl (minus runtests.jl), no recursion
#   * named group "X" -> test/X/  (exact, then case-insensitive)
#   * "QA" -> test/qa/ (or test/QA/)
#   * "All" -> Core + every group folder except QA and except in_all=false groups
#   * "Everything" -> Core + every declared group folder (including QA, in_all=false)
# A declared group whose folder is missing or empty is an ERROR (catches misnamed or
# empty groups). Each discovered file runs via the same isolated @safetestset path as
# explicit mode (`_run_body`), labelled "<group>/<basename>", in sorted order.
# ---------------------------------------------------------------------------

# Run the Core file set: top-level test/*.jl (no Project.toml activation — Core uses
# the main test env). Errors if there are no top-level test files (an empty Core is a
# misconfiguration: the normal SciML layout puts the main tests at the top level).
function _run_core_folder(test_dir::AbstractString)
    files = _core_files(test_dir)
    isempty(files) &&
        throw(ArgumentError("run_tests (folder mode): the \"Core\" group is empty — no top-level *.jl test files (other than runtests.jl) found in $(test_dir). Core = the top-level test folder; put the main test files there."))
    for f in files
        _run_body(f; label = string("Core/", basename(f)))
    end
    return nothing
end

# Run a named (non-Core, non-QA / or QA) group folder. Resolves the folder (exact
# then case-insensitive), errors if it is MISSING or EMPTY (enforced coverage —
# catches a declared-but-misnamed/empty group), activates a sub-env if the folder
# has its own Project.toml, then runs every *.jl file in sorted order. `default_parent`
# is forwarded to `activate_group_env` for the sub-env develop step.
function _run_group_folder(test_dir::AbstractString, name::AbstractString, default_parent)
    folder = _group_folder(test_dir, name)
    folder === nothing &&
        throw(ArgumentError("run_tests (folder mode): group \"$name\" is declared in test_groups.toml but its folder is missing — expected $(joinpath(test_dir, name)) (or a case-insensitive match). Create the folder and add its test files, or remove the group from test_groups.toml."))
    files = _folder_files(folder)
    isempty(files) &&
        throw(ArgumentError("run_tests (folder mode): group \"$name\" folder $(folder) contains no *.jl files. Every declared group must have at least one test file (enforced coverage)."))
    # A group folder with its own Project.toml is a sub-env: activate + develop the
    # package under test + instantiate before running its files (reusing the existing
    # activate_group_env logic, which includes the <1.11 [sources] backport).
    if _project_file(folder) !== nothing
        kwargs = default_parent !== nothing ? (; parent = default_parent) : (;)
        activate_group_env(folder; kwargs...)
    end
    for f in files
        _run_body(f; label = string(name, "/", basename(f)))
    end
    return nothing
end

# Dispatch one group in folder-discovery mode. `group_table` is the parsed
# test_groups.toml (name => options). Resolves the reserved "Core"/"All"/
# "Everything"/"QA" and any declared named group to its folder(s).
function _run_folder_group(
        group::AbstractString,
        test_dir::AbstractString,
        group_table::AbstractDict,
        default_parent,
    )
    if group == "All"
        _run_core_folder(test_dir)
        # Every declared group that opts into All (QA excluded, in_all=false excluded),
        # in sorted order for determinism. "Core" as a declared key is folded into the
        # top-level Core run above and not re-run as a folder.
        for name in sort!(collect(keys(group_table)))
            name in ("Core", "QA") && continue
            _group_alias_target(name, group_table[name]) === nothing || continue
            _group_in_all(name, group_table[name]) || continue
            _run_group_folder(test_dir, name, default_parent)
        end
        return nothing
    elseif group == "Everything"
        # Uncurated full suite: Core + every declared group, including QA and any
        # group with in_all = false. Sorted for determinism. "Core" as a declared key
        # is folded into the top-level Core run and not re-run as a folder.
        _run_core_folder(test_dir)
        for name in sort!(collect(keys(group_table)))
            name == "Core" && continue
            _group_alias_target(name, group_table[name]) === nothing || continue
            _run_group_folder(test_dir, name, default_parent)
        end
        return nothing
    elseif group == "Core"
        _run_core_folder(test_dir)
        return nothing
    elseif group == "QA"
        # QA need not appear in test_groups.toml to be selectable, but if declared its
        # options are still honored for All-exclusion. Folder is test/qa or test/QA.
        _run_group_folder(test_dir, "QA", default_parent)
        return nothing
    elseif haskey(group_table, group)
        # A matrix-only alias section selected by its own name runs the target
        # group's body rather than demanding a `test/<section>/` folder.
        target = _group_alias_target(group, group_table[group])
        if target !== nothing
            _run_folder_group(target, test_dir, group_table, default_parent)
        else
            _run_group_folder(test_dir, group, default_parent)
        end
        return nothing
    else
        # An unknown group in folder mode is an error rather than a silent Core
        # fallthrough: in this mode the group set is fully declared in
        # test_groups.toml, so an unrecognized GROUP is almost certainly a typo.
        known = sort!(collect(keys(group_table)))
        throw(ArgumentError("run_tests (folder mode): GROUP=\"$group\" is not \"All\"/\"Everything\"/\"Core\"/\"QA\" and is not a group declared in test_groups.toml (declared: $(known)). Add it to test_groups.toml or fix the GROUP value."))
    end
end

"""
    run_tests(;
        core, groups = Dict(), qa = nothing,
        env = "GROUP", default = "All", sublib_env = env,
        all = nothing, umbrellas = Dict(),
        lib_dir = nothing, parent = nothing, pkg = nothing
    )

Declarative top-level dispatcher for a SciML `test/runtests.jl`. It owns the whole
group-routing control flow, so a repo replaces its hand-written `if GROUP == "All"
... elseif GROUP == "QA" ...` ladder with a single call.

`run_tests` has two modes:

# Folder-discovery mode (default — call `run_tests()` with no `core`/`groups`/`qa`)

When none of `core`, `groups`, or `qa` is supplied, `run_tests` discovers test files
from folders, so a repo's whole `test/runtests.jl` becomes:

```julia
using SciMLTesting
run_tests()
```

The model:

  * The calling file is `test/runtests.jl`, so the **test directory** is the caller's
    directory (override with the `test_dir` keyword). `test_dir/test_groups.toml` is
    the single source of truth: it lists the **groups** (the CI matrix) and holds
    per-group config (see [`read_test_groups`](@ref)).
  * `group = current_group(; env, default)` selects which group runs.
  * **Folder mapping** (files run via the same isolated `@safetestset` include path as
    explicit mode, in sorted order, labelled `"<group>/<basename>"`):
      - `"Core"` → all top-level `test_dir/*.jl` **except** `runtests.jl`, not
        recursing into subdirectories. (Core = the main test folder, the normal SciML
        layout.) Core uses the main test env (no activation).
      - a named group `"X"` (a `test_groups.toml` key other than `Core`/`QA`) → all
        `*.jl` in `test_dir/X/`, matching the folder to the group name by exact then
        case-insensitive match (group `"Interface"` ⇒ `test/Interface/` or
        `test/interface/`).
      - `"QA"` → all `*.jl` in `test_dir/qa/` (or `test_dir/QA/`).
      - `"All"` → Core (top-level files) **plus** every group folder listed in
        `test_groups.toml` **except** `"QA"` and except any group with `in_all = false`
        (curated All — what a bare `Pkg.test` / unset `GROUP` runs).
      - `"Everything"` → Core **plus every** group folder listed in `test_groups.toml`,
        **including** `"QA"` and groups with `in_all = false`. Use this when you want
        the uncurated full suite (agents / long local runs); see [`run_everything`](@ref).
  * **Sub-env per group.** If a resolved group folder contains a `Project.toml`, it is
    activated ([`activate_group_env`](@ref): `Pkg.activate` + develop the package by
    path + instantiate, with the `<1.11` [`develop_sources!`](@ref) backport) before
    running that folder's files. Core uses the main test env (no activation). The
    develop-parent defaults to the repo root (`dirname(test_dir)`); override with
    `parent`.
  * **Enforced coverage.** *Every* `*.jl` file in the selected group's folder runs —
    you cannot forget to register a test file. A declared group whose folder is
    **missing or empty** is an **error** (catches a misnamed or empty group), as is an
    empty `"Core"`. An unknown `GROUP` (not `All`/`Core`/`QA` and not declared) is also
    an error rather than a silent fall-through.
  * **Helpers / fixtures.** Only the *selected group's* folder is globbed, so any
    subfolder that is **not** a declared group (e.g. `test/shared/`) is never
    auto-discovered — that is where shared `include` fixtures and helper files live.

# Explicit-args mode (v1.1.x — backward-compatible)

Supplying any of `core`, `groups`, or `qa` selects the explicit-args mode below, whose
behavior is unchanged from v1.1.x.

# Arguments

  * `core` — the Core / default test body: a file path to `include` (e.g.
    `joinpath(@__DIR__, "core_tests.jl")`) or a 0-argument thunk. Run for the
    `"All"` and `"Core"` groups.
  * `groups` — a `Dict`/`NamedTuple` mapping a `GROUP` name to that functional
    group's body. Each value is a file path, a 0-arg thunk, or a `NamedTuple`/`Dict`
    of the form `(; body = ..., env = "subdir", parent = ...)` to activate a
    per-group sub-env (via [`activate_group_env`](@ref), which includes the
    [`develop_sources!`](@ref) `[sources]` backport) before running `body`. Groups
    that declare no `env` are treated as in-process and are (by default) *also* run
    as part of `"All"`; see `all` to curate this.
  * `qa` — the QA group body, run for the `"QA"` group (and, by default, as part of
    `"All"`). Accepts the same shapes as a `groups` value. A convenient form is a
    thunk that calls [`run_qa`](@ref): Aqua and ExplicitImports come from
    `SciMLTesting`'s own deps, so `qa = () -> run_qa(MyPkg; explicit_imports = true)`
    (add `using JET` in the body, or a `qa` sub-`env` that provides JET, to also run
    the JET check).
  * `env`, `default` — forwarded to [`current_group`](@ref) to read and normalize
    the selected group (empty string and unset both normalize to `default`). `env`
    is the variable the *root* dispatcher reads to learn which group was requested.
  * `sublib_env` — the environment variable name to hand the sub-group off to when
    routing to a sublibrary, defaulting to `env`. A monorepo whose root reads one
    variable (e.g. `GROUP`) but whose sublibraries read a *different* variable (e.g.
    `ODEDIFFEQ_TEST_GROUP`) sets `sublib_env` to the latter: the root still reads
    `env` to pick the sublibrary, but the `Pkg.test` of that sublibrary runs with
    `ENV[sublib_env]` (not `ENV[env]`) set to the sub-group. When the root and
    sublibraries share a variable (the common case) leave `sublib_env` unset.
  * `all` — curate exactly which groups `"All"` runs, instead of the default
    "`core` + every in-process (no-`env`) group + `qa`". Pass a list of group keys
    (e.g. `["Core", "InterfaceI", "InterfaceII", "Regression_II"]`); `"All"` then
    runs exactly those keys, in the order given, resolved against
    `groups`/`"Core"`/`"QA"`. The root `core` body runs under `"All"` **only if**
    `"Core"` appears in the list, and `qa` runs **only if** `"QA"` appears — so a
    repo can exclude `qa` (and any heavy/environment-specific group) from `"All"`
    simply by leaving it out of the list, while those groups remain selectable by
    name. A listed key runs even if it declares a sub-`env`. When `all === nothing`
    (the default), the legacy behavior is kept (`core` + every in-process group +
    `qa`).
  * `umbrellas` — a `Dict`/`NamedTuple` mapping an umbrella group key to a list of
    member group keys (e.g. `Dict("Interface" => ["InterfaceI", "InterfaceII"])`).
    When `GROUP` equals an umbrella key, every member group is run (in the listed
    order), as though each had been requested in turn. Members may name `groups`
    entries or the reserved `"Core"`/`"QA"` bodies. An umbrella key takes precedence
    over an identically named `groups` entry.
  * `lib_dir` — for a monorepo, the directory holding `lib/<Sublibrary>`
    sub-packages. When given, a `GROUP` naming a sublibrary activates that
    sublibrary and `Pkg.test`s it (see Routing).
  * `parent` — default `parent` forwarded to [`activate_group_env`](@ref) for any
    group that declares an `env` but no `parent` of its own.
  * `pkg` — optional package name/`PackageSpec` to `Pkg.test` for a matched
    sublibrary; defaults to the sublibrary name.
  * `test_dir` — (folder-discovery mode) the test directory holding `test_groups.toml`
    and the group folders. Defaults to the directory of the file that called
    `run_tests` (the repo's `test/runtests.jl`); pass `test_dir = @__DIR__` if it
    cannot be inferred from the call site.

# Routing (explicit-args mode)

Let `group = current_group(; env, default)`:

  * `"All"` — when `all === nothing`, run `core`, then every `groups` entry that
    declares no sub-`env` (in-process groups). When `all` is a list, run exactly the
    listed keys (resolved against `groups`/`"Core"`/`"QA"`), in order — so `core`
    runs only if `"Core"` is listed. `"QA"` is **never** part of `"All"` (even if
    listed in `all`); it is its own CI lane. This is the curated subset a bare
    `Pkg.test` / unset `GROUP` runs.
  * `"Everything"` — the uncurated full suite: run `core`, then **every** `groups`
    entry (including those with a sub-`env`, sorted by name for determinism), then
    `qa` if provided. Ignores the curated `all` list and the in-process-only filter.
    Intended for agents and long local runs that need to wait out the whole suite
    rather than the `"All"` subset; see [`run_everything`](@ref). Does **not** expand
    monorepo `lib/` sublibraries (name those as their own `GROUP`).
  * an umbrella key (a key of `umbrellas`) — run each member group in turn.
  * `"Core"` — run `core`.
  * `"QA"` — run `qa` (errors if `qa === nothing`).
  * a key of `groups` — run that group (activating its sub-`env` first if declared).
  * otherwise, if `lib_dir` is given and `group` resolves to a sublibrary via
    [`detect_sublibrary_group`](@ref) — `Pkg.activate` `lib/<sublib>` and
    `Pkg.test` it with the sub-group exported as `ENV[sublib_env]`. The empty group
    and the reserved names `"All"`/`"Everything"`/`"Core"`/`"QA"` are **never**
    treated as sublibraries even though `isdir(joinpath(lib_dir, ""))` is `true`;
    they fall through to `core`/`qa` above.
  * otherwise — fall through to `core` (an unknown group runs the default body).

# File-path bodies run in an isolated `@safetestset` (preferred form)

A file-path body is run inside its own `@safetestset` — a fresh isolated module —
mirroring OrdinaryDiffEq.jl's canonical `@safetestset "X" begin include("x.jl") end`
structure. This is the **recommended form for `core`/groups** because it is both
world-age-safe and isolated:

  * *World-age-safe.* A module body advances world age per top-level statement, so a
    file that defines a method via a nested `include(mapexpr, file)` (or plain
    `include`) and then *calls* that method in the same `@testset`/expression works.
    (Under the old fresh `Module(gensym())` `Base.include` this raised a world-age
    `MethodError`: "method too new to be called from this world context".)
  * *Isolated.* Each file body runs in its own module, so a global/const/method one
    group defines is invisible to the next group — groups cannot leak symbols into
    one another.
  * *`Test` is in scope automatically.* `@safetestset` brings the full Test API into
    the generated module, so an included file needs no `using Test` of its own. (A
    missing `using Test` in an included file was a recurring source of breakage.)

A thunk body (`() -> ...`) is invoked as-is via `invokelatest` in the caller's
scope. It is **not** isolated and **not** world-age-safe: a runtime closure cannot
be cleanly `@safetestset`-wrapped with a literal `include`, and its world age does
not advance mid-body, so a thunk **cannot** host a
define-via-nested-`include`-then-call pattern. Use a thunk only for a simple inline
testset that is already self-contained; use a file path for anything that
defines-then-calls across a nested `include` or that should be isolated from other
groups.

For a QA group that declares an `env`, the env is activated (`Pkg.activate`) **before**
the QA body runs; activation is process-global and persists into the `@safetestset`
module the body is evaluated in.

# No `Pkg` needed in the repo's `[extras]`

Because `SciMLTesting` bundles `Pkg` and does every `Pkg.activate`/`develop`/
`instantiate`/`test` internally, a repo converted to `run_tests` no longer needs
`Pkg` in its own `[extras]`/`test` target — only `SciMLTesting` (and whatever the
test bodies themselves load, e.g. `Aqua`/`JET` in the QA sub-env). This removes the
`Pkg`-in-`[extras]` dependency-compat nit.

# Examples

```julia
# single package: test/runtests.jl
using SciMLTesting
run_tests(;
    core = joinpath(@__DIR__, "core_tests.jl"),
    qa = (;
        env = "qa", body = () -> begin
            using Aqua, MyPackage
            run_qa(MyPackage)
        end,
    ),
)

# monorepo root: test/runtests.jl
using SciMLTesting
run_tests(;
    core = joinpath(@__DIR__, "core_tests.jl"),
    lib_dir = joinpath(@__DIR__, "..", "lib"),
)

# monorepo root whose sublibraries read a different env var, with a curated "All"
# (excluding the AlgConvergence_* groups and QA) and umbrella groups:
run_tests(;
    core = joinpath(@__DIR__, "core_tests.jl"),
    groups = Dict(
        "InterfaceI" => joinpath(@__DIR__, "interface_i.jl"),
        "InterfaceII" => joinpath(@__DIR__, "interface_ii.jl"),
        "Regression_I" => joinpath(@__DIR__, "regression_i.jl"),
        "Regression_II" => joinpath(@__DIR__, "regression_ii.jl"),
        "AlgConvergence_I" => joinpath(@__DIR__, "alg_i.jl"),
    ),
    qa = (; env = "qa", body = joinpath(@__DIR__, "qa", "qa.jl")),
    all = ["InterfaceI", "InterfaceII", "Regression_I", "Regression_II"],
    umbrellas = Dict(
        "Interface" => ["InterfaceI", "InterfaceII"],
        "Regression" => ["Regression_I", "Regression_II"],
    ),
    sublib_env = "ODEDIFFEQ_TEST_GROUP",
    lib_dir = joinpath(@__DIR__, "..", "lib"),
)
```
"""
function run_tests(;
        core = _UNSET,
        groups = _UNSET,
        qa = _UNSET,
        env::AbstractString = "GROUP",
        default::AbstractString = "All",
        sublib_env::AbstractString = env,
        all = nothing,
        umbrellas = Dict{String, Any}(),
        lib_dir = nothing,
        parent = nothing,
        pkg = nothing,
        test_dir = nothing,
    )
    group = current_group(; env = env, default = default)

    # Folder-discovery mode: no explicit core/groups/qa. The test_groups.toml in the
    # test directory is the group list + per-group config; groups map to folders of
    # *.jl files that are discovered and run (enforced). See `_run_folder_group`.
    if core === _UNSET && groups === _UNSET && qa === _UNSET
        dir = test_dir === nothing ? _caller_test_dir() : abspath(String(test_dir))
        group_table = read_test_groups(dir)
        # Default the develop-parent for any sub-env (e.g. test/qa/Project.toml) to the
        # repo root inferred as dirname(test_dir), unless the caller overrode `parent`.
        default_parent = parent === nothing ? dirname(dir) : parent
        _run_folder_group(group, dir, group_table, default_parent)
        return nothing
    end

    # Explicit-args mode (v1.1.x backward-compat): fill in the legacy defaults for any
    # unset argument so the existing control flow below is unchanged.
    core === _UNSET && (core = nothing)
    groups = groups === _UNSET ? Dict{String, Any}() : groups
    qa === _UNSET && (qa = nothing)

    group_table = _as_string_dict(groups)
    umbrella_table = _as_string_dict(umbrellas)

    if group == "All"
        if all === nothing
            # Legacy default: core, then every in-process functional group. QA is
            # NEVER part of "All" (it runs only as its own GROUP=QA lane), matching
            # folder-discovery mode and the documented invariant. This keeps a
            # downstream harness -- which `Pkg.develop`s the upstream package into the
            # downstream package's own Project.toml and then runs GROUP=All -- from
            # tripping that package's Aqua stale_deps/deps_compat on the injected dep.
            # QA belongs to the package's own CI, not to downstream "All" runs.
            _run_group_spec(_group_spec(core), parent; label = "Core")
            for name in sort!(collect(keys(group_table)))
                spec = _group_spec(group_table[name])
                spec.env === nothing && _run_body(spec.body; label = name)
            end
        else
            # Curated "All": run exactly the listed keys, in order. `core` runs only
            # if "Core" is listed. "QA" is always excluded from "All" (see above), so
            # it is skipped even when a caller lists it in `all`.
            for name in all
                string(name) == "QA" && continue
                _run_named_group(string(name), core, group_table, qa, parent)
            end
        end
        return nothing
    elseif group == "Everything"
        # Uncurated full suite: core + every groups entry (env or not) + qa.
        # Ignores the curated `all` list. Sorted group names for determinism; QA last
        # so functional failures surface before the QA lane.
        core !== nothing && _run_group_spec(_group_spec(core), parent; label = "Core")
        for name in sort!(collect(keys(group_table)))
            _run_group_spec(_group_spec(group_table[name]), parent; label = name)
        end
        qa !== nothing && _run_group_spec(_group_spec(qa), parent; label = "QA")
        return nothing
    elseif haskey(umbrella_table, group)
        # An umbrella key expands to its member groups, each run in turn.
        for member in _as_string_list(umbrella_table[group])
            _run_named_group(member, core, group_table, qa, parent)
        end
        return nothing
    elseif group == "Core"
        _run_group_spec(_group_spec(core), parent; label = "Core")
        return nothing
    elseif group == "QA"
        qa === nothing &&
            throw(ArgumentError("run_tests: GROUP=\"QA\" was requested but no `qa` body was provided"))
        _run_group_spec(_group_spec(qa), parent; label = "QA")
        return nothing
    elseif haskey(group_table, group)
        _run_group_spec(_group_spec(group_table[group]), parent; label = group)
        return nothing
    end

    # Sublibrary routing (monorepo). Guard against the empty group and the reserved
    # names being misdetected as a sublibrary: `isdir(joinpath(lib_dir, ""))` is
    # true, which previously routed an unselected/"All" group to a bogus sublibrary.
    if lib_dir !== nothing && !isempty(group) && !(group in RESERVED_GROUPS)
        sublib, subgroup = detect_sublibrary_group(group, lib_dir)
        if !isempty(sublib) && isdir(joinpath(lib_dir, sublib))
            Pkg.activate(joinpath(lib_dir, sublib))
            test_target = pkg === nothing ? sublib : pkg
            withenv(sublib_env => subgroup) do
                Pkg.test(test_target; allow_reresolve = true)
            end
            return nothing
        end
    end

    # Unknown group: fall through to the default (core) body.
    _run_group_spec(_group_spec(core), parent; label = "Core")
    return nothing
end

"""
    run_everything(; env = "GROUP", kwargs...)

Run the **uncurated full test suite**: every declared group, including those
curated out of `"All"` (QA, `in_all = false`, heavy Downstream/GPU/AlgConvergence
groups, sub-env groups, etc.).

This is a thin convenience for agents and long local runs that need full
confidence rather than the curated `"All"` subset a bare `Pkg.test` runs.
It is exactly:

```julia
withenv(env => "Everything") do
    run_tests(; env = env, kwargs...)
end
```

so every keyword of [`run_tests`](@ref) is accepted and forwarded. The package under
test does **not** need any change: if its `test/runtests.jl` already calls
`run_tests` (OrdinaryDiffEq.jl, NonlinearSolve.jl, folder-discovery packages, …),
setting `GROUP=Everything` (or calling this helper) is enough.

# How to use it (agents)

Prefer the environment variable form — it works with `Pkg.test`, CI-style matrix
entries, and hand-invoked `test/runtests.jl` alike:

```bash
# Full suite. May take many hours on large monorepos (OrdinaryDiffEq is the
# canonical "wait overnight" case). Do not use a short timeout.
GROUP=Everything julia --project -e 'using Pkg; Pkg.test(coverage=false)'

# Packages that read a non-default group env var (e.g. NonlinearSolve):
NONLINEARSOLVE_TEST_GROUP=Everything julia --project -e 'using Pkg; Pkg.test()'

# Direct runtests.jl (when the test env is already active):
GROUP=Everything julia --project=test test/runtests.jl
```

Programmatic form (folder-discovery packages that call bare `run_tests()`):

```julia
using SciMLTesting
run_everything()                                 # ENV["GROUP"] = "Everything"
run_everything(; env = "NONLINEARSOLVE_TEST_GROUP")
run_everything(; test_dir = @__DIR__)            # when call-site inference fails
```

# What runs vs `"All"`

| | `"All"` (default / `Pkg.test`) | `"Everything"` |
| --- | --- | --- |
| Core | yes (unless curated `all` omits it) | yes (if a `core` body is supplied) |
| Groups with `in_all = false` | no | **yes** |
| Groups with a sub-`env` (Downstream, GPU, …) | no (explicit mode default) | **yes** |
| Curated-out of the `all = [...]` list | no | **yes** (list ignored) |
| QA | **never** | **yes** (if a `qa` body / QA folder exists) |
| Monorepo `lib/<Sublib>` packages | no | no — name those as their own `GROUP` |

# Caveats for agents

  * **Runtime.** On large monorepos this can take on the order of **hours** (≈11h is
    realistic for OrdinaryDiffEq). Budget a long wall-clock limit; do not treat a
    multi-hour run as hung.
  * **Hardware / env groups.** GPU, CUDA, and other environment-specific groups
    **are** included. On a machine without that hardware they will fail — that is
    intentional for a full-suite run. Skip them only by selecting groups by name,
    not by using `"Everything"`.
  * **Special-cased groups outside `run_tests`.** A few monorepos still branch on a
    group before calling `run_tests` (e.g. NonlinearSolve's `Trim`). Those branches
    are **not** covered by `"Everything"` unless the repo also handles
    `GROUP == "Everything"` (or folds the group into `run_tests`). Prefer routing
    special groups through `run_tests` so `"Everything"` covers them automatically.
  * **Sublibraries.** `"Everything"` does not `Pkg.test` every `lib/<Sub>`. To cover
    a sublibrary, set `GROUP=<Sublib>` or `GROUP=<Sublib>_<group>` (or use the
    monorepo's sublibrary CI).

See also [`run_tests`](@ref), [`current_group`](@ref), [`read_test_groups`](@ref).
"""
function run_everything(; env::AbstractString = "GROUP", kwargs...)
    return withenv(env => "Everything") do
        return run_tests(; env = env, kwargs...)
    end
end

# Run a named group key against the `groups` table, resolving the reserved
# "Core"/"QA" keys to the `core`/`qa` bodies. Used by curated-"All" and umbrella
# expansion so a listed key behaves exactly as if it had been requested via GROUP.
function _run_named_group(key::AbstractString, core, group_table, qa, parent)
    if key == "Core"
        _run_group_spec(_group_spec(core), parent; label = "Core")
    elseif key == "QA"
        qa === nothing &&
            throw(ArgumentError("run_tests: \"QA\" was listed in `all`/`umbrellas` but no `qa` body was provided"))
        _run_group_spec(_group_spec(qa), parent; label = "QA")
    elseif haskey(group_table, key)
        _run_group_spec(_group_spec(group_table[key]), parent; label = key)
    else
        throw(ArgumentError("run_tests: \"$key\" was listed in `all`/`umbrellas` but is not a key of `groups` (nor the reserved \"Core\"/\"QA\")"))
    end
    return nothing
end

_as_string_list(x::AbstractString) = [x]
_as_string_list(xs) = [string(x) for x in xs]

# Activate a group spec's sub-env (if it declares one) and run its body. For the QA
# body the env is activated (`Pkg.activate`) BEFORE the body runs; activation is
# process-global, so it persists into the `@safetestset` module that `_run_body`
# evaluates the file in. `label` names the resulting `@safetestset` (the group/core
# name); it defaults to "Group" when the caller has no name to hand down.
function _run_group_spec(spec::GroupSpec, default_parent; label::AbstractString = "Group")
    if spec.env !== nothing
        kwargs = spec.parent !== nothing ? (; parent = spec.parent) :
            (default_parent !== nothing ? (; parent = default_parent) : (;))
        activate_group_env(spec.env; kwargs...)
    end
    _run_body(spec.body; label = label)
    return nothing
end

@setup_workload begin
    @compile_workload begin
        current_group(default = "Core")
        public_api_names(SciMLTesting)
        public_reexports(SciMLTesting)
    end
end

_as_string_dict(d::AbstractDict) = Dict{String, Any}(string(k) => v for (k, v) in d)
_as_string_dict(nt::NamedTuple) = Dict{String, Any}(string(k) => v for (k, v) in pairs(nt))

end # module SciMLTesting
