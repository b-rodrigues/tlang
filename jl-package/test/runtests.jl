using JSON
using Serialization
using Test
using tlang

struct ModelSnapshot
    weights::Vector{Float64}
    metadata::Dict{String, Any}
end

function write_artifact(path::AbstractString, value)
    open(path, "w") do io
        Serialization.serialize(io, value)
    end
    return path
end

@testset "Julia node diff helpers" begin
    mktempdir() do tmp_dir
        artifact_a = write_artifact(
            joinpath(tmp_dir, "a.jls"),
            ModelSnapshot([0.1, 0.2, 0.3], Dict("label" => "baseline", "active" => true)),
        )
        artifact_b = write_artifact(
            joinpath(tmp_dir, "b.jls"),
            ModelSnapshot([0.1, 0.25, 0.3], Dict("label" => "candidate", "active" => true)),
        )

        diff = tlang.diff_artifacts(
            artifact_a,
            artifact_b,
            node_a="weights",
            node_b="weights",
            class_a="ModelSnapshot",
            class_b="ModelSnapshot",
        )

        @test diff["kind"] == "julia_object_diff"
        @test diff["identical"] == false
        @test diff["value_type"] == "ModelSnapshot"
        @test diff["summary"]["changes"] > 0
        @test diff["detail"]["renderer"] == "DeepDiffs"
        @test !isempty(diff["detail"]["lines"])
    end

    mktempdir() do tmp_dir
        artifact_a = write_artifact(joinpath(tmp_dir, "a.jls"), Dict("a" => [1, 2, 3]))
        artifact_b = write_artifact(joinpath(tmp_dir, "b.jls"), Dict("a" => [1, 2, 3]))

        diff = tlang.diff_artifacts(artifact_a, artifact_b)

        @test diff["identical"] == true
        @test diff["summary"]["changes"] == 0
        @test isempty(diff["detail"])
    end
end

function _write_log(pipe::AbstractString, nodes, name::AbstractString)
    mkpath(pipe)
    open(joinpath(pipe, name), "w") do io
        JSON.print(io, Dict("nodes" => nodes))
    end
end

function _jl_node(name::AbstractString, path::AbstractString, serializer::AbstractString, deps)
    Dict(
        "node" => String(name),
        "path" => String(path),
        "serializer" => String(serializer),
        "dependencies" => collect(String, deps),
        "runtime" => "T",
        "class" => "String",
        "status" => "Completed",
    )
end

@testset "read_node auto dispatch and tree" begin
    @test tlang._normalize_serializer("^JSON") == "json"
    @test tlang._normalize_serializer("") == "default"

    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        payload = joinpath(tmp_dir, "v.json")
        open(payload, "w") do io
            JSON.print(io, Dict("a" => 1))
        end
        text = joinpath(tmp_dir, "t.txt")
        write(text, "hello\r\n")
        blob = joinpath(tmp_dir, "m.jls")
        open(blob, "w") do io
            Serialization.serialize(io, Dict("w" => 1))
        end
        _write_log(pipe, [
            _jl_node("j", payload, "json", String[]),
            _jl_node("t", text, "text", String[]),
            _jl_node("m", blob, "default", String[]),
        ], "build_log_20260101_000000_abc.json")
        @test read_node("j", pipeline_dir=pipe)["a"] == 1
        @test read_node("t", pipeline_dir=pipe) == "hello\r\n"
        # Note: ^ipc/^parquet branches are untested here because Arrow,
        # DataFrames, and Parquet2 are not test dependencies.
        # rds has no Julia reader.
        bad = joinpath(tmp_dir, "a.rds")
        write(bad, "x")
        _write_log(pipe, [_jl_node("r", bad, "rds", String[])],
            "build_log_20260102_000000_def.json")
        @test_throws ErrorException read_node("r", pipeline_dir=pipe, which_log="20260102")
        # pmml suggests return_path.
        pmml = joinpath(tmp_dir, "m.pmml")
        write(pmml, "<PMML/>")
        _write_log(pipe, [_jl_node("p", pmml, "pmml", String[])],
            "build_log_20260103_000000_ghi.json")
        err = try
            read_node("p", pipeline_dir=pipe, which_log="20260103")
            nothing
        catch e
            sprint(showerror, e)
        end
        @test occursin("return_path", err)
    end

    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        a = joinpath(tmp_dir, "a.txt"); write(a, "a")
        b = joinpath(tmp_dir, "b.txt"); write(b, "b")
        c = joinpath(tmp_dir, "c.txt"); write(c, "c")
        _write_log(pipe, [
            _jl_node("a", a, "text", String[]),
            _jl_node("b", b, "text", ["a"]),
            _jl_node("c", c, "text", ["b"]),
        ], "build_log_20260104_000000_jkl.json")
        @test sort(collect(keys(read_node_tree("a", pipeline_dir=pipe, which_log="20260104")))) == ["a", "b", "c"]
        @test sort(collect(keys(read_node_tree("c", pipeline_dir=pipe, which_log="20260104", include="parents")))) == ["a", "b", "c"]
        both = read_node_tree("b", pipeline_dir=pipe, which_log="20260104", include="both")
        @test both["b"] == "b"
        # Cycle terminates.
        _write_log(pipe, [
            _jl_node("a", a, "text", ["b"]),
            _jl_node("b", b, "text", ["a"]),
        ], "build_log_20260105_000000_mno.json")
        cyc = read_node_tree("a", pipeline_dir=pipe, which_log="20260105", include="both")
        @test sort(collect(keys(cyc))) == ["a", "b"]
        # Unknown dependency errors.
        _write_log(pipe, [_jl_node("a", a, "text", ["ghost"])],
            "build_log_20260106_000000_pqr.json")
        @test_throws ErrorException read_node_tree("a", pipeline_dir=pipe, which_log="20260106", include="parents")
        # Snapshot race: omit which_log so "latest" is used. The racing
        # deserializer writes a newer log that rewrites b to different
        # contents; the in-progress tree must keep the original contents.
        b_new = joinpath(tmp_dir, "b_new.txt"); write(b_new, "CHANGED")
        _write_log(pipe, [
            _jl_node("a", a, "text", String[]),
            _jl_node("b", b, "text", ["a"]),
        ], "build_log_20260108_000000_vwx.json")
        function racing(path)
            _write_log(pipe, [
                _jl_node("a", a, "text", String[]),
                _jl_node("b", b_new, "text", ["a"]),
                _jl_node("c", c, "text", ["b"]),
            ], "build_log_20260109_000000_zzz.json")
            return read(String(path), String)
        end
        tree = read_node_tree("a", pipeline_dir=pipe,
            deserializer=racing, include="children")
        @test sort(collect(keys(tree))) == ["a", "b"]
        @test tree["b"] == "b"
        # Unreadable fallback.
        pmml = joinpath(tmp_dir, "m.pmml"); write(pmml, "<PMML/>")
        _write_log(pipe, [
            _jl_node("good", a, "text", String[]),
            _jl_node("bad", pmml, "pmml", ["good"]),
        ], "build_log_20260110_000000_yza.json")
        @test_throws ErrorException read_node_tree("good", pipeline_dir=pipe, which_log="20260110")
        as_path = read_node_tree("good", pipeline_dir=pipe, which_log="20260110", on_unreadable="path")
        @test as_path["good"] == "a"
        @test endswith(as_path["bad"]["path"], "m.pmml")
        @test as_path["bad"]["serializer"] == "pmml"
        skipped = read_node_tree("good", pipeline_dir=pipe, which_log="20260110", on_unreadable="skip")
        @test sort(collect(keys(skipped))) == ["good"]
    end
end

@testset "inspect" begin
    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        art = joinpath(tmp_dir, "a.txt"); write(art, "a")
        _write_log(pipe, [
            _jl_node("a", art, "text", String[]),
            _jl_node("b", art, "json", ["a"]),
        ], "build_log_20260101_000000_abc.json")
        info = inspect_node("b", pipeline_dir=pipe)
        @test info["name"] == "b"
        @test info["serializer"] == "json"
        @test info["dependencies"] == ["a"]
        @test info["children"] == []
        @test info["error"] === nothing
        @test inspect_node("a", pipeline_dir=pipe)["children"] == ["b"]

        open(joinpath(pipe, "build_log_20260102_000000_def.json"), "w") do io
            JSON.print(io, Dict("nodes" => [
                _jl_node("a", art, "text", String[]),
                _jl_node("b", art, "text", ["a"]),
                _jl_node("c", art, "text", ["b"]),
            ]))
        end
        lin = lineage("b", pipeline_dir=pipe, which_log="20260102")
        @test lin["parents"] == ["a"] && lin["children"] == ["c"]

        # An R failure reads the same from Julia: plain VError JSON.
        verror = joinpath(tmp_dir, "err.json")
        open(verror, "w") do io
            JSON.print(io, Dict("type" => "VError", "code" => "RunError",
                "message" => "Error in lm.fit(x, y) : NA/NaN/Inf in 'y'",
                "context" => Dict("runtime" => "R")))
        end
        _write_log(pipe, [
            Dict("node" => "bad", "path" => verror, "runtime" => "R",
                "serializer" => "default", "dependencies" => String[],
                "status" => "SoftFailed", "class" => "VError"),
            _jl_node("good", art, "text", String[]),
        ], "build_log_20260103_000000_ghi.json")
        err_msg = error_msg("bad", pipeline_dir=pipe, which_log="20260103")
        @test occursin("lm.fit", err_msg)
        @test error_code("bad", pipeline_dir=pipe, which_log="20260103") == "RunError"
        @test_throws ErrorException error_msg("good", pipeline_dir=pipe, which_log="20260103")

        # warning_msg joins own and upstream warnings like T.
        parent_dir = joinpath(tmp_dir, "parent_art"); mkpath(parent_dir)
        write(joinpath(parent_dir, "artifact"), "x")
        open(joinpath(parent_dir, "warnings"), "w") do io
            JSON.print(io, ["stale column"])
        end
        child_dir = joinpath(tmp_dir, "child_art"); mkpath(child_dir)
        write(joinpath(child_dir, "artifact"), "x")
        open(joinpath(child_dir, "warnings"), "w") do io
            JSON.print(io, ["late column"])
        end
        open(joinpath(pipe, "build_log_20260104_000000_jkl.json"), "w") do io
            JSON.print(io, Dict("nodes" => [
                Dict("node" => "parent", "path" => joinpath(parent_dir, "artifact"),
                    "runtime" => "T", "serializer" => "text", "dependencies" => String[],
                    "status" => "Completed", "class" => "String", "warnings" => true),
                Dict("node" => "child", "path" => joinpath(child_dir, "artifact"),
                    "runtime" => "T", "serializer" => "text", "dependencies" => ["parent"],
                    "status" => "Completed", "class" => "String", "warnings" => true),
            ]))
        end
        @test warning_msg("child", pipeline_dir=pipe, which_log="20260104") ==
            "late column. Furthermore, Ancestor node 'parent' reported following warning: stale column"
        @test warning_msg("parent", pipeline_dir=pipe, which_log="20260104") == "stale column"

        # Runtime mismatch hint: foreign bytes fail Serialization.
        pkl = joinpath(tmp_dir, "m.pkl")
        open(pkl, "w") do io
            write(io, UInt8[0x37])
        end
        _write_log(pipe, [
            Dict("node" => "m", "path" => pkl, "runtime" => "Python",
                "serializer" => "default", "dependencies" => String[],
                "status" => "Completed", "class" => "Vector"),
        ], "build_log_20260105_000000_rt.json")
        err = try
            read_node("m", pipeline_dir=pipe, which_log="000000_rt")
            nothing
        catch e
            sprint(showerror, e)
        end
        @test occursin("built by runtime `Python`", err)

        # Completed status with a VError class still counts as failed.
        verror2 = joinpath(tmp_dir, "err2.json")
        open(verror2, "w") do io
            JSON.print(io, Dict("type" => "VError", "code" => "RunError", "message" => "boom"))
        end
        _write_log(pipe, [
            Dict("node" => "cv", "path" => verror2, "runtime" => "R",
                "serializer" => "default", "dependencies" => String[],
                "status" => "Completed", "class" => "VError"),
        ], "build_log_20260111_000000_cmp.json")
        @test error_code("cv", pipeline_dir=pipe, which_log="20260111") == "RunError"
        errs = collect_exceptions(pipeline_dir=pipe, which_log="20260111")
        @test length(errs) == 1 && errs[1]["code"] == "RunError"

        # SoftFailed with a plain class still reads a VError artifact.
        _write_log(pipe, [
            Dict("node" => "sf", "path" => verror2, "runtime" => "R",
                "serializer" => "default", "dependencies" => String[],
                "status" => "SoftFailed", "class" => "DataFrame"),
        ], "build_log_20260111_000000_sf.json")
        @test error_code("sf", pipeline_dir=pipe, which_log="000000_sf") == "RunError"

        # A healthy node never opens its artifact, even when the file holds
        # valid VError JSON.
        _write_log(pipe, [
            _jl_node("ok", verror2, "default", String[]),
        ], "build_log_20260111_000000_ok.json")
        @test_throws ErrorException error_msg("ok", pipeline_dir=pipe, which_log="000000_ok")
        @test inspect_node("ok", pipeline_dir=pipe, which_log="000000_ok")["error"] === nothing

        # Message without a code keeps the class as the code.
        plain = joinpath(tmp_dir, "plain.txt"); write(plain, "x")
        _write_log(pipe, [
            Dict("node" => "mo", "path" => plain, "runtime" => "T",
                "serializer" => "text", "dependencies" => String[],
                "status" => "SoftFailed", "class" => "VDict",
                "error_message" => "just a message"),
        ], "build_log_20260111_000000_mo.json")
        errs = collect_exceptions(pipeline_dir=pipe, which_log="000000_mo")
        @test length(errs) == 1 && errs[1]["code"] == "VDict"

        # Neighbor order is sorted within each level in every language.
        _write_log(pipe, [
            _jl_node("a", art, "text", String[]),
            _jl_node("z", art, "text", ["a"]),
            _jl_node("m", art, "text", ["a"]),
            _jl_node("leaf", art, "text", ["z", "m"]),
        ], "build_log_20260112_000000_dia.json")
        lin = lineage("leaf", pipeline_dir=pipe, which_log="20260112", direction="parents")
        @test lin["parents"] == ["m", "z", "a"]
        lin = lineage("a", pipeline_dir=pipe, which_log="20260112", direction="children")
        @test lin["children"] == ["m", "z", "leaf"]

        # Byte order (not locale order) in every language: B < _ < a < a1.
        _write_log(pipe, [
            _jl_node("root", art, "text", String[]),
            _jl_node("a1", art, "text", ["root"]),
            _jl_node("a", art, "text", ["root"]),
            _jl_node("_x", art, "text", ["root"]),
            _jl_node("B", art, "text", ["root"]),
        ], "build_log_20260112_000000_byte.json")
        lin = lineage("root", pipeline_dir=pipe, which_log="byte", direction="children")
        @test lin["children"] == ["B", "_x", "a", "a1"]

        # A healthy node with a dangling artifact path never opens the file.
        _write_log(pipe, [
            _jl_node("dang", "/tmp/definitely-missing-artifact", "text", String[]),
        ], "build_log_20260113_000000_dng.json")
        @test_throws ErrorException error_msg("dang", pipeline_dir=pipe, which_log="20260113")
        @test inspect_node("dang", pipeline_dir=pipe, which_log="20260113")["error"] === nothing

        # _loaded_module ignores non-module bindings in Main.
        @eval Main __tlang_fake_mod__ = 42
        @test tlang._loaded_module(:__tlang_fake_mod__) === nothing
        @eval Main __tlang_fake_mod__ = nothing
        @test tlang._loaded_module(:JSON) isa Module

        # show_code returns embedded code verbatim and script paths as-is.
        _write_log(pipe, [
            Dict("node" => "emb", "path" => art, "runtime" => "R",
                "serializer" => "default", "dependencies" => String[],
                "status" => "Completed", "class" => "String",
                "source" => "df <- read.csv(\"a.csv\")\nprint(df)"),
            Dict("node" => "scr", "path" => art, "runtime" => "R",
                "serializer" => "default", "dependencies" => String[],
                "status" => "Completed", "class" => "String",
                "script" => "train.R"),
            _jl_node("old", art, "text", String[]),
        ], "build_log_20260114_000000_src.json")
        @test show_code("emb", pipeline_dir=pipe, which_log="20260114") ==
            "df <- read.csv(\"a.csv\")\nprint(df)"
        @test show_code("scr", pipeline_dir=pipe, which_log="20260114") == "train.R"
        @test_throws ErrorException show_code("old", pipeline_dir=pipe, which_log="20260114")
        err = try
            show_code("old", pipeline_dir=pipe, which_log="20260114")
            nothing
        catch e
            sprint(showerror, e)
        end
        @test occursin("record_source", err)

        # show_code verify checks the recorded script hash.
        script_path = joinpath(tmp_dir, "train.R"); write(script_path, "x <- 1\n")
        digest = try
            strip(split(read(`md5sum $script_path`, String))[1])
        catch
            @warn "Skipping verify test: `md5sum` not found."
            nothing
        end
        if !isnothing(digest)
            _write_log(pipe, [
                Dict("node" => "ok", "path" => art, "runtime" => "R",
                    "serializer" => "default", "dependencies" => String[],
                    "status" => "Completed", "class" => "String",
                    "script" => "train.R", "script_hash" => digest),
                Dict("node" => "drifted", "path" => art, "runtime" => "R",
                    "serializer" => "default", "dependencies" => String[],
                    "status" => "Completed", "class" => "String",
                    "script" => "train.R", "script_hash" => repeat("0", 32)),
                Dict("node" => "nohash", "path" => art, "runtime" => "R",
                    "serializer" => "default", "dependencies" => String[],
                    "status" => "Completed", "class" => "String",
                    "script" => "train.R"),
                Dict("node" => "gone", "path" => art, "runtime" => "R",
                    "serializer" => "default", "dependencies" => String[],
                    "status" => "Completed", "class" => "String",
                    "script" => "missing.R", "script_hash" => digest),
                Dict("node" => "emb2", "path" => art, "runtime" => "R",
                    "serializer" => "default", "dependencies" => String[],
                    "status" => "Completed", "class" => "String",
                    "source" => "x <- 1\n"),
            ], "build_log_20260115_000000_ver.json")
            @test show_code("ok", pipeline_dir=pipe, which_log="20260115", verify=true) == "train.R"
            @test_throws ErrorException show_code("drifted", pipeline_dir=pipe, which_log="20260115", verify=true)
            @test_throws ErrorException show_code("nohash", pipeline_dir=pipe, which_log="20260115", verify=true)
            @test_throws ErrorException show_code("gone", pipeline_dir=pipe, which_log="20260115", verify=true)
            @test show_code("emb2", pipeline_dir=pipe, which_log="20260115", verify=true) == "x <- 1\n"
        end
    end
end

@testset "inspect_pipeline" begin
    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        art = joinpath(tmp_dir, "a.txt"); write(art, "a")
        _write_log(pipe, [
            Dict("node" => "a", "path" => art, "runtime" => "T",
                "serializer" => "text", "dependencies" => String[],
                "status" => "Completed", "class" => "String"),
            Dict("node" => "b", "path" => art, "runtime" => "R",
                "serializer" => "json", "dependencies" => ["a"],
                "success" => true, "class" => "VDict"),
            Dict("node" => "c", "path" => art, "runtime" => "Python",
                "serializer" => "csv", "dependencies" => ["b"],
                "success" => "false", "class" => "DataFrame"),
        ], "build_log_20260101_000000_abc.json")
        rows = inspect_pipeline(pipeline_dir=pipe)
        @test [r["node"] for r in rows] == ["a", "b", "c"]
        @test rows[1]["status"] == "Completed"
        @test rows[2]["status"] == "Completed"
        @test rows[3]["status"] == "SoftFailed"
        @test rows[2]["dependencies"] == ["a"]

        other = joinpath(tmp_dir, "o.txt"); write(other, "o")
        _write_log(pipe, [
            Dict("node" => "a", "path" => other, "runtime" => "R",
                "serializer" => "text", "dependencies" => String[],
                "status" => "Completed", "class" => "String"),
        ], "build_log_20260102_000000_zzz.json")
        @test inspect_pipeline(pipeline_dir=pipe)[1]["runtime"] == "R"
        @test inspect_pipeline(pipeline_dir=pipe, which_log="20260101")[1]["runtime"] == "T"
    end

    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        mkpath(pipe)
        open(joinpath(pipe, "dag.json"), "w") do io
            JSON.print(io, [
                Dict("node_name" => "a", "depends" => String[]),
                Dict("node_name" => "b", "depends" => ["a"]),
            ])
        end
        rows = inspect_pipeline(pipeline_dir=pipe)
        @test [r["node"] for r in rows] == ["a", "b"]
        @test all(r -> r["status"] == "unbuilt", rows)
        @test rows[2]["dependencies"] == ["a"]
    end
end

@testset "frames" begin
    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        art = joinpath(tmp_dir, "a.txt"); write(art, "a")
        _write_log(pipe, [
            Dict("node" => "a", "path" => art, "runtime" => "T",
                "serializer" => "text", "dependencies" => String[],
                "status" => "Completed", "duration" => 1.5, "class" => "String"),
            Dict("node" => "b", "path" => art, "runtime" => "R",
                "serializer" => "json", "dependencies" => ["a"],
                "success" => true, "class" => "VDict"),
            Dict("node" => "c", "path" => art, "runtime" => "Python",
                "serializer" => "csv", "dependencies" => ["b"],
                "success" => "false", "class" => "DataFrame"),
        ], "build_log_20260101_000000_abc.json")
        rows = build_log_to_frame(pipeline_dir=pipe, which_log="20260101")
        @test [r["name"] for r in rows] == ["a", "b", "c"]
        @test rows[1]["duration"] == 1.5
        @test rows[3]["status"] == "SoftFailed"

        mkpath(joinpath(tmp_dir, "art"))
        artifact = joinpath(tmp_dir, "art", "artifact"); write(artifact, "x")
        open(joinpath(tmp_dir, "art", "warnings"), "w") do io
            JSON.print(io, ["late column", Dict("kind" => "NA", "message" => "3 NAs")])
        end
        _write_log(pipe, [
            Dict("node" => "bad", "path" => "/tmp/nonexistent",
                "runtime" => "T", "class" => "Error", "status" => "Errored",
                "error_code" => "NixError", "error_message" => "line1\nboom"),
            Dict("node" => "warned", "path" => artifact, "runtime" => "T",
                "class" => "DataFrame", "status" => "Completed", "warnings" => true),
        ], "build_log_20260103_000000_qqq.json")
        errs = collect_exceptions(pipeline_dir=pipe, which_log="20260103")
        @test sort([r["node"] for r in errs]) == ["bad", "warned", "warned"]
        bad = only([r for r in errs if r["node"] == "bad"])
        @test (bad["status"], bad["code"], bad["message"]) == ("Error", "NixError", "boom")

        # A soft failure whose message lives only in the VError artifact.
        verror = joinpath(tmp_dir, "err.json")
        open(verror, "w") do io
            JSON.print(io, Dict("type" => "VError", "code" => "RunError",
                "message" => "Error in lm.fit(x, y)"))
        end
        _write_log(pipe, [
            Dict("node" => "soft", "path" => verror, "runtime" => "R",
                "serializer" => "default", "dependencies" => String[],
                "status" => "SoftFailed", "class" => "VError"),
        ], "build_log_20260105_000000_art.json")
        errs = collect_exceptions(pipeline_dir=pipe, which_log="20260105")
        @test length(errs) == 1
        @test (errs[1]["node"], errs[1]["code"], errs[1]["message"]) ==
            ("soft", "RunError", "Error in lm.fit(x, y)")

        # Warnings sidecar found through a relative log path.
        mkpath(joinpath(tmp_dir, "data"))
        write(joinpath(tmp_dir, "data", "artifact"), "x")
        open(joinpath(tmp_dir, "data", "warnings"), "w") do io
            JSON.print(io, ["late column"])
        end
        _write_log(pipe, [
            Dict("node" => "a", "path" => "data/artifact", "runtime" => "T",
                "serializer" => "text", "dependencies" => String[],
                "status" => "Completed", "class" => "String", "warnings" => true),
        ], "build_log_20260106_000000_rel.json")
        errs = collect_exceptions(pipeline_dir=pipe, which_log="20260106")
        @test length(errs) == 1 && errs[1]["message"] == "late column"

        open(joinpath(pipe, "build_log_20260107_000000_lll.json"), "w") do io
            JSON.print(io, Dict("pipeline" => "demo", "nodes" => []))
        end
        logs = list_logs(pipeline_dir=pipe)
        @test logs[1]["filename"] == "build_log_20260107_000000_lll.json"
        @test logs[1]["pipeline"] == "demo"
    end
end

@testset "pipeline_overview parity" begin
    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        mkpath(pipe)
        art = joinpath(tmp_dir, "a.txt"); write(art, "a")
        verror = joinpath(tmp_dir, "err.json")
        open(verror, "w") do io
            JSON.print(io, Dict("type" => "VError", "code" => "RuntimeError",
                "message" => "boom"))
        end
        _write_log(pipe, [
            Dict("node" => "ok", "path" => art, "runtime" => "T",
                "serializer" => "text", "dependencies" => String[],
                "status" => "Completed", "class" => "String"),
            Dict("node" => "bad", "path" => verror, "runtime" => "T",
                "serializer" => "text", "dependencies" => String[],
                "status" => "Completed", "class" => "VError"),
            Dict("node" => "skip", "path" => art, "runtime" => "R",
                "serializer" => "json", "dependencies" => String[],
                "status" => "Skipped", "class" => "String"),
            Dict("node" => "soft", "path" => art, "runtime" => "Python",
                "serializer" => "csv", "dependencies" => String[],
                "status" => "SoftFailed", "class" => "String",
                "error_code" => "ValueError", "error_message" => "bad value"),
        ], "build_log_20260108_000000_ovw.json")

        rows = pipeline_overview(pipeline_dir=pipe, which_log="20260108")
        @test [r["name"] for r in rows] == ["bad", "soft", "ok", "skip"]
        @test [r["status"] for r in rows] == ["Errored", "Errored", "Built", "Skipped"]
        @test [r["class"] for r in rows] == ["Error", "Error", "String", "String"]
        @test [r["error_code"] for r in rows] ==
            ["RuntimeError", "ValueError", nothing, nothing]
        @test [r["error_message"] for r in rows] ==
            ["boom", "bad value", nothing, nothing]
        @test rows[1]["path"] === nothing

        @test [r["name"] for r in pipeline_overview(pipeline_dir=pipe, which_log="20260108", only="failed")] ==
            ["bad", "soft"]
        @test [r["name"] for r in pipeline_overview(pipeline_dir=pipe, which_log="20260108", only="built")] ==
            ["ok"]
        @test [r["name"] for r in pipeline_overview(pipeline_dir=pipe, which_log="20260108", only="unbuilt")] ==
            ["skip"]
        @test length(pipeline_overview(pipeline_dir=pipe, which_log="20260108", only="all")) == 4
        @test_throws ErrorException pipeline_overview(pipeline_dir=pipe, only="bad")
    end
end

@testset "graph helpers" begin
    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        mkpath(pipe)
        dag = [
            Dict("node_name" => "a", "depends" => String[]),
            Dict("node_name" => "b", "depends" => ["a"]),
            Dict("node_name" => "c", "depends" => ["a", "b"]),
        ]
        open(joinpath(pipe, "dag.json"), "w") do io
            JSON.print(io, dag)
        end
        @test pipeline_edges(pipeline_dir=pipe) == [["a", "b"], ["a", "c"], ["b", "c"]]
        @test "a" in pipeline_roots(pipeline_dir=pipe)
        @test pipeline_leaves(pipeline_dir=pipe) == ["c"]
        @test pipeline_depth(pipeline_dir=pipe) == 2
        @test pipeline_node_depths(pipeline_dir=pipe) == Dict("a" => 0, "b" => 1, "c" => 2)
        @test isempty(pipeline_cycles(pipeline_dir=pipe))
        @test isempty(pipeline_validate(pipeline_dir=pipe))
        @test occursin("digraph pipeline", pipeline_to_dot(pipeline_dir=pipe))
        @test occursin("graph LR", pipeline_to_mermaid(pipeline_dir=pipe))
    end
end

@testset "pipeline frames" begin
    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        art = joinpath(tmp_dir, "a.txt"); write(art, "a")
        _write_log(pipe, [
            Dict("node" => "a", "path" => art, "runtime" => "T",
                "serializer" => "text", "dependencies" => String[],
                "status" => "Completed", "class" => "String", "source" => "[1, 2]"),
            Dict("node" => "b", "path" => art, "runtime" => "R",
                "serializer" => "json", "dependencies" => ["a"],
                "status" => "Completed", "class" => "String", "script" => "train.R"),
            Dict("node" => "c", "path" => art, "runtime" => "Python",
                "serializer" => "csv", "dependencies" => ["b"],
                "status" => "Completed", "class" => "String"),
        ], "build_log_20260101_000000_abc.json")
        rows = pipeline_to_frame(pipeline_dir=pipe)
        @test [r["name"] for r in rows] == ["a", "b", "c"]
        @test [r["depth"] for r in rows] == [0, 1, 2]
        @test [r["command_type"] for r in rows] == ["command", "script", nothing]
        @test rows[2]["deps"] == ["a"]
        # Build logs never store these: always nothing, never faked.
        @test rows[1]["deserializer"] === nothing
        @test rows[1]["noop"] === nothing

        cfg = pipeline_config_to_frame(pipeline_dir=pipe)
        by_name = Dict(r["name"] => r for r in cfg)
        @test by_name["b"]["n_deps"] == 1
        @test by_name["a"]["n_deps"] == 0
        # Unknown provenance stays nothing (unknown, not zero).
        @test by_name["a"]["prov_serializer"] === nothing
        @test by_name["a"]["shell"] === nothing
        @test by_name["a"]["n_funcs"] === nothing
        @test by_name["a"]["n_deps_global"] === nothing
    end

    mktempdir() do tmp_dir
        pipe = joinpath(tmp_dir, "_pipeline")
        mkpath(pipe)
        open(joinpath(pipe, "dag.json"), "w") do io
            JSON.print(io, [
                Dict("node_name" => "a", "depends" => String[]),
                Dict("node_name" => "b", "depends" => ["a"]),
            ])
        end
        rows = pipeline_to_frame(pipeline_dir=pipe)
        @test [r["name"] for r in rows] == ["a", "b"]
        @test [r["depth"] for r in rows] == [0, 1]
        @test rows[1]["runtime"] === nothing
        @test rows[1]["command_type"] === nothing
        cfg = pipeline_config_to_frame(pipeline_dir=pipe)
        @test cfg[2]["n_deps"] == 1
        @test cfg[1]["serializer"] === nothing
    end
end

@testset "Runtime Contract Verification (Stage 5)" begin
    ev = verify_object(
        Dict("coef" => [1.0, 2.0]),
        Dict(
            "has_coef" => o -> haskey(o, "coef"),
            "two_params" => o -> Dict("passed" => length(o["coef"]) == 2, "message" => "ok", "expected" => 2, "actual" => length(o["coef"])),
        );
        node = "fit_jl",
        packages = ["nonexistent_tlang_test_pkg"],
    )
    @test ev["schema_version"] == "1.0"
    @test ev["node"] == "fit_jl"
    @test ev["status"] == "pass"
    @test ev["authority"] == "runtime_verified"
    @test ev["trust"]["runtime"] == "Julia"
    @test ev["trust"]["packages"]["nonexistent_tlang_test_pkg"] == "unknown"

    ev_fail = verify_object(
        Dict{String, Any}(),
        Dict("ok" => _ -> true, "boom" => _ -> error("broken"));
        node = "m",
        policy = "warn",
    )
    @test ev_fail["status"] == "fail"
    @test ev_fail["policy"] == "warn"
    @test ev_fail["authority"] == "runtime_verified"
    @test occursin("broken", ev_fail["output"]["verification"]["checks"][1]["message"])

    called = Ref(false)
    ev_assume = verify_object(
        nothing,
        Dict("c" => _ -> (called[] = true; false));
        policy = "assume",
    )
    @test !called[]
    @test ev_assume["status"] == "unverified"
    @test ev_assume["authority"] == "assumed"
    @test isempty(ev_assume["output"]["verification"]["checks"])

    @test_throws ErrorException verify_object(nothing, Dict{String, Function}(); policy = "bogus")

    mktempdir() do tmp_dir
        path = joinpath(tmp_dir, "evidence.json")
        write_evidence(ev, path)
        loaded = read_evidence(path)
        @test loaded["status"] == "pass"
        @test loaded["node"] == "fit_jl"
        @test loaded["authority"] == "runtime_verified"

        bad_path = joinpath(tmp_dir, "bad.json")
        write(bad_path, "[1, 2, 3]\n")
        @test_throws ErrorException read_evidence(bad_path)
    end

    ev_empty = verify_object(nothing, Dict{String, Function}(); node = "empty")
    @test ev_empty["status"] == "unverified"
    @test ev_empty["authority"] == "assumed"
    @test isempty(ev_empty["output"]["verification"]["checks"])

    ev_edge = verify_object(
        nothing,
        Dict{String, Any}("not_fn" => 123, "bad_ret" => _ -> 42);
        node = "edge",
        packages = ["JSON"],
        contract = Dict("schema_version" => "1.0", "name" => "model_c"),
    )
    @test ev_edge["status"] == "fail"
    edge_by_name = Dict(c["name"] => c for c in ev_edge["output"]["verification"]["checks"])
    @test occursin("not callable", edge_by_name["not_fn"]["message"])
    @test occursin("unsupported type", edge_by_name["bad_ret"]["message"])
    @test ev_edge["output"]["contract"]["name"] == "model_c"
    @test ev_edge["trust"]["packages"]["JSON"] != "unknown"
end
