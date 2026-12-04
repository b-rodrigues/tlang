(* tests/package_manager/test_package_manager.ml *)
(* Tests for the package management scaffolding system *)

let run_tests pass_count fail_count _failures _eval_string eval_string_env _test =
  (* --- Helper for package_manager-specific tests --- *)
  let test_pm name check =
    if check () then begin
      incr pass_count;
      Printf.printf "  SUCCESS %s\n" name
    end else begin
      incr fail_count;
      Printf.printf "  FAILURE %s\n" name
    end
  in

  (* ===================================================== *)
  Printf.printf "Package Manager — Name validation:\n";

  test_pm "valid lowercase name" (fun () ->
    Package_types.validate_name "my-package" = Ok "my-package");

  test_pm "valid with underscores" (fun () ->
    Package_types.validate_name "my_package" = Ok "my_package");

  test_pm "valid with digits" (fun () ->
    Package_types.validate_name "pkg2" = Ok "pkg2");

  test_pm "reject uppercase" (fun () ->
    match Package_types.validate_name "MyPackage" with Error _ -> true | Ok _ -> false);

  test_pm "reject starting with hyphen" (fun () ->
    match Package_types.validate_name "-bad" with Error _ -> true | Ok _ -> false);

  test_pm "reject empty" (fun () ->
    match Package_types.validate_name "" with Error _ -> true | Ok _ -> false);

  test_pm "reject special characters" (fun () ->
    match Package_types.validate_name "my@pkg" with Error _ -> true | Ok _ -> false);

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Template engine:\n";

  test_pm "substitute single variable" (fun () ->
    Template_engine.substitute [("name", "foo")] "Hello {{name}}!" = "Hello foo!");

  test_pm "substitute multiple variables" (fun () ->
    Template_engine.substitute [("a", "1"); ("b", "2")] "{{a}}+{{b}}" = "1+2");

  test_pm "leave unknown variables" (fun () ->
    Template_engine.substitute [] "{{unknown}}" = "{{unknown}}");

  test_pm "handle empty template" (fun () ->
    Template_engine.substitute [("x", "y")] "" = "");

  test_pm "handle no variables in template" (fun () ->
    Template_engine.substitute [("x", "y")] "no vars here" = "no vars here");

  test_pm "handle spaces around variable name" (fun () ->
    Template_engine.substitute [("name", "T")] "{{ name }}" = "T");

  test_pm "handle unclosed braces" (fun () ->
    Template_engine.substitute [("x", "y")] "{{x" = "{{x");

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — TOML parsing:\n";

  let basic_toml = {|
[package]
name = "test-pkg"
version = "1.0.0"
description = "A test package"
authors = ["Alice <alice@example.com>"]
license = "MIT"

[dependencies]

[t]
min_version = "0.51.0"
|} in

  test_pm "parse valid DESCRIPTION.toml" (fun () ->
    match Toml_parser.parse_description_toml basic_toml with
    | Ok cfg -> cfg.name = "test-pkg" && cfg.version = "1.0.0"
                && cfg.license = "MIT" && cfg.min_t_version = "0.51.0"
    | Error _ -> false);

  test_pm "parse authors list" (fun () ->
    match Toml_parser.parse_description_toml basic_toml with
    | Ok cfg -> cfg.authors = ["Alice <alice@example.com>"]
    | Error _ -> false);

  test_pm "missing name gives error" (fun () ->
    let bad_toml = "[package]\nversion = \"1.0.0\"\n" in
    match Toml_parser.parse_description_toml bad_toml with
    | Error _ -> true | Ok _ -> false);

  test_pm "invalid TOML syntax gives error" (fun () ->
    match Toml_parser.parse_description_toml "this is not [toml\n" with
    | Error _ -> true | Ok _ -> false);

  let dep_toml = {|
[package]
name = "with-deps"
version = "0.2.0"

[dependencies]
stats = { git = "https://github.com/t-lang/stats", tag = "v0.51.0" }

[t]
min_version = "0.51.0"
|} in

  test_pm "parse dependencies" (fun () ->
    match Toml_parser.parse_description_toml dep_toml with
    | Ok cfg ->
      (match cfg.dependencies with
       | [dep] -> dep.dep_name = "stats"
                  && dep.git_url = "https://github.com/t-lang/stats"
                  && dep.tag = "v0.51.0"
       | _ -> false)
    | Error _ -> false);

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Debug subshell guards:\n";

  test_pm "R debug startup blocks package manager functions" (fun () ->
    let content = Read_node.r_debug_startup_content () in
    Test_helpers.contains content "install.packages <- function"
    && Test_helpers.contains content "update.packages <- function"
    && Test_helpers.contains content "remove.packages <- function"
    && Test_helpers.contains content "tproject.toml");

  test_pm "Julia debug startup blocks Pkg mutations" (fun () ->
    let content = Read_node.julia_debug_startup_content None in
    Test_helpers.contains content "module _TlangGuardPkg"
    && Test_helpers.contains content "using Pkg"
    && Test_helpers.contains content "Base.loaded_modules[_tlang_pkg_id] = _TlangGuardPkg"
    && Test_helpers.contains content "add(args...; kwargs...) = error"
    && Test_helpers.contains content "rm(args...; kwargs...) = error"
    && Test_helpers.contains content "update(args...; kwargs...) = error"
    && Test_helpers.contains content "develop(args...; kwargs...) = error"
    && Test_helpers.contains content "tproject.toml");

  test_pm "Python debug guard shims are created project-locally" (fun () ->
    let temp_root =
      Filename.concat (Filename.get_temp_dir_name ())
        (Printf.sprintf "tlang-python-guard-%06x" (Random.bits ()))
    in
    Unix.mkdir temp_root 0o755;
    let guards = Read_node.prepare_python_debug_guards temp_root in
    let expected_shims =
      List.for_all
        (fun tool -> Sys.file_exists (Filename.concat guards.bin_dir tool))
        Read_node.python_package_manager_shim_names
    in
    let pip_module = Sys.file_exists (Filename.concat guards.python_dir "pip.py") in
    let project_local =
      Test_helpers.contains guards.root_dir temp_root
      && Test_helpers.contains guards.bin_dir guards.root_dir
      && Test_helpers.contains guards.python_dir guards.root_dir
    in
    Read_node.remove_path_recursively temp_root;
    expected_shims && pip_module && project_local && not (Sys.file_exists temp_root));

  let project_toml = {|
[project]
name = "my-project"
description = "Test project"

[dependencies]

[r-dependencies]
packages = ["dplyr", "tidyr"]

[py-dependencies]
version = "python310"
packages = ["pandas"]

[visualization-tool]
command = "xdg-open"

[t]
min_version = "0.51.0"
|} in

  let project_tools_toml = {|
[project]
name = "tools-project"
description = "Project with tools only"

[dependencies]

[r-dependencies]
packages = []

[py-dependencies]
version = "python314"
packages = []

[additional-tools]
packages = ["quarto"]

[latex]
packages = ["scheme-small"]

[t]
min_version = "0.51.0"
|} in

  test_pm "parse valid tproject.toml" (fun () ->
    match Toml_parser.parse_tproject_toml project_toml with
    | Ok cfg -> cfg.proj_name = "my-project"
                && cfg.proj_description = "Test project"
                && cfg.proj_r_dependencies = ["dplyr"; "tidyr"]
                && cfg.proj_py_version = "python310"
                && cfg.proj_py_resolver = "nixpkgs"
                && cfg.proj_visualization_tool = "xdg-open"
                && cfg.proj_py_dependencies = ["pandas"]
    | Error _ -> false);

  test_pm "parse uv Python resolver without duplicated packages" (fun () ->
    let uv_toml = {|
[project]
name = "uv-project"

[py-dependencies]
version = "python314"
resolver = "uv"
workspace = "python"
|} in
    match Toml_parser.parse_tproject_toml uv_toml with
    | Ok cfg ->
        cfg.proj_py_resolver = "uv"
        && cfg.proj_py_workspace = "python"
        && cfg.proj_py_dependencies = []
    | Error _ -> false);

  test_pm "reject uv Python resolver with tproject packages" (fun () ->
    let uv_toml = {|
[project]
name = "uv-project"

[py-dependencies]
version = "python314"
resolver = "uv"
packages = ["pandas"]
|} in
    match Toml_parser.parse_tproject_toml uv_toml with
    | Ok _ -> false
    | Error msg ->
        Test_helpers.contains msg "[py-dependencies].packages cannot be used");

  test_pm "infer py_version from requires-python ==3.12" (fun () ->
    match Toml_parser.infer_py_version_from_requires_python "==3.12" with
    | Ok v -> v = "python312"
    | Error _ -> false);

  test_pm "infer py_version from requires-python ~=3.10" (fun () ->
    match Toml_parser.infer_py_version_from_requires_python "~=3.10" with
    | Ok v -> v = "python310"
    | Error _ -> false);

  test_pm "infer py_version from requires-python ==3.11.*" (fun () ->
    match Toml_parser.infer_py_version_from_requires_python "==3.11.*" with
    | Ok v -> v = "python311"
    | Error _ -> false);

  test_pm "infer py_version from requires-python >=3.12,<3.13" (fun () ->
    match Toml_parser.infer_py_version_from_requires_python ">=3.12,<3.13" with
    | Ok v -> v = "python312"
    | Error _ -> false);

  test_pm "reject open-ended requires-python >=3.12" (fun () ->
    match Toml_parser.infer_py_version_from_requires_python ">=3.12" with
    | Error _ -> true
    | Ok _ -> false);

  test_pm "reject multi-minor requires-python >=3.10,<3.13" (fun () ->
    match Toml_parser.infer_py_version_from_requires_python ">=3.10,<3.13" with
    | Error _ -> true
    | Ok _ -> false);

  test_pm "reject unparseable requires-python" (fun () ->
    match Toml_parser.infer_py_version_from_requires_python "not-a-version" with
    | Error _ -> true
    | Ok _ -> false);

  test_pm "parse git R package from [r-dependencies] inline table" (fun () ->
    let toml = {|
[project]
name = "test"

[r-dependencies]
packages = ["dplyr"]
myPkg = { git = "https://github.com/user/myPkg", rev = "abc1234def5678" }
|} in
    match Toml_parser.parse_tproject_toml toml with
    | Ok cfg ->
        List.length cfg.proj_r_git_dependencies = 1
        && (List.hd cfg.proj_r_git_dependencies).rgd_name = "myPkg"
        && (List.hd cfg.proj_r_git_dependencies).rgd_git_url = "https://github.com/user/myPkg"
        && (List.hd cfg.proj_r_git_dependencies).rgd_rev = "abc1234def5678"
        && cfg.proj_r_dependencies = ["dplyr"]
    | Error _ -> false);

  test_pm "entries without 'rev' key are silently skipped" (fun () ->
    let toml = {|
[project]
name = "test"

[r-dependencies]
badPkg = { git = "https://github.com/user/bad" }
packages = []
|} in
    match Toml_parser.parse_tproject_toml toml with
    | Ok cfg -> cfg.proj_r_git_dependencies = []
    | Error _ -> false);

  test_pm "pipeline record_source defaults to true and round-trips" (fun () ->
    let base = {|
[project]
name = "test"
|} in
    let off = base ^ "\n[pipeline]\nrecord_source = false\n" in
    let bad = base ^ "\n[pipeline]\nrecord_source = \"false\"\n" in
    match Toml_parser.parse_tproject_toml base, Toml_parser.parse_tproject_toml off with
    | Ok default_cfg, Ok off_cfg ->
        default_cfg.Package_types.proj_record_source
        && not off_cfg.Package_types.proj_record_source
        && Test_helpers.contains (Toml_parser.serialize_tproject_toml off_cfg) "record_source = false"
        && not (Test_helpers.contains (Toml_parser.serialize_tproject_toml default_cfg) "record_source")
        && (match Toml_parser.parse_tproject_toml bad with
            | Error _ -> true
            | Ok _ -> false)
    | _ -> false);

  test_pm "nix_generator includes buildRPackage + fetchGit for git R deps" (fun () ->
    let pkg : Package_types.r_git_dependency =
      { rgd_name = "myPkg"; rgd_git_url = "https://github.com/user/myPkg"; rgd_rev = "abc1234def5678"; rgd_cran_inputs = []; rgd_git_inputs = []; rgd_subdir = None }
    in
    let nix = Nix_generator.generate_project_flake
      ~project_name:"test" ~nixpkgs_date:"2024-01-01" ~t_version:"0.54.0"
      ~uv2nix_commit:"dummy" ~deps:[] ~r_git_deps:[pkg] () in
    Test_helpers.contains nix "buildRPackage"
    && Test_helpers.contains nix "abc1234def5678"
    && Test_helpers.contains nix "https://github.com/user/myPkg"
    && Test_helpers.contains nix "pname = \"myPkg\""
    && Test_helpers.contains nix "rGitPkgs = builtins.attrValues rGitPkgSet;"
    && Test_helpers.contains nix "] ++ rGitPkgs;");

  test_pm "nix_generator escapes Nix interpolation in git R dep strings" (fun () ->
    let evil = "${builtins.abort \"pwned\"}" in
    let pkg : Package_types.r_git_dependency =
      { rgd_name = "evilPkg"; rgd_git_url = "https://example.com/" ^ evil; rgd_rev = "abc1234def5678"; rgd_cran_inputs = []; rgd_git_inputs = []; rgd_subdir = None }
    in
    let nix = Nix_generator.generate_project_flake
      ~project_name:"test" ~nixpkgs_date:"2024-01-01" ~t_version:"0.54.0"
      ~uv2nix_commit:"dummy" ~deps:[] ~r_git_deps:[pkg] () in
    Test_helpers.contains nix "\\${builtins.abort"
    && not (Test_helpers.contains nix evil));

  test_pm "nix_generator deduplicates duplicate git R deps by name" (fun () ->
    let pkg1 : Package_types.r_git_dependency =
      { rgd_name = "myPkg"; rgd_git_url = "https://github.com/user/myPkg"; rgd_rev = "abc1234def5678"; rgd_cran_inputs = []; rgd_git_inputs = []; rgd_subdir = None }
    in
    let pkg2 : Package_types.r_git_dependency =
      { rgd_name = "myPkg"; rgd_git_url = "https://github.com/user/myPkg2"; rgd_rev = "xyz9876"; rgd_cran_inputs = []; rgd_git_inputs = []; rgd_subdir = None }
    in
    let nix = Nix_generator.generate_project_flake
      ~project_name:"test" ~nixpkgs_date:"2024-01-01" ~t_version:"0.54.0"
      ~uv2nix_commit:"dummy" ~deps:[] ~r_git_deps:[pkg1; pkg2] () in
    let occurrences s sub =
      let sub_len = String.length sub in
      let s_len = String.length s in
      let rec count idx acc =
        if idx > s_len - sub_len then acc
        else if String.sub s idx sub_len = sub then count (idx + 1) (acc + 1)
        else count (idx + 1) acc
      in
      count 0 0
    in
    occurrences nix "myPkg = pkgs.rPackages.buildRPackage" = 1
  );

  (* Both generators must resolve the JPMML tools to the jars shipped in
     t-lang: a nixpkgs Maven build would drift and break an unchanged project.
     Both names must also stay out of the nixpkgs `additionalTools` list. *)
  let check_pmml_tools nix =
    Test_helpers.contains nix "writeShellScriptBin \"jpmml-statsmodels\""
    && Test_helpers.contains nix "writeShellScriptBin \"jpmml-evaluator\""
    && Test_helpers.contains nix "share/java/jpmml-statsmodels.jar"
    && Test_helpers.contains nix "share/java/jpmml-evaluator.jar"
    && Test_helpers.contains nix "export T_JPMML_STATSMODELS_JAR="
    && Test_helpers.contains nix "export T_JPMML_EVALUATOR_JAR="
    && Test_helpers.contains nix "++ [ jpmml-statsmodels jpmml-evaluator ]"
    && Test_helpers.contains nix "          jre\n"
    && not (Test_helpers.contains nix "          jpmml-statsmodels\n")
    && not (Test_helpers.contains nix "          jpmml-evaluator\n")
  in
  test_pm "nix_generator: project flake wires PMML tools to the t-lang jars" (fun () ->
    check_pmml_tools
      (Nix_generator.generate_project_flake
         ~project_name:"test" ~nixpkgs_date:"2024-01-01" ~t_version:"0.54.0"
         ~uv2nix_commit:"dummy" ~deps:[]
         ~additional_tools:["jpmml-statsmodels"; "jpmml-evaluator"; "jre"] ()));
  test_pm "nix_generator: package flake wires PMML tools to the t-lang jars" (fun () ->
    check_pmml_tools
      (Nix_generator.generate_package_flake
         ~package_name:"mypkg" ~package_version:"0.1.0" ~nixpkgs_date:"2024-01-01"
         ~t_version:"0.54.0" ~deps:[]
         ~additional_tools:["jpmml-statsmodels"; "jpmml-evaluator"; "jre"] ()));

  test_pm "format project sync message reports T, R, and Python counts" (fun () ->
    match Toml_parser.parse_tproject_toml project_toml with
    | Ok cfg ->
        Update_manager.format_project_sync_message cfg
        = "Syncing 0 T dependencies, 2 R dependencies, 1 Python dependency and 0 Julia dependencies from tproject.toml → flake.nix...\n"
    | Error _ -> false);

  test_pm "format no-T dependency message includes R and Python counts" (fun () ->
    match Toml_parser.parse_tproject_toml project_toml with
    | Ok cfg ->
        Update_manager.format_no_t_project_dependencies_message "tproject.toml" cfg
        = "No T package dependencies declared in tproject.toml; project defines 2 R dependencies and 1 Python dependency.\n"
    | Error _ -> false);

  test_pm "format project sync message includes additional tools and latex packages" (fun () ->
    match Toml_parser.parse_tproject_toml project_tools_toml with
    | Ok cfg ->
        Update_manager.format_project_sync_message cfg
        = "Syncing 0 T dependencies, 0 R dependencies, 0 Python dependencies, 0 Julia dependencies, 1 additional tool and 1 LaTeX package from tproject.toml → flake.nix...\n"
    | Error _ -> false);

  test_pm "format no-T dependency message includes tools-only project config" (fun () ->
    match Toml_parser.parse_tproject_toml project_tools_toml with
    | Ok cfg ->
        Update_manager.format_no_t_project_dependencies_message "tproject.toml" cfg
        = "No T package dependencies declared in tproject.toml; project defines 1 additional tool and 1 LaTeX package.\n"
    | Error _ -> false);

  test_pm "serialize and re-parse package config" (fun () ->
    let cfg = Package_types.default_package_config "roundtrip" in
    let toml_str = Toml_parser.serialize_description_toml cfg in
    match Toml_parser.parse_description_toml toml_str with
    | Ok cfg2 -> cfg2.name = "roundtrip" && cfg2.version = "0.1.0"
    | Error _ -> false);

  test_pm "serialize and re-parse project config" (fun () ->
    let cfg0 = Package_types.default_project_config "roundtrip-proj" in
    let cfg = { cfg0 with proj_r_dependencies = ["foo"]; proj_py_dependencies = ["bar"]; proj_visualization_tool = "imv" } in
    let toml_str = Toml_parser.serialize_tproject_toml cfg in
    match Toml_parser.parse_tproject_toml toml_str with
    | Ok cfg2 -> cfg2.proj_name = "roundtrip-proj" 
                 && cfg2.proj_r_dependencies = ["foo"]
                 && cfg2.proj_visualization_tool = "imv"
                 && cfg2.proj_py_dependencies = ["bar"]
    | Error _ -> false);

  test_pm "analyze missing ONNX pipeline dependencies" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        model = node(command = <{ 1 }>, runtime = Python, serializer = ^onnx)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "onnx-proj" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_py_deps = ["onnxruntime"; "skl2onnx"]
        && analysis.missing_additional_tools = []
        && analysis.reasons = ["node `model` uses `onnx` with runtime `Python`"]
    | _ -> false);

  test_pm "analyze missing Julia ONNX pipeline dependencies" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        model = node(command = <{ 1 }>, runtime = Julia, deserializer = ^onnx)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "onnx-julia-proj" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_julia_deps = ["JSON"; "ONNX"; "ONNXRunTime"]
        && analysis.reasons = [
          "node `model` usage discovery";
          "node `model` uses `onnx` with runtime `Julia`"
        ]
    | _ -> false);

  test_pm "analyze missing Julia ONNX writer dependencies" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        model = node(command = <{ 1 }>, runtime = Julia, serializer = ^onnx)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "onnx-julia-writer-proj" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_julia_deps = ["JSON"; "ONNX"; "ONNXRunTime"]
        && List.mem "node `model` uses `onnx` with runtime `Julia`" analysis.reasons
    | _ -> false);

  test_pm "analyze built-in serializer dependencies explicitly" (fun () ->
    let expected_r =
      [ "arrow"; "jsonlite"; "knitr"; "rmarkdown" ]
    in
    let expected_py =
      [ "ipykernel"; "nbclient"; "nbformat"; "numpy"; "pandas"; "pyarrow"; "pyyaml"; "scikit-learn"; "scipy"; "sklearn2pmml"; "statsmodels" ]
    in
    let expected_tools = [ "jpmml-evaluator"; "jre"; "quarto"; "which" ] in
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = node(command = <{ 1 }>, runtime = R, serializer = ^json)
        b = node(command = <{ 1 }>, runtime = Python, serializer = ^csv)
        c = node(command = <{ 1 }>, runtime = R, serializer = ^ipc)
        d = node(command = <{ 1 }>, runtime = Python, serializer = ^pmml)
        e = node(script = "report.qmd")
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "serializer-proj" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = expected_r
        && analysis.missing_py_deps = expected_py
        && analysis.missing_additional_tools = expected_tools
    | _ -> false);

  test_pm "R code discovery keeps baseline requirements when ggplot2 is absent" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          1 + 1
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "plot-discovery-r" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["jsonlite"]
        && analysis.reasons = ["node `a` usage discovery"]
    | _ -> false);

  test_pm "roxygen importFrom discovers the package" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          #' clean_raw_data Cleans the raw data
          #'
          #' @importFrom dplyr mutate filter
          clean_raw_data <- function(raw_data) {
            mutate(raw_data, x = 1)
          }
          clean_raw_data
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "roxygen-discovery" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["dplyr"; "jsonlite"]
        && analysis.reasons = ["node `a` usage discovery"]
    | _ -> false);

  test_pm "roxygen import discovers several packages" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          #' @import dplyr tidyr
          1 + 1
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "roxygen-import" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["dplyr"; "jsonlite"; "tidyr"]
    | _ -> false);

  test_pm "library call discovers any package" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          library(tidyr)
          1 + 1
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "library-discovery" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["jsonlite"; "tidyr"]
    | _ -> false);

  test_pm "namespaced pkg::fun discovers the package" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          dplyr::mutate(data.frame(x = 1), y = 2)
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "ns-discovery" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["dplyr"; "jsonlite"]
    | _ -> false);

  test_pm "base packages are never required" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          library(stats)
          stats::median(c(1, 2))
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "base-discovery" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["jsonlite"]
    | _ -> false);

  test_pm "tlang companion is never required" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          library(tlang)
          "ok"
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "tlang-discovery" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["jsonlite"]
    | _ -> false);

  test_pm "tlang namespaced use is never required" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          tlang::pipeline_nodes()
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "tlang-ns-discovery" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["jsonlite"]
    | _ -> false);

  test_pm "requireNamespace quoted prompts for package" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          if (!requireNamespace("dplyr", quietly = TRUE)) stop("need dplyr")
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "reqns-quoted" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["dplyr"; "jsonlite"]
    | _ -> false);

  test_pm "requireNamespace unquoted prompts for package" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          requireNamespace(dplyr)
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "reqns-plain" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["dplyr"; "jsonlite"]
    | _ -> false);

  test_pm "loadNamespace quoted prompts for package" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          loadNamespace('dplyr')
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "loadns-quoted" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["dplyr"; "jsonlite"]
    | _ -> false);

  test_pm "short pkg::fun prompts for package" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          hu::fun()
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "short-ns" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["hu"; "jsonlite"]
    | _ -> false);

  test_pm "names in comments cause no prompt" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          1 + 1
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline _ ->
        (* End-to-end: comment text with call names reaches no collector. *)
        let code = "# library(tidyr)\n1 + 1 # requireNamespace(\"dplyr\") # loadNamespace(dplyr)\n" in
        let req = Pipeline_dependency_requirements.scan_code_requirements ~node_name:"a" ~runtime:"R" code in
        req.r_deps = Pipeline_dependency_requirements.String_set.empty
    | _ -> false);

  test_pm "library and :: in strings cause no prompt" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          msg <- "see dplyr::mutate"
          1 + 1
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "string-discovery" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["jsonlite"]
    | _ -> false);

  test_pm "requireNamespace in string or comment causes no prompt" (fun () ->
    let cleaned_s = Pipeline_dependency_requirements.strip_r_strings_and_comments "msg <- \"requireNamespace(dplyr)\"\n" in
    let cleaned_c = Pipeline_dependency_requirements.strip_r_strings_and_comments "# requireNamespace(\"dplyr\")\n1 + 1\n" in
    (not (String.contains cleaned_s '"'))
    && (not (String.contains cleaned_c '#'))
    && (try ignore (Str.search_forward (Str.regexp "requireNamespace") cleaned_s 0); false with Not_found -> true)
    && (try ignore (Str.search_forward (Str.regexp "requireNamespace") cleaned_c 0); false with Not_found -> true));

  test_pm "ggplot2 discovery still works" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = rn(command = <{
          library(ggplot2)
          ggplot(data.frame(x = 1), aes(x, y)) + geom_point()
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "ggplot-discovery" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_r_deps = ["ggplot2"; "jsonlite"]
    | _ -> false);

  test_pm "matplotlib discovery does not force pandas" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = pyn(command = <{
          import matplotlib.pyplot as plt
          fig, ax = plt.subplots()
          ax.plot([1, 2], [3, 4])
          fig
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "plot-discovery-py" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_py_deps = ["cloudpickle"; "matplotlib"]
        && analysis.reasons = ["node `a` usage discovery"]
    | _ -> false);

  test_pm "plotnine discovery adds plotnine and pandas" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = pyn(command = <{
          from plotnine import ggplot, aes, geom_point
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "plotnine-discovery-py" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_py_deps = ["cloudpickle"; "pandas"; "plotnine"]
        && analysis.reasons = ["node `a` usage discovery"]
    | _ -> false);

  test_pm "Julia plot discovery adds plotting packages" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        a = node(runtime = Julia, command = <{
          using TidierPlots
          import Plots
          using Makie
          import CairoMakie
        }>)
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "plot-discovery-jl" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        analysis.missing_julia_deps = ["CairoMakie"; "JSON"; "Makie"; "Plots"; "TidierPlots"]
        && analysis.reasons = ["node `a` usage discovery"]
    | _ -> false);

  test_pm "auto-add pipeline dependencies via env var" (fun () ->
    Random.self_init ();
    let base_dir =
      Filename.concat
        (Filename.get_temp_dir_name ())
        (Printf.sprintf "tlang-pipeline-auto-add-%d-%06d" (Unix.getpid ()) (Random.int 1_000_000))
    in
    let old_cwd = Sys.getcwd () in
    let old_env = Sys.getenv_opt "TLANG_AUTO_ADD_PIPELINE_DEPS" in
    let restore_env () =
      match old_env with
      | Some v -> Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" v
      | None -> Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" ""
    in
    let cleanup () =
      restore_env ();
      Sys.chdir old_cwd;
      let rec remove_path path =
        if Sys.file_exists path then
          if Sys.is_directory path then begin
            Sys.readdir path |> Array.iter (fun name -> remove_path (Filename.concat path name));
            Unix.rmdir path
          end else
            Sys.remove path
      in
      remove_path base_dir
    in
    Fun.protect
      ~finally:cleanup
      (fun () ->
        Unix.mkdir base_dir 0o755;
        let tproject_path = Filename.concat base_dir "tproject.toml" in
        let oc = open_out tproject_path in
        output_string oc (Toml_parser.serialize_tproject_toml (Package_types.default_project_config "auto-add-proj"));
        close_out oc;
        Sys.chdir base_dir;
        Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" "1";
        match fst (eval_string_env {|
          p = pipeline {
            model = node(command = <{ 1 }>, runtime = Python, serializer = ^onnx)
          }
          populate_pipeline(p)
        |} (Packages.init_env ())) with
         | Ast.VError { code = StructuralError; message; _ } ->
             (match Toml_parser.parse_tproject_toml
                      (let ic = open_in tproject_path in
                      Fun.protect ~finally:(fun () -> close_in_noerr ic)
                        (fun () -> really_input_string ic (in_channel_length ic))) with
             | Ok cfg ->
                 let contains sub =
                   try ignore (Str.search_forward (Str.regexp_string sub) message 0); true
                   with Not_found -> false
                 in
                 cfg.proj_py_dependencies = ["onnxruntime"; "skl2onnx"]
                 && contains "Updated "
                 && contains "leave the current shell"
                 && contains "t update"
                  && contains "nix develop"
              | Error _ -> false)
         | _ -> false));

  (* TLANG_ASSUME_YES takes the same update path as an interactive `y`,
     including through the non-interactive gate (which never reaches the
     prompt). stdin state is irrelevant either way. *)
  test_pm "assume-yes updates tproject without prompting" (fun () ->
    Random.self_init ();
    let base_dir =
      Filename.concat
        (Filename.get_temp_dir_name ())
        (Printf.sprintf "tlang-pipeline-assume-yes-%d-%06d" (Unix.getpid ()) (Random.int 1_000_000))
    in
    let old_cwd = Sys.getcwd () in
    let old_yes = Sys.getenv_opt "TLANG_ASSUME_YES" in
    let old_no = Sys.getenv_opt "TLANG_NO_PROMPT" in
    let old_auto = Sys.getenv_opt "TLANG_AUTO_ADD_PIPELINE_DEPS" in
    let restore_env () =
      (match old_yes with
       | Some v -> Unix.putenv "TLANG_ASSUME_YES" v
       | None -> Unix.putenv "TLANG_ASSUME_YES" "");
      (match old_no with
       | Some v -> Unix.putenv "TLANG_NO_PROMPT" v
       | None -> Unix.putenv "TLANG_NO_PROMPT" "");
      (match old_auto with
       | Some v -> Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" v
       | None -> Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" "")
    in
    let cleanup () =
      restore_env ();
      Sys.chdir old_cwd;
      let rec remove_path path =
        if Sys.file_exists path then
          if Sys.is_directory path then begin
            Sys.readdir path |> Array.iter (fun name -> remove_path (Filename.concat path name));
            Unix.rmdir path
          end else
            Sys.remove path
      in
      remove_path base_dir
    in
    Fun.protect
      ~finally:cleanup
      (fun () ->
        Unix.mkdir base_dir 0o755;
        let tproject_path = Filename.concat base_dir "tproject.toml" in
        let oc = open_out tproject_path in
        output_string oc (Toml_parser.serialize_tproject_toml (Package_types.default_project_config "assume-yes-proj"));
        close_out oc;
        Sys.chdir base_dir;
        Unix.putenv "TLANG_ASSUME_YES" "1";
        Unix.putenv "TLANG_NO_PROMPT" "";
        Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" "";
        match fst (eval_string_env {|
          p = pipeline {
            model = node(command = <{ 1 }>, runtime = Python, serializer = ^onnx)
          }
          populate_pipeline(p)
        |} (Packages.init_env ())) with
         | Ast.VError { code = StructuralError; message; _ } ->
             (match Toml_parser.parse_tproject_toml
                      (let ic = open_in tproject_path in
                      Fun.protect ~finally:(fun () -> close_in_noerr ic)
                        (fun () -> really_input_string ic (in_channel_length ic))) with
             | Ok cfg ->
                 let contains sub =
                   try ignore (Str.search_forward (Str.regexp_string sub) message 0); true
                   with Not_found -> false
                 in
                 cfg.proj_py_dependencies = ["onnxruntime"; "skl2onnx"]
                 && contains "Updated "
                 && contains "leave the current shell"
              | Error _ -> false)
         | _ -> false));

  (* When both flags are set, the explicit decline wins: nothing is
     written, even though ASSUME_YES would otherwise update. *)
  test_pm "TLANG_NO_PROMPT wins over TLANG_ASSUME_YES" (fun () ->
    Random.self_init ();
    let base_dir =
      Filename.concat
        (Filename.get_temp_dir_name ())
        (Printf.sprintf "tlang-pipeline-no-prompt-wins-%d-%06d" (Unix.getpid ()) (Random.int 1_000_000))
    in
    let old_cwd = Sys.getcwd () in
    let old_yes = Sys.getenv_opt "TLANG_ASSUME_YES" in
    let old_no = Sys.getenv_opt "TLANG_NO_PROMPT" in
    let restore_env () =
      (match old_yes with
       | Some v -> Unix.putenv "TLANG_ASSUME_YES" v
       | None -> Unix.putenv "TLANG_ASSUME_YES" "");
      (match old_no with
       | Some v -> Unix.putenv "TLANG_NO_PROMPT" v
       | None -> Unix.putenv "TLANG_NO_PROMPT" "")
    in
    let cleanup () =
      restore_env ();
      Sys.chdir old_cwd;
      let rec remove_path path =
        if Sys.file_exists path then
          if Sys.is_directory path then begin
            Sys.readdir path |> Array.iter (fun name -> remove_path (Filename.concat path name));
            Unix.rmdir path
          end else
            Sys.remove path
      in
      remove_path base_dir
    in
    Fun.protect
      ~finally:cleanup
      (fun () ->
        Unix.mkdir base_dir 0o755;
        let tproject_path = Filename.concat base_dir "tproject.toml" in
        let before = Toml_parser.serialize_tproject_toml (Package_types.default_project_config "no-prompt-wins-proj") in
        let oc = open_out tproject_path in
        output_string oc before;
        close_out oc;
        Sys.chdir base_dir;
        Unix.putenv "TLANG_ASSUME_YES" "1";
        Unix.putenv "TLANG_NO_PROMPT" "1";
        let declined =
          match fst (eval_string_env {|
            p = pipeline {
              model = node(command = <{ 1 }>, runtime = Python, serializer = ^onnx)
            }
            populate_pipeline(p)
          |} (Packages.init_env ())) with
           | Ast.VError { code = StructuralError; message; _ } ->
               (try ignore (Str.search_forward (Str.regexp_string "TLANG_NO_PROMPT") message 0); true
                with Not_found -> false)
           | _ -> false
        in
        let ic = open_in tproject_path in
        let after =
          Fun.protect ~finally:(fun () -> close_in_noerr ic)
            (fun () -> really_input_string ic (in_channel_length ic))
        in
        declined && after = before));

  test_pm "interactive pipeline dependency prompt reads from tty" (fun () ->
    let tty_path = Filename.temp_file "tlang-prompt-answer" ".txt" in
    Fun.protect
      ~finally:(fun () ->
        if Sys.file_exists tty_path then Sys.remove tty_path)
      (fun () ->
        let oc = open_out tty_path in
        output_string oc "y\n";
        close_out oc;
        match
          Pipeline_dependency_requirements.read_prompt_answer
            ~tty_path
            ~isatty:(fun () -> true)
            ()
        with
        | Some "y" -> true
        | _ -> false));

  test_pm "interactive pipeline dependency prompt accepts yes variants" (fun () ->
    Pipeline_dependency_requirements.answer_is_yes " y "
    && Pipeline_dependency_requirements.answer_is_yes "YES"
    && not (Pipeline_dependency_requirements.answer_is_yes "n"));

  test_pm "non-interactive prompt never touches stdin" (fun () ->
    Pipeline_dependency_requirements.read_prompt_answer
      ~isatty:(fun () -> false)
      () = None);

  test_pm "TLANG_NO_PROMPT declines without reading" (fun () ->
    let saved = Sys.getenv_opt "TLANG_NO_PROMPT" in
    Unix.putenv "TLANG_NO_PROMPT" "1";
    let result =
      try
        not (Pipeline_dependency_requirements.prompt_to_update
               ~tproject_path:"tproject.toml"
               Pipeline_dependency_requirements.{ missing_r_deps = ["dplyr"];
                 missing_py_deps = []; missing_julia_deps = [];
                 missing_additional_tools = []; missing_latex_pkgs = [];
                 reasons = [] })
      with _ -> false
    in
    (match saved with
     | Some v -> Unix.putenv "TLANG_NO_PROMPT" v
     | None -> Unix.putenv "TLANG_NO_PROMPT" "");
    result);

  test_pm "TLANG_ASSUME_YES accepts without reading" (fun () ->
    let saved_yes = Sys.getenv_opt "TLANG_ASSUME_YES" in
    let saved_no = Sys.getenv_opt "TLANG_NO_PROMPT" in
    Unix.putenv "TLANG_ASSUME_YES" "1";
    Unix.putenv "TLANG_NO_PROMPT" "";
    let result =
      try
        Pipeline_dependency_requirements.prompt_to_update
          ~tproject_path:"tproject.toml"
          Pipeline_dependency_requirements.{ missing_r_deps = ["dplyr"];
            missing_py_deps = []; missing_julia_deps = [];
            missing_additional_tools = []; missing_latex_pkgs = [];
            reasons = [] }
      with _ -> false
    in
    (match saved_yes with
     | Some v -> Unix.putenv "TLANG_ASSUME_YES" v
     | None -> Unix.putenv "TLANG_ASSUME_YES" "");
    (match saved_no with
     | Some v -> Unix.putenv "TLANG_NO_PROMPT" v
     | None -> Unix.putenv "TLANG_NO_PROMPT" "");
    result);

  (* CLI refs save/restore helper: `--yes` / `--no` live in refs (set once
     from the entry point), so each test below restores both refs plus any
     env it touches. Decline always wins, from flags and env alike. *)
  let with_cli_refs yes no f =
    let saved_yes = !(Pipeline_dependency_requirements.cli_yes) in
    let saved_no = !(Pipeline_dependency_requirements.cli_no) in
    Pipeline_dependency_requirements.cli_yes := yes;
    Pipeline_dependency_requirements.cli_no := no;
    Fun.protect
      ~finally:(fun () ->
        Pipeline_dependency_requirements.cli_yes := saved_yes;
        Pipeline_dependency_requirements.cli_no := saved_no)
      f
  in
  let with_cleared_prompt_env f =
    let saved_yes = Sys.getenv_opt "TLANG_ASSUME_YES" in
    let saved_no = Sys.getenv_opt "TLANG_NO_PROMPT" in
    let saved_auto = Sys.getenv_opt "TLANG_AUTO_ADD_PIPELINE_DEPS" in
    Unix.putenv "TLANG_ASSUME_YES" "";
    Unix.putenv "TLANG_NO_PROMPT" "";
    Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" "";
    Fun.protect
      ~finally:(fun () ->
        (match saved_yes with
         | Some v -> Unix.putenv "TLANG_ASSUME_YES" v
         | None -> Unix.putenv "TLANG_ASSUME_YES" "");
        (match saved_no with
         | Some v -> Unix.putenv "TLANG_NO_PROMPT" v
         | None -> Unix.putenv "TLANG_NO_PROMPT" "");
        (match saved_auto with
         | Some v -> Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" v
         | None -> Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" ""))
      f
  in
  let sample_analysis =
    Pipeline_dependency_requirements.{ missing_r_deps = ["dplyr"];
      missing_py_deps = []; missing_julia_deps = [];
      missing_additional_tools = []; missing_latex_pkgs = [];
      reasons = [] }
  in

  test_pm "--yes accepts without reading" (fun () ->
    with_cleared_prompt_env (fun () ->
      with_cli_refs true false (fun () ->
        try
          Pipeline_dependency_requirements.prompt_to_update
            ~tproject_path:"tproject.toml" sample_analysis
        with _ -> false)));

  test_pm "--no declines without reading" (fun () ->
    with_cleared_prompt_env (fun () ->
      with_cli_refs false true (fun () ->
        try
          not (Pipeline_dependency_requirements.prompt_to_update
                 ~tproject_path:"tproject.toml" sample_analysis)
        with _ -> false)));

  (* The CLI rejects `--yes` with `--no` together, but the ref layer still
     resolves both-set to decline: safety wins even if both ever arrive. *)
  test_pm "--no wins over --yes when both refs are set" (fun () ->
    with_cleared_prompt_env (fun () ->
      with_cli_refs true true (fun () ->
        try
          not (Pipeline_dependency_requirements.prompt_to_update
                 ~tproject_path:"tproject.toml" sample_analysis)
        with _ -> false)));

  test_pm "--no wins over TLANG_ASSUME_YES" (fun () ->
    let saved = Sys.getenv_opt "TLANG_ASSUME_YES" in
    Unix.putenv "TLANG_ASSUME_YES" "1";
    let result =
      with_cli_refs false true (fun () ->
        try
          not (Pipeline_dependency_requirements.prompt_to_update
                 ~tproject_path:"tproject.toml" sample_analysis)
        with _ -> false)
    in
    (match saved with
     | Some v -> Unix.putenv "TLANG_ASSUME_YES" v
     | None -> Unix.putenv "TLANG_ASSUME_YES" "");
    result);

  (* Decline wins over affirm even across sources: an ambient
     `TLANG_NO_PROMPT=1` beats an explicit `--yes`. Failing safe beats
     surprising the user with a project-file write they did not expect
     from this command line alone. *)
  test_pm "TLANG_NO_PROMPT wins over --yes" (fun () ->
    let saved = Sys.getenv_opt "TLANG_NO_PROMPT" in
    Unix.putenv "TLANG_NO_PROMPT" "1";
    let result =
      with_cli_refs true false (fun () ->
        try
          not (Pipeline_dependency_requirements.prompt_to_update
                 ~tproject_path:"tproject.toml" sample_analysis)
        with _ -> false)
    in
    (match saved with
     | Some v -> Unix.putenv "TLANG_NO_PROMPT" v
     | None -> Unix.putenv "TLANG_NO_PROMPT" "");
    result);

  (* The decision gate itself, per source: decline always wins, then
     accept, else ask. These hit `decide_prompt` directly — the layer both
     `prompt_to_update` and `ensure_project_requirements` consult. *)
  let decide_label =
    let open Pipeline_dependency_requirements in
    function Decline src -> "decline:" ^ src | Accept src -> "accept:" ^ src | Ask -> "ask"
  in
  test_pm "decide: --no declines" (fun () ->
    with_cleared_prompt_env (fun () ->
      with_cli_refs false true (fun () ->
        decide_label (Pipeline_dependency_requirements.decide_prompt ()) = "decline:`--no`")));

  test_pm "decide: TLANG_NO_PROMPT declines" (fun () ->
    with_cleared_prompt_env (fun () ->
      Unix.putenv "TLANG_NO_PROMPT" "1";
      with_cli_refs false false (fun () ->
        decide_label (Pipeline_dependency_requirements.decide_prompt ()) = "decline:`TLANG_NO_PROMPT`")));

  test_pm "decide: --no wins over --yes" (fun () ->
    with_cleared_prompt_env (fun () ->
      with_cli_refs true true (fun () ->
        match Pipeline_dependency_requirements.decide_prompt () with
        | Pipeline_dependency_requirements.Decline _ -> true
        | _ -> false)));

  test_pm "decide: --yes accepts" (fun () ->
    with_cleared_prompt_env (fun () ->
      with_cli_refs true false (fun () ->
        match Pipeline_dependency_requirements.decide_prompt () with
        | Pipeline_dependency_requirements.Accept _ -> true
        | _ -> false)));

  test_pm "decide: TLANG_ASSUME_YES accepts" (fun () ->
    with_cleared_prompt_env (fun () ->
      Unix.putenv "TLANG_ASSUME_YES" "1";
      with_cli_refs false false (fun () ->
        (match Pipeline_dependency_requirements.decide_prompt () with
         | Pipeline_dependency_requirements.Accept _ -> true
         | _ -> false))));

  test_pm "decide: clean env asks" (fun () ->
    with_cleared_prompt_env (fun () ->
      with_cli_refs false false (fun () ->
        Pipeline_dependency_requirements.decide_prompt () = Pipeline_dependency_requirements.Ask)));

  test_pm "--yes updates tproject without prompting" (fun () ->
    Random.self_init ();
    let base_dir =
      Filename.concat
        (Filename.get_temp_dir_name ())
        (Printf.sprintf "tlang-pipeline-cli-yes-%d-%06d" (Unix.getpid ()) (Random.int 1_000_000))
    in
    let old_cwd = Sys.getcwd () in
    let cleanup () =
      Sys.chdir old_cwd;
      let rec remove_path path =
        if Sys.file_exists path then
          if Sys.is_directory path then begin
            Sys.readdir path |> Array.iter (fun name -> remove_path (Filename.concat path name));
            Unix.rmdir path
          end else
            Sys.remove path
      in
      remove_path base_dir
    in
    Fun.protect
      ~finally:(fun () ->
        Pipeline_dependency_requirements.cli_yes := false;
        cleanup ())
      (fun () ->
        Unix.mkdir base_dir 0o755;
        let tproject_path = Filename.concat base_dir "tproject.toml" in
        let oc = open_out tproject_path in
        output_string oc (Toml_parser.serialize_tproject_toml (Package_types.default_project_config "cli-yes-proj"));
        close_out oc;
        Sys.chdir base_dir;
        with_cleared_prompt_env (fun () ->
          with_cli_refs true false (fun () ->
            match fst (eval_string_env {|
              p = pipeline {
                model = node(command = <{ 1 }>, runtime = Python, serializer = ^onnx)
              }
              populate_pipeline(p)
            |} (Packages.init_env ())) with
             | Ast.VError { code = StructuralError; _ } ->
                 (match Toml_parser.parse_tproject_toml
                          (let ic = open_in tproject_path in
                          Fun.protect ~finally:(fun () -> close_in_noerr ic)
                            (fun () -> really_input_string ic (in_channel_length ic))) with
                  | Ok cfg -> cfg.proj_py_dependencies = ["onnxruntime"; "skl2onnx"]
                  | Error _ -> false)
             | _ -> false))));

  (* Absent `tproject.toml` with auto-add and no decline signal proceeds;
     `--no` blocks that bypass and fails with the actionable message.
     Both call the gate directly on a constructed pipeline, so no Nix
     build can trigger. *)
  test_pm "auto-add bypasses absent tproject without decline signal" (fun () ->
    Random.self_init ();
    let base_dir =
      Filename.concat
        (Filename.get_temp_dir_name ())
        (Printf.sprintf "tlang-pipeline-auto-bypass-%d-%06d" (Unix.getpid ()) (Random.int 1_000_000))
    in
    let old_cwd = Sys.getcwd () in
    let cleanup () =
      Sys.chdir old_cwd;
      let rec remove_path path =
        if Sys.file_exists path then
          if Sys.is_directory path then begin
            Sys.readdir path |> Array.iter (fun name -> remove_path (Filename.concat path name));
            Unix.rmdir path
          end else
            Sys.remove path
      in
      remove_path base_dir
    in
    Fun.protect
      ~finally:cleanup
      (fun () ->
        Unix.mkdir base_dir 0o755;
        Sys.chdir base_dir;
        with_cleared_prompt_env (fun () ->
          with_cli_refs false false (fun () ->
            Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" "1";
            let result =
              match fst (eval_string_env {|
                p = pipeline {
                  model = node(command = <{ 1 }>, runtime = Python, serializer = ^onnx)
                }
                p
              |} (Packages.init_env ())) with
               | Ast.VPipeline p ->
                   (match Pipeline_dependency_requirements.ensure_project_requirements p with
                    | Ok () -> true
                    | Error _ -> false)
               | _ -> false
            in
            Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" "";
            result))));

  test_pm "--no blocks auto-add absent-file bypass" (fun () ->
    Random.self_init ();
    let base_dir =
      Filename.concat
        (Filename.get_temp_dir_name ())
        (Printf.sprintf "tlang-pipeline-no-blocks-%d-%06d" (Unix.getpid ()) (Random.int 1_000_000))
    in
    let old_cwd = Sys.getcwd () in
    let cleanup () =
      Sys.chdir old_cwd;
      let rec remove_path path =
        if Sys.file_exists path then
          if Sys.is_directory path then begin
            Sys.readdir path |> Array.iter (fun name -> remove_path (Filename.concat path name));
            Unix.rmdir path
          end else
            Sys.remove path
      in
      remove_path base_dir
    in
    Fun.protect
      ~finally:cleanup
      (fun () ->
        Unix.mkdir base_dir 0o755;
        Sys.chdir base_dir;
        with_cleared_prompt_env (fun () ->
          with_cli_refs false true (fun () ->
            Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" "1";
            let result =
              match fst (eval_string_env {|
                p = pipeline {
                  model = node(command = <{ 1 }>, runtime = Python, serializer = ^onnx)
                }
                p
              |} (Packages.init_env ())) with
               | Ast.VPipeline p ->
                   (match Pipeline_dependency_requirements.ensure_project_requirements p with
                    | Error msg ->
                        (try ignore (Str.search_forward (Str.regexp_string "was not found") msg 0); true
                         with Not_found -> false)
                    | Ok () -> false)
               | _ -> false
            in
            Unix.putenv "TLANG_AUTO_ADD_PIPELINE_DEPS" "";
            result))));

  test_pm "apply missing Quarto dependencies updates explicit sections" (fun () ->
    let env = Packages.init_env () in
    match fst (eval_string_env {|
      p = pipeline {
        report = node(script = "report.qmd")
      }
      p
    |} env) with
    | Ast.VPipeline p ->
        let cfg = Package_types.default_project_config "quarto-proj" in
        let analysis = Pipeline_dependency_requirements.analyze_missing_requirements p cfg in
        let updated = Pipeline_dependency_requirements.update_config_with_missing_requirements cfg analysis in
        updated.proj_additional_tools = ["quarto"; "which"]
        && updated.proj_r_dependencies = ["knitr"; "rmarkdown"]
        && updated.proj_py_dependencies = ["ipykernel"; "nbclient"; "nbformat"; "pyyaml"]
    | _ -> false);

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Update manager:\n";

  Random.self_init ();

  let rec make_temp_dir attempts =
    if attempts <= 0 then
      None
    else
      let candidate =
        Filename.concat
          (Filename.get_temp_dir_name ())
          (Printf.sprintf "t-update-check-%d-%06d"
             (Unix.getpid ())
             (Random.int 1_000_000))
      in
      try
        Unix.mkdir candidate 0o755;
        Some candidate
      with Unix.Unix_error (Unix.EEXIST, _, _) ->
        make_temp_dir (attempts - 1)
  in

  let rec remove_path path =
    if Sys.file_exists path then
      if Sys.is_directory path then begin
        Sys.readdir path
        |> Array.iter (fun name -> remove_path (Filename.concat path name));
        Unix.rmdir path
      end else
        Sys.remove path
  in

  let create_test_package base_dir package_name source =
    let pkg_dir = Filename.concat base_dir package_name in
    let src_dir = Filename.concat pkg_dir "src" in
    Unix.mkdir pkg_dir 0o755;
    Unix.mkdir src_dir 0o755;
    let ch = open_out (Filename.concat src_dir "main.t") in
    output_string ch source;
    close_out ch
  in

  let unreachable_package_path =
    Filename.concat (Filename.get_temp_dir_name ()) "__tlang_no_packages__"
  in

  let with_package_path path f =
    let original =
      try Some (Sys.getenv "T_PACKAGE_PATH") with Not_found -> None
    in
    Unix.putenv "T_PACKAGE_PATH" path;
    let restore () =
      match original with
      | Some value -> Unix.putenv "T_PACKAGE_PATH" value
      | None ->
          (* OCaml's standard library does not provide a portable unsetenv here,
             so restore to an unreachable sentinel path instead of leaving the
             temporary package directory discoverable to later tests. This
             differs from true unsetting because T_PACKAGE_PATH still exists in
             the None case, but only with a value that cannot resolve packages. *)
          Unix.putenv "T_PACKAGE_PATH" unreachable_package_path
    in
    try
      let result = f () in
      restore ();
      result
    with exn ->
      restore ();
      raise exn
  in

  test_pm "parse remote tag refs ignores dereferenced tags" (fun () ->
    let output = String.concat "\n"
      [ "abc123\trefs/tags/v0.1.0"
      ; "abc123\trefs/tags/v0.1.0^{}"
      ; "def456\trefs/tags/v0.2.0"
      ; "fedcba\trefs/heads/main"
      ]
    in
    Update_manager.parse_remote_tag_refs output = ["v0.1.0"; "v0.2.0"]);

  let git_command_succeeds argv =
    let pid = Unix.create_process "git" argv Unix.stdin Unix.stdout Unix.stderr in
    match Unix.waitpid [] pid with
    | _, Unix.WEXITED 0 -> true
    | _, _ -> false
  in

  let write_file path content =
    let ch = open_out path in
    output_string ch content;
    close_out ch
  in

  (* Helper: restore CI env var to its saved value. Setting to "" is
     equivalent to "unset" for validate_update_prerequisites because
     its check requires a non-empty, non-whitespace value. *)
  let restore_ci saved =
    match saved with Some v -> Unix.putenv "CI" v | None -> Unix.putenv "CI" ""
  in

  test_pm "check_remote_tags finds newer local git tag" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        let repo_dir = Filename.concat base_dir "remote-repo" in
        let project_dir = Filename.concat base_dir "project" in
        let result =
          try
            let setup_ok =
              (try Unix.mkdir repo_dir 0o755; true with Unix.Unix_error _ -> false)
              && git_command_succeeds [| "git"; "-C"; repo_dir; "init"; "--quiet" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.email"; "test@example.com" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.name"; "Test User" |]
            in
            if not setup_ok then
              Error "setup failed"
            else begin
              write_file (Filename.concat repo_dir "README.md") "test repo\n";
              let committed =
                git_command_succeeds [| "git"; "-C"; repo_dir; "add"; "README.md" |]
                && git_command_succeeds [| "git"; "-C"; repo_dir; "commit"; "--quiet"; "-m"; "init" |]
                && git_command_succeeds [| "git"; "-C"; repo_dir; "tag"; "v0.1.0" |]
                && git_command_succeeds [| "git"; "-C"; repo_dir; "tag"; "v0.2.0" |]
                && (try Unix.mkdir project_dir 0o755; true with Unix.Unix_error _ -> false)
              in
              if not committed then
                Error "repo commit failed"
              else begin
                write_file
                  (Filename.concat project_dir "tproject.toml")
                  (Printf.sprintf
                     {|[project]
name = "my-project"
description = "Test project"

[dependencies]
stats = { git = "%s", tag = "v0.1.0" }

[t]
min_version = "0.51.0"
|}
                     repo_dir);
                let old_cwd = Sys.getcwd () in
                Sys.chdir project_dir;
                let check_result =
                  try Update_manager.check_remote_tags () with exn ->
                    Sys.chdir old_cwd;
                    raise exn
                in
                Sys.chdir old_cwd;
                check_result
              end
            end
          with exn ->
            Error (Printexc.to_string exn)
        in
        let cleanup_ok =
          try
            remove_path base_dir;
            true
          with _ -> false
        in
        match result with
        | Ok [update] ->
            cleanup_ok
            && update.dependency_name = "stats"
            && update.current_tag = "v0.1.0"
            && update.latest_tag = "v0.2.0"
        | _ -> false);

  test_pm "validate_update_prerequisites requires a git remote" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        let repo_dir = Filename.concat base_dir "project" in
        let saved_ci = Sys.getenv_opt "CI" in
        let result =
          try
            let setup_ok =
              (try Unix.mkdir repo_dir 0o755; true with Unix.Unix_error _ -> false)
              && git_command_succeeds [| "git"; "-C"; repo_dir; "init"; "--quiet" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.email"; "test@example.com" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.name"; "Test User" |]
            in
            if not setup_ok then
              Error "setup failed"
            else
              let old_cwd = Sys.getcwd () in
              Sys.chdir repo_dir;
              Unix.putenv "CI" "";
              let validation_result =
                try Update_manager.validate_update_prerequisites () with exn ->
                  restore_ci saved_ci;
                  Sys.chdir old_cwd;
                  raise exn
              in
              restore_ci saved_ci;
              Sys.chdir old_cwd;
              validation_result
          with exn ->
            restore_ci saved_ci;
            Error (Printexc.to_string exn)
        in
        let cleanup_ok =
          try
            remove_path base_dir;
            true
          with _ -> false
        in
        cleanup_ok
        &&
        (match result with
        | Error msg ->
            msg = "Git remote is not configured. Add a remote and push the project before running `t update`."
        | Ok () -> false));

  test_pm "validate_update_prerequisites requires a clean working tree" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        let remote_dir = Filename.concat base_dir "remote.git" in
        let repo_dir = Filename.concat base_dir "project" in
        let saved_ci = Sys.getenv_opt "CI" in
        let result =
          try
            let setup_ok =
              git_command_succeeds [| "git"; "init"; "--bare"; remote_dir |]
              && (try Unix.mkdir repo_dir 0o755; true with Unix.Unix_error _ -> false)
              && git_command_succeeds [| "git"; "-C"; repo_dir; "init"; "--quiet" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.email"; "test@example.com" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.name"; "Test User" |]
            in
            if not setup_ok then
              Error "setup failed"
            else begin
              write_file (Filename.concat repo_dir "README.md") "clean repo\n";
              let remote_ok =
                git_command_succeeds [| "git"; "-C"; repo_dir; "add"; "README.md" |]
                && git_command_succeeds [| "git"; "-C"; repo_dir; "commit"; "--quiet"; "-m"; "init" |]
                && git_command_succeeds [| "git"; "-C"; repo_dir; "remote"; "add"; "origin"; remote_dir |]
              in
              if not remote_ok then
                Error "remote setup failed"
              else begin
                write_file (Filename.concat repo_dir "dirty.txt") "needs commit\n";
                let old_cwd = Sys.getcwd () in
                Sys.chdir repo_dir;
                Unix.putenv "CI" "";
                let validation_result =
                  try Update_manager.validate_update_prerequisites () with exn ->
                    restore_ci saved_ci;
                    Sys.chdir old_cwd;
                    raise exn
                in
                restore_ci saved_ci;
                Sys.chdir old_cwd;
                validation_result
              end
            end
          with exn ->
            restore_ci saved_ci;
            Error (Printexc.to_string exn)
        in
        let cleanup_ok =
          try
            remove_path base_dir;
            true
          with _ -> false
        in
        cleanup_ok
        &&
        (match result with
        | Error msg -> msg = "Git working directory is not clean. Commit or stash changes first."
        | Ok () -> false));

  test_pm "validate_update_prerequisites accepts clean repo with remote" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        let remote_dir = Filename.concat base_dir "remote.git" in
        let repo_dir = Filename.concat base_dir "project" in
        let result =
          try
            let setup_ok =
              git_command_succeeds [| "git"; "init"; "--bare"; remote_dir |]
              && (try Unix.mkdir repo_dir 0o755; true with Unix.Unix_error _ -> false)
              && git_command_succeeds [| "git"; "-C"; repo_dir; "init"; "--quiet" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.email"; "test@example.com" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.name"; "Test User" |]
            in
            if not setup_ok then
              Error "setup failed"
            else begin
              write_file (Filename.concat repo_dir "README.md") "clean repo\n";
              let remote_ok =
                git_command_succeeds [| "git"; "-C"; repo_dir; "add"; "README.md" |]
                && git_command_succeeds [| "git"; "-C"; repo_dir; "commit"; "--quiet"; "-m"; "init" |]
                && git_command_succeeds [| "git"; "-C"; repo_dir; "remote"; "add"; "origin"; remote_dir |]
              in
              if not remote_ok then
                Error "remote setup failed"
              else begin
                let old_cwd = Sys.getcwd () in
                Sys.chdir repo_dir;
                let validation_result =
                  try Update_manager.validate_update_prerequisites () with exn ->
                    Sys.chdir old_cwd;
                    raise exn
                in
                Sys.chdir old_cwd;
                validation_result
              end
            end
          with exn ->
            Error (Printexc.to_string exn)
        in
        let cleanup_ok =
          try
            remove_path base_dir;
            true
          with _ -> false
        in
        cleanup_ok && result = Ok ());

  test_pm "validate_update_prerequisites skips checks when CI is set" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        let repo_dir = Filename.concat base_dir "project" in
        let saved_ci = Sys.getenv_opt "CI" in
        let result =
          try
            let setup_ok =
              (try Unix.mkdir repo_dir 0o755; true with Unix.Unix_error _ -> false)
              && git_command_succeeds [| "git"; "-C"; repo_dir; "init"; "--quiet" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.email"; "test@example.com" |]
              && git_command_succeeds [| "git"; "-C"; repo_dir; "config"; "user.name"; "Test User" |]
            in
            if not setup_ok then
              Error "setup failed"
            else
              let old_cwd = Sys.getcwd () in
              Sys.chdir repo_dir;
              Unix.putenv "CI" "true";
              let validation_result =
                try Update_manager.validate_update_prerequisites () with exn ->
                  restore_ci saved_ci;
                  Sys.chdir old_cwd;
                  raise exn
              in
              restore_ci saved_ci;
              Sys.chdir old_cwd;
              validation_result
          with exn ->
            restore_ci saved_ci;
            Error (Printexc.to_string exn)
        in
        let cleanup_ok =
          try
            remove_path base_dir;
            true
          with _ -> false
        in
        cleanup_ok && result = Ok ());

  test_pm "update_flake_lock reports missing project config before git checks" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        let result =
          try
            let old_cwd = Sys.getcwd () in
            Sys.chdir base_dir;
            let update_result =
              try Update_manager.update_flake_lock () with exn ->
                Sys.chdir old_cwd;
                raise exn
            in
            Sys.chdir old_cwd;
            update_result
          with exn ->
            Error (Printexc.to_string exn)
        in
        let cleanup_ok =
          try
            remove_path base_dir;
            true
          with _ -> false
        in
        cleanup_ok
        &&
        (match result with
        | Error msg -> msg = "No tproject.toml or DESCRIPTION.toml found in the current directory."
        | Ok () -> false));

  test_pm "summarize_flake_lock_changes reports structured updates" (fun () ->
    let before = {|
{
  "nodes": {
    "nixpkgs": {
      "locked": {
        "lastModified": 1,
        "narHash": "sha256-old",
        "rev": "oldrev"
      },
      "original": {
        "ref": "2026-03-11"
      }
    }
  }
}
|} in
    let after = {|
{
  "nodes": {
    "nixpkgs": {
      "locked": {
        "lastModified": 2,
        "narHash": "sha256-new",
        "rev": "newrev"
      },
      "original": {
        "ref": "2026-03-12"
      }
    }
  }
}
|} in
    let summary = Update_manager.summarize_flake_lock_changes (Some before) (Some after) in
    List.mem "  - nixpkgs" summary
    && List.mem "      original.ref: 2026-03-11 -> 2026-03-12" summary
    && List.mem "      locked.lastModified: 1 -> 2" summary
    && List.mem "      locked.narHash: sha256-old -> sha256-new" summary
    && List.mem "      locked.rev: oldrev -> newrev" summary);

  test_pm "uv no version infers from pyproject.toml requires-python" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        let python_dir = Filename.concat base_dir "python" in
        Unix.mkdir python_dir 0o755;
        let ch = open_out (Filename.concat python_dir "pyproject.toml") in
        output_string ch {|[project]
name = "test"
requires-python = "==3.12"
dependencies = ["pandas"]
|};
        close_out ch;
        let uv_toml = {|
[project]
name = "uv-project"

[py-dependencies]
resolver = "uv"
workspace = "python"
|} in
        match Toml_parser.parse_tproject_toml ~root_dir:base_dir uv_toml with
        | Ok cfg ->
            let cleanup = (try remove_path base_dir; true with _ -> false) in
            cleanup && cfg.proj_py_version = "python312" && cfg.proj_py_resolver = "uv"
        | Error _ -> (try remove_path base_dir; false with _ -> false));

  test_pm "uv no version errors when pyproject.toml has open-ended requires-python" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        let python_dir = Filename.concat base_dir "python" in
        Unix.mkdir python_dir 0o755;
        let ch = open_out (Filename.concat python_dir "pyproject.toml") in
        output_string ch {|[project]
name = "test"
requires-python = ">=3.12"
dependencies = ["pandas"]
|};
        close_out ch;
        let uv_toml = {|
[project]
name = "uv-project"

[py-dependencies]
resolver = "uv"
workspace = "python"
|} in
        match Toml_parser.parse_tproject_toml ~root_dir:base_dir uv_toml with
        | Ok _ -> (try remove_path base_dir; false with _ -> false)
        | Error msg ->
            let cleanup = (try remove_path base_dir; true with _ -> false) in
            cleanup && Test_helpers.contains msg "ambiguous");

  test_pm "uv no version errors when pyproject.toml is missing" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        let uv_toml = {|
[project]
name = "uv-project"

[py-dependencies]
resolver = "uv"
workspace = "python"
|} in
        match Toml_parser.parse_tproject_toml ~root_dir:base_dir uv_toml with
        | Ok _ -> (try remove_path base_dir; false with _ -> false)
        | Error msg ->
            let cleanup = (try remove_path base_dir; true with _ -> false) in
            cleanup && Test_helpers.contains msg "requires-python' in workspace");

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Scaffold (filesystem):\n";

  let temp_dir () =
    let d = Filename.get_temp_dir_name () ^ "/t-test-" ^
            string_of_int (int_of_float (Unix.gettimeofday () *. 1000.0) mod 100000) in
    d
  in

  let with_doctor_project_dir f =
    match make_temp_dir 8 with
    | None -> false
    | Some dir ->
        Fun.protect
          ~finally:(fun () -> try remove_path dir with _ -> ())
          (fun () ->
             let src_dir = Filename.concat dir "src" in
             if not (Sys.file_exists src_dir) then Unix.mkdir src_dir 0o755;
             f dir)
  in

  test_pm "scaffold_package creates directory tree" (fun () ->
    let dir = temp_dir () in
    let opts = { (Package_types.default_options dir) with
                 target_name = Filename.basename dir;
                 no_git = true } in
    (* scaffold_package creates in CWD so we need to cd *)
    let old_cwd = Sys.getcwd () in
    Sys.chdir (Filename.dirname dir);
    let result = Scaffold.scaffold_package opts in
    Sys.chdir old_cwd;
    let ok = match result with
      | Ok () ->
        Sys.file_exists dir
        && Sys.file_exists (Filename.concat dir "DESCRIPTION.toml")
        && Sys.file_exists (Filename.concat dir "flake.nix")
        && Sys.file_exists (Filename.concat dir "README.md")
        && Sys.file_exists (Filename.concat dir "LICENSE")
        && Sys.file_exists (Filename.concat dir "src/main.t")
        && Sys.file_exists (Filename.concat dir ".envrc")
        && Sys.file_exists (Filename.concat dir ".vscode/extensions.json")
        && Sys.file_exists (Filename.concat dir (Printf.sprintf "tests/test-%s.t" (Filename.basename dir)))
        && Sys.is_directory (Filename.concat dir "tests")
        && Sys.is_directory (Filename.concat dir "examples")
        && Sys.is_directory (Filename.concat dir "docs")
      | Error _ -> false
    in
    (* Cleanup *)
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    ok);

  test_pm "scaffold_project creates directory tree" (fun () ->
    let dir = temp_dir () in
    let opts = { (Package_types.default_options dir) with
                 target_name = Filename.basename dir;
                 no_git = true } in
    let old_cwd = Sys.getcwd () in
    Sys.chdir (Filename.dirname dir);
    let result = Scaffold.scaffold_project opts in
    Sys.chdir old_cwd;
    let ok = match result with
      | Ok () ->
        let toml_path = Filename.concat dir "tproject.toml" in
        let parsed =
          if Sys.file_exists toml_path then
            let ic = open_in toml_path in
            let content = really_input_string ic (in_channel_length ic) in
            close_in ic;
            match Toml_parser.parse_tproject_toml content with
            | Ok cfg -> cfg.proj_license = "EUPL-1.2" && List.mem "Your Name <email@example.com>" cfg.proj_authors
            | Error _ -> false
          else false
        in
        Sys.file_exists dir
        && Sys.file_exists toml_path
        && Sys.file_exists (Filename.concat dir "flake.nix")
        && Sys.file_exists (Filename.concat dir "LICENSE")
        && Sys.file_exists (Filename.concat dir "src/pipeline.t")
        && Sys.file_exists (Filename.concat dir ".envrc")
        && Sys.file_exists (Filename.concat dir ".vscode/extensions.json")
        && Sys.file_exists (Filename.concat dir ".vscode/settings.json")
        && Sys.is_directory (Filename.concat dir "data")
        && Sys.is_directory (Filename.concat dir "outputs")
        && not (Sys.file_exists (Filename.concat dir "tests"))
        && parsed
      | Error _ -> false
    in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    ok);

  test_pm "scaffold_project gitignores the R package fetch cache" (fun () ->
    let dir = temp_dir () in
    let opts = { (Package_types.default_options dir) with
                 target_name = Filename.basename dir;
                 no_git = true } in
    let old_cwd = Sys.getcwd () in
    Sys.chdir (Filename.dirname dir);
    let result = Scaffold.scaffold_project opts in
    Sys.chdir old_cwd;
    let ok = match result with
      | Ok () ->
        let gi_path = Filename.concat dir ".gitignore" in
        if not (Sys.file_exists gi_path) then false
        else begin
          let ic = open_in gi_path in
          let content = really_input_string ic (in_channel_length ic) in
          close_in ic;
          let has needle =
            let n = String.length content and m = String.length needle in
            m <= n &&
            (let rec loop i =
               i <= n - m && (String.sub content i m = needle || loop (i + 1))
             in loop 0)
          in
          has ".t_r_pkg_cache/"
          && has ".t_python_guard/"
          && has ".t_r_profile/"
        end
      | Error _ -> false
    in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    ok);

  test_pm "scaffolded .envrc loads the flake and recommends T + direnv extensions" (fun () ->
    let dir = temp_dir () in
    let opts = { (Package_types.default_options dir) with
                 target_name = Filename.basename dir;
                 no_git = true } in
    let old_cwd = Sys.getcwd () in
    Sys.chdir (Filename.dirname dir);
    let result = Scaffold.scaffold_project opts in
    Sys.chdir old_cwd;
    let read_all path =
      let ic = open_in path in
      let content = really_input_string ic (in_channel_length ic) in
      close_in ic;
      content
    in
    let ok = match result with
      | Ok () ->
        Sys.file_exists (Filename.concat dir ".envrc")
        && read_all (Filename.concat dir ".envrc") = "use flake\n"
        && Test_helpers.contains
             (read_all (Filename.concat dir ".vscode/extensions.json")) "t-lang.t-lang"
        && Test_helpers.contains
             (read_all (Filename.concat dir ".vscode/extensions.json")) "mkhl.direnv"
      | Error _ -> false
    in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    ok);

  test_pm "scaffold rejects invalid name" (fun () ->
    let opts = { (Package_types.default_options "Bad-Name") with no_git = true } in
    match Scaffold.scaffold_package opts with
    | Error _ -> true | Ok () -> false);

  test_pm "scaffold rejects existing dir without --force" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-exist-test" in
    Unix.mkdir dir 0o755;
    let opts = { (Package_types.default_options (Filename.basename dir)) with
                 no_git = true; force = false } in
    let old_cwd = Sys.getcwd () in
    Sys.chdir (Filename.dirname dir);
    let result = Scaffold.scaffold_package opts in
    Sys.chdir old_cwd;
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    match result with Error _ -> true | Ok () -> false);

  test_pm "scaffold with --force overwrites existing dir" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-force-test" in
    Unix.mkdir dir 0o755;
    let opts = { (Package_types.default_options (Filename.basename dir)) with
                 no_git = true; force = true } in
    let old_cwd = Sys.getcwd () in
    Sys.chdir (Filename.dirname dir);
    let result = Scaffold.scaffold_package opts in
    Sys.chdir old_cwd;
    let ok = match result with Ok () -> true | Error _ -> false in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    ok);

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — CLI flag parsing:\n";

  test_pm "parse basic name" (fun () ->
    match Scaffold.parse_init_flags ["my-pkg"] with
    | Ok opts -> opts.target_name = "my-pkg"
    | Error _ -> false);

  test_pm "parse --author flag" (fun () ->
    match Scaffold.parse_init_flags ["my-pkg"; "--author"; "Jane Doe"] with
    | Ok opts -> opts.author = "Jane Doe"
    | Error _ -> false);

  test_pm "parse --license flag" (fun () ->
    match Scaffold.parse_init_flags ["my-pkg"; "--license"; "MIT"] with
    | Ok opts -> opts.license = "MIT"
    | Error _ -> false);

  test_pm "parse --no-git flag" (fun () ->
    match Scaffold.parse_init_flags ["my-pkg"; "--no-git"] with
    | Ok opts -> opts.no_git = true
    | Error _ -> false);

  test_pm "parse --force flag" (fun () ->
    match Scaffold.parse_init_flags ["my-pkg"; "--force"] with
    | Ok opts -> opts.force = true
    | Error _ -> false);

  test_pm "parse combined flags" (fun () ->
    match Scaffold.parse_init_flags ["my-pkg"; "--no-git"; "--force"; "--license"; "MIT"] with
    | Ok opts -> opts.no_git && opts.force && opts.license = "MIT"
    | Error _ -> false);

  test_pm "missing name gives error" (fun () ->
    match Scaffold.parse_init_flags [] with
    | Error _ -> true | Ok _ -> false);

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Nix generator:\n";

  let make_dep name url tag =
    Package_types.{ dep_name = name; git_url = url; tag } in

  test_pm "github URL to flake input" (fun () ->
    match Nix_generator.git_url_to_flake_input
      (make_dep "stats" "https://github.com/t-lang/stats" "v0.51.0") with
    | Ok s -> s = "github:t-lang/stats/v0.51.0"
    | Error _ -> false);

  test_pm "gitlab URL to flake input" (fun () ->
    match Nix_generator.git_url_to_flake_input
      (make_dep "x" "https://gitlab.com/user/repo" "v1.0") with
    | Ok s -> s = "gitlab:user/repo/v1.0"
    | Error _ -> false);

  test_pm "strip .git suffix from URL" (fun () ->
    match Nix_generator.git_url_to_flake_input
      (make_dep "x" "https://github.com/user/repo.git" "v1.0") with
    | Ok s -> s = "github:user/repo/v1.0"
    | Error _ -> false);

  test_pm "generic git URL uses git+ prefix" (fun () ->
    match Nix_generator.git_url_to_flake_input
      (make_dep "x" "https://example.com/repo" "v1.0") with
    | Ok s -> s = "git+https://example.com/repo?ref=v1.0"
    | Error _ -> false);

  test_pm "generate project flake with deps" (fun () ->
    let flake = Nix_generator.generate_project_flake
      ~project_name:"test-proj" ~nixpkgs_date:"2026-02-10"
      ~t_version:"0.51.0" ~uv2nix_commit:"dummy"
      ~deps:[make_dep "stats" "https://github.com/t-lang/stats" "v0.51.0"] () in
    (* Check key parts are present *)
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    has "stats.url = \"github:t-lang/stats/v0.51.0\";"
    && has "tPackages"
    && has "stats.packages"
    && has "t-lang.url"
    && has "rstats-on-nix.cachix.org"
    && has "r_profile_dir"
    && has "R_PROFILE_USER"
    && has "python_guard_dir"
    && has "python_guard_bin");

  test_pm "generate project flake no deps" (fun () ->
    let flake = Nix_generator.generate_project_flake
      ~project_name:"empty" ~nixpkgs_date:"2026-02-10"
      ~t_version:"0.51.0" ~uv2nix_commit:"dummy" ~deps:[] () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    has "t-lang.url" && not (has "tPackages"));

  test_pm "generate package flake" (fun () ->
    let flake = Nix_generator.generate_package_flake
      ~package_name:"my-pkg" ~package_version:"0.2.0"
      ~nixpkgs_date:"2026-02-10" ~t_version:"0.51.0" ~deps:[] () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    has "packages.default" && has "pname = \"t-my-pkg\""
    && has "my-pkg" && has "version = \"0.2.0\"");

  test_pm "generate project flake with additional_tools" (fun () ->
    let flake = Nix_generator.generate_project_flake
      ~project_name:"test-proj" ~nixpkgs_date:"2026-02-10"
      ~t_version:"0.51.0" ~uv2nix_commit:"dummy" ~deps:[]
      ~additional_tools:["pandoc"; "jq"] () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    has "additionalTools" && has "pandoc" && has "jq"
    && has "++ additionalTools");

  test_pm "generate project flake auto-provisions quarto extension" (fun () ->
    let flake = Nix_generator.generate_project_flake
      ~project_name:"test-proj" ~nixpkgs_date:"2026-02-10"
      ~t_version:"0.51.0" ~uv2nix_commit:"dummy" ~deps:[]
      ~additional_tools:["quarto"; "jq"] () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    has "mkdir -p _extensions"
    && has "_extensions/tlang"
    && has "quarto_ext_stamp=\"$quarto_ext_path/.tlang-store-path\""
    && has "cp -R \"$expected_quarto_ext\"/. \"$quarto_ext_path\"/"
    && has "Provisioned T Quarto extension"
    && has "Quarto is enabled via [additional-tools]"
    && not (has "ln -s \"$expected_quarto_ext\" \"_extensions/tlang\""));

  test_pm "generate project flake with latex_pkgs" (fun () ->
    let flake = Nix_generator.generate_project_flake
      ~project_name:"test-proj" ~nixpkgs_date:"2026-02-10"
      ~t_version:"0.51.0" ~uv2nix_commit:"dummy" ~deps:[]
      ~latex_pkgs:["amsmath"; "hyperref"] () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    has "latex-env" && has "texlive.combine"
    && has "scheme-small" && has "amsmath" && has "hyperref");

  test_pm "generate package flake with additional_tools and latex_pkgs" (fun () ->
    let flake = Nix_generator.generate_package_flake
      ~package_name:"my-pkg" ~package_version:"0.2.0"
      ~nixpkgs_date:"2026-02-10" ~t_version:"0.51.0" ~deps:[]
      ~additional_tools:["pandoc"] ~latex_pkgs:["amsmath"] () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    (* The definitions "additionalTools = ..." and "latex-env = ..." only appear
       in the let...in block; references in buildInputs lack the " = " suffix *)
    has "additionalTools = " && has "latex-env = " && has "texlive.combine"
    && has "amsmath" && has "pandoc"
    (* buildInputs should reference latex-env and ++ additionalTools *)
    && has "latex-env\n" && has "++ additionalTools");

  test_pm "invalid nix identifiers are rejected from additional_tools" (fun () ->
    let flake = Nix_generator.generate_project_flake
      ~project_name:"test-proj" ~nixpkgs_date:"2026-02-10"
      ~t_version:"0.51.0" ~uv2nix_commit:"dummy" ~deps:[]
      ~warn_invalid_pkg_names:false
      ~additional_tools:["valid-pkg"; "$(evil)"; "valid_pkg2"; "bad pkg"] () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    has "valid-pkg" && has "valid_pkg2"
    && not (has "$(evil)") && not (has "bad pkg"));

  test_pm "generate project flake exposes runtime companion packages in dev shell" (fun () ->
    let flake = Nix_generator.generate_project_flake
      ~project_name:"polyglot" ~nixpkgs_date:"2026-02-10"
      ~t_version:"0.51.0" ~uv2nix_commit:"dummy" ~deps:[]
      ~r_deps:["dplyr"]
      ~py_deps:["pandas"]
      ~py_version:"python314"
      ~jl_deps:["DataFrames"]
      ~jl_version:"lts"
      () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    has "rpkgs = with pkgs.rPackages; ["
    && has "t-lang.packages.${system}.tlang-r"
    && has "dplyr"
    && has "r-env = (pkgs.rWrapper.override {"
    && has "packages = rpkgs;"
    && has "}).overrideAttrs (finalAttrs: previousAttrs: {"
    && has "buildCommand = previousAttrs.buildCommand"
    && has "# Shell wrapper for R executable."
    && has "R_HOME_DIR="
    && has ".R-elf"
    && not (has "modifiedRWrapper =")
    && has "py-env = (pkgs.python314.withPackages"
    && has "makeWrapperArgs = ["
    && has "LD_LIBRARY_PATH"
    && has "export PYTHONPATH=\"${t-lang.packages.${system}.default}/share/tlang/py-package/src:''${PYTHONPATH:-}\""
    (* nixpkgs resolver: py-env wrapper carries cc/zlib; the shell stays
       pristine (no global LD_LIBRARY_PATH, no openblas) so t/R/Julia keep
       their own libstdc++ (b23fa59). *)
    && not (has "export LD_LIBRARY_PATH=")
    && not (has "openblas")
    && has "export JULIA_LOAD_PATH=\":${t-lang.packages.${system}.tlang-julia-path}:''${JULIA_LOAD_PATH:-}\""
    && has "juliaPkg = pkgs.julia-bin.withPackages"
    && has "export R_LIBS_SITE="
    && has "_t_r_libs="
    && has "R --no-init-file --no-site-file --slave --no-restore");

  test_pm "julia version maps to nixpkgs attribute" (fun () ->
    (* "lts" selects julia-bin like the root flake: julia-lts (1.10.x)
       is flagged insecure upstream and refuses to evaluate. *)
    Nix_generator.julia_attr_of_version "lts" = "julia-bin"
    && Nix_generator.julia_attr_of_version "stable" = "julia-bin"
    && Nix_generator.julia_attr_of_version "bin" = "julia-bin"
    && Nix_generator.julia_attr_of_version "1.13" = "julia_113"
    && Nix_generator.julia_attr_of_version "1.12.7" = "julia_112"
    && Nix_generator.julia_attr_of_version "1.10" = "julia_110");

  test_pm "generate project flake with uv Python resolver" (fun () ->
    let flake = Nix_generator.generate_project_flake
      ~project_name:"uv-proj" ~nixpkgs_date:"2026-02-10"
      ~t_version:"0.51.0" ~uv2nix_commit:"102cb1ffb47c9f722633e947137f578874ea34cd"
      ~deps:[]
      ~py_version:"python314"
      ~py_resolver:"uv"
      ~py_workspace:"python"
      () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    has "pyproject-nix.url = \"github:pyproject-nix/pyproject.nix\""
    && has "uv2nix.url = \"github:pyproject-nix/uv2nix/102cb1ffb47c9f722633e947137f578874ea34cd\""
    && has "pyproject-build-systems.url = \"github:pyproject-nix/build-system-pkgs\""
    && has "pyWorkspace = uv2nix.lib.workspace.loadWorkspace"
    && has "workspaceRoot = ./. + \"/python\""
    && has "py-venv = pySet.mkVirtualEnv \"t-python-uv-env\" pyWorkspace.deps.default"
    && not (has "pkgs.python314.withPackages")
    (* uv resolver: mkVirtualEnv carries no wrapper, so py-env wraps the venv
       binaries explicitly (sourced activate files excluded). No global shell
       export: libs stay scoped to Python processes, t/R/Julia keep theirs. *)
    && has "py-env = pkgs.symlinkJoin {"
    && has "paths = [ py-venv ]"
    && has "nativeBuildInputs = [ pkgs.makeWrapper ]"
    && has "activate* | Activate*) continue ;;"
    && has "libs=\"${pkgs.lib.makeLibraryPath (pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.stdenv.cc.cc.lib pkgs.zlib pkgs.openblas pkgs.gfortran.cc.lib ])}\""
    && has "wrapProgram \"$f\" --prefix LD_LIBRARY_PATH : \"$libs\""
    && has "pkgs.openblas"
    && has "gfortran"
    && not (has "export LD_LIBRARY_PATH="));

  test_pm "dep-less project flake slims shells but keeps tlang-r" (fun () ->
    let flake = Nix_generator.generate_project_flake
      ~project_name:"slim" ~nixpkgs_date:"2026-02-10"
      ~t_version:"0.51.0" ~uv2nix_commit:"dummy" ~deps:[]
      () in
    let has s = try ignore (Str.search_forward (Str.regexp_string s) flake 0); true
                with Not_found -> false in
    (* Node builds use pipeline.nix envs, so the shell skips user package
       sets when nothing is declared. The tlang companion stays wrapped
       (documented: `library(tlang)` works in ad-hoc shell R sessions);
       Python/Julia drop to bare interpreters (node envs are unaffected).
       Companion paths stay exported: the Python package is stdlib-only so
       `import tlang` works bare; the Julia package needs JSON, which
       `t update` auto-adds once any Julia dependency is declared. *)
    has "t-lang.packages.${system}.tlang-r"
    && has "r-env = (pkgs.rWrapper.override {"
    && not (has "rGitPkgs")
    && has "py-env = pkgs.python314;"
    && has "juliaPkg = pkgs.julia-bin;"
    && not (has "withPackages")
    && not (has "symlinkJoin")
    (* Companion paths and hooks stay: adding any dep restores full envs. *)
    && has "export PYTHONPATH=\"${t-lang.packages.${system}.default}/share/tlang/py-package/src:''${PYTHONPATH:-}\""
    && has "export JULIA_LOAD_PATH=\":${t-lang.packages.${system}.tlang-julia-path}:''${JULIA_LOAD_PATH:-}\""
    && has "export R_LIBS_SITE=");

  (* Opt-in real build of the exact wrapper Nix the emitter produces (see
     Nix_generator.uv_venv_wrapper_nix). Off by default: needs nix-build, a
     store daemon, and a resolvable <nixpkgs>. Enable with
     TLANG_TEST_UV_WRAPPER=1. A mock venv stands in for mkVirtualEnv output
     (same layout: bin/python binaries, console scripts, sourced activate
     files, pyvenv.cfg); the wrapper snippet under test is the emitter's own
     text, so emitter/wrapper drift fails loudly instead of silently. *)
  test_pm "uv venv wrapper builds and scopes libs (opt-in real nix build)" (fun () ->
    let enabled = match Sys.getenv_opt "TLANG_TEST_UV_WRAPPER" with
      | Some ("1" | "true" | "yes") -> true | _ -> false in
    let skip reason =
      Printf.printf "  SKIP uv wrapper build skipped (%s)\n" reason; true in
    if not enabled then skip "set TLANG_TEST_UV_WRAPPER=1 to run"
    else if Sys.command "command -v nix-build >/dev/null 2>&1" <> 0 then
      skip "no nix-build"
    else if Sys.command "test \"$(uname -s)\" = Linux" <> 0 then
      skip "Linux-only (wrapper lib list is Linux-scoped)"
    else if Sys.command "nix-instantiate --eval -E 'builtins.toFile \"t-uv-probe\" \"y\"' >/dev/null 2>&1" <> 0 then
      skip "no Nix store daemon"
    else if Sys.command "nix-instantiate --eval -E '<nixpkgs>' >/dev/null 2>&1" <> 0 then
      skip "no resolvable <nixpkgs>"
    else begin
      let dir = Filename.temp_dir "t-uv-wrap-" "" in
      let nix_file = Filename.concat dir "wrap.nix" in
      let wrapper = Nix_generator.uv_venv_wrapper_nix "mockVenv" in
      let content = Printf.sprintf {|let
  pkgs = import <nixpkgs> {};
in with pkgs;
let
  mockVenv = runCommand "mock-venv" {} ''
    mkdir -p $out/bin $out/lib/python3.12/site-packages
    printf '#!/bin/sh\necho "MOCK_MARKER LD=$LD_LIBRARY_PATH"\n' > $out/bin/python
    chmod +x $out/bin/python
    for b in python3 python3.12; do cp $out/bin/python $out/bin/$b; chmod +x $out/bin/$b; done
    printf '#!/bin/sh\necho "TOOL_LD=$LD_LIBRARY_PATH"\n' > $out/bin/tool
    chmod +x $out/bin/tool
    printf '# mock activate (must stay sourcable)\nMOCK_WRAP_ACTIVATE=1\n' > $out/bin/activate
    echo "home = /unused" > $out/pyvenv.cfg
    touch $out/lib/python3.12/site-packages/marker
  '';
%s
in runCommand "uv-wrapper-check" { buildInputs = [ py-env ]; } ''
  set -e
  for b in python python3 python3.12; do
    got=$(${py-env}/bin/$b)
    echo "$got" | grep -q MOCK_MARKER || (echo "missing marker for $b" >&2; exit 1)
    echo "$got" | grep -q "LD=/nix/store" || (echo "no store libs for $b" >&2; exit 1)
  done
  [ -d ${py-env}/lib/python3.12/site-packages ] || (echo "site-packages missing" >&2; exit 1)
  [ -f ${py-env}/pyvenv.cfg ] || (echo "pyvenv.cfg missing" >&2; exit 1)
  ${py-env}/bin/tool | grep -q "TOOL_LD=/nix/store" || (echo "tool did not inherit libs" >&2; exit 1)
  grep -q MOCK_WRAP_ACTIVATE ${py-env}/bin/activate || (echo "activate altered" >&2; exit 1)
  ( . ${py-env}/bin/activate && [ "$MOCK_WRAP_ACTIVATE" = "1" ] ) || (echo "activate not sourcable" >&2; exit 1)
  touch $out
''
|} wrapper in
      let oc = open_out nix_file in
      output_string oc content;
      close_out oc;
      let log_file = Filename.concat dir "build.log" in
      let ok = Sys.command (Printf.sprintf "nix-build %s --no-out-link >%s 2>&1" (Filename.quote nix_file) (Filename.quote log_file)) = 0 in
      (if not ok then
         match (try Some (open_in log_file) with _ -> None) with
         | None -> ()
         | Some ic ->
             (try while true do Printf.eprintf "%s\n" (input_line ic) done
              with End_of_file -> close_in ic));
      ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
      ok
    end);

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Package import conflicts:\n";

  test_pm "importing a standard package is a no-op success" (fun () ->
    let env = Packages.init_env () in
    let (before_mean, _) = eval_string_env "type(mean)" env in
    let (import_result, env_after_import) = eval_string_env "import stats" env in
    let (after_mean, _) = eval_string_env "type(mean)" env_after_import in
    Ast.Utils.value_to_string before_mean = {|"BuiltinFunction"|}
    && Ast.Utils.value_to_string import_result = "NA"
    && Ast.Utils.value_to_string after_mean = {|"BuiltinFunction"|});

  test_pm "full import keeps builtin name and prefixes conflicting package binding" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        create_test_package base_dir "alpha" "mean = 999\nalpha_only = 1\n";
        let success =
          with_package_path base_dir (fun () ->
            let env = Packages.init_env () in
            let (_v, env_after_import) = eval_string_env "import alpha" env in
            let (builtin_mean, _) = eval_string_env "type(mean)" env_after_import in
            let (prefixed_mean, _) = eval_string_env "alpha_mean" env_after_import in
            let (alpha_only, _) = eval_string_env "alpha_only" env_after_import in
            Ast.Utils.value_to_string builtin_mean = {|"BuiltinFunction"|}
            && Ast.Utils.value_to_string prefixed_mean = "999"
            && Ast.Utils.value_to_string alpha_only = "1")
        in
        remove_path base_dir;
        success);

  test_pm "full import renames both conflicting user package bindings" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        create_test_package base_dir "alpha" "shared = 10\nalpha_only = 1\n";
        create_test_package base_dir "beta" "shared = 20\nbeta_only = 2\n";
        let success =
          with_package_path base_dir (fun () ->
            let env = Packages.init_env () in
            let (_v1, env1) = eval_string_env "import alpha" env in
            let (_v2, env2) = eval_string_env "import beta" env1 in
            let (alpha_shared, _) = eval_string_env "alpha_shared" env2 in
            let (beta_shared, _) = eval_string_env "beta_shared" env2 in
            let (shared, _) = eval_string_env "shared" env2 in
            let (alpha_only, _) = eval_string_env "alpha_only" env2 in
            let (beta_only, _) = eval_string_env "beta_only" env2 in
            let shared_str = Ast.Utils.value_to_string shared in
            Ast.Utils.value_to_string alpha_shared = "10"
            && Ast.Utils.value_to_string beta_shared = "20"
            && String.length shared_str >= 5
            && String.sub shared_str 0 5 = "Error"
            && Ast.Utils.value_to_string alpha_only = "1"
            && Ast.Utils.value_to_string beta_only = "2")
        in
        remove_path base_dir;
        success);

  test_pm "selective import also prefixes conflicting package binding" (fun () ->
    match make_temp_dir 8 with
    | None -> false
    | Some base_dir ->
        create_test_package base_dir "gamma" "mean = 321\n";
        let success =
          with_package_path base_dir (fun () ->
            let env = Packages.init_env () in
            let (_v, env_after_import) = eval_string_env "import gamma[mean]" env in
            let (builtin_mean, _) = eval_string_env "type(mean)" env_after_import in
            let (prefixed_mean, _) = eval_string_env "gamma_mean" env_after_import in
            Ast.Utils.value_to_string builtin_mean = {|"BuiltinFunction"|}
            && Ast.Utils.value_to_string prefixed_mean = "321")
        in
        remove_path base_dir;
        success);

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Test Discovery:\n";

  test_pm "discover_tests matches pattern" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-test-disc" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s/tests" (Filename.quote dir)));
    let create f = 
      let ch = open_out (Filename.concat dir ("tests/" ^ f)) in
      close_out ch in
    create "test-foo.t";
    create "bar_test.t";
    create "ignored.t";
    create "test-nested.txt";
    let found = Test_discovery.discover_tests (Filename.concat dir "tests") in
    let base_names = List.map Filename.basename found in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    List.mem "test-foo.t" base_names && List.mem "bar_test.t" base_names &&
    not (List.mem "ignored.t" base_names));

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Package Doctor:\n";

  test_pm "validate_package_structure checks files" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-doctor-pkg" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s/src %s/tests" (Filename.quote dir) (Filename.quote dir)));
    let create f = 
      let ch = open_out (Filename.concat dir f) in
      close_out ch in
    create "DESCRIPTION.toml";
    create "flake.nix";
    create "README.md";
    create "LICENSE";
    create "src/main.t";
    create "tests/test.t";
    let issues = Package_doctor.validate_package_structure dir in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    issues = []); (* Should be empty if valid *)

  test_pm "validate_package_structure detects missing config" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-doctor-bad" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote dir)));
    let issues = Package_doctor.validate_package_structure dir in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    List.exists (fun i -> let open Package_doctor in i.level = Error && 
                          String.contains i.message 'D' (* DESCRIPTION *)) issues);
  test_pm "doctor detects missing Julia debug packages from pipeline requirements" (fun () ->
    with_doctor_project_dir (fun dir ->
      let write rel content =
        let ch = open_out (Filename.concat dir rel) in
        output_string ch content;
        close_out ch
      in
      write "tproject.toml" {|
[project]
name = "doctor-julia-debug"
description = "doctor test"
authors = []

[dependencies]

[r-dependencies]
packages = []

[py-dependencies]
version = "python313"
packages = []

[jl-dependencies]
version = "lts"
packages = []

[additional-tools]
packages = []

[latex]
packages = []

[t]
min_version = "0.52.0"

[nixpkgs]
date = ""
|};
    write "src/pipeline.t" {|
p = pipeline {
  upstream = node(runtime = Julia, command = <{
    using CSV, DataFrames
  }>, serializer = ^csv)
}
|};
      let issues = Package_doctor.project_dependency_issues dir in
      List.exists (fun i -> i.Package_doctor.message = "Missing Julia package `CSV` in `tproject.toml`") issues
      && List.exists (fun i -> i.Package_doctor.message = "Missing Julia package `DataFrames` in `tproject.toml`") issues
      && List.for_all (fun i ->
           match i.Package_doctor.suggestion with
           | Some s -> String.contains s '['
           | None -> false) issues));

  test_pm "doctor detects missing Python and R debug packages from pipeline requirements" (fun () ->
    with_doctor_project_dir (fun dir ->
      let write rel content =
        let ch = open_out (Filename.concat dir rel) in
        output_string ch content;
        close_out ch
      in
      write "tproject.toml" {|
[project]
name = "doctor-multi-debug"
description = "doctor test"
authors = []

[dependencies]

[r-dependencies]
packages = []

[py-dependencies]
version = "python313"
packages = []

[jl-dependencies]
version = "lts"
packages = ["JSON"]

[additional-tools]
packages = []

[latex]
packages = []

[t]
min_version = "0.52.0"

[nixpkgs]
date = ""
|};
    write "src/pipeline.t" {|
p = pipeline {
  py_csv = pyn(command = <{
    import pandas as pd
  }>, serializer = ^csv)
  r_arrow = rn(command = <{
    library(arrow)
  }>, serializer = ^ipc)
}
|};
      let issues = Package_doctor.project_dependency_issues dir in
      List.exists (fun i -> i.Package_doctor.message = "Missing Python package `pandas` in `tproject.toml`") issues
      && List.exists (fun i -> i.Package_doctor.message = "Missing R package `arrow` in `tproject.toml`") issues));

  test_pm "doctor warns when src/pipeline.t is missing" (fun () ->
    with_doctor_project_dir (fun dir ->
      let write rel content =
        let ch = open_out (Filename.concat dir rel) in
        output_string ch content;
        close_out ch
      in
      let pipeline_path = Filename.concat (Filename.concat dir "src") "pipeline.t" in
      write "tproject.toml" {|
[project]
name = "doctor-missing-pipeline"
description = "doctor test"
authors = []

[dependencies]

[py-dependencies]
version = "python313"
packages = ["pandas"]
|};
      let issues = Package_doctor.project_dependency_issues dir in
      List.exists
        (fun i ->
          i.Package_doctor.level = Package_doctor.Warning
          && i.Package_doctor.message
             = Printf.sprintf "No pipeline entrypoint found at `%s`" pipeline_path)
        issues));

  test_pm "doctor skips missing pipeline warning when runtime dependencies are empty" (fun () ->
    with_doctor_project_dir (fun dir ->
      let write rel content =
        let ch = open_out (Filename.concat dir rel) in
        output_string ch content;
        close_out ch
      in
      write "tproject.toml" {|
[project]
name = "doctor-empty-runtime-deps"
description = "doctor test"
authors = []

[dependencies]

[r-dependencies]
packages = []

[py-dependencies]
version = "python313"
packages = []

[jl-dependencies]
version = "lts"
packages = []
|};
      Package_doctor.project_dependency_issues dir = []));

  test_pm "doctor analyzes all pipeline definitions in a program" (fun () ->
    with_doctor_project_dir (fun dir ->
      let write rel content =
        let ch = open_out (Filename.concat dir rel) in
        output_string ch content;
        close_out ch
      in
      write "tproject.toml" {|
[project]
name = "doctor-all-pipelines"
description = "doctor test"
authors = []

[dependencies]

[r-dependencies]
packages = []

[py-dependencies]
version = "python313"
packages = []

[jl-dependencies]
version = "lts"
packages = []
|};
      write "src/pipeline.t" {|
first = pipeline {
  py_csv = pyn(command = <{
    import pandas as pd
  }>, serializer = ^csv)
}

second = pipeline {
  r_arrow = rn(command = <{
    library(arrow)
  }>, serializer = ^ipc)
}
|};
      let issues = Package_doctor.project_dependency_issues dir in
      List.exists (fun i -> i.Package_doctor.message = "Missing Python package `pandas` in `tproject.toml`") issues
      && List.exists (fun i -> i.Package_doctor.message = "Missing R package `arrow` in `tproject.toml`") issues));


  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Release Manager:\n";

  test_pm "get_package_version parses version" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-release-ver" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote dir)));
    let ch = open_out (Filename.concat dir "DESCRIPTION.toml") in
    output_string ch "[package]\nname = \"foo\"\nversion = \"1.2.3\"\ndescription=\"d\"\nauthors=[]\nlicense=\"MIT\"";
    close_out ch;
    let ver = Release_manager.get_package_version dir in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    ver = Ok "1.2.3");

  test_pm "validate_changelog finds version entry" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-release-log" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote dir)));
    let ch = open_out (Filename.concat dir "CHANGELOG.md") in
    output_string ch "# Changelog\n\n## [1.2.3] - 2023-01-01\n\n- Initial release\n";
    close_out ch;
    let res = Release_manager.validate_changelog dir "1.2.3" in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    res = Ok ());

  test_pm "validate_changelog fails on missing entry" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-release-nolog" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote dir)));
    let ch = open_out (Filename.concat dir "CHANGELOG.md") in
    output_string ch "# Changelog\n\n## [0.1.0]\n";
    close_out ch;
    let res = Release_manager.validate_changelog dir "1.2.3" in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    match res with Error _ -> true | Ok _ -> false);

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Documentation Manager:\n";

  test_pm "validate_docs accepts valid structure" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-docs-valid" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s/docs" (Filename.quote dir)));
    ignore (Sys.command (Printf.sprintf "touch %s/docs/index.md" (Filename.quote dir)));
    let res = Documentation_manager.validate_docs dir in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    res = Ok ());

  test_pm "validate_docs rejects missing docs dir" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-docs-missing" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote dir)));
    let res = Documentation_manager.validate_docs dir in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    match res with Error _ -> true | Ok _ -> false);

  test_pm "validate_docs rejects missing index.md" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-docs-noindex" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s/docs" (Filename.quote dir)));
    let res = Documentation_manager.validate_docs dir in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    match res with Error _ -> true | Ok _ -> false);

  print_newline ();

  (* ===================================================== *)
  Printf.printf "Package Manager — Renv Resolver:\n";

  test_pm "split_packages parses CRAN and GitHub/GitLab packages correctly" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-renv-valid" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote dir)));
    let ch = open_out (Filename.concat dir "renv.lock") in
    output_string ch {|{
  "R": {
    "Version": "4.3.1",
    "Repositories": [
      {
        "Name": "CRAN",
        "URL": "https://cloud.r-project.org"
      }
    ]
  },
  "Packages": {
    "digest": {
      "Package": "digest",
      "Version": "0.6.35",
      "Source": "Repository",
      "Repository": "CRAN",
      "Requirements": [
        "R",
        "methods"
      ],
      "Hash": "cf5541604a11f2fc362a2656910609f0"
    },
    "mygitpkg": {
      "Package": "mygitpkg",
      "Version": "1.0.0",
      "Source": "GitHub",
      "RemoteType": "github",
      "RemoteUsername": "user",
      "RemoteRepo": "mygitpkg",
      "RemoteRef": "main",
      "RemoteSha": "abc1234def",
      "Requirements": [
        "digest"
      ],
      "Hash": "abc..."
    },
    "mygitlabpkg": {
      "Package": "mygitlabpkg",
      "Version": "1.0.0",
      "Source": "GitLab",
      "RemoteType": "gitlab",
      "RemoteUsername": "gitlabuser",
      "RemoteRepo": "mygitlabpkg",
      "RemoteRef": "main",
      "RemoteSha": "xyz9876abc",
      "Requirements": [
        "digest"
      ],
      "Hash": "xyz...",
      "RemoteSubdir": "subdir-path"
    }
  }
}|};
    close_out ch;
    let res = Renv_resolver.split_packages ~project_root:dir in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    match res with
    | Ok (cran, git) ->
      List.mem "digest" cran
      && List.length git = 2
      && List.exists (fun g -> g.Package_types.rgd_name = "mygitpkg" && g.rgd_git_url = "https://github.com/user/mygitpkg" && g.rgd_rev = "abc1234def" && g.rgd_cran_inputs = ["digest"] && g.rgd_git_inputs = [] && g.rgd_subdir = None) git
      && List.exists (fun g -> g.Package_types.rgd_name = "mygitlabpkg" && g.rgd_git_url = "https://gitlab.com/gitlabuser/mygitlabpkg" && g.rgd_rev = "xyz9876abc" && g.rgd_cran_inputs = ["digest"] && g.rgd_git_inputs = [] && g.rgd_subdir = Some "subdir-path") git
    | Error _ -> false);

  test_pm "split_packages handles remotes with tags and user prefixes" (fun () ->
    let dir = Filename.get_temp_dir_name () ^ "/t-renv-remotes" in
    ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote dir)));
    let ch = open_out (Filename.concat dir "renv.lock") in
    output_string ch {|{
  "Packages": {
    "dep_pkg": {
      "Package": "dep_pkg",
      "Source": "GitHub",
      "RemoteUsername": "user",
      "RemoteRepo": "dep_pkg",
      "RemoteSha": "hash1"
    },
    "main_pkg": {
      "Package": "main_pkg",
      "Source": "GitHub",
      "RemoteUsername": "user",
      "RemoteRepo": "main_pkg",
      "RemoteSha": "hash2",
      "Remotes": "github::user/dep_pkg@v1.0"
    }
  }
}|};
    close_out ch;
    let res = Renv_resolver.split_packages ~project_root:dir in
    ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
    match res with
    | Ok (_, git) ->
      List.length git = 2
      && List.exists (fun g -> g.Package_types.rgd_name = "main_pkg" && List.mem "dep_pkg" g.rgd_git_inputs && not (List.mem "dep_pkg" g.rgd_cran_inputs)) git
    | Error _ -> false);

  test_pm "split_packages returns error when renv.lock is missing" (fun () ->
    match Renv_resolver.split_packages ~project_root:"/nonexistent_directory_foo_bar" with
    | Error _ -> true
    | Ok _ -> false);

  test_pm "parse_r_git_dependencies warns on malformed inline tables" (fun () ->
    let toml = {|
[project]
name = "test"

[r-dependencies]
bad_pkg = { git = "https://github.com/user/bad" } # missing rev
packages = ["dplyr"]
|} in
    match Toml_parser.parse_tproject_toml toml with
    | Ok cfg -> cfg.proj_r_git_dependencies = []
    | Error _ -> false);

  print_newline ();
  Printf.printf "Package Manager — DESCRIPTION/NAMESPACE parser:\n";

  let sample_description = {|
Package: testpkg
Title: A Test Package
Version: 1.0.0
Depends:
    R (>= 3.5),
    methods
Imports:
    dplyr (>= 1.0.0),
    tidyr,
    ggplot2
LinkingTo:
    Rcpp,
    RcppArmadillo
Remotes:
    user/brotools,
    gitlab::user/anotherpkg
Description: A package used for testing.
|} in

  let sample_namespace = {|
import(dplyr)
importFrom(tidyr, pivot_longer, pivot_wider)
import(ggplot2)
importFrom(Rcpp, evalCpp)
export(my_function)
|} in

  test_pm "parse_dcf_content extracts fields correctly" (fun () ->
    let fields = R_description_resolver.parse_dcf_content sample_description in
    let pkg = List.assoc_opt "Package" fields in
    let vers = List.assoc_opt "Version" fields in
    let imports = List.assoc_opt "Imports" fields in
    pkg = Some "testpkg"
    && vers = Some "1.0.0"
    && (match imports with Some v -> String.contains v ',' | None -> false)
  );

  test_pm "parse_description_deps extracts Imports/Depends/LinkingTo" (fun () ->
    let deps = R_description_resolver.parse_description_deps sample_description in
    List.mem "dplyr" deps
    && List.mem "tidyr" deps
    && List.mem "ggplot2" deps
    && List.mem "Rcpp" deps
    && List.mem "RcppArmadillo" deps
    && not (List.mem "R" deps)
    && not (List.mem "methods" deps)
  );

  test_pm "parse_description_deps strips version specs" (fun () ->
    let deps = R_description_resolver.parse_description_deps sample_description in
    List.mem "dplyr" deps
    && not (List.exists (fun d -> String.contains d '(') deps)
  );

  test_pm "parse_remotes_field extracts remote package names" (fun () ->
    let fields = R_description_resolver.parse_dcf_content sample_description in
    match R_description_resolver.get_dcf_field fields "Remotes" with
    | Some remotes ->
      let pkgs = R_description_resolver.parse_remotes_field remotes in
      List.mem "brotools" pkgs && List.mem "anotherpkg" pkgs
      && List.length pkgs = 2
    | None -> false
  );

  test_pm "parse_namespace_deps extracts imports" (fun () ->
    let deps = R_description_resolver.parse_namespace_deps sample_namespace in
    List.mem "dplyr" deps
    && List.mem "tidyr" deps
    && List.mem "ggplot2" deps
    && List.mem "Rcpp" deps
    && List.length deps = 4
  );

  test_pm "parse empty DESCRIPTION returns no deps" (fun () ->
    let deps = R_description_resolver.parse_description_deps "" in
    deps = []
  );

  test_pm "parse empty NAMESPACE returns no deps" (fun () ->
    let deps = R_description_resolver.parse_namespace_deps "" in
    deps = []
  );

  test_pm "auto_detect_all returns deps unchanged when inputs already populated" (fun () ->
    let dep : Package_types.r_git_dependency =
      { rgd_name = "testpkg"; rgd_git_url = "https://example.com/testpkg"; rgd_rev = "abc123";
        rgd_cran_inputs = ["dplyr"]; rgd_git_inputs = []; rgd_subdir = None }
    in
    let result = R_description_resolver.auto_detect_all ~cache_root:"/nonexistent" ~deps:[dep] in
    match result with
    | [d] -> d.rgd_cran_inputs = ["dplyr"] && d.rgd_git_inputs = []
    | _ -> false
  );

  test_pm "parse_namespace_deps handles import(pkg, except = ...) and multi-parameter forms" (fun () ->
    let ns = "import(pkg1, except = c(a, b))\nimport(pkg2, pkg3, except = a)\nimportFrom(pkg4, fun1, fun2)" in
    let deps = R_description_resolver.parse_namespace_deps ns in
    List.mem "pkg1" deps && List.mem "pkg2" deps && List.mem "pkg3" deps && List.mem "pkg4" deps && List.length deps = 4
  );

  test_pm "parse_remotes_field skips unsupported remote types" (fun () ->
    let remotes = "github::user/repo, gitlab::user/repo2, url::https://example.com/repo, local::/path/to/repo, bioconductor::Biobase" in
    let pkgs = R_description_resolver.parse_remotes_field remotes in
    List.mem "repo" pkgs && List.mem "repo2" pkgs && List.length pkgs = 2
  );

  print_newline ()
