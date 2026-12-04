(* src/package_manager/nix_generator.ml *)
(* Generate and update flake.nix files from T package dependencies *)

open Package_types

(* The JPMML tool table lives in Nix_utils so the pipeline emitter cannot
   drift from this generator. *)
let requested_pmml_jar_tools additional_tools =
  List.filter
    (fun (tool, _, _) -> List.mem tool additional_tools)
    Nix_utils.pmml_jar_tools

let strip_pmml_jar_tools additional_tools =
  List.filter (fun tool -> not (Nix_utils.is_pmml_jar_tool tool)) additional_tools

(* Shared shellHook fragment: re-export R_LIBS_SITE for editors (e.g. Positron)
   that bypass the r-env wrapper and start base R directly. The wrapper sets
   R_LIBS_SITE internally; direnv shells re-export it here. Empty R output
   leaves any existing value untouched (no leading `:`), stderr is silenced. *)
let r_libs_site_hook =
  "            # Export R library paths for editors that bypass the r-env wrapper (e.g. Positron).\n" ^
  "            # The r-env binary wrapper sets R_LIBS_SITE internally. Positron reads R_HOME_DIR\n" ^
  "            # from the shim and then starts base R directly, so re-export here for direnv.\n" ^
  "            if command -v R >/dev/null 2>&1; then\n" ^
  "              _t_r_libs=\"$(R --no-init-file --no-site-file --slave --no-restore -e 'cat(Sys.getenv(\"R_LIBS_SITE\"))' 2>/dev/null)\"\n" ^
  "              if [ -n \"$_t_r_libs\" ]; then\n" ^
  "                export R_LIBS_SITE=\"$_t_r_libs:''${R_LIBS_SITE:-}\"\n" ^
  "              fi\n" ^
  "              unset _t_r_libs\n" ^
  "            fi\n"

(* Nix snippet wrapping a uv venv derivation so its binaries carry
   LD_LIBRARY_PATH. [venv_var] is the Nix expression for the raw venv
   (e.g. [py-venv]). mkVirtualEnv carries no wrapper (unlike withPackages,
   makeWrapperArgs would be silently ignored), so wrap the venv binaries
   explicitly. The wrapper scopes LD_LIBRARY_PATH to Python processes only:
   a global shell export would leak the project's libstdc++ onto t, R, and
   Julia. Sourced activate files are skipped — wrapping them would break
   `source activate`. C/C++ runtimes cover editor tooling (e.g. pyzmq),
   BLAS/Fortran covers numpy. Node builds keep the raw venv and scope their
   libs per-derivation instead (see ld_extra). *)
let uv_venv_wrapper_nix venv_var =
  "        py-env = pkgs.symlinkJoin {\n" ^
  "          name = \"t-python-uv-env\";\n" ^
  "          paths = [ " ^ venv_var ^ " ];\n" ^
  "          nativeBuildInputs = [ pkgs.makeWrapper ];\n" ^
  "          postBuild = ''\n" ^
  (* The lib list is Linux-only: LD_LIBRARY_PATH is a no-op on macOS, so
     skip wrapping there instead of building openblas/gfortran into py-env
     just to set an empty variable. The -n guard keeps macOS shells working
     even if the list ever evaluates empty. *)
  "            libs=\"${pkgs.lib.makeLibraryPath (pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.stdenv.cc.cc.lib pkgs.zlib pkgs.openblas pkgs.gfortran.cc.lib ])}\"\n" ^
  "            for f in $out/bin/*; do\n" ^
  "              case \"$(basename \"$f\")\" in\n" ^
  "                activate* | Activate*) continue ;;\n" ^
  "              esac\n" ^
  "              if [ -f \"$f\" ] && [ -n \"$libs\" ]; then\n" ^
  "                wrapProgram \"$f\" --prefix LD_LIBRARY_PATH : \"$libs\"\n" ^
  "              fi\n" ^
  "            done\n" ^
  "          '';\n" ^
  "        };\n"


(* Nixpkgs attribute for a Julia version string from tproject.toml
   ([jl-dependencies].version, default "lts").
   "lts" maps to julia-bin, matching the root flake: julia-lts (1.10.x)
   is flagged insecure upstream (vendored MbedTLS/curl) and refuses to
   evaluate without an explicit permittedInsecurePackages allowance, so
   emitted flakes must not select it. "stable"/"bin" select the same
   stable binary build. Dotted versions select the versioned attribute
   ("1.13" -> julia_113). *)
let julia_attr_of_version v =
  match String.lowercase_ascii (String.trim v) with
  | "lts" | "stable" | "bin" -> "julia-bin"
  | _ ->
    let parts = List.filter (fun s -> s <> "")
      (String.split_on_char '.' v) in
    let digits = match parts with
      | a :: b :: _ -> a ^ b
      | [a] -> a
      | [] -> v in
    "julia_" ^ digits

let julia_depot_sandbox_hook =
  "            # Create a local Julia depot directory for sandbox guards\n\
   \            julia_depot_dir=\"$PWD/.t_julia_depot\"\n\
   \            mkdir -p \"$julia_depot_dir/config\"\n\
   \            cat > \"$julia_depot_dir/config/startup.jl\" <<'EOF'\n\
   const _tlang_pkg_id = Base.PkgId(Base.UUID(\"44cfe95a-1eb2-52ea-b672-e2afdf69b78f\"), \"Pkg\")\n\
   const _tlang_real_pkg = Base.require(_tlang_pkg_id)\n\n\
   module _TlangGuardPkg\n\
   \  import Main: _tlang_real_pkg\n\
   \  export add, rm, update, develop\n\
   \  msg = \"Don't use imperative package management in this T Julia environment. Declare packages in tproject.toml, run `t update`, and re-enter `nix develop`.\"\n\
   \  add(args...; kwargs...) = error(msg)\n\
   \  rm(args...; kwargs...) = error(msg)\n\
   \  update(args...; kwargs...) = error(msg)\n\
   \  develop(args...; kwargs...) = error(msg)\n\
   \  # Delegate read-only Pkg operations to the real Pkg module\n\
   \  const _real = _tlang_real_pkg\n\
   \  status(args...; kwargs...) = _real.status(args...; kwargs...)\n\
   \  dependencies(args...; kwargs...) = _real.dependencies(args...; kwargs...)\n\
   \  instantiate(args...; kwargs...) = _real.instantiate(args...; kwargs...)\n\
   \  activate(args...; kwargs...) = _real.activate(args...; kwargs...)\n\
   \  project(args...; kwargs...) = _real.project(args...; kwargs...)\n\
   \  compat(args...; kwargs...) = _real.compat(args...; kwargs...)\n\
   end\n\n\
   if isinteractive()\n\
   \  const _tlang_repl_id = Base.PkgId(Base.UUID(\"3fa0cd96-eef1-5676-8a61-b3b8758bbffb\"), \"REPL\")\n\
   \  try\n\
   \    _tlang_repl = Base.require(_tlang_repl_id)\n\n\
   \    function _tlang_install_packages_hook(pkgs::Vector{Symbol})\n\
   \      pkg_str = join(string.(pkgs), \", \")\n\
   \      println(\" │ Packages [\", pkg_str, \"] not found, but packages named [\", pkg_str, \"] are available from\")\n\
   \      println(\" │ a registry.\")\n\
   \      println(\" │ Install packages?\")\n\
   \      println(\" │   (project) pkg> add \", pkg_str)\n\
   \      print(\" └ (y/n) [y]: \")\n\
   \      flush(stdout)\n\
   \      response = lowercase(strip(readline(stdin)))\n\
   \      if response == \"\" || response == \"y\" || response == \"yes\"\n\
   \        println(\"\\nDon't use interactive package installation in this T Julia environment.\")\n\
   \        println(\"Declare packages in tproject.toml, run `t update`, and re-enter `nix develop`.\\n\")\n\
   \      else\n\
   \        println(\"Cancelled.\")\n\
   \      end\n\
   \      return false\n\
   \    end\n\n\
   \    pushfirst!(_tlang_repl.install_packages_hooks, _tlang_install_packages_hook)\n\n\
   \    # Replace Pkg in loaded_modules with the guard\n\
   \    Base.loaded_modules[_tlang_pkg_id] = _TlangGuardPkg\n\
   \  catch err\n\
   \    # Suppress any startup errors so Julia doesn't fail to launch\n\
   \  end\n\n\
   \  using Pkg\n\
   end # if isinteractive()\n\
   EOF\n\
   \            export JULIA_DEPOT_PATH=\"$julia_depot_dir:''${JULIA_DEPOT_PATH:-}\"\n"

let r_profile_sandbox_hook =
  "            # Create a local R profile directory for sandbox guards\n\
   \            r_profile_dir=\"$PWD/.t_r_profile\"\n\
   \            mkdir -p \"$r_profile_dir\"\n\
   \            cat > \"$r_profile_dir/.Rprofile\" <<'EOF'\n\
   options(prompt='r> ', continue='r+ ')\n\
   install.packages <- function(...) stop(\"Don't use install.packages() in this T R environment. Declare packages in tproject.toml, run `t update`, and re-enter `nix develop`.\", call. = FALSE)\n\
   update.packages <- function(...) stop(\"Don't use update.packages() in this T R environment. Declare packages in tproject.toml, run `t update`, and re-enter `nix develop`.\", call. = FALSE)\n\
   remove.packages <- function(...) stop(\"Don't use remove.packages() in this T R environment. Declare packages in tproject.toml, run `t update`, and re-enter `nix develop`.\", call. = FALSE)\n\
   EOF\n\
   \            export R_PROFILE_USER=\"$r_profile_dir/.Rprofile\"\n"

let python_guard_sandbox_hook =
  "            # Create a local Python guard directory\n\
   \            python_guard_dir=\"$PWD/.t_python_guard\"\n\
   \            python_guard_bin=\"$python_guard_dir/bin\"\n\
   \            python_guard_lib=\"$python_guard_dir/python\"\n\
   \            mkdir -p \"$python_guard_bin\" \"$python_guard_lib\"\n\n\
   \            for tool in pip pip3 uv poetry conda mamba micromamba easy_install; do\n\
   \              cat > \"$python_guard_bin/$tool\" <<EOF\n\
   #!/usr/bin/env sh\n\
   printf \"Don't use $tool in this T Python environment. Declare packages in tproject.toml, run 't update', and re-enter 'nix develop'.\\n\" >&2\n\
   exit 1\n\
   EOF\n\
   \              chmod +x \"$python_guard_bin/$tool\"\n\
   \            done\n\n\
   \            cat > \"$python_guard_lib/pip.py\" <<'EOF'\n\
   raise SystemExit(\"Don't use python -m pip in this T Python environment. Declare packages in tproject.toml, run `t update`, and re-enter `nix develop`.\")\n\
   EOF\n\n\
   \            export PATH=\"$python_guard_bin:$PATH\"\n\
   \            export PYTHONPATH=\"$python_guard_lib:''${PYTHONPATH:-}\"\n"



(** Ensure that the "JSON" dependency is present in the list of Julia dependencies.
    T-Lang's polyglot interop uses JSON serialization for data exchange with Julia. *)
let ensure_julia_json_dep deps =
  if List.mem "JSON" deps then deps else "JSON" :: deps

(** Convert a git URL like "https://github.com/user/repo" to a flake input
    like "github:user/repo/tag".
    Supports github.com and gitlab.com URLs. *)
let git_url_to_flake_input (dep : dependency) : (string, string) result =
  let url = dep.git_url in
  let tag = dep.tag in
  (* Strip trailing .git if present *)
  let url = if String.length url > 4 && String.sub url (String.length url - 4) 4 = ".git"
            then String.sub url 0 (String.length url - 4) else url in
  (* Try to parse github.com URLs *)
  let try_prefix prefix scheme =
    let plen = String.length prefix in
    if String.length url >= plen && String.sub url 0 plen = prefix then
      let path = String.sub url plen (String.length url - plen) in
      (* Strip trailing / if present *)
      let path = if String.length path > 0 && path.[String.length path - 1] = '/'
                 then String.sub path 0 (String.length path - 1) else path in
      Some (Printf.sprintf "%s:%s/%s" scheme path tag)
    else None
  in
  match try_prefix "https://github.com/" "github" with
  | Some input -> Ok input
  | None ->
  match try_prefix "https://gitlab.com/" "gitlab" with
  | Some input -> Ok input
  | None ->
    (* For other URLs, use git+url *)
    Ok (Printf.sprintf "git+%s?ref=%s" url tag)

(** Nix-safe identifier: replace hyphens with hyphens (they're valid in Nix),
    but ensure it doesn't start with a digit *)
let nix_safe_name name =
  if String.length name > 0 && name.[0] >= '0' && name.[0] <= '9'
  then "_" ^ name
  else name

(** Validate that a string is a safe Nix package identifier.
    Allowed characters: alphanumeric, hyphen, underscore, dot, plus.
    Must not be empty and must not start with a digit or hyphen.
    Leading hyphens are rejected because no Nix package attribute name starts
    with a hyphen, and allowing them could allow injection via e.g. "--eval".
    This prevents injection of arbitrary Nix code from user-controlled TOML fields. *)
let is_valid_nix_pkg_name s =
  let n = String.length s in
  if n = 0 then false
  else
    let first = s.[0] in
    if (first >= '0' && first <= '9') || first = '-' then false
    else
      let rec check i =
        if i >= n then true
        else
          let c = s.[i] in
          if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
             (c >= '0' && c <= '9') || c = '-' || c = '_' || c = '.' || c = '+'
          then check (i + 1)
          else false
      in
      check 0

(** Filter a list of package names to only valid Nix identifiers.
    Prints a warning for each rejected entry so users are informed
    when their config contains an invalid or potentially unsafe identifier. *)
let safe_pkg_names ?(warn = true) names =
  List.filter (fun name ->
    if is_valid_nix_pkg_name name then true
    else begin
      if warn then
        Printf.eprintf
          "Warning: skipping invalid Nix package identifier %S (only alphanumeric, -, _, ., + are allowed)\n%!"
          name;
      false
    end
  ) names

(** Generate a complete project flake.nix from dependencies *)
let generate_project_flake
    ~(project_name : string)
    ~(nixpkgs_date : string)
    ~(t_version : string)
    ~(uv2nix_commit : string)
    ~(deps : dependency list)
    ?(r_deps : string list = [])
    ?(r_git_deps : Package_types.r_git_dependency list = [])
    ?(py_deps : string list = [])
    ?(py_version : string = "python314")
    ?(py_resolver : string = "nixpkgs")
    ?(py_workspace : string = "python")
    ?(jl_deps : string list = [])
    ?(jl_version : string = "lts")
    ?(additional_tools : string list = [])
    ?(latex_pkgs : string list = [])
    ?(use_atelier : bool = false)
    ?(warn_invalid_pkg_names : bool = true)
    () : string =
  let additional_tools = safe_pkg_names ~warn:warn_invalid_pkg_names additional_tools in
  (* Slim shells: node builds use pipeline.nix's own envs, so the dev shell
     only needs full runtime envs when the project declares that runtime.
     renv-family resolvers already merged lockfile packages into r_deps /
     r_git_deps before this call, so empty lists genuinely mean "no R".
     Bare interpreters stay available for ad-hoc use. Adding any dependency
     and running `t update` restores the full env. *)
  let use_r = r_deps <> [] || r_git_deps <> [] in
  let use_uv = py_resolver = "uv" in
  let use_py = py_deps <> [] || use_uv in
  let use_jl = jl_deps <> [] in
  let jl_deps = ensure_julia_json_dep jl_deps in
  (* `tlang` is provided via `tlang-r`, not nixpkgs `rPackages`. Filter it
     defensively in case an old `tproject.toml` still lists it. *)
  let r_deps = List.filter (fun p -> p <> "tlang") r_deps in
  let has_atelier_in_tools = List.mem "atelier" additional_tools in
  let effective_use_atelier = use_atelier || has_atelier_in_tools in
  let additional_tools = List.filter (fun t -> t <> "atelier") additional_tools in
  let pmml_jar_tools_requested = requested_pmml_jar_tools additional_tools in
  let additional_tools = strip_pmml_jar_tools additional_tools in
  let has_quarto = List.mem "quarto" additional_tools in
  let latex_pkgs = safe_pkg_names ~warn:warn_invalid_pkg_names latex_pkgs in
  let buf = Buffer.create 2048 in
  (* Inputs section *)
  let dep_input_names = List.map (fun d -> nix_safe_name d.dep_name) deps in
  let all_output_args =
    ["self"; "nixpkgs"; "flake-utils"; "t-lang"] @
    (if use_uv then ["pyproject-nix"; "uv2nix"; "pyproject-build-systems"] else []) @
    (if effective_use_atelier then ["atelier"] else []) @ dep_input_names in
  Buffer.add_string buf "{\n";
  Printf.bprintf buf "  description = \"%s — a T data analysis project\";\n\n"
    project_name;
  Buffer.add_string buf "  inputs = {\n";
  Printf.bprintf buf "    nixpkgs.url = \"github:rstats-on-nix/nixpkgs/%s\";\n"
    nixpkgs_date;
  Buffer.add_string buf "    flake-utils.url = \"github:numtide/flake-utils\";\n";
  let tlang_url = match Sys.getenv_opt "TLANG_FLAKE_URL" with Some url -> url | None -> Printf.sprintf "github:b-rodrigues/tlang/v%s" t_version in Printf.bprintf buf "    t-lang.url = \"%s\";\n" tlang_url;
  if use_uv then begin
    Buffer.add_string buf "    # Optional UV/uv2nix Python dependency backend\n";
    Buffer.add_string buf "    pyproject-nix.url = \"github:pyproject-nix/pyproject.nix\";\n";
    Printf.bprintf buf "    uv2nix.url = \"github:pyproject-nix/uv2nix/%s\";\n" uv2nix_commit;
    Buffer.add_string buf "    pyproject-build-systems.url = \"github:pyproject-nix/build-system-pkgs\";\n";
    Buffer.add_string buf "    uv2nix.inputs.pyproject-nix.follows = \"pyproject-nix\";\n";
    Buffer.add_string buf "    pyproject-build-systems.inputs.pyproject-nix.follows = \"pyproject-nix\";\n";
  end;
  if effective_use_atelier then begin
    Buffer.add_string buf "    # Atelier IDE (tmux-based TUI for T)\n";
    Buffer.add_string buf "    atelier.url = \"github:b-rodrigues/atelier/main\";\n";
  end;
  if deps <> [] then begin
    Buffer.add_string buf "\n";
    Buffer.add_string buf "    # T packages — synced from tproject.toml by 't update'\n";
    List.iter (fun dep ->
      match git_url_to_flake_input dep with
      | Ok input ->
        Printf.bprintf buf "    %s.url = \"%s\";\n"
          (nix_safe_name dep.dep_name) input
      | Error _ -> ()
    ) deps
  end;
  Buffer.add_string buf "  };\n\n";
  (* nixConfig *)
  Buffer.add_string buf "  nixConfig = {\n";
  Buffer.add_string buf "    extra-substituters = [\n";
  Buffer.add_string buf "      \"https://rstats-on-nix.cachix.org\"\n";
  Buffer.add_string buf "    ];\n";
  Buffer.add_string buf "    extra-trusted-public-keys = [\n";
  Buffer.add_string buf "      \"rstats-on-nix.cachix.org-1:vdiiVgocg6WeJrODIqdprZRUrhi1JzhBnXv7aWI6+F0=\"\n";
  Buffer.add_string buf "    ];\n";
  Buffer.add_string buf "  };\n\n";
  (* Outputs *)
  Printf.bprintf buf "  outputs = { %s }:\n"
    (String.concat ", " all_output_args);
  Buffer.add_string buf "    flake-utils.lib.eachDefaultSystem (system:\n";
  Buffer.add_string buf "      let\n";
  Buffer.add_string buf "        pkgs = nixpkgs.legacyPackages.${system};\n";
  if deps <> [] then begin
    Buffer.add_string buf "\n";
    Buffer.add_string buf "        # T package dependencies (from tproject.toml)\n";
    Buffer.add_string buf "        tPackages = [\n";
    List.iter (fun dep ->
      Printf.bprintf buf "          %s.packages.${system}.default\n"
        (nix_safe_name dep.dep_name)
    ) deps;
    Buffer.add_string buf "        ];\n"
  end;
  if r_git_deps <> [] then begin
    let deduplicate_r_git_deps deps =
      let rec keep_unique seen acc = function
        | [] -> List.rev acc
        | dep :: rest ->
          if List.mem dep.Package_types.rgd_name seen then
            keep_unique seen acc rest
          else
            keep_unique (dep.rgd_name :: seen) (dep :: acc) rest
      in
      keep_unique [] [] deps
    in
    let r_git_deps = deduplicate_r_git_deps r_git_deps in
    Buffer.add_string buf "\n";
    Buffer.add_string buf "        # R git packages\n";
    Buffer.add_string buf "        rGitPkgSet = rec {\n";
    List.iter (fun g ->
      let nixify_r_pkg_name name =
        String.concat "_" (String.split_on_char '.' name)
      in
      let inputs_str =
        if g.rgd_cran_inputs = [] && g.rgd_git_inputs = [] then ""
        else
          let cran_deps = String.concat " " (List.map nixify_r_pkg_name g.rgd_cran_inputs) in
          let git_deps = String.concat " " (List.map nixify_r_pkg_name g.rgd_git_inputs) in
          let cran_part = if g.rgd_cran_inputs = [] then "[]" else "(with pkgs.rPackages; [ " ^ cran_deps ^ " ])" in
          let git_part = if g.rgd_git_inputs = [] then "[]" else "[ " ^ git_deps ^ " ]" in
          "            propagatedBuildInputs = " ^ cran_part ^ " ++ " ^ git_part ^ " ++ [ pkgs.R pkgs.gettext ];\n"
      in
      let source_root =
        match g.rgd_subdir with
        | Some s -> Printf.sprintf "            sourceRoot = %s;\n" (Nix_utils.nix_double_quote ("source/" ^ s))
        | None -> ""
      in
      Printf.bprintf buf {|          %s = pkgs.rPackages.buildRPackage {
            pname = %s;
            name = %s;
            src = builtins.fetchGit {
              url = %s;
              rev = %s;
            };
%s%s          };
|}        (nixify_r_pkg_name g.rgd_name) (Nix_utils.nix_double_quote g.rgd_name) (Nix_utils.nix_double_quote g.rgd_name) (Nix_utils.nix_double_quote g.rgd_git_url) (Nix_utils.nix_double_quote g.rgd_rev) source_root inputs_str
    ) r_git_deps;
    Buffer.add_string buf "        };\n";
    Buffer.add_string buf "        rGitPkgs = builtins.attrValues rGitPkgSet;\n";
  end;
  Buffer.add_string buf "\n";
  (* The tlang companion package is always present: `library(tlang)` in an
     ad-hoc shell R session is documented (debugging guide), so even a
     project with no declared R packages keeps a minimal wrapper around
     it. User packages extend the same list when declared. *)
  Buffer.add_string buf "        rpkgs = with pkgs.rPackages; [\n";
  Buffer.add_string buf "          t-lang.packages.${system}.tlang-r\n";
  if use_r then begin
  List.iter (fun dep ->
    let nixified = String.concat "_" (String.split_on_char '.' dep) in
    Printf.bprintf buf "          %s\n" nixified
  ) r_deps;
  end;
  if use_r && r_git_deps <> [] then
    Buffer.add_string buf "        ] ++ rGitPkgs;\n"
  else
    Buffer.add_string buf "        ];\n";
  Buffer.add_string buf "\n";
  Buffer.add_string buf "        # R environment\n";
  Buffer.add_string buf "        r-env = (pkgs.rWrapper.override {\n";
  Buffer.add_string buf "          packages = rpkgs;\n";
  Buffer.add_string buf "        }).overrideAttrs (finalAttrs: previousAttrs: {\n";
  Buffer.add_string buf "          buildCommand = previousAttrs.buildCommand + ''\n";
  Buffer.add_string buf "            # Positron on Linux only lists an R binary that looks like the\n";
  Buffer.add_string buf "            # official R shell wrapper (see getRHomePathLinux in\n";
  Buffer.add_string buf "            # extensions/positron-r/src/r-installation.ts): the file must\n";
  Buffer.add_string buf "            # contain '# Shell wrapper for R executable', a 'R_HOME_DIR=...' line,\n";
  Buffer.add_string buf "            # and an 'if test \"''${R_HOME_DIR}\" = \"...\"; then' line. rWrapper\n";
  Buffer.add_string buf "            # ships $out/bin/R as an ELF binary (makeWrapper), so move it aside\n";
  Buffer.add_string buf "            # and expose a small shell shim with the same package environment.\n";
  Buffer.add_string buf "            if [ ! -f \"$out/bin/R\" ]; then\n";
  Buffer.add_string buf "              echo \"r-env: expected $out/bin/R to exist\" >&2\n";
  Buffer.add_string buf "              exit 1\n";
  Buffer.add_string buf "            fi\n";
  Buffer.add_string buf "            mv \"$out/bin/R\" \"$out/bin/.R-elf\"\n";
  Buffer.add_string buf "            rHome=\"${pkgs.R}/lib/R\"\n";
  Buffer.add_string buf "            { echo '#!/bin/sh';\n";
  Buffer.add_string buf "              echo '# Shell wrapper for R executable.';\n";
  Buffer.add_string buf "              echo \"R_HOME_DIR=\\\"$rHome\\\"\";\n";
  Buffer.add_string buf "              echo 'if test \"''${R_HOME_DIR}\" = \"'\"$rHome\"'\"; then';\n";
  Buffer.add_string buf "              echo '  :';\n";
  Buffer.add_string buf "              echo 'fi';\n";
  Buffer.add_string buf "              echo \"exec \\\"$out/bin/.R-elf\\\" \\\"\\$@\\\"\";\n";
  Buffer.add_string buf "            } > \"$out/bin/R\"\n";
  Buffer.add_string buf "            chmod +x \"$out/bin/R\"\n";
  Buffer.add_string buf "          '';\n";
  Buffer.add_string buf "        });\n";
  Buffer.add_string buf "\n";
  Buffer.add_string buf "        # Python environment\n";
  if use_uv then begin
    Printf.bprintf buf "        pyWorkspace = uv2nix.lib.workspace.loadWorkspace { workspaceRoot = ./. + \"/%s\"; };\n" py_workspace;
    Buffer.add_string buf "        pyOverlay = pyWorkspace.mkPyprojectOverlay { sourcePreference = \"wheel\"; };\n";
    Printf.bprintf buf "        pySet = (pkgs.callPackage pyproject-nix.build.packages { python = pkgs.%s; }).overrideScope (pkgs.lib.composeManyExtensions [ pyOverlay pyproject-build-systems.overlays.default ]);\n" py_version;
    Buffer.add_string buf "        py-venv = pySet.mkVirtualEnv \"t-python-uv-env\" pyWorkspace.deps.default;\n";
    Buffer.add_string buf (uv_venv_wrapper_nix "py-venv");
  end else if use_py then begin
    Printf.bprintf buf "        py-env = (pkgs.%s.withPackages (python-pkgs: with python-pkgs; [\n" py_version;
    Buffer.add_string buf "          deepdiff\n";
    List.iter (fun dep ->
      Printf.bprintf buf "          %s\n" dep
    ) py_deps;
    Buffer.add_string buf "        ])).override {\n";
    Buffer.add_string buf "          makeWrapperArgs = [\n";
    Buffer.add_string buf "            \"--prefix\" \"LD_LIBRARY_PATH\" \":\" \"${pkgs.lib.makeLibraryPath [ pkgs.stdenv.cc.cc.lib pkgs.zlib ]}\"\n";
    Buffer.add_string buf "          ];\n";
    Buffer.add_string buf "        };\n";
  end else begin
    Buffer.add_string buf "        # No Python packages declared: bare interpreter only (nodes use\n";
    Buffer.add_string buf "        # pipeline.nix envs). Declaring any Python dependency restores py-env.\n";
    Printf.bprintf buf "        py-env = pkgs.%s;\n" py_version;
  end;
  Buffer.add_string buf "\n";
  Buffer.add_string buf "        # Julia environment\n";
  let jl_attr = julia_attr_of_version jl_version in
  if use_jl then begin
  let jl_pkgs_str = " [ " ^ (String.concat " " (List.map (fun p -> "\"" ^ p ^ "\"") jl_deps)) ^ " ]" in
  Printf.bprintf buf "        juliaPkg = pkgs.%s.withPackages%s;\n" jl_attr jl_pkgs_str;
  end else begin
  Buffer.add_string buf "        # No Julia packages declared: bare interpreter only (nodes use\n";
  Buffer.add_string buf "        # pipeline.nix envs). Declaring any Julia dependency restores juliaPkg.\n";
  Printf.bprintf buf "        juliaPkg = pkgs.%s;\n" jl_attr;
  end;
  List.iter
    (fun (tool, jar, _) ->
      Buffer.add_string buf "\n";
      Printf.bprintf buf "        # %s CLI from the jar shipped with t-lang.\n" tool;
      Printf.bprintf buf "        %s = pkgs.writeShellScriptBin \"%s\" ''\n" tool tool;
      Printf.bprintf buf
        "          exec ${pkgs.lib.getExe pkgs.jre_headless} -jar \"${t-lang.packages.${system}.default}/share/java/%s\" \"$@\"\n"
        jar;
      Buffer.add_string buf "        '';\n")
    pmml_jar_tools_requested;
  if additional_tools <> [] then begin
    Buffer.add_string buf "\n";
    Buffer.add_string buf "        # Additional Tools\n";
    Buffer.add_string buf "        additionalTools = with pkgs; [\n";
    List.iter (fun t -> Printf.bprintf buf "          %s\n" t) additional_tools;
    Buffer.add_string buf "        ];\n"
  end;
  if latex_pkgs <> [] then begin
    Buffer.add_string buf "\n";
    Buffer.add_string buf "        # LaTeX Environment\n";
    Buffer.add_string buf "        latex-env = pkgs.texlive.combine {\n";
    Buffer.add_string buf "          inherit (pkgs.texlive) scheme-small;\n";
    List.iter (fun p -> Printf.bprintf buf "          inherit (pkgs.texlive) %s;\n" p) latex_pkgs;
    Buffer.add_string buf "        };\n"
  end;
  Buffer.add_string buf "      in\n";
  Buffer.add_string buf "      {\n";
  Buffer.add_string buf "        devShells.default = pkgs.mkShell {\n";
  Buffer.add_string buf "          buildInputs = [\n";
  Buffer.add_string buf "            t-lang.packages.${system}.default\n";
            Buffer.add_string buf "            r-env\n";
            Buffer.add_string buf "            py-env\n";
            Buffer.add_string buf "            juliaPkg\n";
            Buffer.add_string buf "            t-lang.packages.${system}.tlang-julia-path\n";
             if effective_use_atelier then Buffer.add_string buf "            atelier.packages.${system}.default\n";
            if latex_pkgs <> [] then Buffer.add_string buf "            latex-env\n";
  let extra_pkgs = 
    (if additional_tools <> [] then " ++ additionalTools" else "") ^
    (match pmml_jar_tools_requested with
     | [] -> ""
     | tools ->
       " ++ [ " ^ String.concat " " (List.map (fun (tool, _, _) -> tool) tools) ^ " ]") ^
    (if deps <> [] then " ++ tPackages" else "")
  in
  Buffer.add_string buf (Printf.sprintf "          ]%s;\n" extra_pkgs);
  Buffer.add_string buf "\n";
  Buffer.add_string buf "          shellHook = ''\n";
  if deps <> [] then begin
    Buffer.add_string buf "            export T_PACKAGE_PATH=\"";
    List.iteri (fun i dep ->
      if i > 0 then Buffer.add_char buf ':';
      Printf.bprintf buf "${%s.packages.${system}.default}/lib/t/packages" (nix_safe_name dep.dep_name)
    ) deps;
    Buffer.add_string buf ":''${T_PACKAGE_PATH:-}\"\n"
  end;
  Printf.bprintf buf "            export PYTHONPATH=\"${t-lang.packages.${system}.default}/share/tlang/py-package/src:''${PYTHONPATH:-}\"\n";
  (* No global LD_LIBRARY_PATH for either resolver: the nixpkgs py-env wrapper
     and the uv venv wrapper above scope the runtime libs to Python processes
     only, so t, R, and Julia keep their own libstdc++ (b23fa59). Node builds
     scope their libs per-derivation instead (see ld_extra). *)
  Printf.bprintf buf "            export JULIA_LOAD_PATH=\":${t-lang.packages.${system}.tlang-julia-path}:''${JULIA_LOAD_PATH:-}\"\n";
  Buffer.add_string buf r_libs_site_hook;
  Buffer.add_string buf julia_depot_sandbox_hook;
  Buffer.add_string buf r_profile_sandbox_hook;
  Buffer.add_string buf python_guard_sandbox_hook;
  Printf.bprintf buf "            echo \"==================================================\"\n";
  Printf.bprintf buf "            echo \"T Project: %s\"\n" project_name;
  Printf.bprintf buf "            echo \"==================================================\"\n";
  Buffer.add_string buf "            echo \"\"\n";
  Buffer.add_string buf "            echo \"Available commands:\"\n";
  Buffer.add_string buf "            echo \"  t repl              - Start T REPL\"\n";
  Buffer.add_string buf "            echo \"  t run <file>        - Run a T file\"\n";
  Buffer.add_string buf "            echo \"  t test              - Run tests\"\n";
  Buffer.add_string buf "            echo \"\"\n";
  Buffer.add_string buf "            echo \"To add dependencies:\"\n";
  Buffer.add_string buf "            echo \"  * Add them to tproject.toml\"\n";
  Buffer.add_string buf "            echo \"  * Run 't update' to sync flake.nix\"\n";
  Buffer.add_string buf "            echo \"\"\n";
  if has_quarto then begin
    Buffer.add_string buf "            mkdir -p _extensions\n";
    Buffer.add_string buf "            expected_quarto_ext=\"${t-lang.packages.${system}.default}/share/tlang/quarto/tlang\"\n";
    Buffer.add_string buf "            quarto_ext_path=\"_extensions/tlang\"\n";
    Buffer.add_string buf "            quarto_ext_stamp=\"$quarto_ext_path/.tlang-store-path\"\n";
    Buffer.add_string buf "            provision_quarto_ext() {\n";
    Buffer.add_string buf "              rm -rf \"$quarto_ext_path\"\n";
    Buffer.add_string buf "              mkdir -p \"$quarto_ext_path\"\n";
    Buffer.add_string buf "              cp -R \"$expected_quarto_ext\"/. \"$quarto_ext_path\"/\n";
    Buffer.add_string buf "              printf '%s\\n' \"$expected_quarto_ext\" > \"$quarto_ext_stamp\"\n";
    Buffer.add_string buf "              echo \"Provisioned T Quarto extension at _extensions/tlang\"\n";
    Buffer.add_string buf "            }\n";
    Buffer.add_string buf "            if [ -L \"$quarto_ext_path\" ]; then\n";
    Buffer.add_string buf "              provision_quarto_ext\n";
    Buffer.add_string buf "            elif [ -d \"$quarto_ext_path\" ] && [ -f \"$quarto_ext_stamp\" ]; then\n";
    Buffer.add_string buf "              current_quarto_ext=\"$(cat \"$quarto_ext_stamp\")\"\n";
    Buffer.add_string buf "              if [ \"$current_quarto_ext\" != \"$expected_quarto_ext\" ]; then\n";
    Buffer.add_string buf "                provision_quarto_ext\n";
    Buffer.add_string buf "              fi\n";
    Buffer.add_string buf "            elif [ -e \"$quarto_ext_path\" ]; then\n";
    Buffer.add_string buf "              echo \"Quarto extension path _extensions/tlang already exists; leaving it unchanged.\"\n";
    Buffer.add_string buf "            else\n";
    Buffer.add_string buf "              provision_quarto_ext\n";
    Buffer.add_string buf "            fi\n";
    Buffer.add_string buf "            echo \"Quarto is enabled via [additional-tools]. Render {t} chunks with filters: [tlang].\"\n";
    Buffer.add_string buf "            echo \"\"\n";
  end;
  List.iter
    (fun (_, jar, env_suffix) ->
      Printf.bprintf buf
        "            export T_JPMML_%s_JAR=\"${t-lang.packages.${system}.default}/share/java/%s\"\n"
        env_suffix jar)
    pmml_jar_tools_requested;
  if pmml_jar_tools_requested <> [] then
    Buffer.add_string buf "            export T_JPMML_JAVA=\"${pkgs.lib.getExe pkgs.jre_headless}\"\n";
  Buffer.add_string buf "          '';\n";
  Buffer.add_string buf "        };\n";
  Buffer.add_string buf "      }\n";
    Buffer.add_string buf "    );\n";
  Buffer.add_string buf "}\n";
  Buffer.contents buf

(** Generate a complete package flake.nix from dependencies *)
let generate_package_flake
    ~(package_name : string)
    ~(package_version : string)
    ~(nixpkgs_date : string)
    ~(t_version : string)
    ~(deps : dependency list)
    ?(additional_tools : string list = [])
    ?(latex_pkgs : string list = [])
    ?(use_atelier : bool = false)
    ?(warn_invalid_pkg_names : bool = true)
    () : string =
  let additional_tools = safe_pkg_names ~warn:warn_invalid_pkg_names additional_tools in
  let jl_deps = ensure_julia_json_dep [] in
  let latex_pkgs = safe_pkg_names ~warn:warn_invalid_pkg_names latex_pkgs in
  let has_atelier_in_tools = List.mem "atelier" additional_tools in
  let effective_use_atelier = use_atelier || has_atelier_in_tools in
  let additional_tools = List.filter (fun t -> t <> "atelier") additional_tools in
  let pmml_jar_tools_requested = requested_pmml_jar_tools additional_tools in
  let additional_tools = strip_pmml_jar_tools additional_tools in
  let buf = Buffer.create 2048 in
  let dep_input_names = List.map (fun d -> nix_safe_name d.dep_name) deps in
  let all_output_args =
    ["self"; "nixpkgs"; "flake-utils"; "t-lang"] @
    (if effective_use_atelier then ["atelier"] else []) @ dep_input_names in
  Buffer.add_string buf "{\n";
  Printf.bprintf buf "  description = \"%s — a T package\";\n\n"
    package_name;
  Buffer.add_string buf "  inputs = {\n";
  Printf.bprintf buf "    nixpkgs.url = \"github:rstats-on-nix/nixpkgs/%s\";\n"
    nixpkgs_date;
  Buffer.add_string buf "    flake-utils.url = \"github:numtide/flake-utils\";\n";
  let tlang_url = match Sys.getenv_opt "TLANG_FLAKE_URL" with Some url -> url | None -> Printf.sprintf "github:b-rodrigues/tlang/v%s" t_version in Printf.bprintf buf "    t-lang.url = \"%s\";\n" tlang_url;
  if effective_use_atelier then begin
    Buffer.add_string buf "    # Atelier IDE (tmux-based TUI for T)\n";
    Buffer.add_string buf "    atelier.url = \"github:b-rodrigues/atelier/main\";\n";
  end;
  if deps <> [] then begin
    Buffer.add_string buf "\n";
    Buffer.add_string buf "    # Package dependencies — synced from DESCRIPTION.toml by 't update'\n";
    List.iter (fun dep ->
      match git_url_to_flake_input dep with
      | Ok input ->
        Printf.bprintf buf "    %s.url = \"%s\";\n"
          (nix_safe_name dep.dep_name) input
      | Error _ -> ()
    ) deps
  end;
  Buffer.add_string buf "  };\n\n";
  (* Outputs *)
  Printf.bprintf buf "  outputs = { %s }:\n"
    (String.concat ", " all_output_args);
  Buffer.add_string buf "    flake-utils.lib.eachDefaultSystem (system:\n";
  Buffer.add_string buf "      let\n";
  Buffer.add_string buf "        pkgs = nixpkgs.legacyPackages.${system};\n";
  List.iter
    (fun (tool, jar, _) ->
      Buffer.add_string buf "\n";
      Printf.bprintf buf "        # %s CLI from the jar shipped with t-lang.\n" tool;
      Printf.bprintf buf "        %s = pkgs.writeShellScriptBin \"%s\" ''\n" tool tool;
      Printf.bprintf buf
        "          exec ${pkgs.lib.getExe pkgs.jre_headless} -jar \"${t-lang.packages.${system}.default}/share/java/%s\" \"$@\"\n"
        jar;
      Buffer.add_string buf "        '';\n")
    pmml_jar_tools_requested;
  if additional_tools <> [] then begin
    Buffer.add_string buf "\n";
    Buffer.add_string buf "        # Additional Tools\n";
    Buffer.add_string buf "        additionalTools = with pkgs; [\n";
    List.iter (fun t -> Printf.bprintf buf "          %s\n" t) additional_tools;
    Buffer.add_string buf "        ];\n"
  end;
  if latex_pkgs <> [] then begin
    Buffer.add_string buf "\n";
    Buffer.add_string buf "        # LaTeX Environment for documentation\n";
    Buffer.add_string buf "        latex-env = pkgs.texlive.combine {\n";
    Buffer.add_string buf "          inherit (pkgs.texlive) scheme-small;\n";
    List.iter (fun p -> Printf.bprintf buf "          inherit (pkgs.texlive) %s;\n" p) latex_pkgs;
    Buffer.add_string buf "        };\n"
  end;
  Buffer.add_string buf "      in\n";
  Buffer.add_string buf "      {\n";
  (* packages.default *)
  Buffer.add_string buf "        packages.default = pkgs.stdenv.mkDerivation {\n";
  Printf.bprintf buf "          pname = \"t-%s\";\n" package_name;
  Printf.bprintf buf "          version = \"%s\";\n" package_version;
  Buffer.add_string buf "          src = ./.;\n\n";
  Buffer.add_string buf "          buildInputs = [\n";
  List.iter (fun dep ->
    Printf.bprintf buf "            %s.packages.${system}.default\n"
      (nix_safe_name dep.dep_name)
  ) deps;
  Buffer.add_string buf "          ];\n\n";
  Buffer.add_string buf "          installPhase = ''\n";
  Printf.bprintf buf "            mkdir -p $out/lib/t/packages/%s\n" package_name;
  Printf.bprintf buf "            cp -r src $out/lib/t/packages/%s/\n" package_name;
  Buffer.add_string buf "            if [ -d \"help\" ]; then\n";
  Printf.bprintf buf "              cp -r help $out/lib/t/packages/%s/\n" package_name;
  Buffer.add_string buf "            fi\n";
  Buffer.add_string buf "          '';\n\n";
  Buffer.add_string buf "          meta = {\n";
  Printf.bprintf buf "            description = \"%s — a T package\";\n" package_name;
  Buffer.add_string buf "          };\n";
  Buffer.add_string buf "        };\n\n";
  (* devShells.default *)
  Buffer.add_string buf "        devShells.default = pkgs.mkShell {\n";
  Buffer.add_string buf "          buildInputs = [\n";
  Buffer.add_string buf "            t-lang.packages.${system}.default\n";
  Buffer.add_string buf "            t-lang.packages.${system}.tlang-julia-path\n";
  Buffer.add_string buf (Printf.sprintf "            (pkgs.%s.withPackages [ %s ])\n"
    (julia_attr_of_version "lts") (String.concat " " (List.map (fun p -> "\"" ^ p ^ "\"") jl_deps)));
  if effective_use_atelier then Buffer.add_string buf "            atelier.packages.${system}.default\n";
  if latex_pkgs <> [] then Buffer.add_string buf "            latex-env\n";
  List.iter (fun dep ->
    Printf.bprintf buf "            %s.packages.${system}.default\n"
      (nix_safe_name dep.dep_name)
  ) deps;
  let extra_pkgs =
    (if additional_tools <> [] then " ++ additionalTools" else "") ^
    (match pmml_jar_tools_requested with
     | [] -> ""
     | tools ->
       " ++ [ " ^ String.concat " " (List.map (fun (tool, _, _) -> tool) tools) ^ " ]")
  in
  Buffer.add_string buf (Printf.sprintf "          ]%s;\n" extra_pkgs);
  Buffer.add_string buf "\n";
  Buffer.add_string buf "          shellHook = ''\n";
  if deps <> [] then begin
    Buffer.add_string buf "            export T_PACKAGE_PATH=\"";
    List.iteri (fun i dep ->
      if i > 0 then Buffer.add_char buf ':';
      Printf.bprintf buf "${%s.packages.${system}.default}/lib/t/packages" (nix_safe_name dep.dep_name)
    ) deps;
    Buffer.add_string buf ":''${T_PACKAGE_PATH:-}\"\n"
  end;
  Printf.bprintf buf "            export PYTHONPATH=\"${t-lang.packages.${system}.default}/share/tlang/py-package/src:''${PYTHONPATH:-}\"\n";
  Printf.bprintf buf "            export JULIA_LOAD_PATH=\":${t-lang.packages.${system}.tlang-julia-path}:''${JULIA_LOAD_PATH:-}\"\n";
  Buffer.add_string buf julia_depot_sandbox_hook;
  Buffer.add_string buf r_profile_sandbox_hook;
  Buffer.add_string buf python_guard_sandbox_hook;
  Printf.bprintf buf "            echo \"==================================================\"\n";
  Printf.bprintf buf "            echo \"T Package: %s\"\n" package_name;
  Printf.bprintf buf "            echo \"==================================================\"\n";
  Buffer.add_string buf "            echo \"\"\n";
  Buffer.add_string buf "            echo \"Available commands:\"\n";
  Buffer.add_string buf "            echo \"  t repl              - Start T REPL\"\n";
  Buffer.add_string buf "            echo \"  t run <file>        - Run a T file\"\n";
  Buffer.add_string buf "            echo \"  t test              - Run tests\"\n";
  Buffer.add_string buf "            echo \"\"\n";
  Buffer.add_string buf "            echo \"To add dependencies:\"\n";
  Buffer.add_string buf "            echo \"  * Add them to DESCRIPTION.toml\"\n";
  Buffer.add_string buf "            echo \"  * Run 't update' to sync flake.nix\"\n";
  Buffer.add_string buf "            echo \"\"\n";
  List.iter
    (fun (_, jar, env_suffix) ->
      Printf.bprintf buf
        "            export T_JPMML_%s_JAR=\"${t-lang.packages.${system}.default}/share/java/%s\"\n"
        env_suffix jar)
    pmml_jar_tools_requested;
  if pmml_jar_tools_requested <> [] then
    Buffer.add_string buf "            export T_JPMML_JAVA=\"${pkgs.lib.getExe pkgs.jre_headless}\"\n";
  Buffer.add_string buf "          '';\n";
  Buffer.add_string buf "        };\n";
  Buffer.add_string buf "      }\n";
  Buffer.add_string buf "    );\n";
  Buffer.add_string buf "}\n";
  Buffer.contents buf

(** Update a flake.nix file in-place or create a new one.
    Backs up the original to flake.nix.bak if it exists.
    [kind] is either `Project` or `Package`. *)
type flake_kind = Project | Package

let install_flake
    ~(kind : flake_kind)
    ~(name : string)
    ~(version : string)
    ~(nixpkgs_date : string)
    ~(t_version : string)
    ~(uv2nix_commit : string)
    ~(deps : dependency list)
    ?(r_deps : string list = [])
    ?(r_git_deps : Package_types.r_git_dependency list = [])
    ?(r_resolver : string = "nixpkgs")
    ?(py_deps : string list = [])
    ?(py_version : string = "python314")
    ?(py_resolver : string = "nixpkgs")
    ?(py_workspace : string = "python")
    ?(jl_deps : string list = [])
    ?(jl_version : string = "lts")
    ?(additional_tools : string list = [])
    ?(latex_pkgs : string list = [])
    ?(use_atelier : bool = false)
    ~(dir : string)
    ~(dry_run : bool)
    () : (string, string) result =
  let flake_path = Filename.concat dir "flake.nix" in
  let r_deps, r_git_deps =
    if kind = Project && Package_types.is_renv_family_resolver r_resolver then
      match Renv_resolver.split_packages ~project_root:dir with
      | Ok (renv_cran, renv_git) ->
        r_deps @ renv_cran, r_git_deps @ renv_git
      | Error msg ->
        Printf.eprintf "Warning: %s\n%!" msg;
        r_deps, r_git_deps
    else r_deps, r_git_deps
  in
  let r_git_deps =
    if r_git_deps = [] then []
    else R_description_resolver.auto_detect_all ~cache_root:(Filename.concat dir ".t_r_pkg_cache") ~deps:r_git_deps
  in
  let content = match kind with
    | Project ->
      generate_project_flake ~project_name:name ~nixpkgs_date ~t_version ~uv2nix_commit ~deps ~r_deps ~r_git_deps ~py_deps ~py_version ~py_resolver ~py_workspace ~jl_deps ~jl_version ~additional_tools ~latex_pkgs ~use_atelier ()
    | Package ->
      generate_package_flake ~package_name:name ~package_version:version
        ~nixpkgs_date ~t_version ~deps ~additional_tools ~latex_pkgs ~use_atelier ()
  in
  if dry_run then begin
    Printf.printf "=== Dry run: flake.nix would be written to %s ===\n\n" flake_path;
    Printf.printf "%s\n" content;
    Ok content
  end else begin
    try
      (* Backup existing flake.nix *)
      (if Sys.file_exists flake_path then begin
        let bak = flake_path ^ ".bak" in
        let ch = open_in flake_path in
        let old =
          Fun.protect
            ~finally:(fun () -> close_in_noerr ch)
            (fun () -> really_input_string ch (in_channel_length ch))
        in
        let ch_out = open_out bak in
        Fun.protect
          ~finally:(fun () -> close_out_noerr ch_out)
          (fun () -> output_string ch_out old)
      end);
      (* Write new flake.nix *)
      let ch = open_out flake_path in
      Fun.protect
        ~finally:(fun () -> close_out_noerr ch)
        (fun () -> output_string ch content);
      Ok content
    with Sys_error msg ->
      Error ("Failed to write flake.nix: " ^ msg)
  end
