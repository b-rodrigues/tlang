module tlang

using JSON
using Serialization

export read_node, read_node_tree, inspect_pipeline, pipeline_overview, inspect_node, lineage, show_code, error_msg, error_code, error_context, warning_msg, list_logs, build_log_to_frame, collect_exceptions, pipeline_nodes, diff_artifacts, diff_nodes, diff_objects, pipeline_edges, pipeline_roots, pipeline_leaves, pipeline_node_depths, pipeline_depth, pipeline_cycles, pipeline_validate, pipeline_to_dot, pipeline_to_mermaid, pipeline_to_frame, pipeline_config_to_frame, verify_object, write_evidence, read_evidence

const FIXTURE_LOGS = ["build_log_ocaml_mock.json", "build_log_legacy_version.json"]

"""
    _list_build_logs(pipeline_dir::String)

List build log JSON files in the pipeline directory, sorted reverse-alphabetically.

Filters out internal fixture logs when running within the repository checkout.

# Arguments
- `pipeline_dir::String`: The path to the pipeline directory containing the build logs.

# Returns
- `Vector{String}`: A sorted list of build log filenames.
"""
function _list_build_logs(pipeline_dir::String)
    logs = filter(f -> startswith(f, "build_log_") && endswith(f, ".json"), readdir(pipeline_dir))
    sort!(logs, rev=true)
    
    # Mirror T's fixture-log filtering only when reading from a repository
    # checkout, where these internal fixture logs can live beside real build logs.
    builder_logs_ml_path = joinpath(dirname(pipeline_dir), "src", "pipeline", "builder_logs.ml")
    if isfile(builder_logs_ml_path) && length(logs) > 1 && any(l -> !(l in FIXTURE_LOGS), logs)
        logs = filter(l -> !(l in FIXTURE_LOGS), logs)
    end
    
    return logs
end

"""
    _select_build_log(logs::Vector{String}, which_log::Union{String, Nothing}, pipeline_dir::String)

Select a build log file from the list based on the provided regex pattern or defaults to the latest.

# Arguments
- `logs::Vector{String}`: A list of available build log filenames.
- `which_log::Union{String, Nothing}`: An optional regex pattern string to select a log.
  If `nothing`, the latest (first in the sorted list) log file is selected.
- `pipeline_dir::String`: The path to the pipeline directory (used in error reporting).

# Returns
- `String`: The selected build log filename.

# Throws
- `ErrorException`: If no build logs are found, or if `which_log` regex is invalid, or if no logs match the pattern.
"""
function _select_build_log(logs::Vector{String}, which_log::Union{String, Nothing}, pipeline_dir::String)
    if isnothing(which_log)
        if isempty(logs)
            error("No build logs found in `$pipeline_dir`. Build the pipeline first.")
        end
        return logs[1]
    end
    
    pattern =
        try
            Regex(which_log)
        catch e
            error("Invalid `which_log` regex pattern \"$which_log\": $e")
        end
    matches = filter(l -> occursin(pattern, l), logs)
    
    if isempty(matches)
        error("No build logs found in `$pipeline_dir` matching \"$which_log\".")
    end
    
    return matches[1]
end

"""
    _find_node_entry(nodes::Vector{Any}, name::String, log_file::String)

Locate the build log entry for a specific node name.

# Arguments
- `nodes::Vector{Any}`: The `nodes` array/list parsed from the build log JSON.
- `name::String`: The name of the node to find.
- `log_file::String`: The name of the build log file (used in error reporting).

# Returns
- `AbstractDict`: The dictionary containing the node configuration and metadata.

# Throws
- `ErrorException`: If the node name cannot be found in the nodes list.
"""
function _find_node_entry(nodes::Vector{Any}, name::String, log_file::String)
    for entry in nodes
        if entry isa AbstractDict && get(entry, "node", nothing) == name
            return entry
        end
    end
    error("Node `$name` not found in build log `$log_file`.")
end

"""
    _validate_node_entry(entry::Any, index::Int, dag_path::String)

Validate a single entry from the DAG configuration.

# Arguments
- `entry::Any`: The raw entry object, expected to be a dictionary.
- `index::Int`: The 1-based index of the entry in the DAG file (used in error reporting).
- `dag_path::String`: The path to the DAG file (used in error reporting).

# Returns
- `Tuple{String, Vector{String}}`: A tuple containing the node name and its sorted, unique dependencies.

# Throws
- `ErrorException`: If the entry is not a dictionary, if `node_name` is invalid, or if `depends` is invalid.
"""
function _validate_node_entry(entry::Any, index::Int, dag_path::String)
    if !(entry isa AbstractDict)
        error("Entry $index in `$dag_path` must be an object.")
    end

    node_name = get(entry, "node_name", nothing)
    depends = get(entry, "depends", String[])
    if isnothing(depends)
        depends = String[]
    end

    if !(node_name isa String) || isempty(strip(node_name))
        error("Entry $index in `$dag_path` has an invalid `node_name`.")
    end

    if !(depends isa Vector)
        error("Node `$node_name` in `$dag_path` has an invalid `depends` list.")
    end

    dep_names = String[]
    for dep in depends
        if !(dep isa String) || isempty(strip(dep))
            error("Node `$node_name` in `$dag_path` has an invalid `depends` list.")
        end
        push!(dep_names, dep)
    end

    return node_name, unique(sort(dep_names))
end

"""
    pipeline_nodes(; pipeline_dir::String="_pipeline", dag_file::String="dag.json")

Get pipeline nodes and their dependencies from the DAG configuration.

Reads and validates the DAG definition from a JSON file (typically `_pipeline/dag.json`)
and returns a dictionary mapping node names to their lists of dependencies.

# Keywords
- `pipeline_dir::String`: The path to the pipeline directory where the DAG file is located.
  Defaults to `"_pipeline"`.
- `dag_file::String`: The filename of the DAG configuration. Defaults to `"dag.json"`.

# Returns
- `Dict{String, Vector{String}}`: A dictionary mapping node names to their sorted, unique dependencies.

# Throws
- `ErrorException`: If the pipeline directory or DAG file does not exist, if the JSON structure is malformed,
  contains duplicate node names, or references unknown dependencies.
"""
function pipeline_nodes(; pipeline_dir::String="_pipeline", dag_file::String="dag.json")
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end

    dag_path = joinpath(pipeline_dir, dag_file)
    if !isfile(dag_path)
        error("DAG file `$dag_path` does not exist.")
    end

    dag = try
        JSON.parsefile(dag_path)
    catch e
        error("Failed to read DAG file `$dag_path`: $e")
    end

    if !(dag isa Vector)
        error("DAG file `$dag_path` must decode to an array.")
    end

    normalized = [_validate_node_entry(entry, idx, dag_path) for (idx, entry) in enumerate(dag)]
    node_names = [name for (name, _) in normalized]

    duplicate_names = unique([name for name in node_names if count(==(name), node_names) > 1])
    if !isempty(duplicate_names)
        error("DAG file `$dag_path` has duplicate node_name values: $(join(sort(duplicate_names), ", "))")
    end

    unknown_deps = String[]
    for (_, deps) in normalized
        for dep in deps
            if !(dep in node_names) && !(dep in unknown_deps)
                push!(unknown_deps, dep)
            end
        end
    end
    if !isempty(unknown_deps)
        error("DAG file `$dag_path` references unknown dependencies: $(join(sort(unknown_deps), ", "))")
    end

    return Dict(normalized)
end

"""
    _resolve_artifact_path(path_val::String, pipeline_dir::String)

Resolve an artifact path from a build log to an absolute file system path.

# Arguments
- `path_val::String`: The relative or absolute path value to resolve.
- `pipeline_dir::String`: The path to the pipeline directory.

# Returns
- `String`: The resolved absolute path to the artifact.
"""
function _resolve_artifact_path(path_val::String, pipeline_dir::String)
    if isabspath(path_val)
        return path_val
    end
    # The artifact path in the log is relative to the project root (parent of _pipeline)
    return abspath(joinpath(dirname(abspath(pipeline_dir)), path_val))
end

"""
    _normalize_serializer(serializer::String)

Strip a leading `^`, trim whitespace, and lowercase so `"^JSON"` maps to
`"json"`. Empty values map to `"default"`.
"""
function _normalize_serializer(serializer::String)
    s = lowercase(strip(serializer))
    while startswith(s, "^")
        s = s[2:end]
    end
    return isempty(strip(s)) ? "default" : s
end

"""
    _auto_deserializer(serializer::String, artifact_path::String)

Pick a deserializer based on the serializer name recorded in the build log.

Supported mappings (each names its Julia package when missing):
- `default`/`tlang`/`tobj`/`serialize` → `Serialization.deserialize`
- `json` → `JSON.parsefile` (`JSON` ships with the package)
- `csv` → `CSV.read(path, DataFrame)` (requires `using CSV, DataFrames`)
- `ipc`/`arrow` → `Arrow.Table(path) |> DataFrame` (requires `using Arrow, DataFrames`)
- `parquet` → `DataFrame(Parquet2.readfile(path))` (requires `using Parquet2, DataFrames`)
- `text`/`txt` → `read(path, String)` (stdlib, verbatim bytes as text)
- `pmml`/`onnx`/`bin`/unknown → explicit error suggesting `return_path=true`
  or a custom `deserializer`.

`^json` returns plain dicts and lists. `^text` returns file contents verbatim
(bytes decoded as UTF-8), matching Python and R.
"""
function _loaded_module(sym::Symbol)
    if isdefined(Main, sym)
        v = getfield(Main, sym)
        v isa Module && return v
    end
    for mod in values(Base.loaded_modules)
        if mod isa Module && nameof(mod) === sym
            return mod
        end
    end
    return nothing
end

function _auto_deserializer(serializer::String, artifact_path::String, runtime::String = "")
    s = _normalize_serializer(serializer)
    if s in ("default", "tlang", "tobj", "serialize")
        try
            return Serialization.deserialize(artifact_path)
        catch e
            e isa InterruptException && rethrow()
            hint = if !isempty(strip(runtime)) && strip(runtime) != "Julia"
                " Node was built by runtime `$(strip(runtime))`; pass a custom `deserializer` or use `return_path=true`."
            else
                ""
            end
            error("Deserializer for serializer `^$s` failed: $(sprint(showerror, e))$hint")
        end
    elseif s == "json"
        return JSON.parsefile(artifact_path)
    elseif s == "csv"
        # Try CSV.jl + DataFrames.jl; give a clear message if they are not loaded.
        csv_mod = _loaded_module(:CSV)
        df_mod = _loaded_module(:DataFrames)
        if isnothing(csv_mod) || isnothing(df_mod)
            error(
                "Node artifact uses serializer `^csv` but `CSV` and `DataFrames` are not loaded. " *
                "Run `using CSV, DataFrames` first (declare `CSV`, `DataFrames` in `tproject.toml`, run `t update`, re-enter `nix develop`), then call read_node() again. " *
                "Or pass `deserializer = p -> CSV.read(p, DataFrame)`."
            )
        end
        return Base.invokelatest(getfield(csv_mod, :read), artifact_path, getfield(df_mod, :DataFrame))
    elseif s in ("ipc", "arrow")
        arrow_mod = _loaded_module(:Arrow)
        df_mod = _loaded_module(:DataFrames)
        if isnothing(arrow_mod) || isnothing(df_mod)
            error(
                "Node artifact uses serializer `^ipc` but `Arrow` and `DataFrames` are not loaded. " *
                "Run `using Arrow, DataFrames` first (declare `Arrow`, `DataFrames` in `tproject.toml`, run `t update`, re-enter `nix develop`), then call read_node() again."
            )
        end
        tbl = Base.invokelatest(getfield(arrow_mod, :Table), artifact_path)
        return Base.invokelatest(getfield(df_mod, :DataFrame), tbl)
    elseif s == "parquet"
        pq_mod = _loaded_module(:Parquet2)
        df_mod = _loaded_module(:DataFrames)
        if isnothing(pq_mod) || isnothing(df_mod)
            error(
                "Node artifact uses serializer `^parquet` but `Parquet2` and `DataFrames` are not loaded. " *
                "Run `using Parquet2, DataFrames` first (declare `Parquet2`, `DataFrames` in `tproject.toml`, run `t update`, re-enter `nix develop`), then call read_node() again."
            )
        end
        return Base.invokelatest(getfield(df_mod, :DataFrame), Base.invokelatest(getfield(pq_mod, :readfile), artifact_path))
    elseif s in ("text", "txt")
        return read(artifact_path, String)
    elseif s == "pmml"
        error(
            "Node artifact uses serializer `^pmml`, which has no built-in Julia reader here. " *
            "Use `return_path=true` plus a custom `deserializer` to inspect the file."
        )
    elseif s == "onnx"
        error(
            "Node artifact uses serializer `^onnx`, which has no built-in Julia reader here. " *
            "Use `return_path=true` plus a custom `deserializer` to inspect the file."
        )
    elseif s == "bin"
        error(
            "Node artifact uses serializer `^bin` (opaque bytes). Use `return_path=true` to get the artifact path or pass a custom `deserializer`."
        )
    else
        # Unknown serializer (e.g. custom formats): raise a clear error
        # consistent with how R and Python read_node behave on formats they
        # cannot deserialize. Use return_path=true or pass a custom deserializer.
        error(
            "read_node: no built-in deserializer for serializer \"$serializer\" (normalized to `$s`). " *
            "Pass a custom `deserializer` function or use `return_path=true` to get the artifact path."
        )
    end
end

"""
    _read_node_entry(node_entry, name, pipeline_dir, deserializer, return_path)

Deserialize one already-located build-log entry. Shared by `read_node()` and
`read_node_tree()` so a tree read uses the single already-selected build log
instead of re-resolving `which_log` per node.
"""
function _read_node_entry(node_entry, name::String, pipeline_dir::String, deserializer, return_path::Bool)
    artifact_path = _resolve_artifact_path(node_entry["path"], pipeline_dir)
    if return_path
        return artifact_path
    end
    actual_deserializer =
        if !isnothing(deserializer)
            (path) -> deserializer(path)
        else
            serializer_name = get(node_entry, "serializer", "default")
            runtime_name = get(node_entry, "runtime", "")
            (path) -> _auto_deserializer(
                serializer_name isa String ? serializer_name : "default", path,
                runtime_name isa String ? runtime_name : "")
        end
    try
        return actual_deserializer(artifact_path)
    catch e
        e isa InterruptException && rethrow()
        error("Failed to deserialize node `$name` from `$artifact_path`: $(sprint(showerror, e))")
    end
end

"""
    read_node(name::String; which_log::Union{String, Nothing} = nothing, pipeline_dir::String = \"_pipeline\", deserializer::Union{Function, Nothing} = nothing, return_path::Bool = false)

Read a node artifact from a built T pipeline.

Locates the requested node in the build log and deserializes its artifact.
When `which_log` is `nothing`, the helper picks the first reverse-alphabetically
sorted `build_log_*.json` file, which matches T's timestamped log naming and
therefore resolves to the most recent build.

If no `deserializer` is provided, the serializer recorded in the build log is used
to pick the right one automatically:
- `default`/`tlang` → `Serialization.deserialize(path)`
- `csv`  → `CSV.read(path, DataFrame)` (requires `using CSV, DataFrames`)
- `json` → `JSON.parsefile(path)`
- `ipc` → `Arrow.Table(path) |> DataFrame` (requires `using Arrow, DataFrames`)
- `parquet` → `DataFrame(Parquet2.readfile(path))` (requires `using Parquet2, DataFrames`)
- `text` → `read(path, String)` (exact bytes as text)
- `pmml`/`onnx`/`bin`/unknown → explicit error suggesting `return_path=true`
  or a custom `deserializer`.

# Arguments
- `name::String`: The name of the node to retrieve.

# Keywords
- `which_log::Union{String, Nothing}`: An optional regex pattern used to select a specific build log file by name.
  If `nothing`, the most recent build log is used.
- `pipeline_dir::String`: The path to the pipeline directory. Defaults to `\"_pipeline\"`.
- `deserializer::Union{Function, Nothing}`: A function to deserialize the node artifact from disk.
  When `nothing` (the default), the serializer field in the build log is used to pick automatically.
- `return_path::Bool`: If `true`, return the absolute path to the artifact file instead of deserializing it.
  Defaults to `false`.

# Returns
- `Any`: The deserialized node artifact, or a string representing the absolute path to the
  artifact file if `return_path` is `true`.

# Throws
- `ErrorException`: If the pipeline directory, build log, or matching log cannot be found, if the node
  cannot be found, or if deserialization fails.
"""
function read_node(
    name::String;
    which_log::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline",
    deserializer::Union{Function, Nothing} = nothing,
    return_path::Bool = false
)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    
    logs = _list_build_logs(pipeline_dir)
    log_file = _select_build_log(logs, which_log, pipeline_dir)
    log_path = joinpath(pipeline_dir, log_file)
    
    build_log = JSON.parsefile(log_path)
    if !haskey(build_log, "nodes") || !(build_log["nodes"] isa Vector)
        error("Build log `$log_file` does not contain a `nodes` array.")
    end
    
    node_entry = _find_node_entry(build_log["nodes"], name, log_file)
    return _read_node_entry(node_entry, name, pipeline_dir, deserializer, return_path)
end

"""
    _build_log_deps_map(nodes::Vector)

Build a node -> dependencies map from a build-log nodes array.
"""
function _build_log_deps_map(nodes::Vector)
    deps = Dict{String, Vector{String}}()
    for entry in nodes
        if !(entry isa AbstractDict)
            continue
        end
        nm = get(entry, "node", nothing)
        if !(nm isa String) || isempty(strip(nm))
            continue
        end
        raw = get(entry, "dependencies", String[])
        if isnothing(raw)
            raw = String[]
        end
        clean = String[]
        if raw isa Vector
            for d in raw
                if d isa String && !isempty(strip(d))
                    push!(clean, d)
                end
            end
        end
        deps[nm] = unique(sort(clean))
    end
    return deps
end

"""
    _closure_nodes(deps::Dict{String, Vector{String}}, name::String, include::String)

Compute the transitive closure over parents, children, or both. Returns the
root first, then the rest in visit order.
"""
function _closure_nodes(deps::Dict{String, Vector{String}}, name::String, include::String)
    if !(include in ("children", "parents", "both"))
        error("`include` must be one of \"children\", \"parents\", \"both\".")
    end
    if !haskey(deps, name)
        error("Node `$name` not found in build log.")
    end
    children_map = Dict{String, Vector{String}}()
    for (node, ds) in deps
        for dep in ds
            push!(get!(children_map, dep, String[]), node)
        end
    end
    seen = String[name]
    seen_set = Set(seen)
    queue = String[name]
    while !isempty(queue)
        current = popfirst!(queue)
        neighbors = String[]
        if include in ("children", "both")
            append!(neighbors, get(children_map, current, String[]))
        end
        if include in ("parents", "both")
            append!(neighbors, get(deps, current, String[]))
        end
        # Sort within each level so child order is deterministic instead of
        # following Dict iteration order.
        sort!(neighbors)
        for nb in neighbors
            if !(nb in seen_set)
                push!(seen_set, nb)
                push!(seen, nb)
                push!(queue, nb)
            end
        end
    end
    missing_deps = sort(collect(setdiff(Set(seen), Set(keys(deps)))))
    if !isempty(missing_deps)
        error("Build log references unknown dependencies: $(join(missing_deps, ", ")).")
    end
    return seen
end

"""
    _fallback_serializer(entry)

Return the build-log serializer for an unreadable node entry, or
`"default"` when missing.
"""
function _fallback_serializer(entry)
    raw = entry isa AbstractDict ? get(entry, "serializer", "default") : "default"
    if raw isa String && !isempty(strip(raw))
        return String(raw)
    end
    return "default"
end

"""
    read_node_tree(name::String; which_log=nothing, pipeline_dir="_pipeline", deserializer=nothing, return_path=false, include="children", on_unreadable="error")

Read a node and all of its related nodes.

Reads the requested node plus its transitive `children` (nodes that depend
on it), `parents` (nodes it depends on), or `both`. Each node uses the
serializer recorded in the build log unless `deserializer` is a function,
in which case that function reads every node. All nodes come from the single
build log selected up front.

A single unreadable node aborts the whole tree by default. Pass
`on_unreadable="path"` to fall back to a `Dict("path", "serializer")` record
for nodes that fail to deserialize (for example `^pmml` model artifacts
downstream), or `on_unreadable="skip"` to omit them. Both fallbacks warn
naming the node, the serializer, the artifact path, and the error.
`return_path=true` returns every path and never triggers the fallback.

# Arguments
- `name::String`: The root node name.

# Keywords
- `which_log::Union{String, Nothing}`: Regex to select a build log. Defaults to latest.
- `pipeline_dir::String`: Pipeline directory. Defaults to `"_pipeline"`.
- `deserializer::Union{Function, Nothing}`: Override reader for every node. Defaults to per-node auto.
- `return_path::Bool`: Return artifact paths instead of values. Defaults to `false`.
- `include::String`: One of `"children"` (default), `"parents"`, `"both"`.
- `on_unreadable::String`: One of `"error"` (default), `"path"`, `"skip"`.

# Returns
- `Dict{String, Any}`: Mapping of node name to value. With
  `on_unreadable="path"`, an unreadable node maps to
  `Dict("path", "serializer")` holding the artifact path and the build-log
  serializer, so the caller can recover manually.
"""
function read_node_tree(
    name::String;
    which_log::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline",
    deserializer::Union{Function, Nothing} = nothing,
    return_path::Bool = false,
    include::String = "children",
    on_unreadable::String = "error"
)
    if !(include in ("children", "parents", "both"))
        error("`include` must be one of \"children\", \"parents\", \"both\".")
    end
    if !(on_unreadable in ("error", "path", "skip"))
        error("`on_unreadable` must be one of \"error\", \"path\", \"skip\".")
    end
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    logs = _list_build_logs(pipeline_dir)
    log_file = _select_build_log(logs, which_log, pipeline_dir)
    log_path = joinpath(pipeline_dir, log_file)
    build_log = JSON.parsefile(log_path)
    if !haskey(build_log, "nodes") || !(build_log["nodes"] isa Vector)
        error("Build log `$log_file` does not contain a `nodes` array.")
    end
    deps = _build_log_deps_map(build_log["nodes"])
    wanted = _closure_nodes(deps, name, include)
    entries = Dict{String, Any}()
    for entry in build_log["nodes"]
        if entry isa AbstractDict && haskey(entry, "node") && entry["node"] isa String
            entries[entry["node"]] = entry
        end
    end
    result = Dict{String, Any}()
    for node_name in wanted
        if return_path
            result[node_name] = _read_node_entry(
                entries[node_name], node_name, pipeline_dir, deserializer, true
            )
            continue
        end
        try
            result[node_name] = _read_node_entry(
                entries[node_name], node_name, pipeline_dir, deserializer, false
            )
        catch e
            e isa InterruptException && rethrow()
            if on_unreadable == "error"
                rethrow(e)
            end
            msg = sprint(showerror, e)
            entry = entries[node_name]
            artifact = _resolve_artifact_path(entry["path"], pipeline_dir)
            serializer = _fallback_serializer(entry)
            if on_unreadable == "path"
                @warn "Node `$node_name` (serializer `$serializer`, artifact `$artifact`) could not be deserialized ($msg); returning a `Dict(path, serializer)` record so you can recover manually."
            else
                @warn "Node `$node_name` (serializer `$serializer`, artifact `$artifact`) could not be deserialized ($msg); skipping it."
            end
            if on_unreadable == "path"
                result[node_name] = Dict{String, Any}(
                    "path" => artifact,
                    "serializer" => serializer,
                )
            end
            # "skip": omit the node.
        end
    end
    return result
end

"""
    _inspect_text_or_nothing(value)

Return trimmed text or `nothing` for missing values.
"""
function _inspect_text_or_nothing(value)
    if value isa String && !isempty(strip(value))
        # String(), not the SubString strip returns: callers test
        # `isa String` on these values.
        return String(strip(value))
    end
    return nothing
end

"""
    inspect_pipeline(; pipeline_dir="_pipeline", which_log=nothing, dag_file="dag.json")

Inspect pipeline nodes and their latest build status.

Reads the selected build log and returns one `Dict` per node with `node`,
`runtime`, `serializer`, `dependencies`, `status`, `class`, and `path`. When
no build logs exist, falls back to the static DAG file with `status` set to
`"unbuilt"`.

# Keywords
- `pipeline_dir::String`: Pipeline directory. Defaults to `"_pipeline"`.
- `which_log::Union{String, Nothing}`: Regex to select a build log. Defaults to latest.
- `dag_file::String`: DAG filename used only when no build logs exist. Defaults to `"dag.json"`.

# Returns
- `Vector{Dict{String, Any}}`: One dict per node.
"""
function inspect_pipeline(;
    pipeline_dir::String = "_pipeline",
    which_log::Union{String, Nothing} = nothing,
    dag_file::String = "dag.json"
)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    logs = _list_build_logs(pipeline_dir)
    if isempty(logs)
        dag_path = joinpath(pipeline_dir, dag_file)
        if !isfile(dag_path)
            error("DAG file `$dag_path` does not exist.")
        end
        dag = try
            JSON.parsefile(dag_path)
        catch e
            error("Failed to read DAG file `$dag_path`: $e")
        end
        if !(dag isa Vector)
            error("DAG file `$dag_path` must decode to an array.")
        end
        rows = Dict{String, Any}[]
        for (idx, entry) in enumerate(dag)
            node_name, deps = _validate_node_entry(entry, idx, dag_path)
            push!(rows, Dict{String, Any}(
                "node" => node_name,
                "runtime" => nothing,
                "serializer" => nothing,
                "dependencies" => deps,
                "status" => "unbuilt",
                "class" => nothing,
                "path" => nothing,
            ))
        end
        return rows
    end
    log_file = _select_build_log(logs, which_log, pipeline_dir)
    log_path = joinpath(pipeline_dir, log_file)
    build_log = JSON.parsefile(log_path)
    if !haskey(build_log, "nodes") || !(build_log["nodes"] isa Vector)
        error("Build log `$log_file` does not contain a `nodes` array.")
    end
    rows = Dict{String, Any}[]
    for entry in build_log["nodes"]
        if !(entry isa AbstractDict)
            continue
        end
        nm = get(entry, "node", nothing)
        if !(nm isa String) || isempty(strip(nm))
            continue
        end
        raw = get(entry, "dependencies", String[])
        clean = String[]
        if raw isa Vector
            for d in raw
                if d isa String && !isempty(strip(d))
                    push!(clean, d)
                end
            end
        end
        artifact = try
            _resolve_artifact_path(entry["path"], pipeline_dir)
        catch
            nothing
        end
        push!(rows, Dict{String, Any}(
            "node" => nm,
            "runtime" => _inspect_text_or_nothing(get(entry, "runtime", nothing)),
            "serializer" => _inspect_text_or_nothing(get(entry, "serializer", nothing)),
            "dependencies" => unique(sort(clean)),
            "status" => _frames_status_of(entry),
            "class" => _inspect_text_or_nothing(get(entry, "class", nothing)),
            "path" => artifact,
        ))
    end
    return rows
end

"""
    _frames_clean_message(message)

Keep the last non-empty message line, truncated like T (max 100 chars).
"""
function _frames_clean_message(message)
    if !(message isa String)
        return ""
    end
    lines = filter(l -> !isempty(strip(l)), map(strip, split(message, '\n')))
    last_line = isempty(lines) ? "" : lines[end]
    return length(last_line) > 100 ? last_line[1:97] * "..." : last_line
end

"""
    _frames_status_of(entry)

Derive a display status from a build-log node entry. Prefers the `status`
string when present, else maps `success` (bool or "true"/"false" string) to
`Completed`/`SoftFailed`.
"""
function _frames_status_of(entry)
    status = get(entry, "status", nothing)
    if status isa String && !isempty(strip(status))
        # String(), not the SubString strip returns: pipeline_overview tests
        # `isa String` to decide Built versus Unbuilt.
        return String(strip(status))
    end
    success = get(entry, "success", nothing)
    if success isa Bool
        return success ? "Completed" : "SoftFailed"
    end
    if success isa String && !isempty(strip(success))
        return lowercase(strip(success)) == "true" ? "Completed" : "SoftFailed"
    end
    return nothing
end

"""
    _frames_duration_of(entry)

Parse a duration value to float, or `nothing` when absent.
"""
function _frames_duration_of(entry)
    duration = get(entry, "duration", nothing)
    if duration isa Bool || isnothing(duration)
        return nothing
    end
    if duration isa Number
        return Float64(duration)
    end
    if duration isa String && !isempty(strip(duration))
        parsed = tryparse(Float64, strip(duration))
        return isnothing(parsed) ? nothing : parsed
    end
    return nothing
end

"""
    _frames_warning_rows(name, entry, pipeline_dir)

Read warning rows from the per-artifact `warnings` sidecar (a JSON array of
strings or `{kind, message}` dicts next to the artifact). The logged path is
resolved against `pipeline_dir` first, so relative log paths still find
their sidecar.
"""
function _frames_warning_rows(name::String, entry, pipeline_dir::String)
    flag = get(entry, "warnings", false)
    has_warnings = if flag isa Bool
        flag
    elseif flag isa String
        lowercase(strip(flag)) == "true"
    else
        false
    end
    if !has_warnings
        return Dict{String, Any}[]
    end
    artifact = try
        _resolve_artifact_path(get(entry, "path", nothing), pipeline_dir)
    catch
        return Dict{String, Any}[]
    end
    sidecar = joinpath(dirname(artifact), "warnings")
    items = try
        JSON.parsefile(sidecar)
    catch
        return Dict{String, Any}[]
    end
    if !(items isa Vector)
        return Dict{String, Any}[]
    end
    rows = Dict{String, Any}[]
    for item in items
        if item isa String
            push!(rows, Dict{String, Any}(
                "node" => name, "status" => "Warning",
                "code" => "Generic", "message" => item))
        elseif item isa AbstractDict
            kind = get(item, "kind", nothing)
            msg = get(item, "message", nothing)
            push!(rows, Dict{String, Any}(
                "node" => name, "status" => "Warning",
                "code" => (kind isa String && !isempty(strip(kind)) ? kind : "Generic"),
                "message" => (msg isa String ? msg : "")))
        end
    end
    return rows
end

"""
    _format_mtime(mtime)

Format a Unix timestamp as local `%Y-%m-%d %H:%M:%S`, matching the
`list_logs()` layout without extra dependencies.
"""
function _format_mtime(mtime::Float64)
    return Base.Libc.strftime("%Y-%m-%d %H:%M:%S", mtime)
end

"""
    list_logs(; pipeline_dir="_pipeline")

List build logs in the pipeline directory, newest first. Each row has
`filename`, `modification_time` (`%Y-%m-%d %H:%M:%S`), `size_kb`, and
`pipeline`. Mirrors T's `list_logs()`.
"""
function list_logs(; pipeline_dir::String = "_pipeline")
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    rows = Dict{String, Any}[]
    for name in _list_build_logs(pipeline_dir)
        full = joinpath(pipeline_dir, name)
        st = try
            stat(full)
        catch
            continue
        end
        logged = try
            JSON.parsefile(full)
        catch
            nothing
        end
        pipeline = if logged isa AbstractDict && get(logged, "pipeline", nothing) isa String
            logged["pipeline"]
        else
            nothing
        end
        mtime = _format_mtime(Float64(st.mtime))
        push!(rows, Dict{String, Any}(
            "filename" => name,
            "modification_time" => mtime,
            "size_kb" => round(st.size / 1024, digits=2),
            "pipeline" => pipeline,
        ))
    end
    return rows
end

"""
    build_log_to_frame(; pipeline_dir="_pipeline", which_log=nothing)

Tabulate one build log as per-node rows with `name`, `status`, `duration`,
and `path`. Mirrors T's `build_log_to_frame()`.
"""
function build_log_to_frame(;
    pipeline_dir::String = "_pipeline",
    which_log::Union{String, Nothing} = nothing
)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    logs = _list_build_logs(pipeline_dir)
    log_file = _select_build_log(logs, which_log, pipeline_dir)
    build_log = JSON.parsefile(joinpath(pipeline_dir, log_file))
    if !haskey(build_log, "nodes") || !(build_log["nodes"] isa Vector)
        error("Build log `$log_file` does not contain a `nodes` array.")
    end
    rows = Dict{String, Any}[]
    for entry in build_log["nodes"]
        if !(entry isa AbstractDict)
            continue
        end
        nm = get(entry, "node", nothing)
        if !(nm isa String) || isempty(strip(nm))
            continue
        end
        path_val = get(entry, "path", nothing)
        push!(rows, Dict{String, Any}(
            "name" => nm,
            "status" => _frames_status_of(entry),
            "duration" => _frames_duration_of(entry),
            "path" => (path_val isa String ? path_val : nothing),
        ))
    end
    return rows
end

"""
    collect_exceptions(; pipeline_dir="_pipeline", which_log=nothing)

Gather error and warning rows from one build log. Each row has `node`,
`status` (`Error`/`Warning`), `code`, and `message`. Mirrors T's
`collect_exceptions()`.
"""
function collect_exceptions(;
    pipeline_dir::String = "_pipeline",
    which_log::Union{String, Nothing} = nothing
)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    logs = _list_build_logs(pipeline_dir)
    log_file = _select_build_log(logs, which_log, pipeline_dir)
    build_log = JSON.parsefile(joinpath(pipeline_dir, log_file))
    if !haskey(build_log, "nodes") || !(build_log["nodes"] isa Vector)
        error("Build log `$log_file` does not contain a `nodes` array.")
    end
    rows = Dict{String, Any}[]
    for entry in build_log["nodes"]
        if !(entry isa AbstractDict)
            continue
        end
        nm = get(entry, "node", nothing)
        if !(nm isa String) || isempty(strip(nm))
            continue
        end
        status = _frames_status_of(entry)
        class_val = get(entry, "class", "")
        class_val = class_val isa String ? class_val : ""
        if status == "Errored"
            code = get(entry, "error_code", nothing)
            msg = _frames_clean_message(get(entry, "error_message", ""))
            push!(rows, Dict{String, Any}(
                "node" => nm, "status" => "Error",
                "code" => (code isa String && !isempty(strip(code)) ? code : "NixError"),
                "message" => (isempty(msg) ? "Nix build failed." : msg)))
        elseif status == "SoftFailed" || class_val in ("VError", "Error")
            err = _error_of_entry(entry, pipeline_dir, class_val)
            if isnothing(err)
                code, msg = isempty(class_val) ? "Error" : class_val, "Node failed with a soft error."
            else
                code, msg = err["code"], err["message"]
            end
            clean = _frames_clean_message(msg)
            push!(rows, Dict{String, Any}(
                "node" => nm, "status" => "Error",
                "code" => code,
                "message" => (isempty(clean) ? "Node failed with a soft error." : clean)))
        end
        append!(rows, _frames_warning_rows(nm, entry, pipeline_dir))
    end
    return rows
end

"""
    _load_inspect_entry(name, which_log, pipeline_dir)

Select the build log once and return `(entry, log_file, deps)`, so callers
never mix two snapshots.
"""
function _load_inspect_entry(name::String, which_log, pipeline_dir::String)
    logs = _list_build_logs(pipeline_dir)
    log_file = _select_build_log(logs, which_log, pipeline_dir)
    build_log = JSON.parsefile(joinpath(pipeline_dir, log_file))
    if !haskey(build_log, "nodes") || !(build_log["nodes"] isa Vector)
        error("Build log `$log_file` does not contain a `nodes` array.")
    end
    entry = _find_node_entry(build_log["nodes"], name, log_file)
    return entry, log_file, _build_log_deps_map(build_log["nodes"])
end

"""
    _verror_from_file(artifact_path)

Parse a VError JSON artifact, or `nothing` when it is not one.
Foreign-runtime failures are stored as VError JSON, so an R error message
reads the same from any language.
"""
function _verror_from_file(artifact_path::String)
    payload = try
        JSON.parsefile(artifact_path)
    catch
        return nothing
    end
    if !(payload isa AbstractDict) || get(payload, "type", nothing) != "VError"
        return nothing
    end
    code = get(payload, "code", nothing)
    message = get(payload, "message", nothing)
    context = get(payload, "context", nothing)
    location = get(payload, "location", nothing)
    return Dict{String, Any}(
        "code" => (code isa String && !isempty(strip(code)) ? code : "RuntimeError"),
        "message" => (message isa String ? message : "Unknown error"),
        "context" => (context isa AbstractDict ? context : nothing),
        "location" => (location isa AbstractDict ? location : nothing),
    )
end

"""
    _looks_failed(entry)

Whether the log entry shows failure (or shows nothing at all). A
`VError`/`Error` class always counts as failed, even when `status` says
otherwise: T soft errors are values, so a stored error can sit beside any
status string. Positively successful nodes skip the artifact read, so large
artifacts are never loaded just to check for errors.
"""
function _looks_failed(entry)
    class_val = get(entry, "class", nothing)
    if class_val isa String && !isempty(strip(class_val)) &&
        strip(class_val) in ("VError", "Error")
        return true
    end
    status = get(entry, "status", nothing)
    if status isa String && !isempty(strip(status))
        return strip(status) in ("Errored", "SoftFailed")
    end
    success = get(entry, "success", nothing)
    if success isa Bool
        return !success
    end
    if success isa String && !isempty(strip(success))
        return lowercase(strip(success)) != "true"
    end
    return true
end

"""
    _error_of_entry(entry, pipeline_dir, default_code="")

Build a node error from an already-loaded entry (no log re-read).
`default_code` names the fallback when the entry carries a message but no
code.
"""
function _error_of_entry(entry, pipeline_dir::String, default_code::String = "")
    code = get(entry, "error_code", nothing)
    message = get(entry, "error_message", nothing)
    code_ok = code isa String && !isempty(strip(code))
    msg_ok = message isa String && !isempty(strip(message))
    if !_looks_failed(entry)
        if !code_ok && !msg_ok
            return nothing
        end
    else
        artifact = try
            _resolve_artifact_path(entry["path"], pipeline_dir)
        catch
            nothing
        end
        if !isnothing(artifact)
            verror = _verror_from_file(artifact)
            if !isnothing(verror)
                return verror
            end
        end
    end
    if code_ok || msg_ok
        fallback = isempty(strip(default_code)) ? "Error" : default_code
        return Dict{String, Any}(
            "code" => (code_ok ? code : fallback),
            "message" => (msg_ok ? message : ""),
            "context" => nothing,
            "location" => nothing,
        )
    end
    return nothing
end

"""
    _require_node_error(entry, name, pipeline_dir, func)

Return the node's error dict, or throw when the node is healthy (mirrors T,
where `error_msg()` on a healthy node is a `TypeError`).
"""
function _require_node_error(entry, name::String, pipeline_dir::String, func::String)
    verror = _error_of_entry(entry, pipeline_dir)
    if isnothing(verror)
        error("Function `$func` expects a failed node, but node `$name` has no error.")
    end
    return verror
end

"""
    error_msg(name::String; which_log=nothing, pipeline_dir="_pipeline")

Return a failed node's human-readable error message. Mirrors T's
`error_msg()`.
"""
function error_msg(
    name::String;
    which_log::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline"
)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    entry, _, _ = _load_inspect_entry(name, which_log, pipeline_dir)
    return _require_node_error(entry, name, pipeline_dir, "error_msg")["message"]
end

"""
    error_code(name::String; which_log=nothing, pipeline_dir="_pipeline")

Return a failed node's error code. Mirrors T's `error_code()`.
"""
function error_code(
    name::String;
    which_log::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline"
)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    entry, _, _ = _load_inspect_entry(name, which_log, pipeline_dir)
    return _require_node_error(entry, name, pipeline_dir, "error_code")["code"]
end

"""
    error_context(name::String; which_log=nothing, pipeline_dir="_pipeline")

Return a failed node's error context dict (possibly empty). Mirrors T's
`error_context()`.
"""
function error_context(
    name::String;
    which_log::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline"
)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    entry, _, _ = _load_inspect_entry(name, which_log, pipeline_dir)
    context = _require_node_error(entry, name, pipeline_dir, "error_context")["context"]
    return context isa AbstractDict ? context : Dict{String, Any}()
end

"""
    warning_msg(name::String; which_log=nothing, pipeline_dir="_pipeline")

Return a node's formatted warnings, or `""` when none. Upstream warnings are
prefixed with the source node name, and multiple warnings join with
`". Furthermore, "`. Mirrors T's `warning_msg()`.
"""
function warning_msg(
    name::String;
    which_log::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline"
)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    logs = _list_build_logs(pipeline_dir)
    log_file = _select_build_log(logs, which_log, pipeline_dir)
    build_log = JSON.parsefile(joinpath(pipeline_dir, log_file))
    if !haskey(build_log, "nodes") || !(build_log["nodes"] isa Vector)
        error("Build log `$log_file` does not contain a `nodes` array.")
    end
    _find_node_entry(build_log["nodes"], name, log_file)
    deps = _build_log_deps_map(build_log["nodes"])
    entries = Dict{String, Any}()
    for entry in build_log["nodes"]
        if entry isa AbstractDict && haskey(entry, "node") && entry["node"] isa String
            entries[entry["node"]] = entry
        end
    end
    messages = String[]
    for row in _frames_warning_rows(name, entries[name], pipeline_dir)
        push!(messages, row["message"])
    end
    for parent in _closure_nodes(deps, name, "parents")[2:end]
        for row in _frames_warning_rows(parent, entries[parent], pipeline_dir)
            push!(messages, "Ancestor node '$parent' reported following warning: $(row["message"])")
        end
    end
    return join(messages, ". Furthermore, ")
end

"""
    inspect_node(name::String; which_log=nothing, pipeline_dir="_pipeline")

Inspect one node's metadata, lineage, error, and warnings. Returns a `Dict`
with `name`, `runtime`, `serializer`, `dependencies`, `children`, `status` (Built or Errored), `class`, `path`, `error`, `error_code`, `error_message`, and `warnings`.
"""
function inspect_node(
    name::String;
    which_log::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline"
)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    entry, _, deps = _load_inspect_entry(name, which_log, pipeline_dir)
    raw_deps = get(entry, "dependencies", String[])
    clean = String[]
    if raw_deps isa Vector
        for d in raw_deps
            if d isa String && !isempty(strip(d))
                push!(clean, d)
            end
        end
    end
    children = sort([n for (n, ds) in deps if name in ds])
    warn_rows = _frames_warning_rows(name, entry, pipeline_dir)
    warnings = [Dict{String, Any}("code" => w["code"], "message" => w["message"]) for w in warn_rows]
    artifact = try
        _resolve_artifact_path(entry["path"], pipeline_dir)
    catch
        nothing
    end
    err = _error_of_entry(entry, pipeline_dir)
    raw_status = _frames_status_of(entry)
    is_failed = err !== nothing || (raw_status isa String && raw_status in ("Errored", "SoftFailed"))
    status = is_failed ? "Errored" : "Built"
    klass = is_failed ? "Error" : _inspect_text_or_nothing(get(entry, "class", nothing))
    err_code = err === nothing ? nothing : get(err, "code", nothing)
    err_msg = err === nothing ? nothing : get(err, "message", nothing)
    return Dict{String, Any}(
        "name" => name,
        "runtime" => _inspect_text_or_nothing(get(entry, "runtime", nothing)),
        "serializer" => _inspect_text_or_nothing(get(entry, "serializer", nothing)),
        "dependencies" => unique(sort(clean)),
        "children" => children,
        "status" => status,
        "class" => klass,
        "path" => status == "Built" ? artifact : nothing,
        "error" => err,
        "error_code" => err_code,
        "error_message" => err_msg,
        "warnings" => warnings,
    )
end

"""
    lineage(name::String; which_log=nothing, pipeline_dir="_pipeline", direction="both")

List a node's transitive parents and children (names only, nearest first).
Returns a `Dict` with `parents` and `children`; only the requested
directions are filled.
"""
function lineage(
    name::String;
    which_log::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline",
    direction::String = "both"
)
    if !(direction in ("parents", "children", "both"))
        error("`direction` must be one of \"parents\", \"children\", \"both\".")
    end
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    _, _, deps = _load_inspect_entry(name, which_log, pipeline_dir)
    parents = String[]
    children = String[]
    if direction in ("parents", "both")
        full = _closure_nodes(deps, name, "parents")
        parents = full[2:end]
    end
    if direction in ("children", "both")
        full = _closure_nodes(deps, name, "children")
        children = full[2:end]
    end
    return Dict{String, Any}("parents" => parents, "children" => children)
end

"""
    show_code(name::String; which_log=nothing, pipeline_dir="_pipeline", verify=false)

Return a node's source code for copy-paste tweaking. Foreign code comes
back verbatim; T expressions come back as normalized T source. Nodes built
from an exterior `script =` file return the script path instead (no copy is
stored). Older build logs without recorded source raise an error telling
you to rebuild.

With `verify=true`, script nodes additionally check the recorded content
hash against the local file and throw when it changed, is missing, or was
never recorded. Embedded nodes ignore `verify`.
"""
function show_code(
    name::String;
    which_log::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline",
    verify::Bool = false
)
    if isempty(strip(name))
        error("`name` must be a non-empty string.")
    end
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    entry, _, _ = _load_inspect_entry(name, which_log, pipeline_dir)
    script = get(entry, "script", nothing)
    if script isa String && !isempty(strip(script))
        script = String(strip(script))
        if verify
            _verify_script(name, entry, script, pipeline_dir)
        end
        return script
    end
    source = get(entry, "source", nothing)
    if source isa String && !isempty(strip(source))
        return source
    end
    error("No source recorded for node `$name`. Rebuild the pipeline to record it (unless `[pipeline].record_source = false` is set).")
end

"""
    _resolve_script(script, pipeline_dir)

Resolve a logged script path against the project, or `nothing` if missing.
"""
function _resolve_script(script::String, pipeline_dir::String)
    candidates = String[script]
    if !isabspath(script)
        pushfirst!(candidates, joinpath(dirname(abspath(pipeline_dir)), script))
    end
    for candidate in candidates
        if isfile(candidate)
            return candidate
        end
    end
    return nothing
end

"""
    _md5_file(path)

Lowercase hex MD5 of a file, via the system tool (`md5sum` or macOS `md5`).
Throws when neither exists.
"""
function _md5_file(path::String)
    out = try
        read(`md5sum $path`, String)
    catch
        try
            read(`md5 -r $path`, String)
        catch
            error("Cannot verify script hashes on this platform: neither `md5sum` nor `md5 -r` was found. Compare the file contents manually.")
        end
    end
    return lowercase(strip(split(out)[1]))
end

"""
    _verify_script(name, entry, script, pipeline_dir)

Check a script file against its recorded hash, throwing on drift.
"""
function _verify_script(name::String, entry, script::String, pipeline_dir::String)
    recorded = get(entry, "script_hash", nothing)
    if !(recorded isa String) || isempty(strip(recorded))
        error("No script hash recorded for node `$name`. Rebuild the pipeline to record it.")
    end
    found = _resolve_script(script, pipeline_dir)
    if isnothing(found)
        error("Script `$script` for node `$name` was not found; cannot verify it.")
    end
    if _md5_file(found) != lowercase(strip(recorded))
        error("Script `$script` for node `$name` changed since the build.")
    end
    return nothing
end

"""
    load_deepdiffs()

Load DeepDiffs lazily so basic package imports still work until diff helpers are used.
"""
function load_deepdiffs()
    try
        Base.eval(@__MODULE__, :(import DeepDiffs))
    catch err
        error(
            "DeepDiffs is required for Julia object diffs. Instantiate the `tlang` Julia package environment so `node_diff()` can compare Julia artifacts. Original error: $err"
        )
    end

    return Base.invokelatest(getfield, @__MODULE__, :DeepDiffs)
end

"""
    shape_info(obj)

Return an object's dimensions as an integer vector when available.
"""
function shape_info(obj)
    try
        dims = size(obj)
        return isempty(dims) ? nothing : [Int(dim) for dim in dims]
    catch
        return nothing
    end
end

"""
    length_info(obj)

Return `length(obj)` when defined.
"""
function length_info(obj)
    try
        return length(obj)
    catch
        return nothing
    end
end

"""
    value_type(obj_a, obj_b; class_a=nothing, class_b=nothing)

Choose the most informative value type label for the diff envelope.
"""
function value_type(obj_a, obj_b; class_a=nothing, class_b=nothing)
    label_a = class_a isa String ? strip(class_a) : ""
    label_b = class_b isa String ? strip(class_b) : ""

    if !isempty(label_a) && label_a == label_b
        return label_a
    end

    if !isempty(label_a) && !isempty(label_b)
        return string(label_a, " -> ", label_b)
    end

    type_a = string(typeof(obj_a))
    type_b = string(typeof(obj_b))
    return type_a == type_b ? type_a : string(type_a, " -> ", type_b)
end

"""
    render_deepdiff(diff)

Render a DeepDiffs diff object to a plain-text summary.
"""
function render_deepdiff(diff)
    rendered = sprint(show, MIME"text/plain"(), diff)
    return isempty(strip(rendered)) ? sprint(show, diff) : rendered
end

"""
    diff_objects(obj_a, obj_b; ...)

Diff two Julia objects and return a T-compatible VDiff envelope.
"""
function diff_objects(
    obj_a,
    obj_b;
    node_a::String = "node_a",
    node_b::String = "node_b",
    log_a::String = "latest",
    log_b::String = "latest",
    class_a = nothing,
    class_b = nothing,
    context::Integer = 3
)
    deepdiffs = load_deepdiffs()
    deepdiff = Base.invokelatest(getfield, deepdiffs, :deepdiff)
    diff = Base.invokelatest(deepdiff, obj_a, obj_b)
    identical_objects = isequal(obj_a, obj_b)
    rendered = identical_objects ? "Objects are identical." : render_deepdiff(diff)
    lines =
        identical_objects ? String[] :
        filter(line -> !isempty(strip(line)), split(rendered, '\n'))

    summary = Dict{String, Any}(
        "changes" => identical_objects ? 0 : length(lines),
        "typeof_a" => string(typeof(obj_a)),
        "typeof_b" => string(typeof(obj_b)),
    )

    len_a = length_info(obj_a)
    len_b = length_info(obj_b)
    if !isnothing(len_a)
        summary["length_a"] = len_a
    end
    if !isnothing(len_b)
        summary["length_b"] = len_b
    end

    shape_a = shape_info(obj_a)
    shape_b = shape_info(obj_b)
    if !isnothing(shape_a)
        summary["shape_a"] = shape_a
    end
    if !isnothing(shape_b)
        summary["shape_b"] = shape_b
    end

    detail =
        identical_objects ? Dict{String, Any}() :
        Dict{String, Any}(
            "renderer" => "DeepDiffs",
            "lines" => lines,
        )

    return Dict{String, Any}(
        "kind" => "julia_object_diff",
        "node_a" => node_a,
        "node_b" => node_b,
        "log_a" => log_a,
        "log_b" => log_b,
        "value_type" => value_type(obj_a, obj_b, class_a=class_a, class_b=class_b),
        "identical" => identical_objects,
        "summary" => summary,
        "detail" => detail,
        "detailed_diff" => rendered,
        "detailed_summary" => rendered,
        "hunks" => Any[],
    )
end

"""
    diff_artifacts(path_a, path_b; ...)

Deserialize two artifacts and diff the resulting Julia objects.
"""
function diff_artifacts(
    path_a::Union{String, AbstractString},
    path_b::Union{String, AbstractString};
    node_a::String = "node_a",
    node_b::String = "node_b",
    log_a::String = "latest",
    log_b::String = "latest",
    class_a = nothing,
    class_b = nothing,
    context::Integer = 3,
    deserializer::Function = Serialization.deserialize
)
    obj_a = deserializer(path_a)
    obj_b = deserializer(path_b)
    return diff_objects(
        obj_a,
        obj_b,
        node_a=node_a,
        node_b=node_b,
        log_a=log_a,
        log_b=log_b,
        class_a=class_a,
        class_b=class_b,
        context=context,
    )
end

"""
    diff_nodes(node_a, node_b; ...)

Load two nodes via `read_node()` and diff their deserialized Julia objects.
"""
function diff_nodes(
    node_a::String,
    node_b::String;
    which_log_a::Union{String, Nothing} = nothing,
    which_log_b::Union{String, Nothing} = nothing,
    pipeline_dir::String = "_pipeline",
    context::Integer = 3,
    deserializer::Function = Serialization.deserialize
)
    path_a = read_node(node_a, which_log=which_log_a, pipeline_dir=pipeline_dir, return_path=true)
    path_b = read_node(node_b, which_log=which_log_b, pipeline_dir=pipeline_dir, return_path=true)

    return diff_artifacts(
        path_a,
        path_b,
        node_a=node_a,
        node_b=node_b,
        log_a=isnothing(which_log_a) ? "latest" : which_log_a,
        log_b=isnothing(which_log_b) ? "latest" : which_log_b,
        context=context,
        deserializer=deserializer,
    )
end

"""
    pipeline_overview(; pipeline_dir="_pipeline", which_log=nothing, only=nothing)

Overview table, failed first. Mirrors T pipeline_overview.
Returns a Vector of Dicts with name, runtime, serializer, dependencies,
status, class, path, error_code, and error_message. Failed nodes carry
status "Errored". Built nodes carry "Built"; unbuilt or skipped nodes keep
their own status instead of being reported as built.
Pass only="failed" for failures only.
"""
function pipeline_overview(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, only::Union{String, Nothing}=nothing)
    only_norm = only === nothing ? nothing : lowercase(strip(only))
    if only_norm !== nothing && !(only_norm in ("failed", "errored", "built", "completed", "unbuilt", "pending", "all"))
        error("pipeline_overview: only must be failed, built, unbuilt, or all, but got \"$only\".")
    end
    rows = inspect_pipeline(pipeline_dir=pipeline_dir, which_log=which_log)
    entries = Dict{String, Any}()
    logs = _list_build_logs(pipeline_dir)
    if !isempty(logs)
        log_file = _select_build_log(logs, which_log, pipeline_dir)
        build_log = JSON.parsefile(joinpath(pipeline_dir, log_file))
        for entry in get(build_log, "nodes", Any[])
            if entry isa AbstractDict
                nm = get(entry, "node", nothing)
                if nm isa String
                    entries[nm] = entry
                end
            end
        end
    end
    out = Dict{String, Any}[]
    for r in rows
        name = get(r, "node", nothing)
        st = get(r, "status", nothing)
        st_text = st isa String ? strip(st) : ""
        entry = name isa String && haskey(entries, name) ? entries[name] : nothing
        err = entry === nothing ? nothing : _error_of_entry(entry, pipeline_dir)
        is_errored = st_text in ("Errored", "SoftFailed") || get(r, "class", nothing) == "Error" || err !== nothing
        status = if is_errored
            "Errored"
        elseif st_text in ("Completed", "Built", "Cached")
            "Built"
        elseif isempty(st_text)
            "Unbuilt"
        else
            st_text
        end
        push!(out, Dict{String, Any}(
            "name" => name,
            "runtime" => get(r, "runtime", nothing),
            "serializer" => get(r, "serializer", nothing),
            "dependencies" => get(r, "dependencies", String[]),
            "status" => status,
            "class" => is_errored ? "Error" : get(r, "class", nothing),
            "path" => is_errored ? nothing : get(r, "path", nothing),
            "error_code" => err isa AbstractDict ? get(err, "code", nothing) : nothing,
            "error_message" => err isa AbstractDict ? get(err, "message", nothing) : nothing,
        ))
    end
    failed = filter(x -> x["status"] == "Errored", out)
    ok = filter(x -> x["status"] != "Errored", out)
    ordered = vcat(failed, ok)
    if only_norm === nothing || only_norm == "all"
        return ordered
    elseif only_norm in ("failed", "errored")
        return failed
    elseif only_norm in ("built", "completed")
        return filter(x -> x["status"] == "Built", ordered)
    else
        return filter(x -> x["status"] in ("Unbuilt", "Pending", "Skipped", "NA"), ordered)
    end
end

"""
    _load_deps_map(; pipeline_dir, which_log, dag_file)

Load node -> dependencies map from build log or DAG file.
"""
function _load_deps_map(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json")
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    logs = _list_build_logs(pipeline_dir)
    if !isempty(logs)
        log_file = _select_build_log(logs, which_log, pipeline_dir)
        build_log = JSON.parsefile(joinpath(pipeline_dir, log_file))
        nodes = get(build_log, "nodes", nothing)
        if !(nodes isa Vector)
            error("Build log `$log_file` does not contain a `nodes` array.")
        end
        out = Dict{String, Vector{String}}()
        for entry in nodes
            if entry isa AbstractDict
                nm = get(entry, "node", nothing)
                if nm isa String && !isempty(strip(nm))
                    deps = get(entry, "dependencies", String[])
                    clean = sorted_unique_strings(deps)
                    out[nm] = clean
                end
            end
        end
        return out
    end
    dag_path = joinpath(pipeline_dir, dag_file)
    if !isfile(dag_path)
        error("DAG file `$dag_path` does not exist.")
    end
    dag = try
        JSON.parsefile(dag_path)
    catch e
        error("Failed to read DAG file `$dag_path`: $e")
    end
    if !(dag isa Vector)
        error("DAG file `$dag_path` must decode to an array.")
    end
    out = Dict{String, Vector{String}}()
    for (idx, entry) in enumerate(dag)
        (name, deps) = _validate_node_entry(entry, idx, dag_path)
        out[name] = deps
    end
    return out
end

function sorted_unique_strings(v)
    if v === nothing
        return String[]
    end
    arr = v isa Vector ? v : [v]
    clean = [strip(String(x)) for x in arr if x isa String && !isempty(strip(String(x)))]
    return sort!(unique!(clean))
end

""" Pipeline dependency edges as [dep, node] pairs. Mirrors T `pipeline_edges`. """
function pipeline_edges(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json")
    deps_map = _load_deps_map(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    # Preserve DAG order: re-read names in file order when no log exists.
    names_order = collect(keys(deps_map))
    if isempty(_list_build_logs(pipeline_dir))
        dag_path = joinpath(pipeline_dir, dag_file)
        dag = JSON.parsefile(dag_path)
        names_order = String[entry["node_name"] for entry in dag if entry isa AbstractDict && haskey(entry, "node_name")]
    end
    edges = Vector{String}[]
    for nm in names_order
        for dep in get(deps_map, nm, String[])
            push!(edges, [dep, nm])
        end
    end
    return edges
end

""" Pipeline root nodes. Mirrors T `pipeline_roots`. """
function pipeline_roots(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json")
    deps_map = _load_deps_map(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    return [k for (k, v) in deps_map if isempty(v)]
end

""" Pipeline leaf nodes. Mirrors T `pipeline_leaves`. """
function pipeline_leaves(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json")
    deps_map = _load_deps_map(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    all_deps = Set{String}()
    for deps in values(deps_map)
        for d in deps
            push!(all_deps, d)
        end
    end
    return [k for k in keys(deps_map) if !(k in all_deps)]
end

""" Topological depth per node. Roots have depth 0. """
function pipeline_node_depths(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json")
    deps_map = _load_deps_map(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    cache = Dict{String, Int}()
    function depth_of(name::String, seen::Set{String})::Int
        if haskey(cache, name)
            return cache[name]
        end
        if name in seen
            return 0
        end
        deps = get(deps_map, name, String[])
        d = isempty(deps) ? 0 : 1 + maximum([depth_of(dep, union(seen, Set([name]))) for dep in deps])
        cache[name] = d
        return d
    end
    return Dict(name => depth_of(name, Set{String}()) for name in keys(deps_map))
end

""" Maximum topological depth. Mirrors T `pipeline_depth`. """
function pipeline_depth(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json")
    depths = pipeline_node_depths(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    return isempty(depths) ? 0 : maximum(values(depths))
end

""" Nodes in dependency cycles. Empty means valid DAG. """
function pipeline_cycles(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json")
    deps_map = _load_deps_map(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    color = Dict(k => 0 for k in keys(deps_map))
    cycles = String[]
    function visit(name::String)
        c = get(color, name, 0)
        if c == 1
            if !(name in cycles)
                push!(cycles, name)
            end
            return
        end
        if c != 0
            return
        end
        color[name] = 1
        for dep in get(deps_map, name, String[])
            if haskey(color, dep)
                visit(dep)
            end
        end
        color[name] = 2
    end
    for nm in keys(deps_map)
        visit(nm)
    end
    return cycles
end

""" Structural validation messages. Empty means valid. """
function pipeline_validate(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json")
    deps_map = _load_deps_map(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    errors = String[]
    for (nm, deps) in deps_map
        for dep in deps
            if !haskey(deps_map, dep)
                push!(errors, "Node `$(nm)` depends on `$(dep)` which does not exist in the pipeline.")
            end
        end
    end
    cycles = pipeline_cycles(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    if !isempty(cycles)
        push!(errors, "Pipeline has dependency cycle(s) involving: $(join(cycles, ", ")).")
    end
    return errors
end

""" Graphviz DOT string of the pipeline graph. """
function pipeline_to_dot(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json", title::Union{String, Nothing}=nothing)
    deps_map = _load_deps_map(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    lines = String["digraph pipeline {"]
    if title !== nothing
        push!(lines, "  label=\"$(title)\";")
    end
    push!(lines, "  rankdir=LR;", "  node [shape=box];")
    for nm in keys(deps_map)
        push!(lines, "  \"$(nm)\";")
    end
    for (nm, deps) in deps_map
        for dep in deps
            push!(lines, "  \"$(dep)\" -> \"$(nm)\";")
        end
    end
    push!(lines, "}")
    return join(lines, "\n") * "\n"
end

""" Mermaid flowchart string of the pipeline graph. """
function pipeline_to_mermaid(; pipeline_dir::String="_pipeline", which_log::Union{String, Nothing}=nothing, dag_file::String="dag.json", title::Union{String, Nothing}=nothing)
    deps_map = _load_deps_map(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    names_list = collect(keys(deps_map))
    ids = Dict(nm => "n$(i)" for (i, nm) in enumerate(names_list))
    lines = String[]
    if title !== nothing
        push!(lines, "---", "tlang-title: $(title)", "---")
    end
    push!(lines, "graph LR")
    for nm in names_list
        push!(lines, "  $(ids[nm])[\"$(nm)\"];")
    end
    for (nm, deps) in deps_map
        for dep in deps
            if haskey(ids, dep)
                push!(lines, "  $(ids[dep]) --> $(ids[nm]);")
            end
        end
    end
    return join(lines, "\n") * "\n"
end

"""
    _command_type_of(entry)

Derive `script` vs `command` from build-log source fields, or `nothing`.
"""
function _command_type_of(entry)
    if !(entry isa AbstractDict)
        return nothing
    end
    script = get(entry, "script", nothing)
    if script isa String && !isempty(strip(script))
        return "script"
    end
    source = get(entry, "source", nothing)
    if source isa String && !isempty(strip(source))
        return "command"
    end
    return nothing
end

"""
    _load_frame_data(pipeline_dir, which_log, dag_file)

Return `(names, entries, deps_map)`. Uses the selected build log when logs
exist, else the static DAG file. `names` preserves file order.
"""
function _load_frame_data(pipeline_dir::String, which_log, dag_file::String)
    if !isdir(pipeline_dir)
        error("Pipeline directory `$pipeline_dir` does not exist.")
    end
    logs = _list_build_logs(pipeline_dir)
    if !isempty(logs)
        log_file = _select_build_log(logs, which_log, pipeline_dir)
        build_log = JSON.parsefile(joinpath(pipeline_dir, log_file))
        if !haskey(build_log, "nodes") || !(build_log["nodes"] isa Vector)
            error("Build log `$log_file` does not contain a `nodes` array.")
        end
        names = String[]
        entries = Dict{String, Any}()
        deps = Dict{String, Vector{String}}()
        for entry in build_log["nodes"]
            if !(entry isa AbstractDict)
                continue
            end
            nm = get(entry, "node", nothing)
            if !(nm isa String) || isempty(strip(nm))
                continue
            end
            push!(names, nm)
            entries[nm] = entry
            raw = get(entry, "dependencies", String[])
            clean = String[]
            if raw isa Vector
                for d in raw
                    if d isa String && !isempty(strip(d))
                        push!(clean, d)
                    end
                end
            end
            deps[nm] = unique(sort(clean))
        end
        return names, entries, deps
    end
    dag_path = joinpath(pipeline_dir, dag_file)
    if !isfile(dag_path)
        error("DAG file `$dag_path` does not exist.")
    end
    dag = try
        JSON.parsefile(dag_path)
    catch e
        error("Failed to read DAG file `$dag_path`: $e")
    end
    if !(dag isa Vector)
        error("DAG file `$dag_path` must decode to an array.")
    end
    names = String[]
    deps = Dict{String, Vector{String}}()
    for (idx, entry) in enumerate(dag)
        (nm, ds) = _validate_node_entry(entry, idx, dag_path)
        push!(names, nm)
        deps[nm] = ds
    end
    return names, Dict{String, Any}(), deps
end

const _CONFIG_COLUMNS = String[
    "name", "runtime", "depth", "command_type", "serializer",
    "deserializer", "noop", "shell", "flake",
    "prov_serializer", "prov_deserializer", "prov_noop", "prov_shell", "prov_flake",
    "n_deps", "n_deps_global", "n_deps_node",
    "n_funcs", "n_funcs_global", "n_funcs_node",
    "n_incs", "n_incs_global", "n_incs_node",
    "n_env_vars", "n_env_vars_global", "n_env_vars_node",
    "n_args", "n_args_global", "n_args_node",
    "n_shell_args", "n_shell_args_global", "n_shell_args_node",
]

"""
    pipeline_to_frame(; pipeline_dir="_pipeline", which_log=nothing, dag_file="dag.json")

Static per-node config table. Mirrors T `pipeline_to_frame`.
One `Dict` per node with `name`, `runtime`, `serializer`, `deserializer`,
`noop`, `deps`, `depth`, and `command_type`.

File-based limits (explicit, not silent): build logs do not store
`deserializer` or `noop`, so both are always `nothing`. `runtime` and
`serializer` are `nothing` for unbuilt nodes from `dag.json`.
`command_type` is `"script"` when the log entry has a `script` field,
`"command"` when it has `source`, else `nothing`. `deps` is a sorted
vector (T uses a comma-separated string).
"""
function pipeline_to_frame(;
    pipeline_dir::String = "_pipeline",
    which_log::Union{String, Nothing} = nothing,
    dag_file::String = "dag.json"
)
    names, entries, deps = _load_frame_data(pipeline_dir, which_log, dag_file)
    depths = pipeline_node_depths(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    rows = Dict{String, Any}[]
    for nm in names
        entry = get(entries, nm, nothing)
        push!(rows, Dict{String, Any}(
            "name" => nm,
            "runtime" => entry === nothing ? nothing : _inspect_text_or_nothing(get(entry, "runtime", nothing)),
            "serializer" => entry === nothing ? nothing : _inspect_text_or_nothing(get(entry, "serializer", nothing)),
            "deserializer" => nothing,
            "noop" => nothing,
            "deps" => get(deps, nm, String[]),
            "depth" => get(depths, nm, 0),
            "command_type" => _command_type_of(entry),
        ))
    end
    return rows
end

"""
    pipeline_config_to_frame(; pipeline_dir="_pipeline", which_log=nothing, dag_file="dag.json")

Per-node config plus provenance counts. Mirrors T `pipeline_config_to_frame`.
Returns all T column names. Only `name`, `runtime`, `depth`,
`command_type`, `serializer`, and `n_deps` come from files. Every
provenance column (`prov_*`), `shell`, `flake`, `deserializer`, `noop`,
and every count except `n_deps` is `nothing` because build logs and
`dag.json` do not store that data. `nothing` means unknown, not zero.
"""
function pipeline_config_to_frame(;
    pipeline_dir::String = "_pipeline",
    which_log::Union{String, Nothing} = nothing,
    dag_file::String = "dag.json"
)
    names, entries, deps = _load_frame_data(pipeline_dir, which_log, dag_file)
    depths = pipeline_node_depths(pipeline_dir=pipeline_dir, which_log=which_log, dag_file=dag_file)
    rows = Dict{String, Any}[]
    for nm in names
        entry = get(entries, nm, nothing)
        row = Dict{String, Any}(k => nothing for k in _CONFIG_COLUMNS)
        row["name"] = nm
        row["runtime"] = entry === nothing ? nothing : _inspect_text_or_nothing(get(entry, "runtime", nothing))
        row["depth"] = get(depths, nm, 0)
        row["command_type"] = _command_type_of(entry)
        row["serializer"] = entry === nothing ? nothing : _inspect_text_or_nothing(get(entry, "serializer", nothing))
        row["n_deps"] = length(get(deps, nm, String[]))
        push!(rows, row)
    end
    return rows
end

# ---------------------------------------------------------------------------
# Stage 5: Runtime contract verification hooks for opaque Julia objects
# ---------------------------------------------------------------------------

const _VALID_CONTRACT_POLICIES = ("strict", "soft", "warn", "assume")

function _contract_package_versions(packages::Union{Vector{String}, Nothing})
    versions = Dict{String, String}()
    packages === nothing && return versions
    for pkg in packages
        ver_str = "unknown"
        try
            sym = Symbol(pkg)
            if isdefined(Main, sym)
                mod = getfield(Main, sym)
                if mod isa Module
                    pv = Base.pkgversion(mod)
                    pv !== nothing && (ver_str = string(pv))
                end
            end
        catch
            ver_str = "unknown"
        end
        versions[pkg] = ver_str
    end
    return versions
end

function _normalize_contract_check_result(name::String, res)
    if res isa Bool
        return Dict{String, Any}(
            "name" => name,
            "passed" => res,
            "message" => res ? "Check `$(name)` passed." : "Check `$(name)` failed.",
            "expected" => nothing,
            "actual" => nothing,
        )
    elseif res isa AbstractDict
        passed = Bool(get(res, "passed", get(res, :passed, false)))
        default_msg = passed ? "Check `$(name)` passed." : "Check `$(name)` failed."
        msg = get(res, "message", get(res, :message, default_msg))
        exp = get(res, "expected", get(res, :expected, nothing))
        act = get(res, "actual", get(res, :actual, nothing))
        return Dict{String, Any}(
            "name" => name,
            "passed" => passed,
            "message" => msg === nothing ? default_msg : string(msg),
            "expected" => exp === nothing ? nothing : string(exp),
            "actual" => act === nothing ? nothing : string(act),
        )
    else
        return Dict{String, Any}(
            "name" => name,
            "passed" => false,
            "message" => "Check `$(name)` returned unsupported type `$(typeof(res))`; expected Bool or Dict with `passed`.",
            "expected" => "Bool or Dict",
            "actual" => string(typeof(res)),
        )
    end
end

"""
    verify_object(obj, checks; node="node", policy="strict", packages=nothing, contract=nothing)

Run declarative check callables against an opaque Julia object and return a
dictionary matching T's canonical `evidence.json` schema (`schema_version = "1.0"`).
Uses `authority = "runtime_verified"` when checks run and `"assumed"` when
`policy == "assume"`.
"""
function verify_object(
    obj,
    checks::AbstractDict;
    node::String = "node",
    policy::String = "strict",
    packages::Union{Vector{String}, Nothing} = nothing,
    contract = nothing
)
    if !(policy in _VALID_CONTRACT_POLICIES)
        error("Invalid policy `$(policy)`. Valid policies: $(join(_VALID_CONTRACT_POLICIES, ", ")).")
    end

    trust = Dict{String, Any}(
        "runtime" => "Julia",
        "runtime_version" => string(VERSION),
        "packages" => _contract_package_versions(packages),
    )

    if policy == "assume"
        ver = Dict{String, Any}(
            "status" => "unverified",
            "authority" => "assumed",
            "checks" => Dict{String, Any}[],
        )
        return Dict{String, Any}(
            "schema_version" => "1.0",
            "node" => node,
            "policy" => policy,
            "status" => "unverified",
            "authority" => "assumed",
            "trust" => trust,
            "inputs" => Any[],
            "output" => Dict{String, Any}("contract" => contract, "verification" => ver),
            "invariants" => Any[],
        )
    end

    entries = Dict{String, Any}[]
    for (k, fn) in sort(collect(checks); by = p -> string(first(p)))
        name = string(k)
        if !(fn isa Function)
            push!(entries, Dict{String, Any}(
                "name" => name,
                "passed" => false,
                "message" => "Check `$(name)` is not callable.",
                "expected" => "Function",
                "actual" => string(typeof(fn)),
            ))
            continue
        end
        try
            res = fn(obj)
            push!(entries, _normalize_contract_check_result(name, res))
        catch err
            push!(entries, Dict{String, Any}(
                "name" => name,
                "passed" => false,
                "message" => "Check `$(name)` raised $(typeof(err)): $(sprint(showerror, err))",
                "expected" => nothing,
                "actual" => string(typeof(err)),
            ))
        end
    end

    if isempty(entries)
        status = "unverified"
        authority = "assumed"
    else
        status = all(e -> e["passed"] === true, entries) ? "pass" : "fail"
        authority = "runtime_verified"
    end

    ver = Dict{String, Any}(
        "status" => status,
        "authority" => authority,
        "checks" => entries,
    )
    return Dict{String, Any}(
        "schema_version" => "1.0",
        "node" => node,
        "policy" => policy,
        "status" => status,
        "authority" => authority,
        "trust" => trust,
        "inputs" => Any[],
        "output" => Dict{String, Any}("contract" => contract, "verification" => ver),
        "invariants" => Any[],
    )
end

"""
    write_evidence(evidence, path::String)

Write a runtime contract evidence dictionary to JSON.
"""
function write_evidence(evidence::AbstractDict, path::String)
    open(path, "w") do io
        JSON.print(io, evidence, 2)
        write(io, '\n')
    end
    return path
end

"""
    read_evidence(path::String)

Read an `evidence.json` file into a Julia dictionary.
"""
function read_evidence(path::String)
    data = JSON.parsefile(path)
    data isa AbstractDict || error("Evidence file `$(path)` must contain a JSON object.")
    return data
end

end # module
