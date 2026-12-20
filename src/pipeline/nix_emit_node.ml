open Ast
open Nix_utils

let indent_string s n =
  let lines = String.split_on_char '\n' s in
  let non_empty_lines = List.filter (fun l -> String.trim l <> "") lines in
  let common_indent =
    match non_empty_lines with
    | [] -> 0
    | first :: _ ->
        let rec count_spaces i =
          if i < String.length first && first.[i] = ' ' then count_spaces (i + 1) else i
        in
        let initial = count_spaces 0 in
        List.fold_left (fun acc line ->
          let rec count i =
            if i < String.length line && line.[i] = ' ' && (i < acc) then count (i + 1) else i
          in
          if String.trim line = "" then acc else count 0
        ) initial non_empty_lines
  in
  let indent = String.make n ' ' in
  lines
  |> List.map (fun line ->
       if String.trim line = "" then ""
       else
         let stripped = if String.length line >= common_indent then String.sub line common_indent (String.length line - common_indent) else line in

         indent ^ stripped)
  |> String.concat "\n"

let strip_hat s = if String.starts_with ~prefix:"^" s then String.sub s 1 (String.length s - 1) else s

let get_format = function
  | Ast.VSerializer s -> Some s.s_format
  | Ast.VString s | Ast.VSymbol s -> Some (strip_hat s |> String.lowercase_ascii)
  | Ast.VDict pairs -> 
      (match List.assoc_opt "format" pairs with
       | Some (VString s) | Some (VSymbol s) -> Some (strip_hat s |> String.lowercase_ascii)
       | Some (VSerializer s) -> Some s.s_format
       | _ -> None)
  | _ -> None


let get_polyglot_snippet ~lang ~kind v =
  match v, lang, kind with
  | Ast.VSerializer s, "R", "writer" -> s.s_r_writer
  | Ast.VSerializer s, "R", "reader" -> s.s_r_reader
  | Ast.VSerializer s, "Python", "writer" -> s.s_py_writer
  | Ast.VSerializer s, "Python", "reader" -> s.s_py_reader
  | Ast.VSerializer s, "Julia", "writer" -> s.s_julia_writer
  | Ast.VSerializer s, "Julia", "reader" -> s.s_julia_reader
  | Ast.VDict pairs, lang, kind ->
      let key = (match lang, kind with
        | "R", "writer" -> "r_writer" | "R", "reader" -> "r_reader"
        | "Python", "writer" -> "py_writer" | "Python", "reader" -> "py_reader"
        | "Julia", "writer" -> "julia_writer" | "Julia", "reader" -> "julia_reader"
        | _ -> "unknown") in
      (match List.assoc_opt key pairs with Some (VRawCode s) -> Some s | _ -> None)
  | _ -> None

let is_ser e f =
  let eval_expr_safe e = Eval.eval_expr (ref Ast.Env.empty) e in
  let ser_val = eval_expr_safe e in
  match get_format ser_val with Some sf -> sf = f | None -> false

let is_des e f =
  let eval_expr_safe e = Eval.eval_expr (ref Ast.Env.empty) e in
  let des_val = eval_expr_safe e in
  match des_val with
  | Ast.VDict pairs -> List.exists (fun (_, v) -> get_format v = Some f) pairs
  | _ -> get_format des_val = Some f

let is_pmml_ser e = is_ser e "pmml"
let is_pmml_des e = is_des e "pmml"

type tlang_tree =
  | Leaf of string
  | Node of (string * tlang_tree) list

(* Per-runtime table mapping a format to its (writer, reader). Top level so
   tests pin it against validation (see mapped_formats_for_runtime): a
   built-in format must validate on exactly the runtimes that map it.
   Readers and writers share it so the two directions cannot disagree.
   A missing entry once made the emitter fall back to the raw format
   string, producing bare default(...) calls in node scripts that spun
   forever (no such builtin exists). *)
let io_fns_for_runtime runtime =
  match runtime with
    | "R" ->
        [ "json", ("r_write_json", "r_read_json");
          "ipc", ("r_write_ipc", "r_read_ipc");
          "parquet", ("r_write_parquet", "r_read_parquet");
          "pmml", ("r_write_pmml", "r_read_pmml");
          "onnx", ("r_write_onnx", "r_read_onnx");
          "csv", ("r_write_csv", "r_read_csv");
          "default", ("saveRDS", "readRDS");
          (* `^tlang` is the legacy spelling of the runtime default. *)
          "tlang", ("saveRDS", "readRDS");
          (* Legacy spelling for the default writer/reader. *)
          "serialize", ("saveRDS", "readRDS"); ]
    | "Python" ->
        [ "json", ("py_write_json", "py_read_json");
          "ipc", ("py_write_ipc", "py_read_ipc");
          "parquet", ("py_write_parquet", "py_read_parquet");
          "pmml", ("py_write_pmml", "py_read_pmml");
          "onnx", ("py_write_onnx", "py_read_onnx");
          "csv", ("py_write_csv", "py_read_csv");
          "default", ("serialize", "deserialize");
          (* `^tlang` is the legacy spelling of the runtime default. *)
          "tlang", ("serialize", "deserialize");
          (* Legacy spelling for the default writer/reader. *)
          "serialize", ("serialize", "deserialize"); ]
    | "Julia" ->
        [ "json", ("jl_write_json", "jl_read_json");
          "ipc", ("jl_write_ipc", "jl_read_ipc");
          "parquet", ("jl_write_parquet", "jl_read_parquet");
          "pmml", ("jl_write_pmml", "jl_read_pmml");
          "onnx", ("jl_write_onnx", "jl_read_onnx");
          "csv", ("jl_write_csv", "jl_read_csv");
          "default", ("jl_serialize", "deserialize");
          (* `^tlang` is the legacy spelling of the runtime default. *)
          "tlang", ("jl_serialize", "deserialize");
          (* Legacy spelling for the default writer/reader. *)
          "serialize", ("jl_serialize", "deserialize"); ]
    | _ ->
        [ "json", ("t_write_json", "t_read_json");
          "ipc", ("write_ipc", "read_ipc");
          "parquet", ("write_parquet", "read_parquet");
          "pmml", ("t_write_pmml", "t_read_pmml");
          "onnx", ("t_write_onnx", "t_read_onnx");
          "csv", ("write_csv", "read_csv");
          (* Asymmetric by necessity: raw bytes go out via write_text and
             come back via read_file (no read_text builtin exists; the old
             fallback emitted a bare text(...) call to nothing). *)
          "text", ("write_text", "read_file");
          "default", ("serialize", "deserialize");
          (* `^tlang` is the legacy spelling of the runtime default. *)
          "tlang", ("serialize", "deserialize");
          (* Legacy spelling for the default writer/reader. *)
          "serialize", ("serialize", "deserialize"); ]
(* Formats with a reader/writer mapping for a runtime. Test seam:
    see test_strategy_closed.ml. *)
let mapped_formats_for_runtime runtime =
  List.map fst (io_fns_for_runtime runtime)

let emit_node ?(proven_claims = []) (name, expr) deps all_pipeline_node_names import_lines runtime serializer deserializer env_vars runtime_args functions includes noop script shell shell_args in_contracts out_contract ~flake_env_name =
  (* Safety net: only include actual nodes in this pipeline as Nix buildInputs.
     The evaluator already filters p_deps, but this guards against any edge cases. *)
  let deps = List.filter (fun d -> List.mem d all_pipeline_node_names) deps in
  (* Invalid env var names cannot reach this emitter through the normal path:
     eval.ml `lookup_env_vars` rejects them with a TypeError at pipeline
     construction time. The filters below are defense-in-depth for direct
     emitter callers: unknown shapes (non-stringable values) and invalid
     names are dropped rather than emitting broken Nix. *)
  let is_valid_env_var_name key =
    let is_initial = function
      | 'A' .. 'Z' | 'a' .. 'z' | '_' -> true
      | _ -> false
    in
    let is_continue = function
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' -> true
      | _ -> false
    in
    String.length key > 0
    && is_initial key.[0]
    && let rec loop idx =
         idx >= String.length key
         || (is_continue key.[idx] && loop (idx + 1))
       in
       loop 1
  in
  let sanitize_env_var_suffix s =
    let buffer = Buffer.create (String.length s) in
    String.iter (function
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' as c -> Buffer.add_char buffer c
      | _ -> Buffer.add_char buffer '_'
    ) s;
    let sanitized = Buffer.contents buffer in
    if sanitized = "" then "_" else sanitized
  in
  let dep_env_var_name dep = "T_NODE_" ^ sanitize_env_var_suffix dep in
  let dep_input_env_var_name dep = "T_INPUT_" ^ sanitize_env_var_suffix dep in



  if noop then
    let pkgs_str = "pkgs" in
    Printf.sprintf {|
  %s = %s.runCommand "%s" {} ''
    mkdir -p $out
    echo "Build skipped for %s" > $out/NOOPBUILD
  '';|} name pkgs_str name name
  else if runtime = "fetchurl" then
    let url = match List.assoc_opt "url" runtime_args with
      | Some (VString u) -> u
      | Some (VSymbol u) -> u
      | _ -> "" in
    let sha256 = match List.assoc_opt "sha256" runtime_args with
      | Some (VString s) -> s
      | Some (VSymbol s) -> s
      | _ -> "" in
    let nix_url = Nix_utils.nix_double_quote url in
    let nix_sha256 = Nix_utils.nix_double_quote sha256 in
    Printf.sprintf {|
  %s = stdenv.mkDerivation {
    name = "%s";
    buildCommand = ''
      mkdir -p $out
      cp ${builtins.fetchurl { url = %s; sha256 = %s; }} $out/artifact
      echo "BinaryFile" > $out/class
    '';
  };
  |} name name nix_url nix_sha256
  else
  let eval_expr_safe e = Eval.eval_expr (ref Ast.Env.empty) e in
  let ser_val = eval_expr_safe serializer in
  let des_val = eval_expr_safe deserializer in

  let ser_fmt = get_format ser_val in
  let is_ser f = match ser_fmt with Some sf -> sf = f | None -> false in
  
  let is_fmt_in_des f = 
    match des_val with
    | Ast.VDict pairs -> List.exists (fun (_, v) -> get_format v = Some f) pairs
    | _ -> get_format des_val = Some f
  in

  (* Readers and writers share one per-runtime table so the two directions
     cannot disagree: a missing entry once made the emitter fall back to
     the raw format string, producing bare default(...) calls in node
     scripts that spun forever (no such builtin exists). *)
  let io_fns = io_fns_for_runtime runtime in
  let lookup_writer fmt =
    match List.assoc_opt fmt io_fns with Some (w, _) -> Some w | None -> None
  in
  let lookup_reader fmt =
    match List.assoc_opt fmt io_fns with Some (_, r) -> Some r | None -> None
  in
  (* A known built-in format with no mapping for this runtime is an
     internal emitter/validation inconsistency: emitting it raw would call
     a nonexistent function in the node script (the silent-hang class that
     `default` once hit). Fail loud, naming the valid set. Anything outside
     the known set is a custom function name, resolved against the node's
     `functions` files at build time, and passes through untouched. *)
  let resolve_known ~role fmt =
    invalid_arg (Printf.sprintf
      "Internal error: no %s for format `%s` on runtime `%s`. Valid built-in formats: %s."
      role fmt runtime
      (String.concat ", " (List.map (fun f -> "^" ^ f) Pipeline_validation.known_serializer_formats)))
  in

  let ext, extra_input = match runtime with
    | "R" -> 
        "R", "r-env"
    | "Python" -> 
        "py", "py-env"
    | "Julia" ->
        "jl", "juliaPkg"
    | "Quarto" ->
        "sh", "r-env" ^ " " ^ "py-env"
    | "sh" ->
        "sh", "pkgs" ^ ".bash"
    | _ -> "t", ""
  in

  let deps_inputs = String.concat " " (if extra_input = "" then deps else extra_input :: deps) in
  (* Emit T_NODE_<dep> as proper Nix derivation attributes so they are present
     in the process environment when `t run` executes the node script.
     Shell-level `export` inside buildCommand is unreliable for child processes
     in some Nix sandbox configurations.
     Note: the value must be a bare Nix identifier (e.g. `T_NODE_foo = foo;`),
     not a string interpolation, since it goes at the attribute level. *)
  let deps_nix_attrs =
    deps
    |> List.map (fun d ->
         Printf.sprintf "    %s = %s;\n    %s = \"${%s}/artifact\";"
           (dep_env_var_name d) d
           (dep_input_env_var_name d) d)
    |> String.concat "\n"
  in
  let deps_exports =
    deps
    |> List.map (fun d ->
         Printf.sprintf "      export %s=${%s}\n      export %s=${%s}/artifact\n"
           (dep_env_var_name d) d
           (dep_input_env_var_name d) d)
    |> String.concat ""
  in
  let imports_echo =
    if runtime = "T" then
      import_lines
      |> List.map (fun line ->
        Printf.sprintf "      echo %s >> node_script.t" (shell_single_quote line))
      |> String.concat "\n"
    else ""
  in
  
  let eval_string_list lst =
    lst
    |> List.map (Eval.eval_expr (ref (Ast.Env.empty)))
    |> List.map (function Ast.VString s -> s | _ -> "")
    |> List.filter (fun s -> s <> "")
  in
  let funcs = eval_string_list functions in
  let _incs = eval_string_list includes in

  let env_value_to_string = function
    | Ast.VString s -> Some s
    | Ast.VSymbol s -> Some s
    | Ast.VInt i -> Some (string_of_int i)
    (* 15 significant digits is enough to round-trip IEEE-754 doubles predictably
       for environment-variable use without forcing trailing noise. *)
    | Ast.VFloat f -> Some (Printf.sprintf "%.15g" f)
    | Ast.VBool true -> Some "true"
    | Ast.VBool false -> Some "false"
    | Ast.(VNA NAGeneric) -> None
    (* Unreachable by construction: node `args` values are restricted to
       scalars and flat lists at construction (see `is_arg_value` in
       eval.ml), and shell args evaluate in an empty environment where no
       type constructor is bound. Kept as a loud backstop that names the
       contract instead of silently dropping the value. *)
    | Ast.VRecord r ->
        invalid_arg (Printf.sprintf
          "Nix emitter: record `%s` cannot cross into node environment/arguments; records are T-side contracts. Pass plain data across the boundary instead."
          r.rec_type)
    | Ast.VUnion u ->
        invalid_arg (Printf.sprintf
          "Nix emitter: union value `%s` of `%s` cannot cross into node environment/arguments; unions are T-side contracts. Pass plain data across the boundary instead."
          u.un_case u.un_type)
    | Ast.VTypeDef t ->
        invalid_arg (Printf.sprintf
          "Nix emitter: type `%s` itself cannot cross into node environment/arguments." t.td_name)
    | _ -> None
  in
  let arg_value_to_strings = function
    | Ast.VList items ->
        items
        |> List.map snd
        |> List.filter_map env_value_to_string
    | value ->
        (match env_value_to_string value with
         | Some s -> [s]
         | None -> [])
  in
  let shell_args_tokens =
    shell_args
    |> List.map (fun expr ->
      let value = Eval.eval_expr (ref (Ast.Env.empty)) expr in
      match env_value_to_string value with
      | Some s -> s
      | None -> Nix_unparse.unparse_expr expr)
  in
  let sh_cli_args_tokens =
    runtime_args
    |> List.map snd
    |> List.concat_map arg_value_to_strings
  in
  let shell_quote_words words =
    String.concat " " (List.map shell_single_quote words)
  in
  let shell_set_args_block words =
    match words with
    | [] -> ""
    | _ -> Printf.sprintf "      set -- %s\n" (shell_quote_words words)
  in
  let shell_uses_command_string args =
    List.exists (fun arg -> arg = "-c" || arg = "-lc" || arg = "-cl") args
  in
  let is_simple_exec_command cmd =
    let looks_like_env_assignment =
      let rec find_equals idx =
        if idx >= String.length cmd then
          None
        else if cmd.[idx] = '=' then
          Some idx
        else
          find_equals (idx + 1)
      in
      let is_assignment_name_char = function
        | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' -> true
        | _ -> false
      in
      match find_equals 0 with
      | Some eq_idx when eq_idx > 0 ->
          let name = String.sub cmd 0 eq_idx in
          let starts_ok =
            match name.[0] with
            | 'A' .. 'Z' | 'a' .. 'z' | '_' -> true
            | _ -> false
          in
          starts_ok
          && let rec loop idx =
               idx >= String.length name
               || (is_assignment_name_char name.[idx] && loop (idx + 1))
             in
             loop 1
      | _ -> false
    in
    let rec loop i =
      if i >= String.length cmd then
        true
      else
        match cmd.[i] with
        | ' ' | '\t' | '\n' | '\r'
        | '\'' | '"' | '`' | '$' | '\\'
        | ';' | '&' | '|' | '<' | '>'
        | '(' | ')' | '{' | '}' | '[' | ']' ->
            false
        | _ -> loop (i + 1)
    in
    cmd <> "" && not looks_like_env_assignment && loop 0
  in
  let flag_key_to_cli_format key =
    String.map (fun c -> if c = '_' then '-' else c) key
  in
  let quarto_cli_tokens =
    if runtime <> "Quarto" then
      []
    else
      (* These keys are handled specially for Quarto nodes: `subcommand` and the
         input-file keys are emitted positionally, while `output_dir` is reserved
         so Quarto outputs always land under $out/artifact. *)
      let reserved_keys = [ "subcommand"; "path"; "file"; "qmd_file"; "input"; "output_dir" ] in
      let lookup_values key =
        match List.assoc_opt key runtime_args with
        | Some value -> arg_value_to_strings value
        | None -> []
      in
      let find_first_values keys =
        Option.value ~default:[] (List.find_map (fun key ->
          let values = lookup_values key in
          if values = [] then None else Some values
        ) keys)
      in
      let subcommand_tokens =
        match lookup_values "subcommand" with
        | [] -> [ "render" ]
        | values -> values
      in
      let input_tokens =
        match script with
        | Some script_path -> [ script_path ]
        | None -> find_first_values [ "path"; "file"; "qmd_file"; "input" ]
      in
      let option_tokens =
        runtime_args
        |> List.filter_map (fun (key, value) ->
          if List.mem key reserved_keys then
            None
          else
            let flag = "--" ^ flag_key_to_cli_format key in
            let tokens =
              match value with
              | Ast.VBool true -> [ flag ]
              | Ast.VBool false | Ast.(VNA NAGeneric) -> []
              | Ast.VList items ->
                  items
                  |> List.map snd
                  |> List.filter_map env_value_to_string
                  |> List.concat_map (fun s -> [ flag; s ])
              | other ->
                  (match env_value_to_string other with
                   | Some s -> [ flag; s ]
                   | None -> [])
            in
            Some tokens)
        |> List.concat
      in
      subcommand_tokens @ input_tokens @ option_tokens @ [ "--output-dir"; ".quarto-output" ]
  in
  let quarto_cli_args_block =
    quarto_cli_tokens
    |> List.map (fun token -> Printf.sprintf "      cli_args+=(%s)" (shell_single_quote token))
    |> String.concat "\n"
  in
  let env_var_block =
    env_vars
    |> List.filter_map (fun (key, value) ->
      if not (is_valid_env_var_name key) then None
      else
      match env_value_to_string value with
      | Some s -> Some (Printf.sprintf "    %s = %s;" (nix_double_quote key) (nix_double_quote s))
      | None -> None
    )
    |> String.concat "\n"
  in

  let src_block = "    src = sources;" in

  (* -------- Node contracts: canonical contract sidecar + tBin verification -------- *)
  let resolved_in_contracts =
    List.filter_map (fun (dep_opt, c) ->
      match dep_opt with
      | Some d -> Some (d, c)
      | None -> (match deps with d :: _ -> Some (d, c) | [] -> None)) in_contracts
  in
  let has_contracts = resolved_in_contracts <> [] || Option.is_some out_contract in
  let contract_bundle_json =
    Yojson.Safe.to_string (`Assoc [
      ("schema_version", `String "1.0");
      ("inputs", `List (List.map (fun (dep, c) ->
        `Assoc [("node", `String dep); ("contract", Contract.to_json c)]) resolved_in_contracts));
      ("output", match out_contract with Some c -> Contract.to_json c | None -> `Null);
    ])
  in
  let pre_drv_name = name ^ "__contract_pre" in
  let raw_drv_name = name ^ "__unverified" in
  let has_pre_drv = resolved_in_contracts <> [] in
  let contract_file_name prefix dep = "_contract_" ^ prefix ^ "_" ^ sanitize_env_var_suffix dep ^ ".json" in
  let heredoc_write path content =
    let escaped = Nix_utils.nix_escape_indented_code content in
    Printf.sprintf "      cat <<'T_CONTRACT_EOF' > %s\n%s\nT_CONTRACT_EOF" path escaped
  in
  let dep_arg dep =
    [ "--dep"; shell_single_quote (dep ^ "=") ^ "\"$T_INPUT_" ^ sanitize_env_var_suffix dep ^ "\"" ]
  in
  let dep_export_lines ds =
    ds
    |> List.map (fun d ->
         Printf.sprintf "      export %s=${%s}/artifact\n" (dep_input_env_var_name d) d)
    |> String.concat ""
  in
  let invariant_deps =
    match out_contract with
    | None -> []
    | Some c ->
        List.fold_left (fun acc inv ->
          match inv with
          | InvRowCountPreserved { from_node = Some d }
          | InvKeysSubsetOf { from_node = Some d; _ } ->
              if List.mem d deps && not (List.mem d acc) then acc @ [d] else acc
          | InvRowCountPreserved { from_node = None }
          | InvKeysSubsetOf { from_node = None; _ } ->
              List.fold_left (fun a d -> if List.mem d a then a else a @ [d]) acc deps
          | InvNrowBetween _ | InvNcolBetween _ | InvMonotonic _ | InvColCompare _ -> acc
        ) [] c.c_invariants
  in
  let verify_max_bytes_attr =
    let forward key =
      match List.assoc_opt key env_vars with
      | Some v ->
          (match env_value_to_string v with
           | Some s -> Printf.sprintf "    %s = %s;\n" key (nix_double_quote s)
           | None -> "")
      | None -> ""
    in
    forward "T_VERIFY_MAX_BYTES" ^ forward "T_VERIFY_REDACT_SAMPLES"
  in
  let verify_max_bytes_arg = "${T_VERIFY_MAX_BYTES:+--max-bytes \"$T_VERIFY_MAX_BYTES\"}" in
  let pre_contract_drv =
    if not has_pre_drv then ""
    else
      let in_deps =
        List.fold_left (fun acc (d, _) -> if List.mem d acc then acc else acc @ [d]) [] resolved_in_contracts
        |> List.filter (fun d -> List.mem d deps)
      in
      let writes =
        heredoc_write "_contract.json" contract_bundle_json
        :: List.map (fun (dep, c) ->
             heredoc_write (contract_file_name "in" dep) (Contract.to_string c)) resolved_in_contracts
      in
      let args =
        [ "--node"; shell_single_quote name; "--runtime"; shell_single_quote runtime;
          "--phase"; "pre"; "--artifact"; "\"$out/artifact\"" ]
        @ List.concat_map (fun (dep, _) ->
            [ "--in-contract"; shell_single_quote (dep ^ "=" ^ contract_file_name "in" dep) ]
            @ dep_arg dep) resolved_in_contracts
        @ [ verify_max_bytes_arg; "--output"; "\"$out/evidence.json\"" ]
      in
      Printf.sprintf {|
  %s = stdenv.mkDerivation {
    name = "%s";
    buildInputs = [ tBin %s ];
%s    buildCommand = ''
      mkdir -p "$out"
%s%s
      t verify %s || { rc=$?; if [ -f "$out/evidence.json" ]; then cat "$out/evidence.json" >&2; fi; exit $rc; }
      cp _contract.json "$out/contract.json"
    '';
  };
|} pre_drv_name pre_drv_name (String.concat " " in_deps)
        verify_max_bytes_attr
        (dep_export_lines in_deps)
        (String.concat "\n" writes ^ "\n")
        (String.concat " " args)
  in
  let verify_contract_drv =
    if not has_contracts then ""
    else
      let post_deps =
        List.fold_left (fun acc d -> if List.mem d acc then acc else acc @ [d]) [] invariant_deps
      in
      let build_inputs =
        [ "tBin"; raw_drv_name ]
        @ (if has_pre_drv then [ pre_drv_name ] else [])
        @ post_deps
      in
      let body =
        match out_contract with
        | None ->
            String.concat "\n" [
              heredoc_write "_contract.json" contract_bundle_json;
              Printf.sprintf "      if [ -f \"${%s}/evidence.json\" ]; then cp \"${%s}/evidence.json\" \"$out/evidence.json\"; fi" pre_drv_name pre_drv_name;
              "      cp _contract.json \"$out/contract.json\"";
            ]
        | Some c ->
            let pre_ev_args =
              if has_pre_drv then [ "--pre-evidence"; Printf.sprintf "\"${%s}/evidence.json\"" pre_drv_name ]
              else []
            in
            let proof_writes, proof_args =
              if proven_claims = [] then ([], [])
              else
                let proofs_json =
                  Yojson.Safe.to_string (`List (List.map (fun s -> `String s) proven_claims))
                in
                ([heredoc_write "_contract_proofs.json" proofs_json], ["--proofs"; "_contract_proofs.json"])
            in
            let args =
              [ "--node"; shell_single_quote name; "--runtime"; shell_single_quote runtime;
                "--phase"; "post"; "--out-contract"; "_contract_out.json"; "--artifact"; "\"$out/artifact\"" ]
              @ pre_ev_args
              @ proof_args
              @ List.concat_map dep_arg post_deps
              @ [ verify_max_bytes_arg; "--output"; "\"$out/evidence.json\"" ]
            in
            String.concat "\n" (
              [
                heredoc_write "_contract.json" contract_bundle_json;
                heredoc_write "_contract_out.json" (Contract.to_string c);
              ]
              @ proof_writes
              @ [
                Printf.sprintf "      t verify %s || { rc=$?; if [ -f \"$out/evidence.json\" ]; then cat \"$out/evidence.json\" >&2; fi; exit $rc; }" (String.concat " " args);
                "      cp _contract.json \"$out/contract.json\"";
              ]
            )
      in
      Printf.sprintf {|
  %s = stdenv.mkDerivation {
    name = "%s";
    buildInputs = [ %s ];
%s    buildCommand = ''
      mkdir -p "$out"
      cp -r ${%s}/* "$out/"
      chmod -R u+w "$out"
%s%s
    '';
  };
|} name name (String.concat " " build_inputs) verify_max_bytes_attr raw_drv_name (dep_export_lines post_deps) body
  in
  let raw_pre_guard =
    if not has_pre_drv then ""
    else
      Printf.sprintf {|      if [ -f "${%s}/class" ] && [ "$(cat "${%s}/class")" = "VError" ]; then
        mkdir -p "$out"
        cp -r ${%s}/* "$out/"
        exit 0
      fi
      if [ -f "${%s}/warnings" ]; then
        mkdir -p "$out"
        cp "${%s}/warnings" "$out/warnings"
      fi|} pre_drv_name pre_drv_name pre_drv_name pre_drv_name pre_drv_name
  in
  let raw_extra_inputs = if has_pre_drv then " " ^ pre_drv_name else "" in
  let raw_na_env = if has_contracts then "    T_COLLECT_NA_COUNTS = \"1\";\n" else "" in
  let target_drv_name = if has_contracts then raw_drv_name else name in



  let source_files =
    if runtime = "R" then
      funcs |> List.map (fun f -> Printf.sprintf "      echo \"source('%s')\" >> node_script.R" f) |> String.concat "\n"
    else if runtime = "Python" then
      funcs |> List.map (fun f -> Printf.sprintf "      echo \"exec(open('%s').read())\" >> node_script.py" f) |> String.concat "\n"
    else if runtime = "Quarto" then
      ""
    else
      funcs |> List.map (fun f -> Printf.sprintf "      echo %s >> node_script.t" (shell_single_quote (Printf.sprintf "import \"%s\"" f))) |> String.concat "\n"
  in
  
  (* Use is_ser instead of is_builtin for serializer checks *)
  let is_ipc_ser    = is_ser "ipc" in
  let is_ipc_des    = is_fmt_in_des "ipc" in
  let is_csv_ser    = is_ser "csv" in
  let is_csv_des    = is_fmt_in_des "csv" in
  let is_json_ser   = is_ser "json" in
  let is_json_des   = is_fmt_in_des "json" in
  let is_pmml_ser   = is_ser "pmml" in
  let is_pmml_des   = is_fmt_in_des "pmml" in
  let is_onnx_ser   = is_ser "onnx" in
  let is_onnx_des   = is_fmt_in_des "onnx" in
  let is_parquet_ser = is_ser "parquet" in
  let is_parquet_des = is_fmt_in_des "parquet" in

  (* Helper: inject runtime-specific helper code into the node script. *)
  let make_injection ~enabled ~r_code ~py_code ~jl_code =
    if enabled then
      match runtime with
      | "R"      -> Printf.sprintf "      cat << 'EOF' >> node_script.R\n%s\nEOF" r_code
      | "Python" -> Printf.sprintf "      cat << 'EOF' >> node_script.py\n%s\nEOF" py_code
      | "Julia"  -> Printf.sprintf "      cat << 'EOF' >> node_script.jl\n%s\nEOF" jl_code
      | _        -> ""
    else ""
  in

  let t_json_r_code = {|
r_write_json <- function(object, path) {
  jsonlite::write_json(object, path, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
}
r_read_json <- function(path) {
  jsonlite::read_json(path, simplifyVector = TRUE)
}
|} in

  let t_json_jl_code = {|
using JSON
function jl_write_json(obj, path)
    open(path, "w") do f
        JSON.print(f, obj)
    end
end
function jl_read_json(path)
    open(path, "r") do f
        JSON.parse(f)
    end
end
|} in

  let t_csv_r_code = {|
r_write_csv <- function(object, path) {
  if (inherits(object, "data.frame")) {
    write.csv(object, path, row.names = FALSE)
  } else {
    write.csv(as.data.frame(object), path, row.names = FALSE)
  }
}
r_read_csv <- function(path) {
  read.csv(path, stringsAsFactors = FALSE)
}
|} in

  let t_csv_jl_code = {|
using CSV, DataFrames
function jl_write_csv(df, path)
    CSV.write(path, df)
end
function jl_read_csv(path)
    CSV.read(path, DataFrame)
end
|} in

  let t_csv_py_code = {|
import pandas as _pd
def py_write_csv(obj, path):
    if hasattr(obj, 'to_pandas'):
        obj = obj.to_pandas()
    if hasattr(obj, 'to_csv'):
        obj.to_csv(path, index=False)
    else:
        _pd.DataFrame(obj).to_csv(path, index=False)
def py_read_csv(path):
    return _pd.read_csv(path)
|} in

  let t_json_py_code = {|
import json
def py_write_json(obj, path):
    with open(path, "w") as f:
        json.dump(obj, f)
def py_read_json(path):
    with open(path) as f:
        return json.load(f)
|} in



  let t_pickle_py_code = {|
import os
import pickle

def serialize(obj, path):
    # Use standard pickle by default.
    # We only switch to cloudpickle/dill if we detect a complex plot object
    # that standard pickle likely cannot handle (due to lambdas/internal state).
    use_enhanced = False
    try:
        mod = type(obj).__module__
        if mod.startswith(("matplotlib", "seaborn", "plotly", "altair", "plotnine")):
            use_enhanced = True
    except Exception:
        pass

    if use_enhanced:
        try:
            import dill
            with open(path, "wb") as f:
                dill.dump(obj, f)
            return
        except Exception:
            pass
        try:
            import cloudpickle as cp
            with open(path, "wb") as f:
                cp.dump(obj, f)
            return
        except Exception:
            pass

    with open(path, "wb") as f:
        pickle.dump(obj, f)

def deserialize(path):
    # Try standard pickle first for maximum compatibility
    try:
        import pickle
        with open(path, "rb") as f:
            return pickle.load(f)
    except Exception:
        pass

    # Try dill next (more robust for Bokeh)
    try:
        import dill
        with open(path, "rb") as f:
            return dill.load(f)
    except Exception:
        pass
    
    # Try cloudpickle as last resort
    try:
        import cloudpickle as cp
        with open(path, "rb") as f:
            return cp.load(f)
    except Exception:
        pass
    
    # Final chance (if cloudpickle import failed but we didn't return)
    with open(path, "rb") as f:
        return pickle.load(f)
|} in

  let t_ipc_r_code = {|
r_write_ipc <- function(object, path) {
  arrow::write_ipc_file(as.data.frame(object), path)
}
r_read_ipc <- function(path) {
  arrow::read_ipc_file(path)
}
|} in

  let t_ipc_jl_code = {|
using Arrow, DataFrames
function jl_write_ipc(df, path)
    Arrow.write(path, df)
end
function jl_read_ipc(path)
    Arrow.Table(path) |> DataFrame
end
|} in

  let t_ipc_py_code = {|
import pyarrow as pa
import pyarrow.ipc as ipc
import pandas as pd

def py_write_ipc(df, path):
    if hasattr(df, 'to_arrow'):
        table = df.to_arrow()
    elif isinstance(df, pd.DataFrame):
        table = pa.Table.from_pandas(df)
    else:
        table = df
    with pa.OSFile(path, 'wb') as f:
        with ipc.new_file(f, table.schema) as writer:
            writer.write_table(table)

def py_read_ipc(path):
    with pa.OSFile(path, 'rb') as f:
        return ipc.open_file(f).read_pandas()
|} in

  let t_parquet_r_code = {|
r_write_parquet <- function(object, path) {
  arrow::write_parquet(as.data.frame(object), path)
}
r_read_parquet <- function(path) {
  arrow::read_parquet(path)
}
|} in

  let t_parquet_jl_code = {|
using Parquet2, DataFrames
function jl_write_parquet(df, path)
    Parquet2.writefile(path, df)
end
function jl_read_parquet(path)
    DataFrame(Parquet2.readfile(path))
end
|} in

  let t_parquet_py_code = {|
import pyarrow as pa
import pyarrow.parquet as pq
import pandas as pd

def py_write_parquet(df, path):
    if hasattr(df, 'to_arrow'):
        table = df.to_arrow()
    elif isinstance(df, pd.DataFrame):
        table = pa.Table.from_pandas(df)
    else:
        table = df
    pq.write_table(table, path)

def py_read_parquet(path):
    return pq.read_table(path).to_pandas()
|} in

  let t_pmml_r_code = {|
r_write_pmml <- function(object, path) {
  if (inherits(object, "glmnet")) {
    r2pmml::r2pmml(object, path, lambda.s = object$lambda[1])
  } else {
    r2pmml::r2pmml(object, path)
  }
  
  # Enrichment for lm/glm/glmnet models
  if (inherits(object, "lm") || inherits(object, "glmnet")) {
    doc <- tryCatch(XML::xmlParse(path), error = function(e) NULL)
    if (is.null(doc)) return(invisible(NULL))
    
    root <- XML::xmlRoot(doc)
    fmt <- function(x) sprintf("%.15g", x)
    
    if (inherits(object, "glmnet")) {
      # For glmnet, we pull the coefficients for the current lambda
      # Note: object$lambda[1] was used for export
      coef_m <- as.matrix(coef(object, s = object$lambda[1]))
      
      coef_list <- list()
      for (nm in rownames(coef_m)) {
        coef_list[[nm]] <- list(
          estimate = coef_m[nm, 1]
        )
      }
      
      reg_nodes <- XML::getNodeSet(doc, "//*[local-name()='RegressionModel' or local-name()='GeneralRegressionModel' or local-name()='MiningModel']")
      if (length(reg_nodes) > 0) {
        reg_node <- reg_nodes[[1]]
        glm_ext <- XML::newXMLNode("Extension",
          attrs = list(
            name  = "GLMStats",
            value = jsonlite::toJSON(list(
              family              = "Gaussian", # glmnet default for alpha=0 is Gaussian if not specified
              link                = "identity",
              coefficients        = coef_list
            ), auto_unbox = TRUE)
          )
        )
        XML::addChildren(reg_node, glm_ext)
        XML::saveXML(doc, file = path)
      }
      return(invisible(NULL))
    }

    s <- tryCatch(summary(object), error = function(e) NULL)
    if (is.null(s)) return(invisible(NULL))
    
    coef_m <- s$coefficients
    is_glm <- inherits(object, "glm")
    
    # Update NumericPredictors and RegressionTable (for Intercept)
    for (nm in rownames(coef_m)) {
      # Namespace-agnostic XPath
      xpath_np <- sprintf("//*[local-name()='NumericPredictor' and @name='%s']", nm)
      if (nm == "(Intercept)") {
         xpath_np <- "//*[local-name()='NumericPredictor' and @name='(Intercept)']"
      }
      
      nodes <- XML::getNodeSet(doc, xpath_np)
      for (nd in nodes) {
        XML::xmlAttrs(nd)[["stdError"]]   <- fmt(coef_m[nm, "Std. Error"])
        stat_name <- if (is_glm) "zStatistic" else "tStatistic"
        XML::xmlAttrs(nd)[[stat_name]]    <- fmt(coef_m[nm, 3])
        XML::xmlAttrs(nd)[["pValue"]]     <- fmt(coef_m[nm, 4])
      }
      
      if (nm == "(Intercept)") {
        xpath_rt <- "//*[local-name()='RegressionTable']"
        nodes_rt <- XML::getNodeSet(doc, xpath_rt)
        for (nd in nodes_rt) {
          XML::xmlAttrs(nd)[["stdError"]]   <- fmt(coef_m[nm, "Std. Error"])
          stat_name <- if (is_glm) "zStatistic" else "tStatistic"
          XML::xmlAttrs(nd)[[stat_name]]    <- fmt(coef_m[nm, 3])
          XML::xmlAttrs(nd)[["pValue"]]     <- fmt(coef_m[nm, 4])
        }
      }
    }
    
    # Model-level statistics
    reg_nodes <- XML::getNodeSet(doc, "//*[local-name()='RegressionModel' or local-name()='GeneralRegressionModel']")
    if (length(reg_nodes) > 0) {
      reg_node <- reg_nodes[[1]]
      
      if (is_glm) {
        # Prepare coefficient data as JSON for fallback
        coef_list <- list()
        for (nm in rownames(coef_m)) {
          coef_list[[nm]] <- list(
            estimate = coef_m[nm, 1],
            std_error = coef_m[nm, 2],
            statistic = coef_m[nm, 3],
            p_value = coef_m[nm, 4]
          )
        }

        # GLM Specific Stats (Extension)
        glm_ext <- XML::newXMLNode("Extension",
          attrs = list(
            name  = "GLMStats",
            value = jsonlite::toJSON(list(
              family              = family(object)$family,
              link                = family(object)$link,
              null_deviance       = fmt(s$null.deviance),
              null_deviance_df    = s$df.null,
              residual_deviance   = fmt(s$deviance),
              residual_deviance_df= s$df.residual,
              dispersion          = fmt(s$dispersion),
              aic                 = fmt(s$aic),
              log_likelihood      = fmt(as.numeric(logLik(object))),
              coefficients        = coef_list
            ), auto_unbox = TRUE)
          )
        )
        XML::addChildren(reg_node, glm_ext)
      } else {
        # LM Specific Stats (PredictiveModelQuality)
        fstat <- if (!is.null(s$fstatistic)) fmt(s$fstatistic[1]) else "NA"
        fpval <- if (!is.null(s$fstatistic)) {
          fmt(pf(s$fstatistic[1], s$fstatistic[2], s$fstatistic[3], lower.tail = FALSE))
        } else "NA"
        
        quality <- XML::newXMLNode("PredictiveModelQuality",
          attrs = list(
            r2 = fmt(s$r.squared),
            `adj-r2` = fmt(s$adj.r.squared),
            aic = fmt(AIC(object)),
            bic = fmt(BIC(object)),
            sigma = fmt(s$sigma),
            nobs = nobs(object),
            fStatistic = fstat,
            fPValue = fpval,
            logLik = fmt(as.numeric(logLik(object))),
            deviance = fmt(deviance(object)),
            dfResidual = df.residual(object)
          )
        )
        XML::addChildren(reg_node, quality)
      }
    }
    
    XML::saveXML(doc, file = path)
  }
}
r_read_pmml <- function(path) {
  path
}
|} in

  let t_pmml_py_code = {|
import os
import subprocess
import tempfile
import pickle

def py_write_pmml(model, path):
    # Check if it's a statsmodels model
    is_sm = False
    try:
        import statsmodels.base.wrapper as sm_wrapper
        if isinstance(model, sm_wrapper.ResultsWrapper):
            is_sm = True
        else:
            # Fallback for different statsmodels versions or types
            kls = type(model).__name__
            if "ResultsWrapper" in kls or hasattr(model, 'save'):
                # Double check it's not a False positive (sklearn models don't have .save)
                if hasattr(model, 'model') and hasattr(model, 'params'):
                    is_sm = True
    except ImportError: pass

    if is_sm:
        return py_export_sm_model(model, path)

    # Otherwise assume sklearn
    try:
        from sklearn2pmml import sklearn2pmml
    except ImportError as exc:
        raise ImportError(
            "PMML export in Python requires the 'sklearn2pmml' package for sklearn models."
        ) from exc
    
    # Basic export
    sklearn2pmml(model, path)
    # sklearn-specific enrichment omitted for brevity here, should follow previous pattern if needed
    _enrich_sklearn_pmml(model, path)

def py_export_sm_model(results, path):
    _assert_supported(results)

    with tempfile.TemporaryDirectory() as tmp:
        pkl_path = os.path.join(tmp, "model.pkl")
        results.save(pkl_path, remove_data=False)

        jar_path = _resolve_jpmml_statsmodels_jar()

        subprocess.run(
            [
                "java", "-jar", jar_path,
                "--pkl-input",  pkl_path,
                "--pmml-output", path,
            ],
            check=True,
        )

    _enrich_sm_model_pmml(results, path)
    return path

def _assert_supported(results):
    import statsmodels.genmod.generalized_linear_model as glm_module

    supported_families = {"Binomial", "Gaussian", "Poisson"}
    supported_links    = {"identity", "log", "logit"}

    if hasattr(results, "family") and results.family is not None:
        family_name = type(results.family).__name__
        link_name   = type(results.family.link).__name__.lower()

        if family_name not in supported_families:
            raise ValueError(
                f"GLM family '{family_name}' is not supported on the Python path. "
                f"Train in R to use this family."
            )
        if link_name not in supported_links:
            raise ValueError(
                f"Link function '{link_name}' is not supported on the Python path. "
                f"Train in R to use this link."
            )

def _resolve_jpmml_statsmodels_jar():
    jar = os.environ.get("T_JPMML_STATSMODELS_JAR")
    if not jar or not os.path.exists(jar):
        raise RuntimeError(
            "JPMML-StatsModels JAR not found. T ships this JAR at "
            "<t-lang>/share/java/jpmml-statsmodels.jar. The t-lang package for "
            "this pipeline is too old or is not a T package; point the t-lang "
            "input at a version that ships the JAR."
        )
    return jar

def _enrich_sklearn_pmml(model, path):
    from sklearn.linear_model import LinearRegression
    if isinstance(model, LinearRegression) and hasattr(model, 'feature_names_in_'):
        try:
            import xml.etree.ElementTree as ET
            tree = ET.parse(path)
            root = tree.getroot()
            reg_model = None
            for el in root.iter():
                if el.tag.endswith('RegressionModel'):
                    reg_model = el
                    break
            if reg_model is not None:
                tag = reg_model.tag
                ns_prefix = tag[:tag.rfind('}')+1] if '}' in tag else ""
                quality = ET.SubElement(reg_model, ns_prefix + 'PredictiveModelQuality')
                for attr in ['r2_', 'adj_r2_', 'aic_', 'bic_', 'sigma_', 'nobs_', 'f_statistic_', 'f_p_value_', 'log_lik_', 'deviance_', 'df_residual_']:
                    if hasattr(model, attr):
                        quality.set(attr.replace('_', "").replace('adjr2', 'adj-r2'), str(getattr(model, attr)))
                tree.write(path)
        except Exception: pass

def _enrich_sm_model_pmml(results, path):
    import json
    try:
        import xml.etree.ElementTree as ET
        tree = ET.parse(path)
        root = tree.getroot()
        reg_model = None
        for el in root.iter():
            if el.tag.endswith('RegressionModel') or el.tag.endswith('GeneralRegressionModel'):
                reg_model = el
                break
        if reg_model is not None:
            tag = reg_model.tag
            ns_prefix = tag[:tag.rfind('}')+1] if '}' in tag else ""
            
            if hasattr(results, "family") and results.family is not None:
                fam = type(results.family).__name__
                lnk = type(results.family.link).__name__.lower()
            else:
                fam = "Gaussian"
                lnk = "identity"
            
            coef_list = {}
            for name, coef in results.params.items():
                c_dict = {"estimate": float(coef)}
                try: c_dict["std_error"] = float(results.bse[name])
                except Exception: pass
                try:
                    stat = results.tvalues[name] if hasattr(results, 'tvalues') else (results.zvalues[name] if hasattr(results, 'zvalues') else None)
                    if stat is not None: c_dict["statistic"] = float(stat)
                except Exception: pass
                try: c_dict["p_value"] = float(results.pvalues[name])
                except Exception: pass
                coef_list[name] = c_dict
                
            glm_stats = {
                "family": fam,
                "link": lnk,
                "coefficients": coef_list
            }
            if hasattr(results, 'null_deviance'): glm_stats["null_deviance"] = str(float(results.null_deviance))
            if hasattr(results, 'df_null'): glm_stats["null_deviance_df"] = int(results.df_null)
            if hasattr(results, 'deviance'): glm_stats["residual_deviance"] = str(float(results.deviance))
            if hasattr(results, 'df_resid'): glm_stats["residual_deviance_df"] = int(results.df_resid)
            if hasattr(results, 'scale'): glm_stats["dispersion"] = str(float(results.scale))
            if hasattr(results, 'aic'): glm_stats["aic"] = str(float(results.aic))
            if hasattr(results, 'llf'): glm_stats["log_likelihood"] = str(float(results.llf))
            
            glm_ext = ET.SubElement(reg_model, ns_prefix + 'Extension')
            glm_ext.set('name', 'GLMStats')
            glm_ext.set('value', json.dumps(glm_stats))
            
            for el in reg_model.iter():
                if el.tag.endswith('NumericPredictor'):
                    nm = el.get('name')
                    if nm and nm in results.params:
                        try: el.set('stdError', str(results.bse[nm]))
                        except Exception: pass
                        try: el.set('zStatistic', str(results.tvalues[nm]))
                        except Exception: pass
                        try: el.set('pValue', str(results.pvalues[nm]))
                        except Exception: pass
                elif el.tag.endswith('RegressionTable'):
                    if 'const' in results.params:
                        try: el.set('stdError', str(results.bse['const']))
                        except Exception: pass
                        try: el.set('zStatistic', str(results.tvalues['const']))
                        except Exception: pass
                        try: el.set('pValue', str(results.pvalues['const']))
                        except Exception: pass

            tree.write(path)
    except Exception:
        pass

def py_read_pmml(path):
    class JPMMLModel:
        def __init__(self, pmml_path):
            self.pmml_path = pmml_path
        
        def predict(self, df):
            import subprocess
            import tempfile
            import os
            import pandas as pd

            jar_path = os.environ.get("T_JPMML_EVALUATOR_JAR")
            if not jar_path or not os.path.exists(jar_path):
                raise RuntimeError(
                    "JPMML-Evaluator JAR not found. T ships this JAR at "
                    "<t-lang>/share/java/jpmml-evaluator.jar. The t-lang package "
                    "for this pipeline is too old or is not a T package; point "
                    "the t-lang input at a version that ships the JAR."
                )

            with tempfile.TemporaryDirectory() as tmp:
                in_path = os.path.join(tmp, "input.csv")
                out_path = os.path.join(tmp, "output.csv")
                
                # Write input (CSV standardized bridge)
                df.to_csv(in_path, index=False)
                
                # Execute JPMML
                subprocess.run([
                    "java", "-jar", jar_path,
                    "--model", self.pmml_path,
                    "--input", in_path,
                    "--output", out_path
                ], check=True)
                
                # Read output
                return pd.read_csv(out_path)
    
    return JPMMLModel(path)
|} in

  let t_pmml_jl_code = {|
using JavaCall, CSV, DataFrames, StatsModels

# Wrapper for PMML models in Julia
mutable struct JPMMLModel
    path::String
end

function jl_read_pmml(path)
    return JPMMLModel(path)
end

# predict() overload for JPMML models
function predict(model::JPMMLModel, df::DataFrame)
    if !JavaCall.isloaded()
        jar_path = get(ENV, "T_JPMML_EVALUATOR_JAR", "")
        if jar_path != "" && isfile(jar_path)
            JavaCall.addClassPath(jar_path)
        end
        JavaCall.init()
    end
    
    mktempdir() do tmpdir
        in_path = joinpath(tmpdir, "in.csv")
        out_path = joinpath(tmpdir, "out.csv")
        CSV.write(in_path, df)
        
        # Call the JPMML evaluator via JavaCall
            try
                MainClass = JavaCall.@jimport org.jpmml.evaluator.example.EvaluationExample
                JavaCall.jcall(MainClass, "main", Nothing, (Vector{JavaCall.JString},), ["--model", model.path, "--input", in_path, "--output", out_path])
            catch e2
                error("JPMML evaluation failed. Ensure T_JPMML_EVALUATOR_JAR is correctly set. Errors: $e, $e2")
            end
        
        if !isfile(out_path)
            error("JPMML evaluation failed: output file not created.")
        end
        
        return CSV.read(out_path, DataFrame)
    end
end

function jl_write_pmml(model, path)
    # Check if it's a StatsModels regression model (e.g. from GLM.jl)
    type_name = string(typeof(model))
    if !contains(type_name, "TableRegressionModel")
        error("PMML export in Julia currently only supports TableRegressionModel (from GLM.jl). Found: $type_name")
    end
    
    try
        # Access names and values via StatsModels API
        f = StatsModels.formula(model)
        target = string(f.lhs)
        c_names = StatsModels.coefnames(model)
        c_vals = StatsModels.coef(model)
        # Prefer the generic extractor first, then fall back to GLM-specific access.
        # If neither path yields one standard error per coefficient, export NaNs and
        # omit the PMML stdError attributes instead of silently fabricating values.
        function safe_std_errors(model, n_coefs)
            try
                vals = collect(stderror(model))
                if length(vals) == n_coefs
                    return vals
                end
                @warn "Julia PMML export got mismatched standard errors from `stderror(model)`; omitting stdError attributes." coefficient_count=n_coefs std_error_count=length(vals)
            catch err
                try
                    vals = collect(GLM.stderror(model))
                    if length(vals) == n_coefs
                        return vals
                    end
                    @warn "Julia PMML export got mismatched standard errors from `GLM.stderror(model)`; omitting stdError attributes." coefficient_count=n_coefs std_error_count=length(vals)
                catch glm_err
                    @warn "Julia PMML export could not extract coefficient standard errors from `stderror(model)` or `GLM.stderror(model)`; omitting stdError attributes." primary_error=string(err) fallback_error=string(glm_err)
                end
            end
            return fill(NaN, n_coefs)
        end
        std_errs = safe_std_errors(model, length(c_vals))
        format_std_error_attr(value) = isnan(value) ? "" : " stdError=\"$value\""
        
        # Determine if it's classification (Binomial) or regression
        is_classification = false
        if hasproperty(model.model, :rr) && hasproperty(model.model.rr, :family)
            fam = string(typeof(model.model.rr.family))
            if contains(fam, "Binomial")
                is_classification = true
            end
        end
        
        func_name = is_classification ? "classification" : "regression"
        
        # Build PMML XML string
        pmml = """<?xml version="1.0" encoding="UTF-8"?>
<PMML version="4.4" xmlns="http://www.dmg.org/PMML-4_4">
  <Header copyright="T-Lang Julia Bridge">
    <Application name="T-Lang" version="0.51"/>
  </Header>
  <DataDictionary>
"""
        for name in c_names
            if name == "(Intercept)" continue end
            pmml *= "    <DataField name=\"$name\" optype=\"continuous\" dataType=\"double\"/>\n"
        end
        pmml *= "    <DataField name=\"$target\" optype=\"continuous\" dataType=\"double\"/>\n"
        pmml *= "  </DataDictionary>\n"
        
        pmml *= "  <RegressionModel functionName=\"$func_name\" modelName=\"JuliaGLM\" targetFieldName=\"$target\">\n"
        pmml *= "    <MiningSchema>\n"
        for name in c_names
            if name == "(Intercept)" continue end
            pmml *= "      <MiningField name=\"$name\" usageType=\"active\"/>\n"
        end
        pmml *= "      <MiningField name=\"$target\" usageType=\"target\"/>\n"
        pmml *= "    </MiningSchema>\n"
        
        intercept = 0.0
        intercept_std_error = NaN
        if "(Intercept)" in c_names
            idx = findfirst(x -> x == "(Intercept)", c_names)
            intercept = c_vals[idx]
            intercept_std_error = std_errs[idx]
        end
        
        pmml *= "    <RegressionTable intercept=\"$intercept\"$(format_std_error_attr(intercept_std_error))>\n"
        for i in 1:length(c_names)
            name = c_names[i]
            val = c_vals[i]
            if name == "(Intercept)" continue end
            std_err = std_errs[i]
            pmml *= "      <NumericPredictor name=\"$name\" coefficient=\"$val\"$(format_std_error_attr(std_err))/>\n"
        end
        pmml *= "    </RegressionTable>\n"
        pmml *= "  </RegressionModel>\n"
        pmml *= "</PMML>"
        
        write(path, pmml)
        return path
    catch e
        error("PMML export failed for Julia model: $e")
    end
end
|} in

  let t_error_py_code = {|
import json
import os
import sys
import traceback

def py_write_error(msg, path):
    if isinstance(msg, dict) and msg.get("type") == "VError":
        err_info = msg
    else:
        traceback_text = msg if isinstance(msg, str) else str(msg)
        message_lines = [line for line in traceback_text.splitlines() if line.strip()]
        err_info = {
            "type": "VError",
            "code": "RuntimeError",
            "message": message_lines[-1].strip() if message_lines else traceback_text,
            "na_count": 0,
            "context": {
                "runtime_traceback": traceback_text,
                "node_status": "errored"
            },
            "location": None
        }
    with open(path, "w") as f:
        json.dump(err_info, f)
    with open(os.path.join(os.path.dirname(path), "class"), "w") as f:
        f.write("VError")

def py_is_error(obj):
    return isinstance(obj, dict) and obj.get("type") == "VError"

def py_write_warnings(warnings_list, path):
    cleaned = [str(w.message if hasattr(w, "message") else w) for w in warnings_list]
    if cleaned:
        existing = []
        if os.path.exists(path):
            try:
                with open(path, "r") as f:
                    prev = json.load(f)
                if isinstance(prev, list):
                    existing = prev
            except Exception:
                existing = []
        with open(path, "w") as f:
            json.dump(existing + cleaned, f)
|} in

  let t_error_r_code = {|
r_write_error <- function(msg, path) {
  if (is.list(msg) && !is.null(msg$type) && msg$type == "VError") {
    err_info <- msg
  } else {
    err_info <- list(
      type = "VError",
      code = "RuntimeError",
      message = as.character(msg),
      na_count = 0,
      context = list(
        runtime_traceback = as.character(msg),
        node_status = "errored"
      ),
      location = NULL
    )
  }
  jsonlite::write_json(err_info, path, auto_unbox = TRUE)
  writeLines("VError", file.path(dirname(path), "class"))
}

r_is_error <- function(obj) {
  is.list(obj) && !is.null(obj$type) && obj$type == "VError"
}

r_write_warnings <- function(warns, path) {
  if (length(warns) > 0) {
    existing <- list()
    if (file.exists(path)) {
      prev <- tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE), error = function(e) NULL)
      if (is.list(prev)) existing <- prev
    }
    jsonlite::write_json(c(existing, as.list(as.character(warns))), path, auto_unbox = TRUE)
  }
}
|} in

  let t_error_jl_code = {|
mutable struct TCaptureLogger <: AbstractLogger
    warnings::Vector{String}
end

TCaptureLogger() = TCaptureLogger(String[])

Logging.min_enabled_level(::TCaptureLogger) = Logging.Warn
Logging.shouldlog(::TCaptureLogger, level, _module, group, id) = level >= Logging.Warn
Logging.catch_exceptions(::TCaptureLogger) = false

function Logging.handle_message(logger::TCaptureLogger, level, message, _module, group, id, file, line; kwargs...)
    if level >= Logging.Warn
        push!(logger.warnings, string(message))
    end
end

using Serialization

function jl_error_message(err)
    try
        sprint(showerror, err)
    catch _
        string(err)
    end
end

function jl_error_traceback(err)
    try
        sprint(io -> showerror(io, err, catch_backtrace()))
    catch _
        jl_error_message(err)
    end
end

function jl_write_error(msg, path)
    err_info =
        if msg isa AbstractDict && get(msg, "type", nothing) == "VError"
            msg
        elseif msg isa AbstractDict && get(msg, :type, nothing) == "VError"
            msg
        else
            traceback_text = jl_error_traceback(msg)
            Dict(
                "type" => "VError",
                "code" => "RuntimeError",
                "message" => jl_error_message(msg),
                "na_count" => 0,
                "context" => Dict(
                    "runtime_traceback" => traceback_text,
                    "node_status" => "errored"
                ),
                "location" => nothing
            )
        end
    open(path, "w") do f
        JSON.print(f, err_info)
    end
    open(joinpath(dirname(path), "class"), "w") do f
        write(f, "VError")
    end
end

function jl_is_error(obj)
    (obj isa AbstractDict && get(obj, "type", nothing) == "VError") ||
    (obj isa AbstractDict && get(obj, :type, nothing) == "VError")
end

function jl_write_warnings(warnings_list, path)
    cleaned = [string(w) for w in warnings_list if !isempty(strip(string(w)))]
    if !isempty(cleaned)
        existing = Any[]
        if isfile(path)
            try
                prev = JSON.parsefile(path)
                if prev isa AbstractVector
                    existing = collect(Any, prev)
                end
            catch
            end
        end
        open(path, "w") do f
            JSON.print(f, vcat(existing, cleaned))
        end
    end
end

function jl_serialize(obj, path)
    # T-Lang default Julia serialization uses the standard library Serialization package.
    # Note on Julia-version coupling: native Serialization is process-to-process and not stable
    # across major/minor Julia versions. However, in our sandboxed/pinned Nix architecture,
    # any update to the Julia version in the flake changes the Nix store path, which naturally
    # invalidates and rebuilds the cache anyway.
    try
        Serialization.serialize(path, obj)
        return path
    catch err
        err_msg = jl_error_message(err)
        error(
            "T-Lang Julia serialization error: failed to serialize object of type $(typeof(obj)) " *
            "using native Serialization at $(path). Underlying error: $(err_msg)"
        )
    end
end
|} in

  let t_onnx_r_code = {|
r_write_onnx <- function(object, path) {
  # The 'onnx' R package provides Protobuf bindings but no direct model-to-onnx conversion for arbitrary R models (like lm, xgbtree).
  stop("ONNX serialization is not currently supported for R models in T. Consider using PMML (^pmml) for model interchange or training/exporting your model from Python.")
}

r_read_onnx <- function(path) {
  if (!requireNamespace("onnx", quietly = TRUE))
    stop("Package 'onnx' is required for ONNX deserialization in R.")
  if (exists("onnx", where="package:onnx") && !is.null(onnx::onnx$load_model)) {
    onnx::onnx$load_model(path)
  } else {
    onnx::load_from_file(path)
  }
}
|} in

  let t_onnx_py_code = {|
def _infer_n_features(model):
    import numpy as np
    if hasattr(model, 'n_features_in_'):
        return int(model.n_features_in_)
    if hasattr(model, 'coef_'):
        c = np.array(model.coef_)
        return c.shape[-1] if c.ndim >= 1 else 1
    if hasattr(model, 'in_features'):
        return int(model.in_features)
    modules = getattr(model, 'modules', None)
    if callable(modules):
        for module in model.modules():
            if hasattr(module, 'in_features'):
                return int(module.in_features)
    raise RuntimeError(
        "Unable to infer ONNX input feature count. "
        "Expected a scikit-learn model (n_features_in_, coef_), "
        "a PyTorch model (in_features, modules), or another model "
        "with explicit feature metadata."
    )

def _make_dummy_input(model):
    import torch
    return torch.randn(1, _infer_n_features(model))

def py_write_onnx(model, path):
    import numpy as np
    try:
        from skl2onnx import convert_sklearn
        from skl2onnx.common.data_types import FloatTensorType
        n_features = _infer_n_features(model)
        initial_types = [("input", FloatTensorType([None, n_features]))]
        onnx_model = convert_sklearn(model, initial_types=initial_types, target_opset=21)
        with open(path, "wb") as f:
            f.write(onnx_model.SerializeToString())
        return path
    except ImportError:
        pass
    try:
        import torch
        dummy = _make_dummy_input(model)
        torch.onnx.export(model, dummy, path, opset_version=17)
        return path
    except ImportError:
        pass
    raise RuntimeError(
        "ONNX export in Python requires 'skl2onnx' (for scikit-learn models) "
        "or 'torch' (for PyTorch models). Add the required package to "
        "[py-dependencies].packages in tproject.toml, run `t update`, and "
        "re-enter `nix develop`."
    )

def py_read_onnx(path):
    try:
        import onnxruntime as rt
        return rt.InferenceSession(path)
    except ImportError:
        raise RuntimeError(
            "ONNX deserialization requires 'onnxruntime'. "
            "Add `onnxruntime` to [py-dependencies].packages in "
            "tproject.toml, run `t update`, and re-enter `nix develop`."
        )
|} in

  let t_onnx_jl_code = {|
import ONNXRunTime as ORT
using ONNX

function jl_write_onnx(model, path)
    try
        ONNX.save(path, model)
    catch e
        if e isa MethodError
            error("T-Lang Julia ONNX export error: $(typeof(model)) is not compatible with ONNX.jl. Only ONNX.jl-supported graph/tape objects can be written directly in Julia.")
        else
            error("ONNX serialization failed in Julia: $(sprint(showerror, e))")
        end
    end
end

function jl_read_onnx(path)
    try
        return ORT.load_inference(path)
    catch e
        error("ONNX deserialization failed in Julia: $(sprint(showerror, e))")
    end
end
|} in

  let json_injection   = make_injection ~enabled:(is_json_ser || is_json_des || deps <> [])  ~r_code:t_json_r_code  ~py_code:t_json_py_code ~jl_code:t_json_jl_code in
  let csv_injection    = make_injection ~enabled:(is_csv_ser   || is_csv_des)   ~r_code:t_csv_r_code   ~py_code:t_csv_py_code ~jl_code:t_csv_jl_code in
  let ipc_injection    = make_injection ~enabled:(is_ipc_ser   || is_ipc_des)   ~r_code:t_ipc_r_code   ~py_code:t_ipc_py_code ~jl_code:t_ipc_jl_code in
  let parquet_injection = make_injection ~enabled:(is_parquet_ser || is_parquet_des) ~r_code:t_parquet_r_code ~py_code:t_parquet_py_code ~jl_code:t_parquet_jl_code in
  let pmml_injection   = make_injection ~enabled:(is_pmml_ser  || is_pmml_des)  ~r_code:t_pmml_r_code  ~py_code:t_pmml_py_code ~jl_code:t_pmml_jl_code in
  let onnx_injection   = make_injection ~enabled:(is_onnx_ser  || is_onnx_des)  ~r_code:t_onnx_r_code  ~py_code:t_onnx_py_code ~jl_code:t_onnx_jl_code in
  let pickle_injection =
    if runtime = "Python" then
      Printf.sprintf "      cat << 'EOF' >> node_script.py\n%s\nEOF" t_pickle_py_code
    else ""
  in

  let error_injection =
    match runtime with
    | "R"      -> Printf.sprintf "      cat << 'EOF' >> node_script.R\n%s\nEOF" t_error_r_code
    | "Python" -> Printf.sprintf "      cat << 'EOF' >> node_script.py\n%s\nEOF" t_error_py_code
    | "Julia"  -> Printf.sprintf "      cat << 'EOF' >> node_script.jl\n%s\nEOF" t_error_jl_code
    | _        -> ""
  in

  let visualization_r_code = {|
r_non_empty_string <- function(value) {
  is.character(value) && length(value) > 0 && !is.na(value[[1]]) && nzchar(value[[1]])
}

r_compact_named_list <- function(entries) {
  entries <- Filter(Negate(is.null), entries)
  if (length(entries) == 0) {
    list()
  } else {
    do.call(c, entries)
  }
}

r_mapping_to_list <- function(mapping) {
  if (is.null(mapping) || length(mapping) == 0) {
    return(list())
  }
  r_compact_named_list(lapply(names(mapping), function(name) {
    value <- mapping[[name]]
    label <- tryCatch(rlang::as_label(value), error = function(e) NULL)
    if (is.null(label) || !nzchar(label)) NULL else setNames(list(label), name)
  }))
}

r_labels_to_list <- function(plot) {
  label_keys <- c("title", "subtitle", "caption", "x", "y", "colour", "color", "fill")
  r_compact_named_list(lapply(label_keys, function(key) {
    value <- plot$labels[[key]]
    if (r_non_empty_string(value)) setNames(list(as.character(value[[1]])), key) else NULL
  }))
}

r_layers_to_list <- function(plot) {
  if (is.null(plot$layers) || length(plot$layers) == 0) {
    list()
  } else {
    as.list(vapply(plot$layers, function(layer) {
      geom_class <- class(layer$geom)[1]
      sub("^Geom", "", geom_class)
    }, character(1)))
  }
}

r_extract_plot_metadata <- function(object) {
  if (!inherits(object, "ggplot")) {
    return(NULL)
  }
  labels <- r_labels_to_list(object)
  title <- labels$title
  if (!r_non_empty_string(title)) {
    title <- NULL
  } else {
    title <- as.character(title[[1]])
  }
  mapping <- r_mapping_to_list(object$mapping)
  metadata <- list(
    class = "ggplot",
    backend = "R",
    title = title,
    mapping = mapping,
    labels = labels,
    layers = r_layers_to_list(object),
    `_display_keys` = c("class", "backend", "title", "mapping", "labels", "layers")
  )
  metadata
}

r_visual_class <- function(object) {
  metadata <- r_extract_plot_metadata(object)
  if (!is.null(metadata)) {
    metadata$class
  } else {
    as.character(class(object)[1])
  }
}

r_save_viz_metadata <- function(object, path) {
  metadata <- r_extract_plot_metadata(object)
  if (is.null(metadata)) {
    return(FALSE)
  }
  jsonlite::write_json(metadata, path, auto_unbox = TRUE, null = "null")
  TRUE
}

r_save_meta <- function(object, path) {
  tryCatch({
    meta <- list()
    cls <- tryCatch(as.character(class(object)[1]), error = function(e) NULL)
    if (!is.null(cls) && length(cls) == 1 && !is.na(cls) && nzchar(cls)) meta$class <- cls
    if (inherits(object, "fable")) {
      # tidyverts forecast tables (fable): horizon is the count of unique
      # forecast time-index steps (not nrow, which scales with keys * models).
      meta$kind <- "forecast"
      h <- tryCatch({
        idx <- attr(object, "index")
        if (!is.null(idx)) {
          idx_col <- as.character(idx)[1]
          as.integer(length(unique(object[[idx_col]])))
        } else {
          iv <- tsibble::index_var(object)
          as.integer(length(unique(object[[iv]])))
        }
      }, error = function(e) NULL)
      if (is.null(h) || length(h) != 1 || is.na(h)) {
        h <- tryCatch(as.integer(nrow(object)), error = function(e) NULL)
      }
      if (!is.null(h) && length(h) == 1 && !is.na(h)) meta$horizon <- h
      mth <- tryCatch(paste(unique(object$.model), collapse = ", "), error = function(e) NULL)
      if (!is.null(mth) && length(mth) == 1 && !is.na(mth) && nzchar(mth)) meta$method <- mth
    } else if (inherits(object, "mdl_df") || inherits(object, "model_df")) {
      # tidyverts mables: one fitted model column per model type. These
      # inherit data.frame, so they must run before the frame branch.
      meta$kind <- "model"
      meta$task <- "time_series"
      mcols <- tryCatch({
        mc <- names(object)[vapply(object, inherits, logical(1), "lst_mdl")]
        if (length(mc) == 0) mc <- setdiff(names(object), fabletools::key_vars(object))
        mc
      }, error = function(e) NULL)
      if (!is.null(mcols) && length(mcols) > 0) {
        meta$method <- paste(mcols, collapse = ", ")
        meta$n_features <- length(mcols)
        meta$features <- as.list(mcols)
      }
      no <- tryCatch(as.integer(nrow(object)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
    } else if (is.data.frame(object)) {
      meta$kind <- "dataframe"
      meta$dimensions <- list(nrow(object), ncol(object))
      nms <- tryCatch(names(object), error = function(e) NULL)
      if (!is.null(nms)) {
        meta$features <- as.list(as.character(nms))
        meta$columns <- as.list(as.character(nms))
        dts <- vapply(object, function(cl) {
          if (inherits(cl, "Date")) "date"
          else if (inherits(cl, "POSIXct") || inherits(cl, "POSIXlt")) "datetime"
          else if (is.integer(cl)) "int"
          else if (is.numeric(cl)) "double"
          else if (is.logical(cl)) "bool"
          else if (is.factor(cl) || is.character(cl)) "string"
          else "string"
        }, character(1))
        meta$dtypes <- as.list(dts)
        if (identical(Sys.getenv("T_COLLECT_NA_COUNTS"), "1")) {
          meta$na_counts <- as.list(vapply(object, function(cl) as.integer(sum(is.na(cl))), integer(1)))
        }
      }
    } else if (inherits(object, "table")) {
      meta$kind <- "table"
      dm <- tryCatch(dim(object), error = function(e) NULL)
      if (!is.null(dm) && length(dm) > 0 && !any(is.na(dm))) meta$dimensions <- as.list(as.integer(dm))
      tp <- tryCatch(typeof(object), error = function(e) NULL)
      if (!is.null(tp) && length(tp) == 1 && !is.na(tp) && nzchar(tp)) meta$dtype <- tp
    } else if (inherits(object, "pam")) {
      meta$kind <- "model"
      meta$task <- "clustering"
      cl <- tryCatch(object$clustering, error = function(e) NULL)
      if (!is.null(cl) && length(cl) > 0) {
        meta$n_clusters <- length(unique(cl))
        meta$n_obs <- as.integer(length(cl))
      }
    } else if (inherits(object, "zoo")) {
      # zoo covers xts (xts extends zoo). Both are index series, not
      # matrices, even though they carry a 2-element dim.
      meta$kind <- "series"
      no <- tryCatch(as.integer(NROW(object)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      cns <- tryCatch(colnames(object), error = function(e) NULL)
      if (!is.null(cns) && length(cns) > 0) {
        meta$n_features <- length(cns)
        meta$features <- as.list(as.character(cns))
      } else {
        nc <- tryCatch(as.integer(NCOL(object)), error = function(e) NULL)
        if (!is.null(nc) && length(nc) == 1 && !is.na(nc) && nc > 1) meta$n_features <- nc
      }
      metrics <- list()
      fr <- tryCatch(frequency(object), error = function(e) NULL)
      if (!is.null(fr) && length(fr) == 1 && !is.na(fr) && fr > 1) metrics$period <- as.integer(fr)
      st <- tryCatch(start(object), error = function(e) NULL)
      if (!is.null(st) && length(st) > 0 && !any(is.na(st))) meta$start <- paste(as.character(st), collapse = "-")
      en <- tryCatch(end(object), error = function(e) NULL)
      if (!is.null(en) && length(en) > 0 && !any(is.na(en))) meta$end <- paste(as.character(en), collapse = "-")
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "uGARCHfit")) {
      # S4 object. This branch runs before the dim() checks so slot
      # access stays local to one place.
      meta$kind <- "model"
      meta$task <- "time_series"
      vm <- tryCatch(as.character(object@model$modeldesc$vmodel), error = function(e) NULL)
      if (!is.null(vm) && length(vm) == 1 && !is.na(vm) && nzchar(vm)) {
        mi <- tryCatch(as.integer(object@model$modelinc[8:9]), error = function(e) NULL)
        if (!is.null(mi) && length(mi) == 2 && !any(is.na(mi))) {
          meta$method <- paste0(vm, "(", mi[1], ",", mi[2], ")")
        } else {
          meta$method <- vm
        }
      }
      no <- tryCatch(length(stats::fitted(object)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      np <- tryCatch(sum(object@fit$ipars[, 4]), error = function(e) NULL)
      if (!is.null(np) && length(np) == 1 && !is.na(np)) {
        npar <- as.integer(np)
        if (npar > 0) meta$n_params <- npar
      }
      metrics <- list()
      ll <- tryCatch(as.numeric(rugarch::likelihood(object)), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      ic <- tryCatch(rugarch::infocriteria(object), error = function(e) NULL)
      if (!is.null(ic)) {
        aic <- tryCatch(as.numeric(ic["Akaike", 1]), error = function(e) NULL)
        if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- aic
        bic <- tryCatch(as.numeric(ic["Bayes", 1]), error = function(e) NULL)
        if (!is.null(bic) && length(bic) == 1 && !is.na(bic)) metrics$bic <- bic
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "mcmc")) {
      # coda::mcmc — a draws x parameters matrix; a chain, not a matrix.
      meta$kind <- "chain"
      nr <- tryCatch(nrow(object), error = function(e) NULL)
      if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_draws <- as.integer(nr)
      nc <- tryCatch(ncol(object), error = function(e) NULL)
      if (!is.null(nc) && length(nc) == 1 && !is.na(nc)) meta$n_params <- as.integer(nc)
    } else if (inherits(object, "mcmc.list")) {
      # coda::mcmc.list — a list of mcmc chains.
      meta$kind <- "chain"
      nch <- tryCatch(length(object), error = function(e) NULL)
      if (!is.null(nch) && length(nch) == 1 && !is.na(nch)) meta$n_chains <- as.integer(nch)
      if (!is.null(nch) && nch > 0) {
        first <- tryCatch(object[[1]], error = function(e) NULL)
        if (!is.null(first)) {
          nr <- tryCatch(nrow(first), error = function(e) NULL)
          if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_draws <- as.integer(nr)
          nc <- tryCatch(ncol(first), error = function(e) NULL)
          if (!is.null(nc) && length(nc) == 1 && !is.na(nc)) meta$n_params <- as.integer(nc)
        }
      }
    } else if (inherits(object, "mstl")) {
      # forecast::mstl — multiple seasonal decomposition; matrix-like, so
      # this branch runs before the generic matrix check.
      meta$kind <- "model"
      meta$task <- "time_series"
      nr <- tryCatch(nrow(object), error = function(e) NULL)
      if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_obs <- as.integer(nr)
      vn <- tryCatch(colnames(object), error = function(e) NULL)
      if (!is.null(vn) && length(vn) > 0) {
        meta$n_features <- length(vn)
        meta$features <- as.list(as.character(vn))
      }
    } else if (inherits(object, "dist")) {
      # stats::dist — a compressed distance object, not a plain vector.
      meta$kind <- "dist"
      sz <- tryCatch(as.integer(attr(object, "Size")), error = function(e) NULL)
      if (!is.null(sz) && length(sz) == 1 && !is.na(sz)) meta$n_obs <- sz
      md <- tryCatch(attr(object, "method"), error = function(e) NULL)
      if (!is.null(md) && length(md) == 1 && !is.na(md) && nzchar(md)) meta$method <- md
    } else if (tryCatch(is(object, "Matrix"), error = function(e) FALSE)) {
      # Matrix package sparse matrices; S4 with a dim method.
      meta$kind <- "matrix"
      dm <- tryCatch(as.integer(dim(object)), error = function(e) NULL)
      if (!is.null(dm) && length(dm) == 2 && !any(is.na(dm))) meta$dimensions <- as.list(dm)
      metrics <- list()
      nzv <- tryCatch(as.integer(Matrix::nnzero(object)), error = function(e) NULL)
      if (!is.null(nzv) && length(nzv) == 1 && !is.na(nzv)) metrics$nnz <- nzv
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "lavaan")) {
      # lavaan SEM/CFA fits; S4. fitMeasures carries the standard indices.
      meta$kind <- "model"
      meta$method <- "SEM"
      fm <- tryCatch(lavaan::fitMeasures(object), error = function(e) NULL)
      if (!is.null(fm)) {
        npar <- tryCatch(as.numeric(fm["npar"]), error = function(e) NULL)
        if (!is.null(npar) && length(npar) == 1 && !is.na(npar)) meta$n_params <- as.integer(npar)
        ntot <- tryCatch(as.numeric(fm["ntotal"]), error = function(e) NULL)
        if (!is.null(ntot) && length(ntot) == 1 && !is.na(ntot)) meta$n_obs <- as.integer(ntot)
        metrics <- list()
        for (nm in c("chisq", "pvalue", "cfi", "rmsea")) {
          vv <- tryCatch(as.numeric(fm[[nm]]), error = function(e) NULL)
          if (!is.null(vv) && length(vv) == 1 && !is.na(vv)) metrics[[nm]] <- vv
        }
        if (length(metrics) > 0) meta$metrics <- metrics
      }
    } else if (inherits(object, "ca.jo")) {
      # urca::ca.jo — Johansen cointegration test; S4.
      meta$kind <- "test"
      tp <- tryCatch(as.character(object@type), error = function(e) NULL)
      if (!is.null(tp) && length(tp) == 1 && !is.na(tp) && nzchar(tp)) meta$method <- paste0("Johansen-", tp)
      metrics <- list()
      ts <- tryCatch(as.numeric(object@teststat[1]), error = function(e) NULL)
      if (!is.null(ts) && length(ts) == 1 && !is.na(ts)) metrics$statistic <- ts
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "ur.df") || inherits(object, "ur.kpss")) {
      # urca unit-root tests; S4.
      meta$kind <- "test"
      md <- tryCatch(class(object)[1], error = function(e) NULL)
      if (!is.null(md) && length(md) == 1 && !is.na(md) && nzchar(md)) meta$method <- md
      metrics <- list()
      ts <- tryCatch(as.numeric(object@teststat[1]), error = function(e) NULL)
      if (!is.null(ts) && length(ts) == 1 && !is.na(ts)) metrics$statistic <- ts
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "vglm")) {
      # VGAM vector generalized linear models; S4.
      meta$kind <- "model"
      vf <- tryCatch(as.character(object@family@vfamily)[1], error = function(e) NULL)
      if (!is.null(vf) && length(vf) == 1 && !is.na(vf) && nzchar(vf)) {
        meta$method <- vf
        if (grepl("binomial|multinomial|cumulative", vf)) meta$task <- "classification"
        else meta$task <- "regression"
      }
      no <- tryCatch(as.integer(stats::nobs(object)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
    } else if (inherits(object, "ksvm")) {
      # kernlab::ksvm; S4.
      meta$kind <- "model"
      tp <- tryCatch(paste(as.character(object@type), collapse = ""), error = function(e) NULL)
      if (!is.null(tp) && length(tp) == 1 && !is.na(tp) && nzchar(tp)) {
        meta$method <- tp
        if (grepl("svc", tp)) meta$task <- "classification"
        else if (grepl("svr", tp)) meta$task <- "regression"
      }
      kl <- tryCatch(paste(as.character(class(object@kernelf)[1]), collapse = ""), error = function(e) NULL)
      if (!is.null(kl) && length(kl) == 1 && !is.na(kl) && nzchar(kl)) {
        meta$method <- if (!is.null(meta$method)) paste0(meta$method, " (", kl, ")") else kl
      }
      metrics <- list()
      nsv <- tryCatch(sum(as.numeric(object@nSV)), error = function(e) NULL)
      if (!is.null(nsv) && length(nsv) == 1 && !is.na(nsv)) metrics$n_support_vectors <- nsv
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "BinaryTree")) {
      # party::ctree (S4 class BinaryTree).
      meta$kind <- "model"
      no <- tryCatch(as.integer(length(party::where(object))), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      nn <- tryCatch({
        cnt <- function(nd) {
          if (is.null(nd)) return(0L)
          if (isTRUE(nd$terminal)) return(1L)
          1L + cnt(nd$left) + cnt(nd$right)
        }
        cnt(object@tree)
      }, error = function(e) NULL)
      if (!is.null(nn) && length(nn) == 1 && !is.na(nn) && nn > 0L) meta$n_nodes <- as.integer(nn)
      resp <- tryCatch(object@responses@variables[[1]], error = function(e) NULL)
      if (!is.null(resp)) {
        if (is.factor(resp)) meta$task <- "classification"
        else meta$task <- "regression"
      }
    } else if (inherits(object, "party")) {
      # partykit::ctree (S3 class "constparty" / "party").
      meta$kind <- "model"
      info <- tryCatch(object$info, error = function(e) NULL)
      no <- tryCatch(as.integer(info$nobs), error = function(e) NULL)
      if (is.null(no) || length(no) == 0 || is.na(no)) no <- tryCatch(as.integer(nrow(object$data)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      nn <- tryCatch(length(partykit::nodeids(object)), error = function(e) NULL)
      if (!is.null(nn) && length(nn) == 1 && !is.na(nn)) meta$n_nodes <- nn
      resp <- tryCatch(object$fitted[["(response)"]], error = function(e) NULL)
      if (!is.null(resp)) {
        if (is.factor(resp)) meta$task <- "classification"
        else meta$task <- "regression"
      }
    } else if (inherits(object, "Seurat")) {
      # Seurat single-cell data; S4.
      meta$kind <- "dataset"
      no <- tryCatch(as.integer(nrow(object@meta.data)), error = function(e) NULL)
      if (is.null(no) || length(no) == 0 || is.na(no)) no <- tryCatch(as.integer(ncol(object)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      nf <- tryCatch(as.integer(length(rownames(x = object))), error = function(e) NULL)
      if (!is.null(nf) && length(nf) == 1 && !is.na(nf)) meta$n_features <- nf
      aa <- tryCatch(as.character(object@active.assay), error = function(e) NULL)
      if (!is.null(aa) && length(aa) == 1 && !is.na(aa) && nzchar(aa)) meta$method <- aa
    } else if (!is.null(dim(object)) && length(dim(object)) == 2) {
      meta$kind <- "matrix"
      meta$dimensions <- as.list(as.integer(dim(object)))
      tp <- tryCatch(typeof(object), error = function(e) NULL)
      if (!is.null(tp) && length(tp) == 1 && !is.na(tp) && nzchar(tp)) meta$dtype <- tp
    } else if (!is.null(dim(object)) && length(dim(object)) > 2) {
      meta$kind <- "array"
      meta$dimensions <- as.list(as.integer(dim(object)))
      tp <- tryCatch(typeof(object), error = function(e) NULL)
      if (!is.null(tp) && length(tp) == 1 && !is.na(tp) && nzchar(tp)) meta$dtype <- tp
    } else if (inherits(object, "factor")) {
      meta$kind <- "factor"
      lv <- tryCatch(levels(object), error = function(e) NULL)
      if (!is.null(lv) && length(lv) > 0) {
        meta$n_levels <- length(lv)
        lv <- as.character(lv)
        if (length(lv) > 500) lv <- lv[1:500]
        meta$levels <- as.list(lv)
      }
    } else if (inherits(object, "ts")) {
      meta$kind <- "series"
      meta$n_obs <- as.integer(length(object))
      fr <- tryCatch(stats::frequency(object), error = function(e) NULL)
      metrics <- list()
      if (!is.null(fr) && length(fr) == 1 && !is.na(fr) && fr > 0) metrics$period <- as.integer(fr)
      if (length(metrics) > 0) meta$metrics <- metrics
      st <- tryCatch(stats::start(object), error = function(e) NULL)
      if (!is.null(st) && length(st) > 0 && !any(is.na(st))) meta$start <- paste(st, collapse = "-")
      en <- tryCatch(stats::end(object), error = function(e) NULL)
      if (!is.null(en) && length(en) > 0 && !any(is.na(en))) meta$end <- paste(en, collapse = "-")
    } else if (is.atomic(object) && is.null(dim(object)) && !inherits(object, "factor")) {
      meta$kind <- "vector"
      meta$dimensions <- list(length(object))
      tp <- tryCatch(typeof(object), error = function(e) NULL)
      if (inherits(object, "Date")) tp <- "date"
      else if (inherits(object, "POSIXt")) tp <- "datetime"
      if (!is.null(tp) && length(tp) == 1 && !is.na(tp) && nzchar(tp)) meta$dtype <- tp
    } else if (inherits(object, "gam")) {
      # mgcv::gam — smooth terms. Placed before the lm/glm branch because
      # gam inherits glm; coefficient names stay visible, so smooth terms
      # like s(wt) survive as features.
      meta$kind <- "model"
      fam <- tryCatch(object$family$family, error = function(e) NULL)
      if (is.null(fam)) fam <- tryCatch(stats::family(object)$family, error = function(e) NULL)
      if (!is.null(fam) && length(fam) == 1 && !is.na(fam) && fam == "binomial") {
        meta$task <- "classification"
      } else {
        meta$task <- "regression"
      }
      no <- tryCatch(as.integer(stats::nobs(object)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      cf <- tryCatch(stats::coef(object), error = function(e) NULL)
      if (!is.null(cf)) {
        nms <- names(cf)
        if (!is.null(nms)) {
          feats <- nms[!is.na(nms) & nms != "(Intercept)"]
          meta$n_features <- length(feats)
          meta$features <- as.list(feats)
        } else {
          meta$n_features <- length(cf)
        }
      }
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      s <- tryCatch(summary(object), error = function(e) NULL)
      metrics <- list()
      if (!is.null(s)) {
        edf <- tryCatch(as.numeric(s$edf), error = function(e) NULL)
        if (!is.null(edf) && length(edf) >= 1 && !any(is.na(edf))) metrics$edf <- sum(edf)
        rsq <- tryCatch(as.numeric(s$r.sq), error = function(e) NULL)
        if (!is.null(rsq) && length(rsq) == 1 && !is.na(rsq)) metrics$r_squared <- rsq
      }
      sm <- tryCatch(length(object$smooth), error = function(e) NULL)
      if (!is.null(sm) && length(sm) == 1 && !is.na(sm)) metrics$smooths <- as.integer(sm)
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "lm") || inherits(object, "glm")) {
      meta$kind <- "model"
      fam <- tryCatch(object$family$family, error = function(e) NULL)
      if (is.null(fam)) fam <- tryCatch(stats::family(object)$family, error = function(e) NULL)
      if (!is.null(fam) && length(fam) == 1 && !is.na(fam) && fam == "binomial") {
        meta$task <- "classification"
      } else {
        meta$task <- "regression"
      }
      no <- tryCatch(stats::nobs(object), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      cf <- tryCatch(stats::coef(object), error = function(e) NULL)
      if (!is.null(cf)) {
        nms <- names(cf)
        if (!is.null(nms)) {
          feats <- nms[!is.na(nms) & nms != "(Intercept)"]
          meta$n_features <- length(feats)
          meta$features <- as.list(feats)
        } else {
          meta$n_features <- length(cf)
        }
      }
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      metrics <- list()
      s <- tryCatch(summary(object), error = function(e) NULL)
      if (!is.null(s)) {
        if (!is.null(s$r.squared) && length(s$r.squared) == 1 && !is.na(s$r.squared)) metrics$r_squared <- as.numeric(s$r.squared)
        if (!is.null(s$adj.r.squared) && length(s$adj.r.squared) == 1 && !is.na(s$adj.r.squared)) metrics$adj_r_squared <- as.numeric(s$adj.r.squared)
      }
      aic <- tryCatch(stats::AIC(object), error = function(e) NULL)
      if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- as.numeric(aic)
      bic <- tryCatch(stats::BIC(object), error = function(e) NULL)
      if (!is.null(bic) && length(bic) == 1 && !is.na(bic)) metrics$bic <- as.numeric(bic)
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "randomForest")) {
      meta$kind <- "model"
      tp <- tryCatch(object$type, error = function(e) NULL)
      if (!is.null(tp) && length(tp) == 1 && !is.na(tp) && tp == "classification") {
        meta$task <- "classification"
      } else if (!is.null(tp) && length(tp) == 1 && !is.na(tp) && tp == "regression") {
        meta$task <- "regression"
      }
      nt <- tryCatch(object$ntree, error = function(e) NULL)
      if (!is.null(nt) && length(nt) == 1 && !is.na(nt)) meta$n_trees <- as.integer(nt)
      ny <- tryCatch(length(object$y), error = function(e) NULL)
      if (!is.null(ny) && length(ny) == 1 && !is.na(ny) && ny > 0) meta$n_obs <- as.integer(ny)
      tm <- tryCatch(attr(object$terms, "term.labels"), error = function(e) NULL)
      if (is.null(tm)) tm <- tryCatch(rownames(object$importance), error = function(e) NULL)
      if (!is.null(tm) && length(tm) > 0) {
        feats <- as.character(tm)
        meta$n_features <- length(feats)
        meta$features <- as.list(feats)
      }
      metrics <- list()
      rsq <- tryCatch(object$rsq, error = function(e) NULL)
      if (!is.null(rsq) && length(rsq) >= 1 && !is.na(rsq[length(rsq)])) metrics$r_squared <- as.numeric(rsq[length(rsq)])
      er <- tryCatch(object$err.rate, error = function(e) NULL)
      if (!is.null(er) && nrow(er) >= 1 && "OOB" %in% colnames(er)) {
        oob <- tryCatch(er[nrow(er), "OOB"], error = function(e) NULL)
        if (!is.null(oob) && length(oob) == 1 && !is.na(oob)) metrics$oob_error <- as.numeric(oob)
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "xgb.Booster")) {
      meta$kind <- "model"
      fn <- tryCatch(object$feature_names, error = function(e) NULL)
      if (!is.null(fn) && length(fn) > 0) {
        feats <- as.character(fn)
        meta$n_features <- length(feats)
        meta$features <- as.list(feats)
      }
      nr <- tryCatch(object$niter, error = function(e) NULL)
      if (is.null(nr)) nr <- tryCatch({
        dt <- xgboost::xgb.model.dt.tree(model = object)
        length(unique(dt$Tree))
      }, error = function(e) NULL)
      if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_rounds <- as.integer(nr)
    } else if (inherits(object, "lgb.Booster")) {
      meta$kind <- "model"
      pr <- tryCatch(object$params, error = function(e) NULL)
      if (!is.null(pr)) {
        objv <- tryCatch(pr$objective, error = function(e) NULL)
        if (!is.null(objv) && length(objv) == 1 && !is.na(objv)) {
          if (grepl("binary|multi", objv)) meta$task <- "classification"
          else if (grepl("regression|poisson|gamma|tweedie", objv)) meta$task <- "regression"
        }
        if (is.null(meta$n_rounds)) {
          ni <- tryCatch(pr$num_iterations, error = function(e) NULL)
          if (!is.null(ni) && length(ni) == 1 && !is.na(ni)) meta$n_rounds <- as.integer(ni)
        }
      }
      if (is.null(meta$n_rounds)) {
        bi <- tryCatch(object$best_iter, error = function(e) NULL)
        if (!is.null(bi) && length(bi) == 1 && !is.na(bi) && bi > 0) meta$n_rounds <- as.integer(bi)
      }
      fn <- tryCatch(object$feature_names, error = function(e) NULL)
      if (!is.null(fn) && length(fn) > 0) {
        feats <- as.character(fn)
        meta$n_features <- length(feats)
        meta$features <- as.list(feats)
      }
    } else if (inherits(object, "kmeans")) {
      meta$kind <- "model"
      meta$task <- "clustering"
      sz <- tryCatch(object$size, error = function(e) NULL)
      if (!is.null(sz) && length(sz) > 0) {
        meta$n_clusters <- length(sz)
        meta$n_obs <- as.integer(sum(sz))
      }
      ctr <- tryCatch(object$centers, error = function(e) NULL)
      if (!is.null(ctr)) {
        vn <- tryCatch(colnames(ctr), error = function(e) NULL)
        if (!is.null(vn) && length(vn) > 0) {
          meta$n_features <- length(vn)
          meta$features <- as.list(as.character(vn))
        }
      }
      metrics <- list()
      bt <- tryCatch(as.numeric(object$betweenss), error = function(e) NULL)
      tt <- tryCatch(as.numeric(object$totss), error = function(e) NULL)
      if (!is.null(bt) && !is.null(tt) && length(bt) == 1 && length(tt) == 1 && !is.na(bt) && !is.na(tt) && tt != 0) {
        metrics$var_explained <- bt / tt
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "hclust") || inherits(object, "twins")) {
      meta$kind <- "model"
      meta$task <- "clustering"
      md <- tryCatch(object$method, error = function(e) NULL)
      if (!is.null(md) && length(md) == 1 && !is.na(md) && nzchar(md)) meta$method <- md
      od <- tryCatch(object$order, error = function(e) NULL)
      if (!is.null(od) && length(od) > 0) meta$n_obs <- as.integer(length(od))
      ht <- tryCatch(object$height, error = function(e) NULL)
      if (!is.null(ht) && length(ht) > 0 && !any(is.na(ht))) {
        metrics <- list(max_height = as.numeric(max(ht)))
        meta$metrics <- metrics
      }
    } else if (inherits(object, "prcomp") || inherits(object, "princomp")) {
      meta$kind <- "model"
      meta$task <- "dim_reduction"
      sdv <- tryCatch(object$sdev, error = function(e) NULL)
      if (!is.null(sdv) && length(sdv) > 0 && !any(is.na(sdv))) {
        meta$n_components <- length(sdv)
        vv <- sdv^2
        if (sum(vv) != 0) meta$metrics <- list(var_first = as.numeric(vv[1] / sum(vv)))
      }
      rot <- tryCatch(object$rotation, error = function(e) NULL)
      if (is.null(rot)) rot <- tryCatch(object$loadings, error = function(e) NULL)
      if (!is.null(rot)) {
        vn <- tryCatch(rownames(rot), error = function(e) NULL)
        if (is.null(vn)) vn <- tryCatch(colnames(rot), error = function(e) NULL)
        if (!is.null(vn) && length(vn) > 0) {
          meta$n_features <- length(vn)
          meta$features <- as.list(as.character(vn))
        }
      }
      xx <- tryCatch(object$x, error = function(e) NULL)
      if (!is.null(xx)) {
        nr <- tryCatch(nrow(xx), error = function(e) NULL)
        if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_obs <- as.integer(nr)
      }
      if (is.null(meta$n_obs)) {
        no <- tryCatch(object$n.obs, error = function(e) NULL)
        if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      }
    } else if (inherits(object, "HoltWinters")) {
      meta$kind <- "model"
      meta$task <- "time_series"
      metrics <- list()
      for (nm in c("alpha", "beta", "gamma")) {
        vv <- tryCatch(object[[nm]], error = function(e) NULL)
        if (is.numeric(vv) && length(vv) == 1 && !is.na(vv)) metrics[[nm]] <- as.numeric(vv)
      }
      sse <- tryCatch(as.numeric(object$SSE), error = function(e) NULL)
      if (!is.null(sse) && length(sse) == 1 && !is.na(sse)) metrics$sse <- sse
      if (length(metrics) > 0) meta$metrics <- metrics
      no <- tryCatch(length(object$x), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
    } else if (inherits(object, "StructTS")) {
      meta$kind <- "model"
      meta$task <- "time_series"
      metrics <- list()
      ll <- tryCatch(as.numeric(object$loglik), error = function(e) NULL)
      if (is.null(ll)) ll <- tryCatch(as.numeric(stats::logLik(object)), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      if (length(metrics) > 0) meta$metrics <- metrics
      no <- tryCatch(length(object$data), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
    } else if (inherits(object, "stl")) {
      meta$kind <- "model"
      meta$task <- "time_series"
      tsm <- tryCatch(object$time.series, error = function(e) NULL)
      if (!is.null(tsm)) {
        nr <- tryCatch(nrow(tsm), error = function(e) NULL)
        if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_obs <- as.integer(nr)
        vn <- tryCatch(colnames(tsm), error = function(e) NULL)
        if (!is.null(vn) && length(vn) > 0) {
          meta$n_features <- length(vn)
          meta$features <- as.list(as.character(vn))
        }
        fr <- tryCatch(stats::frequency(tsm), error = function(e) NULL)
        metrics <- list()
        if (!is.null(fr) && length(fr) == 1 && !is.na(fr) && fr > 0) metrics$period <- as.integer(fr)
        if (length(metrics) > 0) meta$metrics <- metrics
      }
    } else if (inherits(object, "coxph")) {
      meta$kind <- "model"
      meta$task <- "survival"
      no <- tryCatch(as.integer(object$n), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      cf <- tryCatch(names(stats::coef(object)), error = function(e) NULL)
      if (!is.null(cf) && length(cf) > 0) {
        meta$n_features <- length(cf)
        meta$features <- as.list(as.character(cf))
      }
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      metrics <- list()
      ll <- tryCatch(as.numeric(utils::tail(object$loglik, 1)), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      ci <- tryCatch(as.numeric(object$concordance[["concordance"]]), error = function(e) NULL)
      if (!is.null(ci) && length(ci) == 1 && !is.na(ci)) metrics$concordance <- ci
      nev <- tryCatch(as.integer(object$nevent), error = function(e) NULL)
      if (!is.null(nev) && length(nev) == 1 && !is.na(nev)) metrics$n_events <- nev
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "survfit")) {
      meta$kind <- "model"
      meta$task <- "survival"
      no <- tryCatch(object$n, error = function(e) NULL)
      if (!is.null(no) && length(no) > 0 && !any(is.na(no))) meta$n_obs <- as.integer(sum(no))
      st <- tryCatch(names(object$strata), error = function(e) NULL)
      if (!is.null(st) && length(st) > 0) {
        meta$n_groups <- length(st)
        if (length(st) <= 50) meta$groups <- as.list(setNames(as.integer(object$n), st))
      }
    } else if (inherits(object, "rpart")) {
      meta$kind <- "model"
      md <- tryCatch(object$method, error = function(e) NULL)
      if (!is.null(md) && length(md) == 1 && !is.na(md)) {
        if (md == "class") meta$task <- "classification"
        else meta$task <- "regression"
      }
      fr <- tryCatch(object$frame, error = function(e) NULL)
      if (!is.null(fr)) {
        nr <- tryCatch(nrow(fr), error = function(e) NULL)
        if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_nodes <- as.integer(nr)
        vv <- tryCatch(fr$var, error = function(e) NULL)
        if (!is.null(vv)) {
          feats <- unique(as.character(vv[vv != "<leaf>" & !is.na(vv)]))
          if (length(feats) > 0) {
            meta$n_features <- length(feats)
            meta$features <- as.list(feats)
          }
        }
      }
    } else if (inherits(object, "density")) {
      meta$kind <- "distribution"
      no <- tryCatch(object$n, error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      bw <- tryCatch(as.numeric(object$bw), error = function(e) NULL)
      if (!is.null(bw) && length(bw) == 1 && !is.na(bw)) metrics$bw <- bw
      kn <- tryCatch(object$kernel, error = function(e) NULL)
      if (!is.null(kn) && length(kn) == 1 && !is.na(kn) && nzchar(kn)) meta$method <- kn
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "acf")) {
      meta$kind <- "model"
      meta$task <- "time_series"
      no <- tryCatch(object$n.used, error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      tp <- tryCatch(object$type, error = function(e) NULL)
      if (!is.null(tp) && length(tp) == 1 && !is.na(tp) && nzchar(tp)) meta$method <- tp
      se <- tryCatch(object$series, error = function(e) NULL)
      if (!is.null(se) && length(se) == 1 && !is.na(se) && nzchar(se)) meta$target <- se
    } else if (inherits(object, "smooth.spline")) {
      meta$kind <- "model"
      meta$task <- "regression"
      no <- tryCatch(object$n, error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      lam <- tryCatch(as.numeric(object$lambda), error = function(e) NULL)
      if (!is.null(lam) && length(lam) == 1 && !is.na(lam)) metrics$lambda <- lam
      df <- tryCatch(as.numeric(object$df), error = function(e) NULL)
      if (!is.null(df) && length(df) == 1 && !is.na(df)) metrics$df <- df
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "ecdf")) {
      meta$kind <- "distribution"
      no <- tryCatch(get("nobs", envir = environment(object)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
    } else if (inherits(object, "merMod")) {
      meta$kind <- "model"
      if (inherits(object, "glmerMod")) {
        fam <- tryCatch(stats::family(object)$family, error = function(e) NULL)
        if (!is.null(fam) && length(fam) == 1 && !is.na(fam) && fam == "binomial") {
          meta$task <- "classification"
        } else {
          meta$task <- "regression"
        }
      } else {
        meta$task <- "regression"
      }
      no <- tryCatch(stats::nobs(object), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      cf <- tryCatch(names(lme4::fixef(object)), error = function(e) NULL)
      if (!is.null(cf) && length(cf) > 0) {
        feats <- cf[!is.na(cf) & cf != "(Intercept)"]
        meta$n_features <- length(feats)
        meta$features <- as.list(feats)
      }
      ng <- tryCatch(lme4::ngrps(object), error = function(e) NULL)
      if (!is.null(ng) && length(ng) > 0 && !any(is.na(ng))) {
        meta$n_groups <- as.integer(sum(ng))
        gnm <- names(ng)
        if (is.null(gnm)) gnm <- paste0("group", seq_along(ng))
        meta$groups <- as.list(setNames(as.integer(ng), gnm))
      }
      metrics <- list()
      ll <- tryCatch(as.numeric(stats::logLik(object)), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      dv <- tryCatch(as.numeric(stats::deviance(object)), error = function(e) NULL)
      if (!is.null(dv) && length(dv) == 1 && !is.na(dv)) metrics$deviance <- dv
      aic <- tryCatch(stats::AIC(object), error = function(e) NULL)
      if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- as.numeric(aic)
      bic <- tryCatch(stats::BIC(object), error = function(e) NULL)
      if (!is.null(bic) && length(bic) == 1 && !is.na(bic)) metrics$bic <- as.numeric(bic)
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "lda") || inherits(object, "qda")) {
      meta$kind <- "model"
      meta$task <- "classification"
      no <- tryCatch(object$N, error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      lv <- tryCatch(object$lev, error = function(e) NULL)
      metrics <- list()
      if (!is.null(lv) && length(lv) > 0) metrics$n_classes <- length(lv)
      mn <- tryCatch(object$means, error = function(e) NULL)
      if (!is.null(mn)) {
        vn <- tryCatch(colnames(mn), error = function(e) NULL)
        if (!is.null(vn) && length(vn) > 0) {
          meta$n_features <- length(vn)
          meta$features <- as.list(as.character(vn))
        }
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "polr")) {
      meta$kind <- "model"
      meta$task <- "classification"
      no <- tryCatch(object$nobs, error = function(e) NULL)
      if (is.null(no)) no <- tryCatch(object$n, error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      lv <- tryCatch(object$lev, error = function(e) NULL)
      metrics <- list()
      if (!is.null(lv) && length(lv) > 0) metrics$n_classes <- length(lv)
      cf <- tryCatch(names(object$coefficients), error = function(e) NULL)
      if (!is.null(cf) && length(cf) > 0) {
        meta$n_features <- length(cf)
        meta$features <- as.list(as.character(cf))
      }
      dv <- tryCatch(as.numeric(object$deviance), error = function(e) NULL)
      if (!is.null(dv) && length(dv) == 1 && !is.na(dv)) metrics$deviance <- dv
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "fitdistr")) {
      meta$kind <- "model"
      no <- tryCatch(object$n, error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      es <- tryCatch(object$estimate, error = function(e) NULL)
      if (!is.null(es) && length(es) > 0) {
        nms <- names(es)
        if (!is.null(nms)) {
          meta$n_features <- length(nms)
          meta$features <- as.list(as.character(nms))
        }
      }
      metrics <- list()
      ll <- tryCatch(as.numeric(object$loglik), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "nls")) {
      meta$kind <- "model"
      meta$task <- "regression"
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      cf <- tryCatch(names(stats::coef(object)), error = function(e) NULL)
      if (!is.null(cf) && length(cf) > 0) {
        meta$n_features <- length(cf)
        meta$features <- as.list(as.character(cf))
      }
      rs <- tryCatch(stats::residuals(object), error = function(e) NULL)
      if (!is.null(rs) && length(rs) > 0) meta$n_obs <- as.integer(length(rs))
      metrics <- list()
      sg <- tryCatch(as.numeric(stats::sigma(object)), error = function(e) NULL)
      if (!is.null(sg) && length(sg) == 1 && !is.na(sg)) metrics$sigma <- sg
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "htest")) {
      meta$kind <- "test"
      md <- tryCatch(object$method, error = function(e) NULL)
      if (!is.null(md) && length(md) == 1 && !is.na(md) && nzchar(md)) meta$method <- md
      metrics <- list()
      pv <- tryCatch(as.numeric(object$p.value), error = function(e) NULL)
      if (!is.null(pv) && length(pv) == 1 && !is.na(pv)) metrics$p_value <- pv
      st <- tryCatch(as.numeric(object$statistic), error = function(e) NULL)
      if (!is.null(st) && length(st) == 1 && !is.na(st)) metrics$statistic <- st
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "loess")) {
      meta$kind <- "model"
      meta$task <- "regression"
      no <- tryCatch(object$n, error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      sp <- tryCatch(object$pars$span, error = function(e) NULL)
      if (!is.null(sp) && length(sp) == 1 && !is.na(sp)) metrics$span <- as.numeric(sp)
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "multinom")) {
      meta$kind <- "model"
      meta$task <- "classification"
      metrics <- list()
      lv <- tryCatch(object$lev, error = function(e) NULL)
      if (!is.null(lv) && length(lv) > 0) metrics$n_classes <- length(lv)
      cf <- tryCatch(object$coefnames, error = function(e) NULL)
      if (!is.null(cf) && length(cf) > 0) {
        feats <- cf[!is.na(cf) & cf != "(Intercept)"]
        meta$n_features <- length(feats)
        meta$features <- as.list(as.character(feats))
      }
      fr <- tryCatch(object$fitted.values, error = function(e) NULL)
      if (!is.null(fr)) {
        nr <- tryCatch(nrow(fr), error = function(e) NULL)
        if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_obs <- as.integer(nr)
      }
      dv <- tryCatch(as.numeric(object$deviance), error = function(e) NULL)
      if (!is.null(dv) && length(dv) == 1 && !is.na(dv)) metrics$deviance <- dv
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "nnet")) {
      meta$kind <- "model"
      lv <- tryCatch(object$lev, error = function(e) NULL)
      metrics <- list()
      if (!is.null(lv) && length(lv) > 0) {
        meta$task <- "classification"
        metrics$n_classes <- length(lv)
      }
      fr <- tryCatch(object$fitted.values, error = function(e) NULL)
      if (!is.null(fr)) {
        nr <- tryCatch(nrow(fr), error = function(e) NULL)
        if (is.null(nr)) nr <- tryCatch(length(fr), error = function(e) NULL)
        if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_obs <- as.integer(nr)
      }
      cf <- tryCatch(object$coefnames, error = function(e) NULL)
      if (!is.null(cf) && length(cf) > 0) {
        feats <- cf[!is.na(cf) & cf != "(Intercept)"]
        meta$n_features <- length(feats)
        meta$features <- as.list(as.character(feats))
      }
      vv <- tryCatch(as.numeric(object$value), error = function(e) NULL)
      if (!is.null(vv) && length(vv) == 1 && !is.na(vv)) metrics$loss <- vv
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "Arima") || inherits(object, "arima")) {
      meta$kind <- "model"
      meta$task <- "time_series"
      no <- tryCatch(stats::nobs(object), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      arma <- tryCatch(object$arma, error = function(e) NULL)
      if (!is.null(arma) && length(arma) == 7 && !any(is.na(arma))) {
        arma <- as.integer(arma)
        meta$order <- list(arma[1], arma[6], arma[2])
        if (arma[5] > 1 && (arma[3] > 0 || arma[7] > 0 || arma[4] > 0)) meta$seasonal_order <- list(arma[3], arma[7], arma[4], arma[5])
      }
      cf <- tryCatch(stats::coef(object), error = function(e) NULL)
      if (!is.null(cf)) {
        nms <- names(cf)
        if (!is.null(nms)) {
          feats <- nms[!is.na(nms)]
          meta$n_features <- length(feats)
          meta$features <- as.list(feats)
        } else {
          meta$n_features <- length(cf)
        }
      }
      metrics <- list()
      ll <- tryCatch(as.numeric(object$loglik), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      s2 <- tryCatch(as.numeric(object$sigma2), error = function(e) NULL)
      if (!is.null(s2) && length(s2) == 1 && !is.na(s2)) metrics$sigma2 <- s2
      aic <- tryCatch(stats::AIC(object), error = function(e) NULL)
      if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- as.numeric(aic)
      bic <- tryCatch(stats::BIC(object), error = function(e) NULL)
      if (!is.null(bic) && length(bic) == 1 && !is.na(bic)) metrics$bic <- as.numeric(bic)
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "ets")) {
      # forecast::ets — exponential smoothing state space model.
      meta$kind <- "model"
      meta$task <- "time_series"
      m <- tryCatch(object$m, error = function(e) NULL)
      if (!is.null(m) && length(m) == 1 && !is.na(m) && m > 1) meta$seasonal_period <- list(as.integer(m))
      mth <- tryCatch(object$method, error = function(e) NULL)
      if (!is.null(mth) && length(mth) == 1 && !is.na(mth) && nzchar(mth)) meta$method <- mth
      no <- tryCatch(length(object$x), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      for (nm in c("aic", "bic", "sigma2")) {
        vv <- tryCatch(as.numeric(object[[nm]]), error = function(e) NULL)
        if (!is.null(vv) && length(vv) == 1 && !is.na(vv)) metrics[[nm]] <- vv
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "bats") || inherits(object, "tbats")) {
      # forecast::bats / tbats — exponential smoothing for multiple seasonality.
      meta$kind <- "model"
      meta$task <- "time_series"
      sp <- tryCatch(object$seasonal.periods, error = function(e) NULL)
      if (is.null(sp)) sp <- tryCatch(object$k, error = function(e) NULL)
      if (!is.null(sp) && length(sp) > 0 && !any(is.na(sp))) {
        per <- as.numeric(sp[sp > 1])
        if (length(per) > 0) {
          meta$seasonal_period <- lapply(per, function(v) if (v == floor(v)) as.integer(v) else v)
        }
      }
      no <- tryCatch(length(object$y), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      # forecast::bats/tbats store uppercase AIC (unlike ets/Arima lowercase aic).
      aic <- tryCatch(as.numeric(if (!is.null(object$AIC)) object$AIC else object$aic), error = function(e) NULL)
      if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- aic
      bic <- tryCatch(as.numeric(if (!is.null(object$BIC)) object$BIC else object$bic), error = function(e) NULL)
      if (!is.null(bic) && length(bic) == 1 && !is.na(bic)) metrics$bic <- bic
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "nnetar")) {
      # forecast::nnetar — neural network autoregression.
      meta$kind <- "model"
      meta$task <- "time_series"
      mth <- tryCatch(object$method, error = function(e) NULL)
      if (!is.null(mth) && length(mth) == 1 && !is.na(mth) && nzchar(mth)) meta$method <- mth
      m <- tryCatch(object$m, error = function(e) NULL)
      if (!is.null(m) && length(m) == 1 && !is.na(m) && m > 1) meta$seasonal_period <- list(as.integer(m))
      no <- tryCatch(length(object$x), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      for (nm in c("size", "repeats")) {
        vv <- tryCatch(as.numeric(object[[nm]]), error = function(e) NULL)
        if (!is.null(vv) && length(vv) == 1 && !is.na(vv)) metrics[[nm]] <- vv
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "forecast")) {
      # forecast package result objects: naive, snaive, rwf, splinef, thetaf.
      meta$kind <- "forecast"
      mth <- tryCatch(object$method, error = function(e) NULL)
      if (!is.null(mth) && length(mth) == 1 && !is.na(mth) && nzchar(mth)) meta$method <- mth
      h <- tryCatch(length(object$mean), error = function(e) NULL)
      if (!is.null(h) && length(h) == 1 && !is.na(h)) meta$horizon <- as.integer(h)
      se <- tryCatch(object$series, error = function(e) NULL)
      if (!is.null(se) && length(se) == 1 && !is.na(se) && nzchar(se)) meta$target <- se
      no <- tryCatch(length(object$x), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      lv <- tryCatch(object$level, error = function(e) NULL)
      if (!is.null(lv) && length(lv) > 0 && !any(is.na(lv))) metrics$level <- as.numeric(lv[1])
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "prophet")) {
      # prophet (R) — additive regression with changepoints and seasonalities.
      meta$kind <- "model"
      meta$task <- "time_series"
      nr <- tryCatch(nrow(object$history), error = function(e) NULL)
      if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_obs <- as.integer(nr)
      cp <- tryCatch(length(object$changepoints), error = function(e) NULL)
      if (!is.null(cp) && length(cp) == 1 && !is.na(cp)) meta$changepoints <- as.integer(cp)
      sn <- tryCatch(names(object$seasonalities), error = function(e) NULL)
      if (!is.null(sn) && length(sn) > 0) meta$features <- as.list(as.character(sn))
    } else if (inherits(object, "garch")) {
      # tseries::garch — ARCH/GARCH volatility model.
      meta$kind <- "model"
      meta$task <- "time_series"
      od <- tryCatch(object$order, error = function(e) NULL)
      if (!is.null(od) && length(od) >= 2 && !any(is.na(od[1:2]))) {
        meta$method <- paste0("GARCH(", as.integer(od[1]), ",", as.integer(od[2]), ")")
      }
      no <- tryCatch(length(object$residuals), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      aic <- tryCatch(as.numeric(object$aic), error = function(e) NULL)
      if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- aic
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "varest") || inherits(object, "vec2var")) {
      # vars package: VAR (varest) and cointegrated VECM converted to VAR.
      meta$kind <- "model"
      meta$task <- "time_series"
      pp <- tryCatch(object$p, error = function(e) NULL)
      if (!is.null(pp) && length(pp) == 1 && !is.na(pp)) {
        meta$order <- list(as.integer(pp))
        meta$method <- paste0("VAR(", as.integer(pp), ")")
      }
      kk <- tryCatch(object$K, error = function(e) NULL)
      if (!is.null(kk) && length(kk) == 1 && !is.na(kk)) meta$n_equations <- as.integer(kk)
      no <- tryCatch(object$obs, error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
    } else if (inherits(object, "cv.glmnet") || inherits(object, "glmnet")) {
      # glmnet / cv.glmnet. Task comes from the fit class (lognet, multnet,
      # coxnet); cv objects read their inner glmnet.fit for shape facts.
      meta$kind <- "model"
      target_obj <- object
      if (inherits(object, "cv.glmnet")) {
        gfit <- tryCatch(object$glmnet.fit, error = function(e) NULL)
        if (!is.null(gfit)) target_obj <- gfit
      }
      cls_all <- tryCatch(paste(class(target_obj), collapse = " "), error = function(e) "")
      if (grepl("lognet", cls_all) || grepl("multnet", cls_all)) meta$task <- "classification"
      else if (grepl("coxnet", cls_all)) meta$task <- "survival"
      else meta$task <- "regression"
      dm <- tryCatch(as.integer(target_obj$dim[1]), error = function(e) NULL)
      if (is.null(dm) || length(dm) == 0 || is.na(dm[1])) dm <- tryCatch(as.integer(nrow(stats::coef(target_obj))), error = function(e) NULL)
      if (!is.null(dm) && length(dm) == 1 && !is.na(dm) && dm > 0) {
        meta$n_features <- dm
        nl <- tryCatch(length(target_obj$lambda), error = function(e) NULL)
        if (!is.null(nl) && length(nl) == 1 && !is.na(nl)) meta$n_lambda <- as.integer(nl)
      }
      metrics <- list()
      dr <- tryCatch(as.numeric(max(target_obj$dev.ratio)), error = function(e) NULL)
      if (!is.null(dr) && length(dr) == 1 && !is.na(dr)) metrics$dev_ratio <- dr
      if (inherits(object, "cv.glmnet")) {
        lmin <- tryCatch(as.numeric(object$lambda.min), error = function(e) NULL)
        if (!is.null(lmin) && length(lmin) == 1 && !is.na(lmin)) metrics$lambda_min <- lmin
        l1se <- tryCatch(as.numeric(object$lambda.1se), error = function(e) NULL)
        if (!is.null(l1se) && length(l1se) == 1 && !is.na(l1se)) metrics$lambda_1se <- l1se
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "ranger")) {
      meta$kind <- "model"
      tt <- tryCatch(object$treetype, error = function(e) NULL)
      if (!is.null(tt) && length(tt) == 1 && !is.na(tt) && nzchar(tt)) {
        if (tt == "Regression") meta$task <- "regression"
        else if (tt == "Classification" || tt == "Probability estimation") meta$task <- "classification"
        else if (tt == "Survival") meta$task <- "survival"
      }
      nt <- tryCatch(as.integer(object$num.trees), error = function(e) NULL)
      if (!is.null(nt) && length(nt) == 1 && !is.na(nt)) meta$n_trees <- nt
      nf <- tryCatch(as.integer(object$num.independent.variables), error = function(e) NULL)
      if (!is.null(nf) && length(nf) == 1 && !is.na(nf)) meta$n_features <- nf
      no <- tryCatch(as.integer(object$num.samples), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      fns <- tryCatch(as.character(object$forest$independent.variable.names), error = function(e) NULL)
      if (!is.null(fns) && length(fns) > 0) meta$features <- as.list(fns)
      metrics <- list()
      pe <- tryCatch(as.numeric(object$prediction.error), error = function(e) NULL)
      if (!is.null(pe) && length(pe) == 1 && !is.na(pe)) metrics$oob_error <- pe
      rsq <- tryCatch(as.numeric(object$r.squared), error = function(e) NULL)
      if (!is.null(rsq) && length(rsq) == 1 && !is.na(rsq)) metrics$r_squared <- rsq
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "catboost.Model")) {
      meta$kind <- "model"
      lf <- tryCatch(catboost.get_plain_params(object)$loss_function, error = function(e) NULL)
      if (!is.null(lf) && length(lf) == 1 && !is.na(lf) && nzchar(lf)) meta$method <- as.character(lf)
      nt <- tryCatch(as.integer(object$tree_count), error = function(e) NULL)
      if (!is.null(nt) && length(nt) == 1 && !is.na(nt)) meta$n_trees <- nt
      nf <- tryCatch(as.integer(object$feature_count), error = function(e) NULL)
      if (!is.null(nf) && length(nf) == 1 && !is.na(nf)) meta$n_features <- nf
      fns <- tryCatch(rownames(object$feature_importances), error = function(e) NULL)
      if (!is.null(fns) && length(fns) > 0) meta$features <- as.list(as.character(fns))
    } else if (inherits(object, "arfima")) {
      # forecast::arfima — fractionally differenced ARIMA.
      meta$kind <- "model"
      meta$task <- "time_series"
      no <- tryCatch(length(object$x), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
    } else if (inherits(object, "seas")) {
      # seasonal::seas — X-13-ARIMA-SEATS adjustments.
      meta$kind <- "model"
      meta$task <- "time_series"
      meta$method <- "X-13-ARIMA-SEATS"
      no <- tryCatch(length(object$x), error = function(e) NULL)
      if (is.null(no) || length(no) == 0 || no == 0) no <- tryCatch(nrow(object$data), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no) && no > 0) meta$n_obs <- as.integer(no)
    } else if (inherits(object, "marssMLE")) {
      # MARSS package fits.
      meta$kind <- "model"
      meta$task <- "time_series"
      ll <- tryCatch(stats::logLik(object), error = function(e) NULL)
      no <- tryCatch(as.integer(attr(ll, "nobs")), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      np <- tryCatch(as.integer(object$num.params), error = function(e) NULL)
      if (!is.null(np) && length(np) == 1 && !is.na(np)) meta$n_params <- np
      metrics <- list()
      llv <- tryCatch(as.numeric(ll), error = function(e) NULL)
      if (!is.null(llv) && length(llv) == 1 && !is.na(llv)) metrics$loglik <- llv
      aic <- tryCatch(as.numeric(object$AIC), error = function(e) NULL)
      if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- aic
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "bsts")) {
      # bsts Bayesian structural time series. Field access stays minimal
      # because posterior draws differ across versions.
      meta$kind <- "model"
      meta$task <- "time_series"
    } else if (inherits(object, "train")) {
      # caret::train — resampling-tuned model wrapper.
      meta$kind <- "model"
      mth <- tryCatch(as.character(object$method), error = function(e) NULL)
      if (!is.null(mth) && length(mth) == 1 && !is.na(mth) && nzchar(mth)) meta$method <- mth
      res <- tryCatch(object$results, error = function(e) NULL)
      if (!is.null(res)) {
        rn <- tryCatch(names(res), error = function(e) NULL)
        if (!is.null(rn)) {
          if ("Accuracy" %in% rn || "Kappa" %in% rn) meta$task <- "classification"
          else if ("RMSE" %in% rn || "Rsquared" %in% rn) meta$task <- "regression"
        }
      }
      perf <- tryCatch(caret::getTrainPerf(object), error = function(e) NULL)
      metrics <- list()
      if (!is.null(perf)) {
        for (nm in c("TrainAccuracy", "TrainKappa", "TrainRMSE", "TrainRsquared")) {
          vv <- tryCatch(as.numeric(perf[[nm]]), error = function(e) NULL)
          if (!is.null(vv) && length(vv) == 1 && !is.na(vv)) {
            key <- if (nm == "TrainRsquared") "r_squared" else tolower(sub("^Train", "", nm))
            metrics[[key]] <- vv
          }
        }
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "model_fit") || inherits(object, "workflow")) {
      # parsnip model_fit and tidymodels workflows; both hold a spec with
      # engine and mode.
      meta$kind <- "model"
      target_spec <- NULL
      if (inherits(object, "model_fit")) {
        target_spec <- tryCatch(object$spec, error = function(e) NULL)
      } else {
        target_spec <- tryCatch(object$fit$fit$spec, error = function(e) NULL)
        if (is.null(target_spec)) target_spec <- tryCatch(object$fit$actions$model$spec, error = function(e) NULL)
        if (is.null(target_spec)) target_spec <- tryCatch(object$fit$spec, error = function(e) NULL)
      }
      if (!is.null(target_spec)) {
        eng <- tryCatch(as.character(target_spec$engine), error = function(e) NULL)
        if (!is.null(eng) && length(eng) == 1 && !is.na(eng) && nzchar(eng)) meta$method <- eng
        mod <- tryCatch(as.character(target_spec$mode), error = function(e) NULL)
        if (!is.null(mod) && length(mod) == 1 && !is.na(mod) && nzchar(mod)) meta$task <- mod
      }
      no <- tryCatch({
        if (inherits(object, "workflow") && !is.null(object$pre$mold$outcomes)) {
          as.integer(nrow(object$pre$mold$outcomes))
        } else NULL
      }, error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
    } else if (inherits(object, "svm")) {
      # e1071::svm (type/kernel are integer codes: type 0,1=class, 2=one-class, 3,4=reg; kernel 0=linear, 1=polynomial, 2=radial, 3=sigmoid).
      meta$kind <- "model"
      tp <- tryCatch(object$type, error = function(e) NULL)
      if (!is.null(tp) && length(tp) == 1 && !is.na(tp)) {
        if (is.numeric(tp)) {
          if (tp %in% c(0, 1)) meta$task <- "classification"
          else if (tp %in% c(3, 4)) meta$task <- "regression"
          else if (tp == 2) meta$task <- "anomaly_detection"
        } else {
          tp_s <- as.character(tp)
          if (grepl("classification", tp_s)) meta$task <- "classification"
          else if (grepl("regression", tp_s)) meta$task <- "regression"
        }
      }
      kl <- tryCatch(object$kernel, error = function(e) NULL)
      if (!is.null(kl) && length(kl) == 1 && !is.na(kl)) {
        if (is.numeric(kl)) {
          knames <- c("linear", "polynomial", "radial", "sigmoid")
          ki <- as.integer(kl) + 1L
          if (ki >= 1L && ki <= length(knames)) meta$method <- knames[ki]
        } else if (nzchar(as.character(kl))) {
          meta$method <- as.character(kl)
        }
      }
      nf <- tryCatch(ncol(object$SV), error = function(e) NULL)
      if (!is.null(nf) && length(nf) == 1 && !is.na(nf)) meta$n_features <- as.integer(nf)
      metrics <- list()
      nsv <- tryCatch(sum(as.numeric(object$nSV)), error = function(e) NULL)
      if (!is.null(nsv) && length(nsv) == 1 && !is.na(nsv)) metrics$n_support_vectors <- nsv
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "gbm")) {
      # gbm boosted trees.
      meta$kind <- "model"
      dst <- tryCatch({
        dd <- object$distribution
        if (is.list(dd)) as.character(dd$name) else as.character(dd)
      }, error = function(e) NULL)
      if (!is.null(dst) && length(dst) == 1 && !is.na(dst) && nzchar(dst)) {
        meta$method <- dst
        if (dst %in% c("bernoulli", "adaboost", "AdaBoost.R2", "multinomial")) meta$task <- "classification"
        else if (dst == "coxph") meta$task <- "survival"
        else if (dst == "pairwise") meta$task <- "ranking"
        else meta$task <- "regression"
      }
      nt <- tryCatch(as.integer(object$n.trees), error = function(e) NULL)
      if (!is.null(nt) && length(nt) == 1 && !is.na(nt)) meta$n_trees <- nt
      metrics <- list()
      sh <- tryCatch(as.numeric(object$shrinkage), error = function(e) NULL)
      if (!is.null(sh) && length(sh) == 1 && !is.na(sh)) metrics$shrinkage <- sh
      cv <- tryCatch(as.numeric(utils::tail(object$cv.error, 1)), error = function(e) NULL)
      if (!is.null(cv) && length(cv) == 1 && !is.na(cv)) metrics$cv_error <- cv
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "C5.0")) {
      # C50::C5.0 rule-based trees.
      meta$kind <- "model"
      meta$task <- "classification"
      metrics <- list()
      tr <- tryCatch(object$trials, error = function(e) NULL)
      if (!is.null(tr) && length(tr) >= 1) {
        tv <- if ("Actual" %in% names(tr)) as.integer(tr[["Actual"]]) else as.integer(tr[1])
        if (length(tv) == 1 && !is.na(tv)) metrics$trials <- tv
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "earth")) {
      # earth MARS regression.
      meta$kind <- "model"
      meta$task <- "regression"
      no <- tryCatch(length(object$residuals), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      rsq <- tryCatch(as.numeric(utils::tail(object$rsq, 1)), error = function(e) NULL)
      if (!is.null(rsq) && length(rsq) == 1 && !is.na(rsq)) metrics$rsq <- rsq
      grsq <- tryCatch(as.numeric(utils::tail(object$grsq, 1)), error = function(e) NULL)
      if (!is.null(grsq) && length(grsq) == 1 && !is.na(grsq)) metrics$grsq <- grsq
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "mvr")) {
      # pls partial least squares.
      meta$kind <- "model"
      meta$task <- "regression"
      nc <- tryCatch(as.integer(object$ncomp), error = function(e) NULL)
      if (!is.null(nc) && length(nc) == 1 && !is.na(nc)) meta$n_components <- nc
      no <- tryCatch(as.integer(object$nobs), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
    } else if (inherits(object, "rq")) {
      # quantreg quantile regression.
      meta$kind <- "model"
      meta$task <- "regression"
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      no <- tryCatch(length(object$residuals), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      tau <- tryCatch(as.numeric(object$tau), error = function(e) NULL)
      if (!is.null(tau) && length(tau) == 1 && !is.na(tau)) metrics$tau <- tau
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "survreg")) {
      # survival parametric regression.
      meta$kind <- "model"
      meta$task <- "survival"
      dst <- tryCatch({
        dd <- object$dist
        if (is.list(dd)) as.character(dd$name) else as.character(dd)
      }, error = function(e) NULL)
      if (!is.null(dst) && length(dst) == 1 && !is.na(dst) && nzchar(dst)) meta$method <- dst
      no <- tryCatch(as.integer(object$n), error = function(e) NULL)
      if (is.null(no) || length(no) == 0 || is.na(no[1])) no <- tryCatch(as.integer(stats::nobs(object)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      metrics <- list()
      ll <- tryCatch(as.numeric(stats::logLik(object)), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "lme") || inherits(object, "gls")) {
      # nlme linear mixed / generalized least squares models.
      meta$kind <- "model"
      meta$task <- "regression"
      no <- tryCatch(as.integer(object$dims$N), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      q <- tryCatch(as.integer(object$dims$Q), error = function(e) NULL)
      ng <- tryCatch(object$dims$ngrps, error = function(e) NULL)
      if (!is.null(ng) && !is.null(q) && length(q) == 1 && !is.na(q) && q > 0 && length(ng) >= q) {
        ng <- ng[seq_len(q)]
        if (!any(is.na(ng))) {
          meta$n_groups <- as.integer(sum(ng))
          gnm <- names(ng)
          if (is.null(gnm)) gnm <- paste0("group", seq_along(ng))
          meta$groups <- as.list(setNames(as.integer(ng), gnm))
        }
      }
      fm <- tryCatch(as.formula(object$call$fixed), error = function(e) NULL)
      if (is.null(fm)) fm <- tryCatch(as.formula(object$call$model), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      metrics <- list()
      ll <- tryCatch(as.numeric(stats::logLik(object)), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      aic <- tryCatch(as.numeric(stats::AIC(object)), error = function(e) NULL)
      if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- aic
      bic <- tryCatch(as.numeric(stats::BIC(object)), error = function(e) NULL)
      if (!is.null(bic) && length(bic) == 1 && !is.na(bic)) metrics$bic <- bic
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "clm") || inherits(object, "clmm")) {
      # ordinal cumulative link models.
      meta$kind <- "model"
      meta$task <- "classification"
      lk <- tryCatch(as.character(object$link), error = function(e) NULL)
      if (!is.null(lk) && length(lk) == 1 && !is.na(lk) && nzchar(lk)) meta$method <- lk
      no <- tryCatch(as.integer(stats::nobs(object)), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      metrics <- list()
      ll <- tryCatch(as.numeric(stats::logLik(object)), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      aic <- tryCatch(as.numeric(stats::AIC(object)), error = function(e) NULL)
      if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- aic
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "betareg")) {
      # betareg beta regression.
      meta$kind <- "model"
      meta$task <- "regression"
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      no <- tryCatch(as.integer(object$n), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      metrics <- list()
      # In betareg, object$phi is a logical flag; the scalar precision estimate
      # lives under object$coefficients$precision (unless numeric phi is supplied).
      phi <- tryCatch({
        pr <- object$coefficients$precision
        if (!is.null(pr) && is.numeric(pr) && length(pr) == 1 && !is.na(pr)) {
          as.numeric(pr[[1]])
        } else if (is.numeric(object$phi) && length(object$phi) == 1 && !is.na(object$phi)) {
          as.numeric(object$phi)
        } else NULL
      }, error = function(e) NULL)
      if (!is.null(phi) && length(phi) == 1 && !is.na(phi)) metrics$phi <- phi
      pr2 <- tryCatch(as.numeric(object$pseudo.r.squared), error = function(e) NULL)
      if (!is.null(pr2) && length(pr2) == 1 && !is.na(pr2)) metrics$pseudo_r_squared <- pr2
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "zeroinfl") || inherits(object, "hurdle")) {
      # pscl count models with excess zeros.
      meta$kind <- "model"
      meta$task <- "regression"
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      no <- tryCatch(as.integer(object$n), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      metrics <- list()
      ll <- tryCatch(as.numeric(object$loglik), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      aic <- tryCatch(as.numeric(stats::AIC(object)), error = function(e) NULL)
      if (!is.null(aic) && length(aic) == 1 && !is.na(aic)) metrics$aic <- aic
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "plm")) {
      # plm panel linear models.
      meta$kind <- "model"
      meta$task <- "regression"
      fm <- tryCatch(stats::formula(object), error = function(e) NULL)
      if (!is.null(fm)) {
        meta$formula <- paste(deparse(fm), collapse = " ")
        fch <- tryCatch(as.character(fm), error = function(e) NULL)
        if (!is.null(fch) && length(fch) == 3 && !is.na(fch[2]) && nzchar(fch[2])) meta$target <- fch[2]
      }
      no <- tryCatch(nrow(object$model), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
    } else if (inherits(object, "Mclust")) {
      # mclust model-based clustering.
      meta$kind <- "model"
      meta$task <- "clustering"
      g <- tryCatch(as.integer(object$G), error = function(e) NULL)
      if (!is.null(g) && length(g) == 1 && !is.na(g)) meta$n_clusters <- g
      mn <- tryCatch(as.character(object$modelName), error = function(e) NULL)
      if (!is.null(mn) && length(mn) == 1 && !is.na(mn) && nzchar(mn)) meta$method <- mn
      no <- tryCatch(as.integer(object$n), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      metrics <- list()
      bic <- tryCatch(as.numeric(object$bic), error = function(e) NULL)
      if (!is.null(bic) && length(bic) == 1 && !is.na(bic)) metrics$bic <- bic
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "dbscan")) {
      # dbscan / fpc density clustering.
      meta$kind <- "model"
      meta$task <- "clustering"
      cl <- tryCatch(object$cluster, error = function(e) NULL)
      if (!is.null(cl) && length(cl) > 0) {
        uc <- unique(cl)
        ncl <- length(uc[uc != 0])
        meta$n_clusters <- as.integer(ncl)
        meta$n_obs <- as.integer(length(cl))
      }
      metrics <- list()
      ep <- tryCatch(as.numeric(object$eps), error = function(e) NULL)
      if (!is.null(ep) && length(ep) == 1 && !is.na(ep)) metrics$eps <- ep
      mp <- tryCatch(as.numeric(object$minPts), error = function(e) NULL)
      if (is.null(mp) || length(mp) == 0 || is.na(mp[1])) mp <- tryCatch(as.numeric(object$MinPts), error = function(e) NULL)
      if (!is.null(mp) && length(mp) == 1 && !is.na(mp)) metrics$min_pts <- mp
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "clara") || inherits(object, "fanny")) {
      # cluster package partitioning with silhouettes.
      meta$kind <- "model"
      meta$task <- "clustering"
      ci <- tryCatch(object$clusinfo, error = function(e) NULL)
      if (!is.null(ci) && nrow(ci) > 0) {
        meta$n_clusters <- as.integer(nrow(ci))
        meta$n_obs <- as.integer(sum(ci[, "size"]))
      } else {
        cl <- tryCatch(object$clustering, error = function(e) NULL)
        if (!is.null(cl) && length(cl) > 0) {
          meta$n_clusters <- as.integer(length(unique(cl[!is.na(cl)])))
          meta$n_obs <- as.integer(length(cl))
        }
      }
      metrics <- list()
      sw <- tryCatch(as.numeric(object$silinfo$avg.width), error = function(e) NULL)
      if (!is.null(sw) && length(sw) == 1 && !is.na(sw)) metrics$silhouette <- sw
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "mixEM")) {
      # mixtools finite mixture fits.
      meta$kind <- "model"
      meta$task <- "density"
      nk <- tryCatch(length(object$lambda), error = function(e) NULL)
      if (!is.null(nk) && length(nk) == 1 && !is.na(nk)) meta$n_components <- as.integer(nk)
      metrics <- list()
      ll <- tryCatch(as.numeric(utils::tail(object$loglik, 1)), error = function(e) NULL)
      if (!is.null(ll) && length(ll) == 1 && !is.na(ll)) metrics$loglik <- ll
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "PCA") || inherits(object, "MCA") || inherits(object, "FAMD")) {
      # FactoMineR multivariate analyses.
      meta$kind <- "model"
      meta$task <- "dim_reduction"
      ind <- tryCatch(object$ind$coord, error = function(e) NULL)
      if (!is.null(ind)) {
        nr <- tryCatch(nrow(ind), error = function(e) NULL)
        if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_obs <- as.integer(nr)
        nc <- tryCatch(ncol(ind), error = function(e) NULL)
        if (!is.null(nc) && length(nc) == 1 && !is.na(nc)) meta$n_components <- as.integer(nc)
      }
      metrics <- list()
      vf <- tryCatch(as.numeric(object$eig[1, 2]) / 100, error = function(e) NULL)
      if (!is.null(vf) && length(vf) == 1 && !is.na(vf)) metrics$var_first <- vf
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "CA")) {
      # FactoMineR correspondence analysis; rows live under $row.
      meta$kind <- "model"
      meta$task <- "dim_reduction"
      rw <- tryCatch(object$row$coord, error = function(e) NULL)
      if (!is.null(rw)) {
        nr <- tryCatch(nrow(rw), error = function(e) NULL)
        if (!is.null(nr) && length(nr) == 1 && !is.na(nr)) meta$n_obs <- as.integer(nr)
        nc <- tryCatch(ncol(rw), error = function(e) NULL)
        if (!is.null(nc) && length(nc) == 1 && !is.na(nc)) meta$n_components <- as.integer(nc)
      }
      metrics <- list()
      vf <- tryCatch(as.numeric(object$eig[1, 2]) / 100, error = function(e) NULL)
      if (!is.null(vf) && length(vf) == 1 && !is.na(vf)) metrics$var_first <- vf
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "fa") || inherits(object, "principal")) {
      # psych factor analysis and principal components.
      meta$kind <- "model"
      meta$task <- "dim_reduction"
      nf <- tryCatch(as.integer(object$factors), error = function(e) NULL)
      if (!is.null(nf) && length(nf) == 1 && !is.na(nf)) meta$n_components <- nf
      rt <- tryCatch(as.character(object$rotation), error = function(e) NULL)
      if (!is.null(rt) && length(rt) == 1 && !is.na(rt) && nzchar(rt)) meta$method <- rt
      no <- tryCatch(as.integer(object$n.obs), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- no
      metrics <- list()
      rmsea <- tryCatch(as.numeric(object$RMSEA[1]), error = function(e) NULL)
      if (!is.null(rmsea) && length(rmsea) == 1 && !is.na(rmsea)) metrics$rmsea <- rmsea
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "igraph")) {
      # igraph networks.
      meta$kind <- "graph"
      nn <- tryCatch(as.integer(igraph::vcount(object)), error = function(e) NULL)
      if (!is.null(nn) && length(nn) == 1 && !is.na(nn)) meta$n_nodes <- nn
      ne <- tryCatch(as.integer(igraph::ecount(object)), error = function(e) NULL)
      if (!is.null(ne) && length(ne) == 1 && !is.na(ne)) meta$n_edges <- ne
    } else if (inherits(object, "smooth")) {
      # smooth package state-space models (es, ss, ces, ...).
      meta$kind <- "model"
      meta$task <- "time_series"
      od <- tryCatch(as.integer(object$order), error = function(e) NULL)
      if (!is.null(od) && length(od) > 0 && !any(is.na(od))) meta$order <- as.list(od)
      no <- tryCatch(length(object$y), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      for (nm in c("AIC", "BIC")) {
        vv <- tryCatch(as.numeric(object$IC[[nm]]), error = function(e) NULL)
        if (!is.null(vv) && length(vv) == 1 && !is.na(vv)) metrics[[tolower(nm)]] <- vv
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else if (inherits(object, "dlmFiltered")) {
      # dlm package filtered state-space fits.
      meta$kind <- "model"
      meta$task <- "time_series"
      no <- tryCatch(length(object$y), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
    } else if (inherits(object, "keras.engine.training.Model")) {
      # keras for R models; R6 objects.
      meta$kind <- "model"
      np <- tryCatch(as.integer(object$count_params()), error = function(e) NULL)
      if (!is.null(np) && length(np) == 1 && !is.na(np)) meta$n_params <- np
      nl <- tryCatch(as.integer(length(object$layers)), error = function(e) NULL)
      if (!is.null(nl) && length(nl) == 1 && !is.na(nl)) meta$n_layers <- nl
    } else if (inherits(object, "nn_module") || inherits(object, "torch_module")) {
      # torch for R models; R6 objects.
      meta$kind <- "model"
      np <- tryCatch(as.integer(sum(sapply(object$parameters, function(p) p$numel()))), error = function(e) NULL)
      if (!is.null(np) && length(np) == 1 && !is.na(np)) meta$n_params <- np
      nl <- tryCatch(as.integer(length(object$modules)), error = function(e) NULL)
      if (!is.null(nl) && length(nl) == 1 && !is.na(nl)) meta$n_layers <- nl
    } else if (inherits(object, "nn")) {
      # neuralnet fits.
      meta$kind <- "model"
      no <- tryCatch(nrow(object$covariate), error = function(e) NULL)
      if (!is.null(no) && length(no) == 1 && !is.na(no)) meta$n_obs <- as.integer(no)
      metrics <- list()
      for (nm in c("error", "steps")) {
        vv <- tryCatch(as.numeric(object$result.matrix[nm, 1]), error = function(e) NULL)
        if (!is.null(vv) && length(vv) == 1 && !is.na(vv)) metrics[[nm]] <- vv
      }
      if (length(metrics) > 0) meta$metrics <- metrics
    } else {
      meta$kind <- "other"
    }
    if (!is.null(meta$features) && length(meta$features) > 500) meta$features <- meta$features[1:500]
    meta_write_ok <- tryCatch({
      jsonlite::write_json(meta, path, auto_unbox = TRUE, null = "null", digits = NA)
      TRUE
    }, error = function(e) FALSE)
    if (!isTRUE(meta_write_ok)) {
      meta$metrics <- NULL
      meta$features <- NULL
      meta$formula <- NULL
      meta_write_ok2 <- tryCatch({
        jsonlite::write_json(meta, path, auto_unbox = TRUE, null = "null", digits = NA)
        TRUE
      }, error = function(e) FALSE)
      if (!isTRUE(meta_write_ok2)) {
        try(jsonlite::write_json(list(kind = "unknown"), path, auto_unbox = TRUE), silent = TRUE)
      }
    }
  }, error = function(e) {
    try(jsonlite::write_json(list(kind = "unknown"), path, auto_unbox = TRUE), silent = TRUE)
  })
  invisible(NULL)
}
|} in

  let visualization_py_code = {|
import json

def _py_clean_mapping_value(value):
    text = str(value)
    if text.startswith("after_stat(") or text.startswith("stage("):
        return text
    if text.startswith("'") and text.endswith("'"):
        return text[1:-1]
    return text

def _py_compact_dict(entries):
    return {key: value for key, value in entries.items() if value not in (None, "", [], {})}

def _py_plotnine_mapping(mapping):
    if mapping is None:
        return {}
    return _py_compact_dict({key: _py_clean_mapping_value(value) for key, value in mapping.items()})

def _py_plotnine_labels(obj):
    labels_obj = getattr(obj, "labels", None)
    if labels_obj is None:
        return {}
    return _py_compact_dict({
        "title": getattr(labels_obj, "title", None),
        "subtitle": getattr(labels_obj, "subtitle", None),
        "caption": getattr(labels_obj, "caption", None),
        "x": getattr(labels_obj, "x", None),
        "y": getattr(labels_obj, "y", None),
        "color": getattr(labels_obj, "color", None),
        "fill": getattr(labels_obj, "fill", None),
    })

def _py_plotnine_layers(obj):
    layers = []
    for layer in getattr(obj, "layers", []) or []:
        geom = getattr(layer, "geom", None)
        geom_name = type(geom).__name__ if geom is not None else None
        if geom_name:
            layers.append(geom_name.replace("geom_", ""))
    return layers

def _py_matplotlib_layers(ax):
    layers = []
    if getattr(ax, "lines", None):
        layers.extend(type(line).__name__ for line in ax.lines)
    if getattr(ax, "collections", None):
        layers.extend(type(collection).__name__ for collection in ax.collections)
    if getattr(ax, "patches", None):
        layers.extend(type(patch).__name__ for patch in ax.patches if type(patch).__name__ != "Spine")
    if getattr(ax, "images", None):
        layers.extend(type(image).__name__ for image in ax.images)
    deduped = []
    for layer in layers:
        if layer not in deduped:
            deduped.append(layer)
    return deduped

def py_extract_plot_metadata(obj):
    try:
        from plotnine.ggplot import ggplot as PlotnineGGPlot
    except Exception:
        PlotnineGGPlot = None
    if PlotnineGGPlot is not None and isinstance(obj, PlotnineGGPlot):
        labels = _py_plotnine_labels(obj)
        return {
            "class": "plotnine",
            "backend": "Python",
            "title": labels.get("title"),
            "mapping": _py_plotnine_mapping(getattr(obj, "mapping", None)),
            "labels": labels,
            "layers": _py_plotnine_layers(obj),
            "_display_keys": ["class", "backend", "title", "mapping", "labels", "layers"],
        }

    try:
        from matplotlib.figure import Figure as MatplotlibFigure
        from matplotlib.axes import Axes as MatplotlibAxes
    except Exception:
        MatplotlibFigure = ()
        MatplotlibAxes = ()

    figure = None
    axes = None
    # Default title; backend-specific extraction below can replace it, and the
    # later figure/axes fallback only runs when the title is still empty.
    title = None
    viz_class = "matplotlib"

    # Seaborn support
    try:
        # Check by module name to avoid hard dependency on seaborn in the extractor
        obj_type = type(obj)
        if obj_type.__module__.startswith("seaborn"):
            viz_class = "seaborn"
            if hasattr(obj, "fig"):
                figure = obj.fig
            elif hasattr(obj, "figure"):
                figure = obj.figure
            if figure and not axes:
                axes = figure.axes[0] if getattr(figure, "axes", None) else None
    except Exception:
        pass

    # Plotly support
    try:
        obj_type = type(obj)
        if obj_type.__module__.startswith("plotly"):
            viz_class = "plotly"
            if hasattr(obj, "layout") and obj.layout.title:
                t = obj.layout.title
                if hasattr(t, "text"):
                    title = t.text
                elif isinstance(t, str):
                    title = t
    except Exception:
        pass

    # Altair support
    try:
        if type(obj).__module__.startswith("altair"):
            viz_class = "altair"
            if hasattr(obj, "title") and obj.title:
                title = str(obj.title)
    except Exception:
        pass

    if figure is None and axes is None:
        if MatplotlibFigure and isinstance(obj, MatplotlibFigure):
            figure = obj
            axes = obj.axes[0] if getattr(obj, "axes", None) else None
        elif MatplotlibAxes and isinstance(obj, MatplotlibAxes):
            axes = obj
            figure = getattr(obj, "figure", None)
    if figure is None and axes is None:
        if viz_class not in ["plotly", "altair"]:
            return None
    else:
        suptitle = getattr(figure, "_suptitle", None) if figure is not None else None
        if title is None and suptitle is not None:
            text = suptitle.get_text()
            if text:
                title = text
        if title is None and axes is not None:
            text = axes.get_title()
            if text:
                title = text

    labels = _py_compact_dict({
        "title": title,
        "x": axes.get_xlabel() if axes is not None else None,
        "y": axes.get_ylabel() if axes is not None else None,
    })
    return {
        "class": viz_class,
        "backend": "Python",
        "title": title,
        "mapping": {},
        "labels": labels,
        "layers": _py_matplotlib_layers(axes) if axes is not None else [],
        "_display_keys": ["class", "backend", "title", "mapping", "labels", "layers"],
    }

def py_visual_class(obj):
    metadata = py_extract_plot_metadata(obj)
    if metadata is not None:
        return metadata.get("class", "matplotlib")
    return type(obj).__name__

def py_save_viz_metadata(obj, path):
    metadata = py_extract_plot_metadata(obj)
    if metadata is not None:
        with open(path, "w") as f:
            json.dump(metadata, f)

def _tlang_sanitize_json(v):
    import math as _tlang_math
    if isinstance(v, bool):
        return v
    if isinstance(v, float):
        return v if _tlang_math.isfinite(v) else None
    if isinstance(v, dict):
        out = {}
        for k, x in v.items():
            sx = _tlang_sanitize_json(x)
            if sx is not None:
                out[k] = sx
        return out
    if isinstance(v, (list, tuple)):
        out = []
        for x in v:
            sx = _tlang_sanitize_json(x)
            if sx is not None:
                out.append(sx)
        return out
    return v

def _tlang_dl_meta(obj):
    """Best-effort facts for torch / keras models.

    Returns None when the object belongs to neither framework. Checks
    sys.modules so torch is never imported when not already loaded."""
    try:
        import sys as _tlang_sys
        _tlang_torch = _tlang_sys.modules.get("torch")
        if _tlang_torch is not None and isinstance(obj, _tlang_torch.nn.Module):
            out = {"kind": "model"}
            try:
                out["n_params"] = int(sum(p.numel() for p in obj.parameters()))
            except Exception:
                pass
            try:
                out["n_layers"] = int(sum(1 for m in obj.modules() if len(list(m.children())) == 0))
            except Exception:
                pass
            return out
    except Exception:
        pass
    try:
        if callable(getattr(obj, "count_params", None)) and getattr(obj, "layers", None) is not None:
            out = {"kind": "model"}
            try:
                out["n_params"] = int(obj.count_params())
            except Exception:
                pass
            try:
                out["n_layers"] = int(len(obj.layers))
            except Exception:
                pass
            try:
                opt = getattr(obj, "optimizer", None)
                if opt is not None:
                    out["method"] = type(opt).__name__
            except Exception:
                pass
            return out
    except Exception:
        pass
    return None

def _tlang_norm_dtype(raw):
    t = str(raw).lower()
    if "datetime" in t or "timestamp" in t:
        return "datetime"
    if "date" in t:
        return "date"
    if "bool" in t:
        return "bool"
    if "int" in t or "uint" in t or "long" in t:
        return "int"
    if "float" in t or "double" in t or "decimal" in t:
        return "double"
    return "string"

def _tlang_df_meta(obj, meta):
    try:
        if not hasattr(obj, "columns"):
            return
        cols = [str(c) for c in list(obj.columns)]
        meta["columns"] = cols
        dtypes = None
        try:
            dt = obj.dtypes
            if isinstance(dt, dict):
                dtypes = [_tlang_norm_dtype(dt[c]) for c in list(obj.columns)]
            elif hasattr(dt, "tolist"):
                dtypes = [_tlang_norm_dtype(x) for x in dt.tolist()]
            else:
                dtypes = [_tlang_norm_dtype(x) for x in list(dt)]
        except Exception:
            try:
                sch = obj.schema
                if isinstance(sch, dict):
                    dtypes = [_tlang_norm_dtype(sch[c]) for c in list(obj.columns)]
            except Exception:
                dtypes = None
        if dtypes is None or len(dtypes) != len(cols):
            dtypes = ["string"] * len(cols)
        meta["dtypes"] = dtypes
        import os as _tlang_os
        if _tlang_os.environ.get("T_COLLECT_NA_COUNTS") == "1":
            nas = None
            try:
                sums = obj.isna().sum()
                if hasattr(sums, "tolist"):
                    nas = [int(x) for x in sums.tolist()]
                elif isinstance(sums, dict):
                    nas = [int(sums[c]) for c in list(obj.columns)]
            except Exception:
                try:
                    nc = obj.null_count()
                    if hasattr(nc, "row"):
                        nas = [int(x) for x in nc.row(0)]
                except Exception:
                    nas = None
            if nas is None or len(nas) != len(cols):
                nas = [0] * len(cols)
            meta["na_counts"] = nas
    except Exception:
        pass

def py_save_meta(obj, path):
    try:
        import json as _tlang_json
        meta = {}
        cls = type(obj)
        meta["class"] = cls.__name__
        mod = getattr(cls, "__module__", "") or ""
        shape = getattr(obj, "shape", None)
        frame_2d = False
        try:
            frame_2d = (mod.startswith(("pandas", "polars", "geopandas"))) and shape is not None and len(shape) == 2
        except Exception:
            frame_2d = False
        if frame_2d:
            meta["kind"] = "dataframe"
            meta["dimensions"] = [int(shape[0]), int(shape[1])]
            try:
                meta["features"] = [str(c) for c in list(obj.columns)]
            except Exception:
                pass
            _tlang_df_meta(obj, meta)
        elif (mod.startswith("pyarrow") and cls.__name__ == "Table"):
            meta["kind"] = "dataframe"
            try:
                meta["dimensions"] = [int(obj.num_rows), int(obj.num_columns)]
            except Exception:
                pass
            try:
                meta["features"] = [str(c) for c in list(obj.column_names)]
            except Exception:
                pass
            try:
                meta["columns"] = [str(c) for c in list(obj.column_names)]
                meta["dtypes"] = [_tlang_norm_dtype(obj.schema.field(c).type) for c in list(obj.column_names)]
                import os as _tlang_os2
                if _tlang_os2.environ.get("T_COLLECT_NA_COUNTS") == "1":
                    meta["na_counts"] = [int(obj.column(i).null_count) for i in range(len(obj.column_names))]
            except Exception:
                pass
        elif mod.startswith("polars") and cls.__name__ == "LazyFrame":
            # Lazy frames carry no row count until collected; report the
            # schema only.
            meta["kind"] = "dataframe"
            try:
                names = None
                try:
                    names = obj.collect_schema().names()
                except Exception:
                    names = None
                if names is None:
                    names = obj.columns
                if names:
                    meta["features"] = [str(c) for c in list(names)]
            except Exception:
                pass
        elif mod.startswith("xarray") and cls.__name__ == "Dataset":
            # xarray datasets: variables plus coordinates, no single shape.
            meta["kind"] = "dataset"
            try:
                meta["features"] = [str(v) for v in list(obj.data_vars.keys())]
                meta["n_features"] = len(meta["features"])
            except Exception:
                pass
            try:
                meta.setdefault("metrics", {})["n_coords"] = int(len(list(obj.coords.keys())))
            except Exception:
                pass
        elif mod.startswith(("sklearn", "imblearn")) or (mod.startswith("lightgbm") and cls.__name__ not in ("Booster", "Dataset")):
            meta["kind"] = "model"
            est_type = None
            try:
                tags_fn = getattr(obj, "__sklearn_tags__", None)
                if callable(tags_fn):
                    est_type = getattr(tags_fn(), "estimator_type", None)
            except Exception:
                est_type = None
            if est_type is None:
                try:
                    est_type = getattr(obj, "_estimator_type", None)
                except Exception:
                    est_type = None
            if est_type == "classifier":
                meta["task"] = "classification"
            elif est_type == "regressor":
                meta["task"] = "regression"
            elif est_type == "clusterer":
                meta["task"] = "clustering"
            elif est_type == "density_estimator":
                meta["task"] = "density"
            elif est_type == "outlier_detector":
                meta["task"] = "anomaly_detection"
            elif est_type == "ranker" or "Ranker" in cls.__name__:
                meta["task"] = "ranking"
            elif "task" not in meta and any(k in cls.__name__ for k in ("PCA", "TruncatedSVD", "NMF", "FactorAnalysis")):
                meta["task"] = "dim_reduction"
            if "task" not in meta:
                try:
                    tags_fn2 = getattr(obj, "__sklearn_tags__", None)
                    if callable(tags_fn2):
                        ttags = getattr(tags_fn2(), "transformer_tags", None)
                        if ttags is not None:
                            meta["kind"] = "transformer"
                except Exception:
                    pass
            n_feat = getattr(obj, "n_features_in_", None)
            if n_feat is not None:
                try:
                    meta["n_features"] = int(n_feat)
                except Exception:
                    pass
            else:
                try:
                    coef = getattr(obj, "coef_", None)
                    if coef is not None:
                        cshape = getattr(coef, "shape", None)
                        if cshape is not None and len(cshape) >= 1:
                            meta["n_features"] = int(cshape[-1])
                except Exception:
                    pass
            try:
                feats = getattr(obj, "feature_names_in_", None)
                if feats is not None:
                    meta["features"] = [str(f) for f in list(feats)]
            except Exception:
                pass
            try:
                classes = getattr(obj, "classes_", None)
                if classes is not None:
                    meta.setdefault("metrics", {})["n_classes"] = int(len(list(classes)))
            except Exception:
                pass
            try:
                bi = getattr(obj, "best_iteration", None)
                if bi is None:
                    bi = getattr(obj, "best_iteration_", None)
                if bi is not None:
                    meta.setdefault("metrics", {})["best_iteration"] = int(bi)
            except Exception:
                pass
            try:
                cc = getattr(obj, "cluster_centers_", None)
                if cc is not None:
                    meta["n_clusters"] = int(len(cc))
                else:
                    nc = getattr(obj, "n_clusters_", None)
                    if nc is not None:
                        meta["n_clusters"] = int(nc)
                    else:
                        lab = getattr(obj, "labels_", None)
                        if lab is not None:
                            uniq = set()
                            for v in list(lab):
                                try:
                                    iv = int(v)
                                except Exception:
                                    continue
                                if iv != -1:
                                    uniq.add(iv)
                            meta["n_clusters"] = len(uniq)
            except Exception:
                pass
            try:
                iner = getattr(obj, "inertia_", None)
                if iner is not None:
                    meta.setdefault("metrics", {})["inertia"] = float(iner)
            except Exception:
                pass
            try:
                evr = getattr(obj, "explained_variance_ratio_", None)
                if evr is not None:
                    ev = [float(v) for v in list(evr)]
                    if ev:
                        meta["n_components"] = len(ev)
                        meta.setdefault("metrics", {})["var_first"] = ev[0]
            except Exception:
                pass
            try:
                nc = getattr(obj, "n_components", None)
                if nc is not None and "n_components" not in meta:
                    meta["n_components"] = int(nc)
            except Exception:
                pass
            try:
                bs = getattr(obj, "best_score_", None)
                if bs is not None:
                    meta.setdefault("metrics", {})["best_score"] = float(bs)
            except Exception:
                pass
            try:
                lb = getattr(obj, "lower_bound_", None)
                if lb is not None:
                    meta.setdefault("metrics", {})["lower_bound"] = float(lb)
            except Exception:
                pass
            try:
                bb = getattr(obj, "booster_", None)
                if bb is not None and "n_rounds" not in meta:
                    try:
                        rounds = int(bb.current_iteration())
                    except Exception:
                        rounds = None
                    if rounds is None:
                        try:
                            per = int(bb.num_model_per_iteration())
                            if per > 0:
                                rounds = int(bb.num_trees()) // per
                        except Exception:
                            rounds = None
                    if rounds is None:
                        try:
                            rounds = int(bb.num_trees())
                        except Exception:
                            rounds = None
                    if rounds is not None:
                        meta["n_rounds"] = rounds
            except Exception:
                pass
        elif mod.startswith("xgboost"):
            if cls.__name__ == "Booster":
                meta["kind"] = "model"
                try:
                    import json as _tlang_cfg_json
                    cfg = _tlang_cfg_json.loads(obj.save_config())
                    oname = ((cfg.get("learner", {}).get("objective", {}) or {}).get("name", "") or "")
                    if any(k in oname for k in ("binary", "multi", "softmax")):
                        meta["task"] = "classification"
                    elif any(k in oname for k in ("reg:", "squarederror", "gamma", "tweedie")):
                        meta["task"] = "regression"
                except Exception:
                    pass
                try:
                    rounds = None
                    try:
                        rounds = int(obj.num_boosted_rounds())
                    except Exception:
                        rounds = None
                    if rounds is None:
                        try:
                            rounds = int(obj.current_iteration())
                        except Exception:
                            rounds = None
                    if rounds is None:
                        try:
                            per = int(obj.num_model_per_iteration())
                            if per > 0:
                                rounds = int(obj.num_trees()) // per
                        except Exception:
                            rounds = None
                    if rounds is None:
                        try:
                            rounds = int(obj.num_trees())
                        except Exception:
                            rounds = None
                    if rounds is not None:
                        meta["n_rounds"] = rounds
                except Exception:
                    pass
                try:
                    nf = obj.num_features()
                    if nf is not None:
                        meta["n_features"] = int(nf)
                except Exception:
                    pass
                try:
                    fnames = obj.feature_names
                    if fnames is not None:
                        meta["features"] = [str(f) for f in list(fnames)]
                except Exception:
                    pass
            elif cls.__name__ == "DMatrix":
                meta["kind"] = "data"
                try:
                    meta["dimensions"] = [int(obj.num_row()), int(obj.num_col())]
                except Exception:
                    pass
                try:
                    fnames = getattr(obj, "feature_names", None)
                    if fnames is not None:
                        meta["features"] = [str(f) for f in list(fnames)]
                except Exception:
                    pass
            else:
                meta["kind"] = "model"
                try:
                    tags_fn = getattr(obj, "__sklearn_tags__", None)
                    if callable(tags_fn):
                        est_type = getattr(tags_fn(), "estimator_type", None)
                        if est_type == "classifier":
                            meta["task"] = "classification"
                        elif est_type == "regressor":
                            meta["task"] = "regression"
                        elif est_type == "ranker" or "Ranker" in cls.__name__:
                            meta["task"] = "ranking"
                except Exception:
                    pass
                if "task" not in meta and ("Ranker" in cls.__name__):
                    meta["task"] = "ranking"
                try:
                    gb = getattr(obj, "get_booster", lambda: None)()
                    if gb is not None:
                        try:
                            meta["n_rounds"] = int(gb.num_boosted_rounds())
                        except Exception:
                            pass
                        try:
                            nf = gb.num_features()
                            if nf is not None and "n_features" not in meta:
                                meta["n_features"] = int(nf)
                        except Exception:
                            pass
                except Exception:
                    pass
                try:
                    nf = getattr(obj, "n_features_in_", None)
                    if nf is not None:
                        meta["n_features"] = int(nf)
                except Exception:
                    pass
                try:
                    feats = getattr(obj, "feature_names_in_", None)
                    if feats is not None:
                        meta["features"] = [str(f) for f in list(feats)]
                except Exception:
                    pass
                try:
                    classes = getattr(obj, "classes_", None)
                    if classes is not None:
                        meta.setdefault("metrics", {})["n_classes"] = int(len(list(classes)))
                except Exception:
                    pass
                try:
                    bi = getattr(obj, "best_iteration", None)
                    if bi is None:
                        bi = getattr(obj, "best_iteration_", None)
                    if bi is not None:
                        meta.setdefault("metrics", {})["best_iteration"] = int(bi)
                except Exception:
                    pass
        elif mod.startswith("lightgbm"):
            if cls.__name__ == "Dataset":
                meta["kind"] = "data"
                try:
                    meta["dimensions"] = [int(obj.num_data()), int(obj.num_feature())]
                except Exception:
                    pass
            else:
                meta["kind"] = "model"
                try:
                    prm = getattr(obj, "params", None)
                    if isinstance(prm, dict):
                        oname = str(prm.get("objective", "") or "")
                        if any(k in oname for k in ("binary", "multiclass", "softmax")):
                            meta["task"] = "classification"
                        elif any(k in oname for k in ("regression", "poisson", "gamma", "tweedie")):
                            meta["task"] = "regression"
                except Exception:
                    pass
                try:
                    rounds = None
                    try:
                        rounds = int(obj.current_iteration())
                    except Exception:
                        rounds = None
                    if rounds is None:
                        try:
                            per = int(obj.num_model_per_iteration())
                            if per > 0:
                                rounds = int(obj.num_trees()) // per
                        except Exception:
                            rounds = None
                    if rounds is None:
                        try:
                            rounds = int(obj.num_trees())
                        except Exception:
                            rounds = None
                    if rounds is not None:
                        meta["n_rounds"] = rounds
                except Exception:
                    pass
                try:
                    nf = obj.num_feature()
                    if nf is not None:
                        meta["n_features"] = int(nf)
                except Exception:
                    pass
                try:
                    fnames = obj.feature_name()
                    if fnames is not None:
                        meta["features"] = [str(f) for f in list(fnames)]
                except Exception:
                    pass
        elif mod.startswith("prophet"):
            # prophet (Python) — additive regression with changepoints.
            meta["kind"] = "model"
            meta["task"] = "time_series"
            try:
                hist = getattr(obj, "history", None)
                if hist is not None:
                    meta["n_obs"] = int(len(hist))
            except Exception:
                pass
            try:
                cps = getattr(obj, "changepoints", None)
                if cps is not None:
                    meta["changepoints"] = int(len(list(cps)))
            except Exception:
                pass
            try:
                seas = getattr(obj, "seasonalities", None)
                if isinstance(seas, dict) and seas:
                    meta["features"] = [str(k) for k in list(seas.keys())]
            except Exception:
                pass
        elif mod.startswith("pmdarima"):
            # pmdarima.ARIMA wraps a statsmodels result under arima_res_.
            meta["kind"] = "model"
            meta["task"] = "time_series"
            try:
                o = getattr(obj, "order", None)
                if o is not None:
                    meta["order"] = [int(v) for v in list(o)]
            except Exception:
                pass
            try:
                so = getattr(obj, "seasonal_order", None)
                if so is not None:
                    so_list = [int(v) for v in list(so)]
                    if len(so_list) == 4 and so_list[3] > 1 and any(v > 0 for v in so_list[:3]):
                        meta["seasonal_order"] = so_list
            except Exception:
                pass
            try:
                res = getattr(obj, "arima_res_", None)
                if res is not None:
                    _n = getattr(res, "nobs", None)
                    if _n is not None:
                        meta["n_obs"] = int(_n)
                    for _mk, _ma in (("aic", "aic"), ("bic", "bic")):
                        _mv = getattr(res, _ma, None)
                        if _mv is not None:
                            meta.setdefault("metrics", {})[_mk] = float(_mv)
            except Exception:
                pass
        elif mod.startswith(("sktime.forecasting", "darts.models", "statsforecast.models")):
            # Forecasting libraries: class name carries the model; the
            # fitted horizon comes from fh (sktime), while darts chunk
            # lengths are training hyperparameters stored in metrics.
            meta["kind"] = "model"
            meta["task"] = "time_series"
            try:
                fh = getattr(obj, "fh", None)
                if fh is not None:
                    meta["horizon"] = int(len(fh))
            except Exception:
                pass
            try:
                ocl = getattr(obj, "output_chunk_length", None)
                if ocl is not None:
                    meta.setdefault("metrics", {})["output_chunk_length"] = int(ocl)
            except Exception:
                pass
            try:
                icl = getattr(obj, "input_chunk_length", None)
                if icl is not None:
                    meta.setdefault("metrics", {})["input_chunk_length"] = int(icl)
            except Exception:
                pass
        elif mod.startswith("catboost"):
            meta["kind"] = "model"
            if "Classifier" in cls.__name__:
                meta["task"] = "classification"
            elif "Regressor" in cls.__name__:
                meta["task"] = "regression"
            elif "Ranker" in cls.__name__:
                meta["task"] = "ranking"
            try:
                meta["n_trees"] = int(obj.tree_count_)
            except Exception:
                pass
            try:
                fnames = obj.feature_names_
                if fnames is not None:
                    feats = [str(f) for f in list(fnames)]
                    meta["features"] = feats
                    meta["n_features"] = len(feats)
            except Exception:
                pass
            try:
                bi = getattr(obj, "best_iteration_", None)
                if bi is None:
                    bi = getattr(obj, "best_iteration", None)
                if bi is not None:
                    meta.setdefault("metrics", {})["best_iteration"] = int(bi)
            except Exception:
                pass
        elif mod.startswith("transformers"):
            # HuggingFace transformers: distinguish tokenizers/pipelines from models.
            if "Tokenizer" in cls.__name__ or mod.startswith("transformers.tokenization"):
                meta["kind"] = "transformer"
                try:
                    vs = getattr(obj, "vocab_size", None)
                    if vs is not None:
                        meta.setdefault("metrics", {})["vocab_size"] = int(vs)
                except Exception:
                    pass
            elif "Pipeline" in cls.__name__ or mod.startswith("transformers.pipelines"):
                meta["kind"] = "transformer"
                try:
                    ptask = getattr(obj, "task", None)
                    if ptask:
                        meta["method"] = str(ptask)
                except Exception:
                    pass
            else:
                meta["kind"] = "model"
                try:
                    cfg = getattr(obj, "config", None)
                    mt = getattr(cfg, "model_type", None)
                    if mt:
                        meta["method"] = str(mt)
                except Exception:
                    pass
                try:
                    np_fn = getattr(obj, "num_parameters", None)
                    if callable(np_fn):
                        meta["n_params"] = int(np_fn())
                except Exception:
                    pass
        elif mod.startswith("tbats"):
            # tbats package — exponential smoothing for multiple seasonality.
            meta["kind"] = "model"
            meta["task"] = "time_series"
            try:
                sp = getattr(obj, "seasonal_periods", None)
                if sp is None:
                    sp = getattr(getattr(getattr(obj, "params", None), "components", None), "seasonal_periods", None)
                if sp is not None:
                    per = [int(float(v)) if float(v).is_integer() else float(v) for v in list(sp) if float(v) > 1]
                    if per:
                        meta["seasonal_period"] = per
            except Exception:
                pass
            try:
                for _mn, _cands in (("aic", ("aic_", "aic")), ("bic", ("bic_", "bic"))):
                    for _c in _cands:
                        _v = getattr(obj, _c, None)
                        if _v is None:
                            continue
                        try:
                            val = _v() if callable(_v) else _v
                            meta.setdefault("metrics", {})[_mn] = float(val)
                        except Exception:
                            pass
                        break
            except Exception:
                pass
        elif mod.startswith("skforecast"):
            # skforecast autoregressive forecasters.
            meta["kind"] = "model"
            meta["task"] = "time_series"
            try:
                lags = getattr(obj, "lags", None)
                if lags is not None:
                    meta["order"] = [int(len(list(lags)))]
            except Exception:
                pass
        elif mod.startswith("pyspark.ml"):
            # PySpark ML models and pipelines.
            meta["kind"] = "model"
            try:
                if mod.endswith("classification"):
                    meta["task"] = "classification"
                elif mod.endswith("regression"):
                    meta["task"] = "regression"
                elif mod.endswith("clustering"):
                    meta["task"] = "clustering"
            except Exception:
                pass
            try:
                stages = getattr(obj, "stages", None)
                if stages is not None:
                    meta.setdefault("metrics", {})["n_stages"] = int(len(list(stages)))
            except Exception:
                pass
        elif mod.startswith("networkx"):
            # networkx graphs.
            meta["kind"] = "graph"
            try:
                meta["n_nodes"] = int(obj.number_of_nodes())
            except Exception:
                pass
            try:
                meta["n_edges"] = int(obj.number_of_edges())
            except Exception:
                pass
        elif mod.startswith("gensim"):
            # gensim topic and embedding models.
            meta["kind"] = "model"
            try:
                if cls.__name__ in ("LdaModel", "LdaMulticore", "LsiModel"):
                    nt = getattr(obj, "num_topics", None)
                    if nt is None:
                        nt = getattr(obj, "num_topics_best", None)
                    if nt is not None:
                        meta["n_components"] = int(nt)
                        meta["task"] = "dim_reduction"
            except Exception:
                pass
            try:
                if cls.__name__ == "Word2Vec":
                    vs = getattr(obj, "vector_size", None)
                    if vs is not None:
                        meta.setdefault("metrics", {})["vector_size"] = int(vs)
                    wv = getattr(obj, "wv", None)
                    if wv is not None:
                        meta.setdefault("metrics", {})["n_vocab"] = int(len(getattr(wv, "index_to_key", [])))
            except Exception:
                pass
        elif mod.startswith("dask") and cls.__name__ == "DataFrame":
            # dask lazy frames: schema only, plus partition count.
            meta["kind"] = "dataframe"
            try:
                meta["features"] = [str(c) for c in list(obj.columns)]
            except Exception:
                pass
            try:
                meta.setdefault("metrics", {})["npartitions"] = int(obj.npartitions)
            except Exception:
                pass
        elif mod.startswith("PIL"):
            # PIL images: size and mode, not a matrix.
            meta["kind"] = "image"
            try:
                sz = getattr(obj, "size", None)
                if sz is not None and len(sz) == 2:
                    meta["dimensions"] = [int(sz[0]), int(sz[1])]
            except Exception:
                pass
            try:
                md = getattr(obj, "mode", None)
                if md:
                    meta["dtype"] = str(md)
            except Exception:
                pass
        elif mod.startswith("neuralprophet"):
            # NeuralProphet forecasts; a torch model underneath.
            meta["kind"] = "model"
            meta["task"] = "time_series"
            try:
                inner = getattr(obj, "model", None)
                if inner is not None:
                    meta["n_params"] = int(sum(p.numel() for p in inner.parameters()))
            except Exception:
                pass
        elif mod.startswith("tslearn"):
            # tslearn time-series learners.
            meta["kind"] = "model"
            if "KMeans" in cls.__name__ or "KShape" in cls.__name__:
                meta["task"] = "clustering"
            try:
                nc = getattr(obj, "n_clusters", None)
                if nc is not None:
                    meta["n_clusters"] = int(nc)
            except Exception:
                pass
        elif mod.startswith("statsmodels"):
            meta["kind"] = "model"
            order = None
            try:
                model = getattr(obj, "model", None)
                if model is not None:
                    o = getattr(model, "order", None)
                    if o is not None:
                        order = [int(v) for v in list(o)]
            except Exception:
                order = None
            if order is not None:
                meta["task"] = "time_series"
                meta["order"] = order
                try:
                    so = getattr(obj.model, "seasonal_order", None)
                    if so is not None:
                        so_list = [int(v) for v in list(so)]
                        if len(so_list) == 4 and so_list[3] > 1 and any(v > 0 for v in so_list[:3]):
                            meta["seasonal_order"] = so_list
                except Exception:
                    pass
            if "task" not in meta:
                try:
                    if "MarkovRegression" in cls.__name__ or "MarkovAutoregression" in cls.__name__:
                        meta["task"] = "time_series"
                except Exception:
                    pass
            if "task" not in meta:
                try:
                    if "Regression" in cls.__name__:
                        meta["task"] = "regression"
                except Exception:
                    pass
            if "task" not in meta:
                try:
                    if "MixedLM" in cls.__name__:
                        meta["task"] = "regression"
                except Exception:
                    pass
            if "task" not in meta:
                try:
                    if "MNLogit" in cls.__name__ or "Multinomial" in cls.__name__:
                        meta["task"] = "classification"
                except Exception:
                    pass
            if "task" not in meta:
                try:
                    if "PHReg" in cls.__name__:
                        meta["task"] = "survival"
                except Exception:
                    pass
            if "task" not in meta:
                try:
                    if "VAR" in cls.__name__:
                        meta["task"] = "time_series"
                except Exception:
                    pass
            if "task" not in meta:
                try:
                    if "VECM" in cls.__name__:
                        meta["task"] = "time_series"
                except Exception:
                    pass
            try:
                kf = getattr(getattr(obj, "model", None), "k_factors", None)
                if kf is not None:
                    meta["n_components"] = int(kf)
            except Exception:
                pass
            try:
                kr = getattr(getattr(obj, "model", None), "k_regimes", None)
                if kr is not None:
                    meta.setdefault("metrics", {})["n_regimes"] = int(kr)
            except Exception:
                pass
            try:
                kar = getattr(getattr(obj, "model", None), "k_ar", None)
                if kar is not None and "order" not in meta:
                    meta["order"] = [int(kar)]
            except Exception:
                pass
            if "task" not in meta:
                try:
                    fam = getattr(getattr(obj, "model", None), "family", None)
                    fname = type(fam).__name__ if fam is not None else ""
                    if "Binomial" in fname or "Bernoulli" in fname:
                        meta["task"] = "classification"
                    elif "Gaussian" in fname or "Normal" in fname or "Poisson" in fname or "Gamma" in fname:
                        meta["task"] = "regression"
                except Exception:
                    pass
            if "task" not in meta:
                try:
                    mname = type(getattr(obj, "model", None)).__name__
                    if "Logit" in mname or "Probit" in mname:
                        meta["task"] = "classification"
                except Exception:
                    pass
            try:
                n = getattr(obj, "nobs", None)
                if n is not None:
                    meta["n_obs"] = int(n)
            except Exception:
                pass
            try:
                params = getattr(obj, "params", None)
                if isinstance(params, dict):
                    pass
                elif params is not None:
                    names = None
                    # Multinomial outcomes sit in columns; predictors are the index.
                    is_mnlogit = False
                    try:
                        is_mnlogit = "MNLogit" in cls.__name__ or "Multinomial" in cls.__name__
                    except Exception:
                        pass
                    if not is_mnlogit:
                        try:
                            cols = getattr(params, "columns", None)
                            if cols is not None:
                                names = [str(v) for v in list(cols)]
                        except Exception:
                            names = None
                    if names is None:
                        try:
                            idx = getattr(params, "index", None)
                            if idx is not None:
                                names = [str(v) for v in list(idx) if str(v) not in ("Intercept", "const")]
                        except Exception:
                            names = None
                    if names:
                        meta["n_features"] = len(names)
                        meta["features"] = names
                    else:
                        try:
                            meta["n_features"] = int(len(params))
                        except Exception:
                            pass
            except Exception:
                pass
            if "task" not in meta:
                try:
                    if "HoltWinters" in cls.__name__ or "ETS" in cls.__name__:
                        meta["task"] = "time_series"
                except Exception:
                    pass
            for _mkey, _mattr in (("aic", "aic"), ("bic", "bic"), ("loglik", "llf"),
                                   ("r_squared", "rsquared"), ("deviance", "deviance")):
                try:
                    _mv = getattr(obj, _mattr, None)
                    if _mv is not None:
                        meta.setdefault("metrics", {})[_mkey] = float(_mv)
                except Exception:
                    pass
            try:
                _groups = getattr(getattr(obj, "model", None), "groups", None)
                if _groups is not None:
                    import numpy as _tlang_np
                    _u, _c = _tlang_np.unique(_tlang_np.asarray(_groups, dtype=str), return_counts=True)
                    _names = [str(v) for v in list(_u)]
                    _counts = [int(v) for v in list(_c)]
                    if _names:
                        meta["n_groups"] = len(_names)
                        if len(_names) <= 50:
                            meta["groups"] = dict(zip(_names, _counts))
            except Exception:
                pass
        elif mod.startswith("scipy") and getattr(obj, "shape", None) is None:
            st = getattr(obj, "statistic", None)
            pv = getattr(obj, "pvalue", None)
            if st is not None and pv is not None:
                meta["kind"] = "test"
                try:
                    meta.setdefault("metrics", {})["statistic"] = float(st)
                except Exception:
                    pass
                try:
                    meta.setdefault("metrics", {})["p_value"] = float(pv)
                except Exception:
                    pass
            elif "frozen" in cls.__name__:
                meta["kind"] = "distribution"
                try:
                    d = getattr(obj, "dist", None)
                    dn = getattr(d, "name", None) if d is not None else None
                    if dn:
                        meta["method"] = str(dn)
                except Exception:
                    pass
                try:
                    meta.setdefault("metrics", {})["mean"] = float(obj.mean())
                except Exception:
                    pass
                try:
                    meta.setdefault("metrics", {})["std"] = float(obj.std())
                except Exception:
                    pass
            else:
                meta["kind"] = "other"
        elif shape is not None:
            try:
                dims = [int(v) for v in list(shape)]
            except Exception:
                dims = None
            dtype = None
            try:
                dt = getattr(obj, "dtype", None)
                if dt is not None:
                    dtype = getattr(dt, "name", None) or str(dt)
            except Exception:
                dtype = None
            if dims is None:
                meta["kind"] = "other"
            elif len(dims) == 2:
                meta["kind"] = "matrix"
                meta["dimensions"] = dims
                if dtype is not None:
                    meta["dtype"] = dtype
            elif len(dims) == 1:
                meta["kind"] = "vector"
                meta["dimensions"] = dims
                if dtype is not None:
                    meta["dtype"] = dtype
            elif len(dims) > 2:
                meta["kind"] = "array"
                meta["dimensions"] = dims
                if dtype is not None:
                    meta["dtype"] = dtype
            else:
                meta["kind"] = "other"
            try:
                nnz = getattr(obj, "nnz", None)
                if nnz is not None and meta.get("kind") in ("matrix", "vector", "array"):
                    meta.setdefault("metrics", {})["nnz"] = int(nnz)
            except Exception:
                pass
        else:
            # No module or shape matched: try duck-typed deep-learning
            # frameworks (torch / keras) before giving up.
            _tlang_dl = None
            try:
                _tlang_dl = _tlang_dl_meta(obj)
            except Exception:
                _tlang_dl = None
            if _tlang_dl is not None:
                for _dk, _dv in _tlang_dl.items():
                    meta[_dk] = _dv
            else:
                meta["kind"] = "other"
        try:
            _feats = meta.get("features")
            if isinstance(_feats, list) and len(_feats) > 500:
                meta["features"] = _feats[:500]
        except Exception:
            pass
        meta = _tlang_sanitize_json(meta)
        with open(path, "w") as f:
            _tlang_json.dump(meta, f, default=str)
    except Exception:
        try:
            import json as _tlang_json2
            with open(path, "w") as f:
                _tlang_json2.dump({"kind": "unknown"}, f)
        except Exception:
            pass
|} in

  let visualization_jl_code = {|
import JSON

function jl_non_empty_string(value)
    try
        !isempty(strip(string(value)))
    catch
        false
    end
end

function jl_string_or_nothing(value)
    value === nothing && return nothing
    raw =
        try
            if applicable(getindex, value)
                value[]
            else
                value
            end
        catch
            value
        end
    try
        text = strip(string(raw))
        isempty(text) ? nothing : text
    catch
        nothing
    end
end

function jl_compact_dict(entries)
    out = Dict{String, Any}()
    for (key, value) in entries
        if value === nothing
            continue
        elseif value isa AbstractString && isempty(strip(value))
            continue
        elseif value isa AbstractVector && isempty(value)
            continue
        elseif value isa AbstractDict && isempty(value)
            continue
        end
        out[string(key)] = value
    end
    out
end

function jl_lookup(container, key)
    container === nothing && return nothing
    candidates =
        if key isa Symbol
            Any[key, String(key)]
        elseif key isa AbstractString
            Any[key, Symbol(key)]
        else
            Any[key]
        end
    for candidate in candidates
        if container isa AbstractDict
            if haskey(container, candidate)
                return container[candidate]
            end
        elseif container isa NamedTuple
            if candidate isa Symbol && candidate in keys(container)
                return getproperty(container, candidate)
            end
        else
            # Try getproperty first
            try
                if candidate isa Symbol && hasproperty(container, candidate)
                    return getproperty(container, candidate)
                end
            catch
            end
            # Fallback to getfield for structs
            try
                if candidate isa Symbol && candidate in fieldnames(typeof(container))
                    return getfield(container, candidate)
                end
            catch
            end
        end
    end
    nothing
end

function jl_type_parts(obj)
    T = typeof(obj)
    (string(parentmodule(T)), string(nameof(T)))
end

function jl_module_matches(module_name, expected)
    module_name == expected ||
        startswith(module_name, expected * ".") ||
        endswith(module_name, "." * expected) ||
        occursin("." * expected * ".", module_name)
end

function jl_find_module(name::AbstractString)
    for (_, mod) in Base.loaded_modules
        if string(nameof(mod)) == name
            return mod
        end
    end
    nothing
end

function jl_resolve_fn(obj, mod_names, fn_sym::Symbol)
    pm = parentmodule(typeof(obj))
    if isdefined(pm, fn_sym)
        return getfield(pm, fn_sym)
    end
    names_list = mod_names isa AbstractString ? (mod_names,) : mod_names
    for name in names_list
        m = jl_find_module(name)
        if m !== nothing && isdefined(m, fn_sym)
            return getfield(m, fn_sym)
        end
    end
    if isdefined(Main, fn_sym)
        return getfield(Main, fn_sym)
    end
    nothing
end

function jl_first_string(container, keys)
    for key in keys
        value = jl_string_or_nothing(jl_lookup(container, key))
        if value !== nothing
            return value
        end
    end
    nothing
end

function jl_mapping_to_dict(mapping)
    mapping === nothing && return Dict{String, Any}()
    out = Dict{String, Any}()
    if mapping isa AbstractDict
        for (key, value) in mapping
            cleaned = jl_string_or_nothing(value)
            if cleaned !== nothing
                out[string(key)] = cleaned
            end
        end
        return out
    end
    keys_list =
        try
            collect(propertynames(mapping))
        catch
            Any[]
        end
    for key in keys_list
        cleaned = jl_string_or_nothing(jl_lookup(mapping, key))
        if cleaned !== nothing
            out[string(key)] = cleaned
        end
    end
    out
end

function jl_labels_from_container(container)
    labels = Dict{String, Any}()
    for key in ["title", "subtitle", "caption", "x", "y", "xlabel", "ylabel", "color", "colour", "fill"]
        value = jl_string_or_nothing(jl_lookup(container, key))
        if value !== nothing
            normalized =
                key == "xlabel" ? "x" :
                key == "ylabel" ? "y" :
                key == "colour" ? "color" :
                key
            labels[normalized] = value
        end
    end
    labels
end

function jl_dedup_strings(items)
    seen = Set{String}()
    out = String[]
    for item in items
        value = jl_string_or_nothing(item)
        if value !== nothing && !(value in seen)
            push!(seen, value)
            push!(out, value)
        end
    end
    out
end

function jl_tidierplots_layers(obj)
    layers = jl_lookup(obj, :geoms)
    if layers === nothing; layers = jl_lookup(obj, :layers); end
    if !(layers isa AbstractVector)
        plots = jl_lookup(obj, :plots)
        if plots isa AbstractVector
            return ["GGPlotGrid (" * string(length(plots)) * " plots)"]
        end
        inner = jl_lookup(obj, :plot)
        if inner !== nothing && inner !== obj
            return jl_tidierplots_layers(inner)
        end
        return String[]
    end
    jl_dedup_strings([
        begin
            # Try various fields for the geom name
            geom = jl_lookup(layer, :geom)
            if geom === nothing; geom = jl_lookup(layer, :type); end
            if geom === nothing; geom = jl_lookup(layer, :geom_type); end
            if geom === nothing; geom = jl_lookup(layer, :layer_type); end
            
            name =
                if geom !== nothing
                    string(nameof(typeof(geom)))
                else
                    # Fallback to the layer object's own type
                    string(nameof(typeof(layer)))
                end
            
            # Clean up common suffixes
            name = replace(name, "Geom" => "")
            name = replace(name, "Layer" => "")
            name
        end
        for layer in layers
    ])
end

function jl_plots_primary_subplot(obj)
    subplots = jl_lookup(obj, :subplots)
    if subplots isa AbstractVector && !isempty(subplots)
        return first(subplots)
    end
    nothing
end

function jl_plots_layers(obj, subplot)
    series_sources = Any[]
    for container in (obj, subplot)
        series = jl_lookup(container, :series_list)
        if series isa AbstractVector
            append!(series_sources, series)
        end
    end
    if isempty(series_sources)
        return String[]
    end
    jl_dedup_strings([
        begin
            attrs = jl_lookup(series, :plotattributes)
            seriestype = jl_string_or_nothing(jl_lookup(attrs, :seriestype))
            if seriestype === nothing
                seriestype = jl_string_or_nothing(jl_lookup(series, :seriestype))
            end
            seriestype === nothing ? string(nameof(typeof(series))) : seriestype
        end
        for series in series_sources
    ])
end

function jl_makie_figure(obj)
    module_name, type_name = jl_type_parts(obj)
    if jl_module_matches(module_name, "Makie") || jl_module_matches(module_name, "CairoMakie")
        if type_name == "Figure"
            return obj
        elseif startswith(type_name, "FigureAxisPlot")
            fig = jl_lookup(obj, :figure)
            if fig !== nothing
                return fig
            end
        end
    end
    fig = jl_lookup(obj, :figure)
    if fig === nothing
        return nothing
    end
    fig_module, fig_type = jl_type_parts(fig)
    if (jl_module_matches(fig_module, "Makie") || jl_module_matches(fig_module, "CairoMakie")) && fig_type == "Figure"
        return fig
    end
    nothing
end

function jl_makie_primary_axis(fig)
    content = jl_lookup(fig, :content)
    if !(content isa AbstractVector)
        return nothing
    end
    for item in content
        item_type = string(nameof(typeof(item)))
        if occursin("Axis", item_type)
            return item
        end
    end
    nothing
end

function jl_extract_plot_metadata(obj)
    module_name, type_name = jl_type_parts(obj)

    if jl_module_matches(module_name, "TidierPlots") && (type_name == "GGPlot" || type_name == "GGPlotGrid" || type_name == "Layer")
        labs_obj = jl_lookup(obj, :axis_options)
        if labs_obj !== nothing
            # axis_options usually has an 'opt' field which is the Dict
            inner_opt = jl_lookup(labs_obj, :opt)
            if inner_opt !== nothing; labs_obj = inner_opt; end
        end
        if labs_obj === nothing; labs_obj = jl_lookup(obj, :labs); end
        if labs_obj === nothing; labs_obj = jl_lookup(obj, :labels); end
        
        mapping_obj = jl_lookup(obj, :default_aes)
        if mapping_obj !== nothing
            # default_aes usually has an 'aes' field which is the Dict
            inner_aes = jl_lookup(mapping_obj, :aes)
            if inner_aes !== nothing; mapping_obj = inner_aes; end
        end
        if mapping_obj === nothing; mapping_obj = jl_lookup(obj, :mapping); end
        if mapping_obj === nothing; mapping_obj = jl_lookup(obj, :aes); end
        
        labels = jl_labels_from_container(labs_obj)
        mapping = jl_mapping_to_dict(mapping_obj)
        layers = jl_tidierplots_layers(obj)
        
        # Fallback for mapping from first layer if default is empty
        if isempty(mapping)
             layers_list = jl_lookup(obj, :geoms)
             if layers_list === nothing; layers_list = jl_lookup(obj, :layers); end
             if layers_list isa AbstractVector && !isempty(layers_list)
                 first_layer = first(layers_list)
                 # Layer also has an 'aes' field which might be an Aes object
                 l_mapping_obj = jl_lookup(first_layer, :aes)
                 if l_mapping_obj !== nothing
                     l_inner_aes = jl_lookup(l_mapping_obj, :aes)
                     if l_inner_aes !== nothing; l_mapping_obj = l_inner_aes; end
                 end
                 if l_mapping_obj === nothing; l_mapping_obj = jl_lookup(first_layer, :mapping); end
                 mapping = jl_mapping_to_dict(l_mapping_obj)
             end
        end

        if isempty(labels) && isempty(mapping)
             inner = jl_lookup(obj, :plot)
             if inner !== nothing && inner !== obj
                 return jl_extract_plot_metadata(inner)
             end
        end

        title = get(labels, "title", nothing)
        return Dict(
            "class" => "tidierplots",
            "backend" => "Julia",
            "title" => title,
            "mapping" => mapping,
            "labels" => labels,
            "layers" => layers,
            "_display_keys" => ["class", "backend", "title", "mapping", "labels", "layers"],
        )
    end

    if jl_module_matches(module_name, "Plots") && type_name == "Plot"
        plot_attrs = jl_lookup(obj, :plotattributes)
        subplot = jl_plots_primary_subplot(obj)
        attrs = jl_lookup(subplot, :attr)
        subplot_attrs =
            if attrs === nothing
                jl_lookup(subplot, :plotattributes)
            else
                attrs
            end
        direct_title = jl_first_string(plot_attrs, [:title, "title", :plot_title, "plot_title"])
        title =
            if direct_title === nothing
                jl_first_string(subplot_attrs, [:title, "title", :plot_title, "plot_title"])
            else
                direct_title
            end
        labels = jl_compact_dict([
            "title" => title,
            "x" => jl_first_string(subplot_attrs, [:xlabel, "xlabel", :xguide, "xguide", :guide, "guide"]),
            "y" => jl_first_string(subplot_attrs, [:ylabel, "ylabel", :yguide, "yguide"]),
        ])
        return Dict(
            "class" => "plotsjl",
            "backend" => "Julia",
            "title" => title,
            "labels" => labels,
            "layers" => jl_plots_layers(obj, subplot),
            "_display_keys" => ["class", "backend", "title", "labels", "layers"],
        )
    end

    figure = jl_makie_figure(obj)
    if figure !== nothing
        axis = jl_makie_primary_axis(figure)
        title = jl_first_string(axis, [:title, "title"])
        labels = jl_compact_dict([
            "title" => title,
            "x" => jl_first_string(axis, [:xlabel, "xlabel"]),
            "y" => jl_first_string(axis, [:ylabel, "ylabel"]),
        ])
        content = jl_lookup(figure, :content)
        layers =
            if content isa AbstractVector
                jl_dedup_strings([string(nameof(typeof(item))) for item in content])
            else
                String[]
            end
        return Dict(
            "class" => "makie",
            "backend" => "Julia",
            "title" => title,
            "labels" => labels,
            "layers" => layers,
            "_display_keys" => ["class", "backend", "title", "labels", "layers"],
        )
    end

    nothing
end

function jl_visual_class(obj)
    metadata = jl_extract_plot_metadata(obj)
    metadata === nothing ? string(typeof(obj)) : metadata["class"]
end

function jl_save_viz_metadata(obj, path)
    metadata = jl_extract_plot_metadata(obj)
    if metadata === nothing
        return false
    end
    open(path, "w") do f
        JSON.print(f, metadata)
    end
    true
end

function jl_sanitize_json_value(v)
    if v === nothing || v === missing
        return nothing
    elseif v isa AbstractFloat
        return isfinite(v) ? v : nothing
    elseif v isa AbstractDict
        out = Dict{String, Any}()
        for (k, x) in v
            sx = jl_sanitize_json_value(x)
            if sx !== nothing
                out[string(k)] = sx
            end
        end
        return out
    elseif v isa AbstractVector && !(v isa AbstractString)
        out = Any[]
        for x in v
            sx = jl_sanitize_json_value(x)
            if sx !== nothing
                push!(out, sx)
            end
        end
        return out
    else
        return v
    end
end

function jl_save_meta(obj, path)
    try
        meta = Dict{String, Any}()
        cls = string(typeof(obj))
        if length(cls) > 200
            cls = cls[1:prevind(cls, 201)] * "..."
        end
        meta["class"] = cls
        iscat = obj isa AbstractArray && try
            occursin("Categorical", string(eltype(obj)))
        catch
            false
        end
        issciml = try
            jl_module_matches(string(parentmodule(typeof(obj))), "SciMLBase") &&
                (string(nameof(typeof(obj))) == "ODEProblem" || string(nameof(typeof(obj))) == "ODESolution")
        catch
            false
        end
        if obj isa AbstractDataFrame
            meta["kind"] = "dataframe"
            try
                meta["dimensions"] = [Int(nrow(obj)), Int(ncol(obj))]
            catch
            end
            try
                meta["features"] = string.(names(obj))
            catch
            end
            try
                nms = names(obj)
                meta["columns"] = string.(nms)
                function norm_dt(T)
                    s = lowercase(string(T))
                    if occursin("datetime", s) || occursin("timestamp", s)
                        return "datetime"
                    elseif occursin("date", s)
                        return "date"
                    elseif occursin("bool", s)
                        return "bool"
                    elseif occursin("int", s) || occursin("uint", s)
                        return "int"
                    elseif occursin("float", s) || occursin("real", s)
                        return "double"
                    else
                        return "string"
                    end
                end
                meta["dtypes"] = [norm_dt(eltype(obj[!, c])) for c in nms]
                if get(ENV, "T_COLLECT_NA_COUNTS", "") == "1"
                    meta["na_counts"] = [Int(count(ismissing, obj[!, c])) for c in nms]
                end
            catch
            end
        elseif iscat
            # CategoricalArrays.jl values — mirrors R factors. Resolve levels()
            # via the package module so `import CategoricalArrays: categorical` works.
            meta["kind"] = "factor"
            try
                levels_fn = jl_resolve_fn(obj, ("CategoricalArrays", "DataAPI"), :levels)
                if levels_fn !== nothing
                    lvs = levels_fn(obj)
                    meta["n_levels"] = Int(length(lvs))
                    meta["levels"] = string.(lvs)
                end
            catch
            end
            try
                meta["n_obs"] = Int(length(obj))
            catch
            end
        elseif issciml
            # SciML differential equation problems and solutions (ODESolution
            # subtypes AbstractArray, so this must run before AbstractArray).
            meta["kind"] = "ode"
            try
                ts = hasproperty(obj, :tspan) ? obj.tspan : obj.prob.tspan
                mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                mm["tspan_start"] = Float64(ts[1])
                mm["tspan_end"] = Float64(ts[2])
                meta["metrics"] = mm
            catch
            end
            try
                meta["n_obs"] = Int(length(obj.t))
            catch
            end
            try
                meta["method"] = string(obj.retcode)
            catch
            end
        elseif obj isa AbstractArray
            shp = try
                Int.(collect(size(obj)))
            catch
                nothing
            end
            if shp !== nothing
                meta["dimensions"] = shp
            end
            try
                meta["dtype"] = string(eltype(obj))
            catch
            end
            if ndims(obj) == 2
                meta["kind"] = "matrix"
            elseif ndims(obj) == 1
                meta["kind"] = "vector"
            else
                meta["kind"] = "array"
            end
        else
            meta["kind"] = "other"
            isforest = try
                hasproperty(obj, :trees) && hasproperty(obj, :n_feat)
            catch
                false
            end
            if isforest
                meta["kind"] = "model"
                try
                    meta["n_trees"] = Int(length(obj.trees))
                catch
                end
                try
                    meta["n_features"] = Int(obj.n_feat)
                catch
                end
                try
                    labT = typeof(obj).parameters[2]
                    meta["task"] = labT <: Real ? "regression" : "classification"
                catch
                end
            end
            iskmeans = try
                hasproperty(obj, :counts) && hasproperty(obj, :totalcost) && (hasproperty(obj, :centers) || hasproperty(obj, :medoids))
            catch
                false
            end
            if iskmeans
                meta["kind"] = "model"
                meta["task"] = "clustering"
                try
                    meta["n_clusters"] = Int(length(obj.counts))
                catch
                end
                try
                    meta["n_obs"] = Int(sum(obj.counts))
                catch
                end
                try
                    meta["n_features"] = Int(size(obj.centers, 1))
                catch
                end
                try
                    mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                    mm["totalcost"] = Float64(obj.totalcost)
                    meta["metrics"] = mm
                catch
                end
            end
            ishclust = try
                hasproperty(obj, :merges) && hasproperty(obj, :heights) && hasproperty(obj, :order) && hasproperty(obj, :linkage)
            catch
                false
            end
            if ishclust
                meta["kind"] = "model"
                meta["task"] = "clustering"
                try
                    meta["method"] = string(obj.linkage)
                catch
                end
                try
                    meta["n_obs"] = Int(length(obj.order))
                catch
                end
                try
                    mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                    mm["max_height"] = Float64(maximum(obj.heights))
                    meta["metrics"] = mm
                catch
                end
            end
            istimearray = try
                hasproperty(obj, :timestamp) && hasproperty(obj, :values)
            catch
                false
            end
            if istimearray
                meta["kind"] = "series"
                try
                    meta["n_obs"] = Int(length(obj.timestamp))
                catch
                end
                try
                    vv = obj.values
                    if vv isa AbstractArray && ndims(vv) == 2
                        meta["n_features"] = Int(size(vv, 2))
                    end
                catch
                end
            end
            issingletree = try
                (!isforest) && ((hasproperty(obj, :feature) && hasproperty(obj, :threshold) && (hasproperty(obj, :left) || hasproperty(obj, :right))) || (hasproperty(obj, :featid) && hasproperty(obj, :featval) && (hasproperty(obj, :left) || hasproperty(obj, :right))) || (hasproperty(obj, :node) && hasproperty(obj, :n_feat)))
            catch
                false
            end
            if issingletree
                meta["kind"] = "model"
                try
                    meta["n_features"] = Int(obj.n_feat)
                catch
                end
                try
                    labT = typeof(obj).parameters[2]
                    meta["task"] = labT <: Real ? "regression" : "classification"
                catch
                end
            end
            ishypotest = try
                tn = string(typeof(obj))
                (occursin("Test", tn) || occursin("test", tn)) && (hasproperty(obj, :pvalue) || hasproperty(obj, :statistic))
            catch
                false
            end
            if ishypotest
                meta["kind"] = "test"
                try
                    if hasproperty(obj, :pvalue)
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["p_value"] = Float64(obj.pvalue)
                        meta["metrics"] = mm
                    end
                catch
                end
                try
                    if hasproperty(obj, :statistic)
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["statistic"] = Float64(obj.statistic)
                        meta["metrics"] = mm
                    end
                catch
                end
            end
            ispca = try
                hasproperty(obj, :prinvars) && hasproperty(obj, :tvar)
            catch
                false
            end
            if ispca
                meta["kind"] = "model"
                meta["task"] = "dim_reduction"
                try
                    pv = obj.prinvars
                    meta["n_components"] = Int(length(pv))
                    tv = obj.tvar
                    if tv != 0
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["var_first"] = Float64(pv[1] / tv)
                        meta["metrics"] = mm
                    end
                catch
                end
                try
                    meta["n_features"] = Int(size(obj.proj, 1))
                catch
                end
            end
            isssm = try
                hasproperty(obj, :order) && hasproperty(obj, :results)
            catch
                false
            end
            if isssm
                meta["kind"] = "model"
                meta["task"] = "time_series"
                try
                    o = obj.order
                    if o isa Tuple
                        meta["order"] = Int.(collect(o[1]))
                        if length(o) > 1
                            meta["seasonal_order"] = Int.(collect(o[2]))
                        end
                    else
                        meta["order"] = Int.([o.p, o.d, o.q])
                        if o.s > 1
                            meta["seasonal_order"] = Int.([o.P, o.D, o.Q, o.s])
                        end
                    end
                catch
                end
                try
                    ll_fn = jl_resolve_fn(obj, ("StateSpaceModels",), :loglike)
                    if ll_fn !== nothing
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["loglik"] = Float64(ll_fn(obj))
                        meta["metrics"] = mm
                    end
                catch
                end
            end
            isdist = try
                jl_module_matches(string(parentmodule(typeof(obj))), "Distributions")
            catch
                false
            end
            if isdist
                # Distributions.jl values (Normal, Beta, truncated, ...).
                meta["kind"] = "distribution"
                try
                    meta["method"] = string(nameof(typeof(obj)))
                catch
                end
                try
                    mean_fn = jl_resolve_fn(obj, ("Distributions", "Statistics"), :mean)
                    if mean_fn !== nothing
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["mean"] = Float64(mean_fn(obj))
                        meta["metrics"] = mm
                    end
                catch
                end
                try
                    std_fn = jl_resolve_fn(obj, ("Distributions", "Statistics"), :std)
                    if std_fn !== nothing
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["std"] = Float64(std_fn(obj))
                        meta["metrics"] = mm
                    end
                catch
                end
            end
            ischains = try
                jl_module_matches(string(parentmodule(typeof(obj))), "MCMCChains") && string(nameof(typeof(obj))) == "Chains"
            catch
                false
            end
            if ischains
                # MCMCChains.Chains — Turing / AbstractMCMC sampling output.
                # size is (draws, variables, chains).
                meta["kind"] = "chain"
                try
                    sz = size(obj)
                    if length(sz) == 3
                        meta["n_draws"] = Int(sz[1])
                        meta["n_params"] = Int(sz[2])
                        meta["n_chains"] = Int(sz[3])
                    end
                catch
                end
            end
            isflux = try
                jl_module_matches(string(parentmodule(typeof(obj))), "Flux")
            catch
                false
            end
            if isflux
                # Flux.jl models (Chain and layers). Prefer Flux.trainables (Flux >= 0.14)
                # to avoid deprecation warnings from Flux.params.
                meta["kind"] = "model"
                try
                    if hasproperty(obj, :layers)
                        meta["n_layers"] = Int(length(obj.layers))
                    end
                catch
                end
                try
                    flux_mod = jl_find_module("Flux")
                    if flux_mod === nothing
                        flux_mod = parentmodule(typeof(obj))
                    end
                    if isdefined(flux_mod, :trainables)
                        ps = getfield(flux_mod, :trainables)(obj)
                        meta["n_params"] = Int(sum(length, ps; init = 0))
                    elseif isdefined(flux_mod, :params)
                        ps = getfield(flux_mod, :params)(obj)
                        meta["n_params"] = Int(sum(length, ps; init = 0))
                    end
                catch
                end
            end
            ismljmachine = try
                jl_module_matches(string(parentmodule(typeof(obj))), "MLJBase") && string(nameof(typeof(obj))) == "Machine"
            catch
                false
            end
            if ismljmachine
                # MLJ.jl fitted machines; the model field names the algorithm.
                meta["kind"] = "model"
                try
                    mdl = jl_lookup(obj, :model)
                    if mdl !== nothing
                        mname = string(nameof(typeof(mdl)))
                        meta["method"] = mname
                        if occursin("Classifier", mname)
                            meta["task"] = "classification"
                        elseif occursin("Regressor", mname)
                            meta["task"] = "regression"
                        end
                    end
                catch
                end
            end
            isxgboostbooster = try
                jl_module_matches(string(parentmodule(typeof(obj))), "XGBoost") && string(nameof(typeof(obj))) == "Booster"
            catch
                false
            end
            if isxgboostbooster
                # XGBoost.jl boosters.
                meta["kind"] = "model"
                try
                    bi = jl_lookup(obj, :best_iteration)
                    if bi !== nothing
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["best_iteration"] = Float64(bi)
                        meta["metrics"] = mm
                    end
                catch
                end
            end
            isarch = try
                jl_module_matches(string(parentmodule(typeof(obj))), "ARCHModels")
            catch
                false
            end
            if isarch
                # ARCHModels.jl volatility fits.
                meta["kind"] = "model"
                meta["task"] = "time_series"
                try
                    meta["method"] = string(nameof(typeof(obj)))
                catch
                end
            end
            iscmeans = try
                jl_module_matches(string(parentmodule(typeof(obj))), "Clustering") &&
                    hasproperty(obj, :centers) && hasproperty(obj, :weights) && !hasproperty(obj, :counts)
            catch
                false
            end
            if iscmeans
                # Clustering.jl fuzzy c-means.
                meta["kind"] = "model"
                meta["task"] = "clustering"
                try
                    meta["n_clusters"] = Int(size(obj.centers, 2))
                catch
                end
                try
                    meta["n_features"] = Int(size(obj.centers, 1))
                catch
                end
            end
            isdbscan = try
                jl_module_matches(string(parentmodule(typeof(obj))), "Clustering") &&
                    hasproperty(obj, :clusters) && !(obj isa AbstractVector)
            catch
                false
            end
            if isdbscan
                # Clustering.jl DBSCAN results. Use assignments length (includes noise,
                # matching R's dbscan) when available, falling back to core+boundary.
                meta["kind"] = "model"
                meta["task"] = "clustering"
                try
                    meta["n_clusters"] = Int(length(obj.clusters))
                catch
                end
                try
                    if hasproperty(obj, :assignments)
                        meta["n_obs"] = Int(length(obj.assignments))
                    else
                        total = 0
                        for c in obj.clusters
                            ci = jl_lookup(c, :core_indices)
                            if ci === nothing; ci = jl_lookup(c, :core_idxs); end
                            bi = jl_lookup(c, :boundary_indices)
                            if bi === nothing; bi = jl_lookup(c, :boundary_idxs); end
                            total += (ci === nothing ? 0 : length(ci)) + (bi === nothing ? 0 : length(bi))
                        end
                        meta["n_obs"] = Int(total)
                    end
                catch
                end
            end
            ismvs = try
                jl_module_matches(string(parentmodule(typeof(obj))), "MultivariateStats")
            catch
                false
            end
            if ismvs
                mvs_name = try
                    string(nameof(typeof(obj)))
                catch
                    ""
                end
                if mvs_name in ("ICA", "FactorAnalysis", "PPCA")
                    meta["kind"] = "model"
                    meta["task"] = "dim_reduction"
                    try
                        meta["n_components"] = Int(size(obj.W, 2))
                    catch
                        try
                            outdim_fn = jl_resolve_fn(obj, ("MultivariateStats",), :outdim)
                            if outdim_fn !== nothing
                                meta["n_components"] = Int(outdim_fn(obj))
                            end
                        catch
                        end
                    end
                elseif mvs_name == "KernelPCA"
                    meta["kind"] = "model"
                    meta["task"] = "dim_reduction"
                    try
                        ev = obj.λ
                        meta["n_components"] = Int(length(ev))
                        s = sum(ev)
                        if s != 0
                            mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                            mm["var_first"] = Float64(ev[1] / s)
                            meta["metrics"] = mm
                        end
                    catch
                    end
                elseif mvs_name == "MulticlassLDA"
                    meta["kind"] = "model"
                    meta["task"] = "dim_reduction"
                    try
                        meta["n_components"] = Int(size(obj.proj, 2))
                    catch
                    end
                    try
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["n_classes"] = Float64(size(obj.pmeans, 2))
                        meta["metrics"] = mm
                    catch
                    end
                end
            end
            isgraphsjl = try
                jl_module_matches(string(parentmodule(typeof(obj))), "Graphs") && startswith(string(nameof(typeof(obj))), "Simple")
            catch
                false
            end
            if isgraphsjl
                # Graphs.jl networks; resolve nv/ne via package module.
                meta["kind"] = "graph"
                try
                    nv_fn = jl_resolve_fn(obj, ("Graphs",), :nv)
                    if nv_fn !== nothing
                        meta["n_nodes"] = Int(nv_fn(obj))
                    end
                catch
                end
                try
                    ne_fn = jl_resolve_fn(obj, ("Graphs",), :ne)
                    if ne_fn !== nothing
                        meta["n_edges"] = Int(ne_fn(obj))
                    end
                catch
                end
            end
            isjumpmodel = try
                jl_module_matches(string(parentmodule(typeof(obj))), "JuMP") && string(nameof(typeof(obj))) == "Model"
            catch
                false
            end
            if isjumpmodel
                # JuMP optimization models; resolve num_variables/num_constraints via JuMP.
                meta["kind"] = "optimization"
                try
                    nv_fn = jl_resolve_fn(obj, ("JuMP",), :num_variables)
                    if nv_fn !== nothing
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["n_variables"] = Float64(nv_fn(obj))
                        meta["metrics"] = mm
                    end
                catch
                end
                try
                    nc_fn = jl_resolve_fn(obj, ("JuMP",), :num_constraints)
                    if nc_fn !== nothing
                        nc_val = try
                            nc_fn(obj; count_variable_in_set_constraints = false)
                        catch
                            nc_fn(obj)
                        end
                        mm = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                        mm["n_constraints"] = Float64(nc_val)
                        meta["metrics"] = mm
                    end
                catch
                end
            end
            isgmm = try
                jl_module_matches(string(parentmodule(typeof(obj))), "GaussianMixtures") && occursin("GMM", string(nameof(typeof(obj))))
            catch
                false
            end
            if isgmm
                # GaussianMixtures.jl fits.
                meta["kind"] = "model"
                meta["task"] = "density"
                try
                    meta["n_components"] = Int(obj.n)
                catch
                end
            end
            try
                nobs_fn = jl_resolve_fn(obj, ("StatsAPI", "StatsBase", "GLM"), :nobs)
                if nobs_fn !== nothing
                    meta["n_obs"] = Int(nobs_fn(obj))
                end
            catch
            end
            try
                f = try
                    obj.formula
                catch
                    try
                        obj.mf.f.formula
                    catch
                        try
                            obj.mf.f
                        catch
                            nothing
                        end
                    end
                end
                if f !== nothing
                    meta["formula"] = string(f)
                    try
                        meta["target"] = string(f.lhs)
                    catch
                    end
                end
            catch
            end
            try
                d = try
                    string(typeof(obj.model.rr.d))
                catch
                    ""
                end
                if occursin("Binomial", d) || occursin("Bernoulli", d)
                    meta["task"] = "classification"
                elseif occursin("Normal", d) || occursin("Gaussian", d)
                    meta["task"] = "regression"
                end
            catch
            end
            try
                cn_fn = jl_resolve_fn(obj, ("StatsAPI", "StatsBase", "GLM"), :coefnames)
                if cn_fn !== nothing
                    cn = cn_fn(obj)
                    feats = filter(x -> x != "(Intercept)", string.(cn))
                    if !isempty(feats)
                        meta["n_features"] = length(feats)
                        meta["features"] = feats
                    end
                end
            catch
            end
            try
                metrics = haskey(meta, "metrics") ? meta["metrics"] : Dict{String, Any}()
                for (mkey, fsym) in (("r_squared", :r2), ("aic", :aic), ("deviance", :deviance), ("loglik", :loglikelihood))
                    try
                        mfn = jl_resolve_fn(obj, ("StatsAPI", "StatsBase", "GLM"), fsym)
                        if mfn !== nothing
                            metrics[mkey] = Float64(mfn(obj))
                        end
                    catch
                    end
                end
                if !isempty(metrics)
                    meta["metrics"] = metrics
                end
            catch
            end
            if haskey(meta, "task")
                meta["kind"] = "model"
            end
        end
        try
            if haskey(meta, "features") && meta["features"] isa AbstractVector && length(meta["features"]) > 500
                meta["features"] = collect(meta["features"])[1:500]
            end
        catch
        end
        meta = jl_sanitize_json_value(meta)
        try
            open(path, "w") do f
                JSON.print(f, meta)
            end
        catch
            try
                delete!(meta, "metrics")
                delete!(meta, "features")
                delete!(meta, "formula")
                open(path, "w") do f
                    JSON.print(f, meta)
                end
            catch
            end
        end
    catch
        try
            open(path, "w") do f
                JSON.print(f, Dict("kind" => "unknown"))
            end
        catch
        end
    end
    nothing
end

mutable struct TlangNamespace
    dict::Dict{Symbol, Any}
end
Base.getproperty(ns::TlangNamespace, sym::Symbol) = getfield(ns, :dict)[sym]
Base.setproperty!(ns::TlangNamespace, sym::Symbol, val) = (getfield(ns, :dict)[sym] = val)
|} in

  let visualization_injection =
    match runtime with
    | "R" -> Printf.sprintf "      cat << 'EOF' >> node_script.R\n%s\nEOF" visualization_r_code
    | "Python" -> Printf.sprintf "      cat << 'EOF' >> node_script.py\n%s\nEOF" visualization_py_code
    | "Julia" -> Printf.sprintf "      cat << 'EOF' >> node_script.jl\n%s\nEOF" visualization_jl_code
    | _ -> ""
  in

  (* Logic for deserializing dependencies *)
  let deps_script_lines =
    if runtime = "Quarto" || runtime = "sh" || runtime = "fetchurl" then
      ""
    else
      let get_load_stmt dep_name =
        let prefix = if runtime = "R" then "dep_" else "__dep_" in
        let safe_var = prefix ^ sanitize_env_var_suffix dep_name in
        let dep_var = dep_env_var_name dep_name in
        let rec lookup_in_list target = function
          | [] -> None
          | (Some n, e) :: _ when n = target -> Some e
          | _ :: rest -> lookup_in_list target rest
        in
        let rec lookup_in_dict target = function
          | [] -> None
          | (n, e) :: _ when n = target -> Some e
          | _ :: rest -> lookup_in_dict target rest
        in
        let strategy_expr = match deserializer.Ast.node with
          | Ast.ListLit items -> (match lookup_in_list dep_name items with Some e -> e | None -> Ast.mk_expr (Ast.Var "default"))
          | Ast.DictLit items ->
              (* A dict carrying `format` is a single strategy dict, not a
                 per-dependency map: use it directly instead of silently
                 falling back to `default` (no silent magic). *)
              if List.mem_assoc "format" items then deserializer
              else (match lookup_in_dict dep_name items with Some e -> e | None -> Ast.mk_expr (Ast.Var "default"))
          | Ast.Value (Ast.VDict items) ->
              if List.mem_assoc "format" items then deserializer
              else
                (match List.assoc_opt dep_name items with
                 | Some v -> Ast.mk_expr (Ast.Value v)
                 | None -> Ast.mk_expr (Ast.Var "default"))
          | _ -> deserializer
        in
        let strategy = Nix_unparse.expr_to_string strategy_expr in

        let des_node_val = eval_expr_safe strategy_expr in
        let des_fn = match get_format des_node_val with
          | Some fmt ->
              (match get_polyglot_snippet ~lang:runtime ~kind:"reader" des_node_val with
               | Some snippet -> snippet
               | None ->
                   (match lookup_reader fmt with
                    | Some r -> r
                    | None ->
                        if List.mem fmt Pipeline_validation.known_serializer_formats then
                          resolve_known ~role:"reader" fmt
                        else
                          raise (Invalid_argument (Printf.sprintf
                            "Internal error: no reader for strategy format `%s` on runtime `%s`. Valid built-in formats: %s. For a custom format, define a strategy dict with inline snippets (see docs/serializers.md)."
                            fmt runtime
                            (String.concat ", " (List.map (fun f -> "^" ^ f) Pipeline_validation.known_serializer_formats))))))
          | None ->
            if strategy = "default" then
              (if runtime = "R" then "readRDS" else if runtime = "Python" then "deserialize" else if runtime = "Julia" then "deserialize" else "deserialize")
            else
              strategy
        in
        match runtime with
        | "R" ->
            Printf.sprintf {|      echo "if (file.exists(file.path(\"$%s\", \"class\")) && readLines(file.path(\"$%s\", \"class\"), 1) == \"VError\") {" >> node_script.R
      echo "  %s <- r_read_json(file.path(\"$%s\", \"artifact\"))" >> node_script.R
      echo "} else {" >> node_script.R
      echo "  %s <- %s(file.path(\"$%s\", \"artifact\"))" >> node_script.R
      echo "}" >> node_script.R|} dep_var dep_var safe_var dep_var safe_var des_fn dep_var
        | "Python" ->
            Printf.sprintf {|      echo "if os.path.exists(os.path.join(\"$%s\", \"class\")) and open(os.path.join(\"$%s\", \"class\")).read().strip() == \"VError\":" >> node_script.py
      echo "    %s = py_read_json(os.path.join(\"$%s\", \"artifact\"))" >> node_script.py
      echo "else:" >> node_script.py
      echo "    %s = %s(os.path.join(\"$%s\", \"artifact\"))" >> node_script.py|} dep_var dep_var safe_var dep_var safe_var des_fn dep_var
        | "Julia" ->
            Printf.sprintf {|      echo "if isfile(joinpath(\"$%s\", \"class\")) && readline(joinpath(\"$%s\", \"class\")) == \"VError\"" >> node_script.jl
      echo "    %s = jl_read_json(joinpath(\"$%s\", \"artifact\"))" >> node_script.jl
      echo "else" >> node_script.jl
      echo "    %s = %s(joinpath(\"$%s\", \"artifact\"))" >> node_script.jl
      echo "end" >> node_script.jl|} dep_var dep_var safe_var dep_var safe_var des_fn dep_var
        | "T" | _ ->
            Printf.sprintf {|      echo "if (file_exists(\"$%s/class\") && (read_file(\"$%s/class\") == \"VError\" || read_file(\"$%s/class\") == \"VError\\n\" || read_file(\"$%s/class\") == \"Error\" || read_file(\"$%s/class\") == \"Error\\n\")) {" >> node_script.t
      echo "  %s = deserialize(\"$%s/artifact\")" >> node_script.t
      echo "} else {" >> node_script.t
      echo "  %s = %s(\"$%s/artifact\")" >> node_script.t
      echo "}" >> node_script.t|} dep_var dep_var dep_var dep_var dep_var safe_var dep_var safe_var des_fn dep_var
      in

      let python_namespace_assigns dep_name safe_var =
        let parts = String.split_on_char '.' dep_name in
        match parts with
        | [] -> ""
        | [single] -> Printf.sprintf "      echo \"%s = %s\" >> node_script.py" single safe_var
        | first :: rest ->
            let rec loop prefix = function
              | [] -> []
              | [last] ->
                  [Printf.sprintf "      echo \"%s.%s = %s\" >> node_script.py" prefix last safe_var]
              | next :: xs ->
                  let current = prefix ^ "." ^ next in
                  let check = Printf.sprintf "      echo \"if not hasattr(%s, '%s'): %s.%s = Namespace()\" >> node_script.py" prefix next prefix next in
                  check :: loop current xs
            in
            let init = [
              "      echo \"class Namespace: pass\" >> node_script.py";
              Printf.sprintf "      echo \"if '%s' not in globals():\" >> node_script.py" first;
              Printf.sprintf "      echo \"    %s = Namespace()\" >> node_script.py" first;
            ] in
            String.concat "\n" (init @ loop first rest)
      in

      let julia_namespace_assigns dep_name safe_var =
        let parts = String.split_on_char '.' dep_name in
        match parts with
        | [] -> ""
        | [single] -> Printf.sprintf "      echo \"%s = %s\" >> node_script.jl" single safe_var
        | first :: rest ->
            let rec loop prefix = function
              | [] -> []
              | [last] ->
                  [Printf.sprintf "      echo \"%s.%s = %s\" >> node_script.jl" prefix last safe_var]
              | next :: xs ->
                  let current = prefix ^ "." ^ next in
                  let check = Printf.sprintf "      echo \"if !haskey(getfield(%s, :dict), :%s); %s.dict[:%s] = TlangNamespace(Dict{Symbol, Any}()); end\" >> node_script.jl" prefix next prefix next in
                  check :: loop current xs
            in
            let init = [
              Printf.sprintf "      echo \"if !@isdefined(%s); %s = TlangNamespace(Dict{Symbol, Any}()); end\" >> node_script.jl" first first;
            ] in
            String.concat "\n" (init @ loop first rest)
      in

      let build_t_assignments deps =
        let rec insert tree path expr =
          match path with
          | [] -> Leaf expr
          | x :: xs ->
              match tree with
              | Leaf _ -> Leaf expr
              | Node children ->
                  let child = match List.assoc_opt x children with
                    | Some c -> c
                    | None -> Node []
                  in
                  let new_child = insert child xs expr in
                  let new_children = (x, new_child) :: (List.filter (fun (k, _) -> k <> x) children) in
                  Node new_children
        in
        let rec to_t_expr = function
          | Leaf expr -> expr
          | Node children ->
              let entries = List.map (fun (k, child) ->
                Printf.sprintf "%s: %s" k (to_t_expr child)
              ) children in
              "[\n  " ^ String.concat ",\n  " entries ^ "\n]"
        in
        let root = ref (Node []) in
        List.iter (fun d ->
          let safe_var = "__dep_" ^ sanitize_env_var_suffix d in
          let parts = String.split_on_char '.' d in
          root := insert !root parts safe_var
        ) deps;
        match !root with
        | Leaf _ -> []
        | Node children ->
            List.map (fun (k, child) ->
              let expr_str = to_t_expr child in
              Printf.sprintf {|      cat <<'EOF' >> node_script.t
%s = %s
EOF|} k (Nix_utils.nix_escape_indented_code expr_str)
            ) children
      in

      let load_calls = List.map get_load_stmt deps in
      let assign_calls = match runtime with
        | "R" ->
            List.map (fun d ->
              let safe_var = "dep_" ^ sanitize_env_var_suffix d in
              Printf.sprintf "      echo \"%s <- %s\" >> node_script.R" d safe_var
            ) deps
        | "Python" ->
            List.map (fun d ->
              let safe_var = "__dep_" ^ sanitize_env_var_suffix d in
              python_namespace_assigns d safe_var
            ) deps
        | "Julia" ->
            List.map (fun d ->
              let safe_var = "__dep_" ^ sanitize_env_var_suffix d in
              julia_namespace_assigns d safe_var
            ) deps
        | _ ->
            build_t_assignments deps
      in
      String.concat "\n" (load_calls @ assign_calls)
  in
  let quarto_read_node_substitutions =
    match runtime, script with
    | "Quarto", Some script_path ->
        deps
      |> List.map (fun d ->
          let double_quoted_read_node = Printf.sprintf {|read_node(\"%s\")|} d in
          let double_quoted_store_path = Printf.sprintf "'%s/artifact'" ("$" ^ dep_env_var_name d) in
          let single_quoted_read_node = Printf.sprintf {|read_node('%s')|} d in
          let single_quoted_store_path = Printf.sprintf "'%s/artifact'" ("$" ^ dep_env_var_name d) in
          Printf.sprintf
            {|      sed -i -e "s|%s|%s|g" -e "s|%s|%s|g" %s|}
            double_quoted_read_node
            double_quoted_store_path
            single_quoted_read_node
            single_quoted_store_path
            (shell_single_quote script_path))
        |> String.concat "\n"
    | _ -> ""
  in

  let expr_s = Nix_unparse.unparse_expr expr in
  let ser_s = Nix_unparse.expr_to_string serializer in
  let uses_default_serializer = ser_s = "default" || ser_fmt = Some "default" in
  let ser_call =
    match get_format ser_val with
    | Some fmt ->
        (match get_polyglot_snippet ~lang:runtime ~kind:"writer" ser_val with
         | Some snippet -> snippet
         | None ->
             (match lookup_writer fmt with
              | Some w -> w
              | None ->
                  if List.mem fmt Pipeline_validation.known_serializer_formats then
                    resolve_known ~role:"writer" fmt
                  else
                    raise (Invalid_argument (Printf.sprintf
                      "Internal error: no writer for strategy format `%s` on runtime `%s`. Valid built-in formats: %s. For a custom format, define a strategy dict with inline snippets (see docs/serializers.md)."
                      fmt runtime
                      (String.concat ", " (List.map (fun f -> "^" ^ f) Pipeline_validation.known_serializer_formats))))))
    | None ->
        if ser_s = "default" then
          (if runtime = "R" then "saveRDS" else if runtime = "Python" then "serialize" else if runtime = "Julia" then "jl_serialize" else "serialize")
        else
          ser_s
  in
  let res1_line_for val_name =
    if ser_call = "write_text" then
      Printf.sprintf "      if (is_error(%s)) { res1 = serialize(%s, \\\"$out/artifact\\\") } else { res1 = write_text(\\\"$out/artifact\\\", %s) }" val_name val_name val_name
    else
      Printf.sprintf "      if (is_error(%s)) { res1 = serialize(%s, \\\"$out/artifact\\\") } else { res1 = %s(%s, \\\"$out/artifact\\\") }" val_name val_name ser_call val_name
  in

  let is_raw_code = match expr.Ast.node with RawCode _ -> true | _ -> false in

  let r_emit_artifact value_name =
    let viz_call = Printf.sprintf "  r_save_viz_metadata(%s, file.path(Sys.getenv('out'), 'viz'))" value_name in
    let meta_call = Printf.sprintf "  r_save_meta(%s, file.path(Sys.getenv('out'), 'meta'))" value_name in
    let artifact_path = "file.path(Sys.getenv('out'), 'artifact')" in
    if uses_default_serializer then
      Printf.sprintf {|%s
  %s(%s, %s)
%s|} viz_call ser_call value_name artifact_path meta_call
    else
      Printf.sprintf {|  %s(%s, %s)
%s|} ser_call value_name artifact_path meta_call
  in

  let py_emit_artifact value_name =
    let viz_call = Printf.sprintf "    py_save_viz_metadata(%s, os.path.join(os.environ['out'], 'viz'))" value_name in
    let meta_call = Printf.sprintf "    py_save_meta(%s, os.path.join(os.environ['out'], 'meta'))" value_name in
    let artifact_path = "os.path.join(os.environ['out'], 'artifact')" in
    if uses_default_serializer then
      Printf.sprintf {|%s
    %s(%s, %s)
%s|} viz_call ser_call value_name artifact_path meta_call
    else
      Printf.sprintf {|    %s(%s, %s)
%s|} ser_call value_name artifact_path meta_call
  in

  let julia_emit_artifact value_name =
    let viz_call = Printf.sprintf "jl_save_viz_metadata(%s, joinpath(ENV[\"out\"], \"viz\"))" value_name in
    let meta_call = Printf.sprintf "jl_save_meta(%s, joinpath(ENV[\"out\"], \"meta\"))" value_name in
    let artifact_path = "joinpath(ENV[\"out\"], \"artifact\")" in
    let serialize_call =
      Printf.sprintf "    %s(%s, %s)" ser_call value_name artifact_path
    in
    let meta_line = Printf.sprintf "    %s" meta_call in
    if uses_default_serializer then
      Printf.sprintf {|    %s
%s
%s|} viz_call serialize_call meta_line
    else
      Printf.sprintf {|%s
%s|} serialize_call meta_line
  in

  let julia_class_expr value_name =
    if uses_default_serializer then
      Printf.sprintf "jl_visual_class(%s)" value_name
    else
      Printf.sprintf "string(typeof(%s))" value_name
  in

  let is_import_line line =
    let l = String.trim line in
    if runtime = "Python" then
      String.starts_with ~prefix:"import " l || String.starts_with ~prefix:"from " l
    else if runtime = "R" then
      String.starts_with ~prefix:"library(" l || String.starts_with ~prefix:"require(" l
    else if runtime = "Julia" then
      String.starts_with ~prefix:"using " l || String.starts_with ~prefix:"import " l
    else false
  in

  let hoisted_imports =
    if is_raw_code then
      let lines = String.split_on_char '\n' expr_s in
      let imports = List.filter is_import_line lines in
      if imports = [] then ""
      else
        let code = String.concat "\n" (List.map String.trim imports) in
        Printf.sprintf "      cat <<'EOF' >> node_script.%s\n%s\nEOF\n" ext (Nix_utils.nix_escape_indented_code code)
    else ""
  in

  (* Check if raw code string contains a Python assignment to node_name.
     Looks for `name = ` (assignment, not `==` comparison) at the start of a line. *)
  let raw_assigns_to name s =
    let prefix = name ^ " = " in
    let prefix_eq = name ^ " ==" in
    String.split_on_char '\n' s
    |> List.exists (fun line ->
      let l = String.trim line in
      String.length l >= String.length prefix &&
      String.sub l 0 (String.length prefix) = prefix &&
      not (String.length l >= String.length prefix_eq &&
           String.sub l 0 (String.length prefix_eq) = prefix_eq))
  in

  let is_assignment_stmt s =
    let depth = ref 0 in
    let found_assignment = ref false in
    for i = 0 to String.length s - 1 do
      match s.[i] with
      | '(' | '[' | '{' -> incr depth
      | ')' | ']' | '}' -> if !depth > 0 then decr depth
      | '=' when !depth = 0 ->
          let is_comparison =
            (i > 0 && (match s.[i-1] with '<' | '>' | '!' | '=' -> true | _ -> false)) ||
            (i < String.length s - 1 && s.[i+1] = '=')
          in
          if not is_comparison then found_assignment := true
      | _ -> ()
    done;
    !found_assignment
  in

  let get_assignment_name s =
    let depth = ref 0 in
    let found_pos = ref (-1) in
    for i = 0 to String.length s - 1 do
      if !found_pos = -1 then
        match s.[i] with
        | '(' | '[' | '{' -> incr depth
        | ')' | ']' | '}' -> if !depth > 0 then decr depth
        | '=' when !depth = 0 ->
            let is_comparison =
              (i > 0 && (match s.[i-1] with '<' | '>' | '!' | '=' -> true | _ -> false)) ||
              (i < String.length s - 1 && s.[i+1] = '=')
            in
            if not is_comparison then found_pos := i
        | _ -> ()
    done;
    if !found_pos = -1 then None
    else
      let left = String.sub s 0 !found_pos in
      let rec trim_right_ops t =
        if t = "" then ""
        else
          let last = t.[String.length t - 1] in
          if List.mem last ['+'; '-'; '*'; '/'; '%'; '&'; '|'; '^'; '<'; '>'; ':'] then
            trim_right_ops (String.sub t 0 (String.length t - 1) |> String.trim)
          else t
      in
      let t = String.trim left |> trim_right_ops in
      let name = match String.split_on_char ':' t with
        | [] -> t
        | h :: _ -> String.trim h
      in
      Some name
  in

  (* expr_s with import/library lines removed, for use in assignment wrappers *)
  let expr_s_no_imports, _python_was_auto_returned =
    if is_raw_code then
      let lines = String.split_on_char '\n' expr_s in
      let is_comment_line line =
        let l = String.trim line in
        if runtime = "Python" || runtime = "R" || runtime = "Julia" then String.starts_with ~prefix:"#" l
        else false
      in
      let non_imports = List.filter (fun l -> not (is_import_line l) && not (is_comment_line l)) lines in
      (* Remove leading/trailing blank lines after stripping *)
      let non_imports = List.filter (fun l -> String.trim l <> "") non_imports in
      if runtime = "Python" && not (raw_assigns_to name expr_s) then
         match List.rev non_imports with
         | last :: rest when
             let l = String.trim last in
             not (is_assignment_stmt l) &&
             not (String.starts_with ~prefix:"print(" l) &&
             not (String.starts_with ~prefix:"raise " l) &&
             not (String.starts_with ~prefix:"import " l) &&
             not (String.starts_with ~prefix:"from " l) &&
             not (String.starts_with ~prefix:"if " l) &&
             not (String.starts_with ~prefix:"for " l) &&
             not (String.starts_with ~prefix:"while " l) &&
             not (String.starts_with ~prefix:"with " l) &&
             not (String.starts_with ~prefix:"def " l) &&
             not (String.starts_with ~prefix:"class " l) &&
             not (String.starts_with ~prefix:"assert " l) &&
             not (String.starts_with ~prefix:"yield " l) &&
             not (String.starts_with ~prefix:"del " l) &&
             not (String.starts_with ~prefix:"global " l) &&
             not (String.starts_with ~prefix:"nonlocal " l) &&
             not (String.starts_with ~prefix:"return " l)
             ->
             let last_trimmed = String.trim last in
             let spaces = ref 0 in
             while !spaces < String.length last && (last.[!spaces] = ' ' || last.[!spaces] = '\t') do
               incr spaces
             done;
             let ind = String.sub last 0 !spaces in
             String.concat "\n" (List.rev ((ind ^ "return " ^ last_trimmed) :: rest)), true
         | last :: rest ->
             (match get_assignment_name last with
              | Some n ->
                  let spaces = ref 0 in
                  while !spaces < String.length last && (last.[!spaces] = ' ' || last.[!spaces] = '\t') do
                    incr spaces
                  done;
                  let ind = String.sub last 0 !spaces in
                  String.concat "\n" (List.rev ((ind ^ "return " ^ n) :: last :: rest)), true
              | None -> String.concat "\n" non_imports, false)
         | _ -> String.concat "\n" non_imports, false
      else if runtime = "T" then
         match List.rev non_imports with
         | last :: rest when (is_assignment_stmt last) ->
             (match get_assignment_name last with
              | Some n -> String.concat "\n" (List.rev (n :: last :: rest)), false
              | None -> String.concat "\n" non_imports, false)
         | _ -> String.concat "\n" non_imports, false
      else
        String.concat "\n" non_imports, false
    else expr_s, false
  in




  let assign_script_lines =
    if runtime = "Quarto" then
      ""
    else match script with
    | Some script_path ->
        (* Script-based node: source the external script file.
           The script should assign the result to a variable named after the node.
           All pipeline dependencies are already available as variables from deps_script_lines.
           Use shell_single_quote to safely embed the source/exec call in an echo command. *)
        let orig_name = match String.split_on_char '.' name |> List.rev with
          | x :: _ -> x
          | [] -> name
        in
        if runtime = "sh" then
          let shell_cmd = match shell with Some s -> s | None -> "sh" in
          let script_tokens = shell_cmd :: shell_args_tokens @ [ script_path ] @ sh_cli_args_tokens in
          Printf.sprintf "      printf '%%s\\n' %s >> node_script.sh"
            (shell_single_quote ("exec " ^ shell_quote_words script_tokens))
        else if runtime = "R" then
          let r_source = shell_single_quote (Printf.sprintf {|source("%s")|} script_path) in
          let r_ser = shell_single_quote (Printf.sprintf {|%s
  writeLines(r_visual_class(%s), file.path(Sys.getenv('out'), 'class'))|} (r_emit_artifact orig_name) orig_name) in
          Printf.sprintf {|      echo %s >> node_script.R
      echo %s >> node_script.R
|} r_source r_ser
        else if runtime = "Python" then
          let py_exec = shell_single_quote (Printf.sprintf {|exec(open("%s").read(), globals())|} script_path) in
          let py_ser = shell_single_quote (Printf.sprintf {|__node_result = %s
%s
    with open(os.path.join(os.environ['out'], 'class'), 'w') as f:
        f.write(py_visual_class(__node_result))|} orig_name (py_emit_artifact "__node_result")) in
          Printf.sprintf {|      echo %s >> node_script.py
      echo %s >> node_script.py
|} py_exec py_ser
        else if runtime = "Julia" then
          let jl_include = shell_single_quote (Printf.sprintf {|include("%s")|} script_path) in
          let jl_ser = shell_single_quote (Printf.sprintf {|__node_result = %s
%s
    open(joinpath(ENV["out"], "class"), "w") do f
        write(f, %s)
    end|} orig_name (julia_emit_artifact "__node_result") (julia_class_expr "__node_result")) in
          Printf.sprintf {|      echo %s >> node_script.jl
      echo %s >> node_script.jl
|} jl_include jl_ser
        else
          let t_import = shell_single_quote (Printf.sprintf {|      import "%s"|} script_path) in
          let res1_line_local = res1_line_for "__node_result" in
          Printf.sprintf {|      echo %s >> node_script.t
      echo "      __node_result = %s" >> node_script.t
      echo "%s" >> node_script.t
      echo "      if (is_error(res1)) { print(\"Serialization failed:\"); print(res1); exit(1) } else { 0 }" >> node_script.t
      echo "      res2 = write_text(\"$out/class\", type(__node_result))" >> node_script.t
      echo "      if (is_error(res2)) { print(\"Class write failed:\"); print(res2); exit(1) } else { 0 }" >> node_script.t|} t_import orig_name res1_line_local
    | None ->
    if runtime = "R" then
      if is_raw_code then
        Printf.sprintf {|      echo "captured_warns <- list()" >> node_script.R
      echo "node_result <- withCallingHandlers({" >> node_script.R
      echo "  local({" >> node_script.R
      echo "    tryCatch({" >> node_script.R
      cat <<'EOF' >> node_script.R
%s
EOF
      echo "    }, error = function(e) {" >> node_script.R
      echo "      r_write_error(e, \"$out/artifact\")" >> node_script.R
      echo "      quit(save = 'no', status = 0)" >> node_script.R
      echo "    })" >> node_script.R
      echo "  })" >> node_script.R
      echo "}, warning = function(w) {" >> node_script.R
      echo "  captured_warns <<- append(captured_warns, conditionMessage(w))" >> node_script.R
      echo "  invokeRestart('muffleWarning')" >> node_script.R
      echo "})" >> node_script.R
       echo "if (r_is_error(node_result)) {" >> node_script.R
       echo "  r_write_error(node_result, file.path(Sys.getenv('out'), 'artifact'))" >> node_script.R
       echo "} else {" >> node_script.R
       cat <<'EOF' >> node_script.R
%s
EOF
       echo "  writeLines(r_visual_class(node_result), file.path(Sys.getenv('out'), 'class'))" >> node_script.R
       echo "  r_write_warnings(captured_warns, file.path(Sys.getenv('out'), 'warnings'))" >> node_script.R
       echo "}" >> node_script.R|} (Nix_utils.nix_escape_indented_code expr_s_no_imports) (Nix_utils.nix_escape_indented_code (r_emit_artifact "node_result"))
      else
        Printf.sprintf {|      echo "captured_warns <- list()" >> node_script.R
      echo "tryCatch({" >> node_script.R
      echo "  node_result <- withCallingHandlers({" >> node_script.R
      cat <<'EOF' >> node_script.R
node_result <- %s
EOF
      echo "  }, warning = function(w) {" >> node_script.R
      echo "    captured_warns <<- append(captured_warns, conditionMessage(w))" >> node_script.R
      echo "    invokeRestart('muffleWarning')" >> node_script.R
      echo "  })" >> node_script.R
      echo "}, error = function(e) {" >> node_script.R
      echo "  r_write_error(e, \"$out/artifact\")" >> node_script.R
      echo "  quit(save = 'no', status = 0)" >> node_script.R
      echo "})" >> node_script.R
       echo "if (r_is_error(node_result)) {" >> node_script.R
       echo "  r_write_error(node_result, file.path(Sys.getenv('out'), 'artifact'))" >> node_script.R
       echo "} else {" >> node_script.R
       cat <<'EOF' >> node_script.R
%s
EOF
       echo "  writeLines(r_visual_class(node_result), file.path(Sys.getenv('out'), 'class'))" >> node_script.R
       echo "  r_write_warnings(captured_warns, file.path(Sys.getenv('out'), 'warnings'))" >> node_script.R
       echo "}" >> node_script.R|} (Nix_utils.nix_escape_indented_code expr_s) (Nix_utils.nix_escape_indented_code (r_emit_artifact "node_result"))
    else if runtime = "Python" then
      if is_raw_code then
        if raw_assigns_to name expr_s then
           (* Statement-style: raw code explicitly assigns to node name — use as-is *)
           Printf.sprintf {|      echo "import warnings" >> node_script.py
      echo "try:" >> node_script.py
      echo "    with warnings.catch_warnings(record=True) as captured_warns:" >> node_script.py
      echo "        warnings.simplefilter('always')" >> node_script.py
      cat <<'EOF' >> node_script.py
%s
EOF
      echo "    __node_result = %s" >> node_script.py
      echo "except Exception as e:" >> node_script.py
      echo "    py_write_error(traceback.format_exc(), \"$out/artifact\")" >> node_script.py
      echo "    sys.exit(0)" >> node_script.py
      echo "if py_is_error(__node_result):" >> node_script.py
      echo "    py_write_error(__node_result, os.path.join(os.environ['out'], 'artifact'))" >> node_script.py
      echo "else:" >> node_script.py
      cat <<'EOF' >> node_script.py
%s
EOF
      echo "    with open(os.path.join(os.environ['out'], 'class'), 'w') as f: f.write(py_visual_class(__node_result))" >> node_script.py
      echo "    py_write_warnings(captured_warns, os.path.join(os.environ['out'], 'warnings'))" >> node_script.py|} (Nix_utils.nix_escape_indented_code (indent_string expr_s 8)) name (Nix_utils.nix_escape_indented_code (py_emit_artifact "__node_result"))
        else
          let globals_decl =
            if deps = [] then ""
            else Printf.sprintf "    global %s\n" (String.concat ", " deps)
          in
          Printf.sprintf {|      echo "def __node_runner():" >> node_script.py
%s      cat <<'EOF' >> node_script.py
%s
EOF
      echo "    return" >> node_script.py
      echo "try:" >> node_script.py
      echo "    import warnings" >> node_script.py
      echo "    with warnings.catch_warnings(record=True) as captured_warns:" >> node_script.py
      echo "        warnings.simplefilter('always')" >> node_script.py
      echo "        __node_result = __node_runner()" >> node_script.py
      echo "except Exception as e:" >> node_script.py
      echo "    py_write_error(traceback.format_exc(), os.path.join(os.environ['out'], 'artifact'))" >> node_script.py
      echo "    sys.exit(0)" >> node_script.py
      echo "if py_is_error(__node_result):" >> node_script.py
      echo "    py_write_error(__node_result, os.path.join(os.environ['out'], 'artifact'))" >> node_script.py
      echo "else:" >> node_script.py
      cat <<'EOF' >> node_script.py
%s
EOF
      echo "    with open(os.path.join(os.environ['out'], 'class'), 'w') as f: f.write(py_visual_class(__node_result))" >> node_script.py
      echo "    py_write_warnings(captured_warns, os.path.join(os.environ['out'], 'warnings'))" >> node_script.py|}
            (if globals_decl = "" then "" else Printf.sprintf "      echo %s >> node_script.py\n" (Nix_utils.nix_escape_indented_code (shell_single_quote globals_decl)))
            (Nix_utils.nix_escape_indented_code (indent_string expr_s_no_imports 4)) (Nix_utils.nix_escape_indented_code (py_emit_artifact "__node_result"))
      else
        Printf.sprintf {|      echo "import warnings" >> node_script.py
      echo "try:" >> node_script.py
      echo "    with warnings.catch_warnings(record=True) as captured_warns:" >> node_script.py
      echo "        warnings.simplefilter('always')" >> node_script.py
      cat <<'EOF' >> node_script.py
%s
EOF
      echo "except Exception as e:" >> node_script.py
      echo "    py_write_error(traceback.format_exc(), os.path.join(os.environ['out'], 'artifact'))" >> node_script.py
      echo "    sys.exit(0)" >> node_script.py
      echo "if py_is_error(__node_result):" >> node_script.py
      echo "    py_write_error(__node_result, os.path.join(os.environ['out'], 'artifact'))" >> node_script.py
      echo "else:" >> node_script.py
      cat <<'EOF' >> node_script.py
%s
EOF
      echo "    with open(os.path.join(os.environ['out'], 'class'), 'w') as f: f.write(py_visual_class(__node_result))" >> node_script.py
      echo "    py_write_warnings(captured_warns, os.path.join(os.environ['out'], 'warnings'))" >> node_script.py|} (Nix_utils.nix_escape_indented_code (indent_string (Printf.sprintf "__node_result = %s" expr_s) 8)) (Nix_utils.nix_escape_indented_code (py_emit_artifact "__node_result"))
    else if runtime = "Julia" then
      let emitted_expr = Nix_utils.nix_escape_indented_code (indent_string expr_s_no_imports 12) in
      let emitted_artifact = Nix_utils.nix_escape_indented_code (julia_emit_artifact "__node_result") in
      String.concat "\n"
        [
          {|      echo "captured_logger = TCaptureLogger()" >> node_script.jl|};
          {|      echo "try" >> node_script.jl|};
          {|      echo "    local __tlang_node_thunk = () -> begin" >> node_script.jl|};
          {|      cat <<'EOF' >> node_script.jl|};
          emitted_expr;
          {|EOF|};
          {|      echo "    end" >> node_script.jl|};
          {|      echo "    global __node_result = with_logger(captured_logger) do" >> node_script.jl|};
          {|      echo "        Base.invokelatest(__tlang_node_thunk)" >> node_script.jl|};
          {|      echo "    end" >> node_script.jl|};
          {|      echo "catch e" >> node_script.jl|};
          {|      echo "    jl_write_error(e, joinpath(ENV[\"out\"], \"artifact\"))" >> node_script.jl|};
          {|      echo "    exit(0)" >> node_script.jl|};
          {|      echo "end" >> node_script.jl|};
          {|      echo "if jl_is_error(__node_result)" >> node_script.jl|};
          {|      echo "    jl_write_error(__node_result, joinpath(ENV[\"out\"], \"artifact\"))" >> node_script.jl|};
          {|      echo "else" >> node_script.jl|};
          {|      cat <<'EOF' >> node_script.jl|};
          emitted_artifact;
          {|EOF|};
          Printf.sprintf {|      echo "    open(joinpath(ENV[\"out\"], \"class\"), \"w\") do f; write(f, %s); end" >> node_script.jl|} (julia_class_expr "__node_result");
          {|      echo "    jl_write_warnings(captured_logger.warnings, joinpath(ENV[\"out\"], \"warnings\"))" >> node_script.jl|};
          {|      echo "end" >> node_script.jl|};
        ]
    else if runtime = "sh" then
      (match expr.Ast.node with
      | RawCode { raw_text; _ } ->
          Printf.sprintf "      cat <<'EOF' >> node_script.sh\n%s\nEOF" (Nix_utils.nix_escape_indented_code raw_text)
      | Value (VString cmd) | Value (VSymbol cmd) ->
          if shell = None && shell_args_tokens = [] && sh_cli_args_tokens <> [] && is_simple_exec_command cmd then
            let set_args = shell_set_args_block sh_cli_args_tokens in
            Printf.sprintf {|%s      printf '%%s\n' %s >> node_script.sh|}
              set_args
              (shell_single_quote (Printf.sprintf "exec %s \"$@\"" (shell_single_quote cmd)))
          else
            let set_args = shell_set_args_block sh_cli_args_tokens in
            Printf.sprintf {|%s      cat <<'EOF' >> node_script.sh
%s
EOF|} set_args (Nix_utils.nix_escape_indented_code cmd)
      | _ -> "      printf '%%s\\n' true >> node_script.sh")
    else (* T runtime *)
      if is_raw_code then
        let res1_line_local = res1_line_for "__node_result" in
        Printf.sprintf {|      echo "      __node_result = {" >> node_script.t
      cat <<'EOF' >> node_script.t
%s
EOF
      echo "      }" >> node_script.t
      echo "%s" >> node_script.t
      echo "      if (is_error(res1)) { print(\"Serialization failed:\"); print(res1); exit(1) } else { 0 }" >> node_script.t
      echo "      res2 = write_text(\"$out/class\", type(__node_result))" >> node_script.t
      echo "      if (is_error(res2)) { print(\"Class write failed:\"); print(res2); exit(1) } else { 0 }" >> node_script.t|} (Nix_utils.nix_escape_indented_code expr_s_no_imports) res1_line_local
      else
        let res1_line_local = res1_line_for "__node_result" in
        Printf.sprintf {|      cat <<'EOF' >> node_script.t
      __node_result = %s
EOF
      echo "%s" >> node_script.t
      echo "      if (is_error(res1)) { print(\"Serialization failed:\"); print(res1); exit(1) } else { 0 }" >> node_script.t
      echo "      res2 = write_text(\"$out/class\", type(__node_result))" >> node_script.t
      echo "      if (is_error(res2)) { print(\"Class write failed:\"); print(res2); exit(1) } else { 0 }" >> node_script.t|} (Nix_utils.nix_escape_indented_code expr_s) res1_line_local
  in

  let runtime_base_packages =
    match runtime with
    (* Logging is required for TCaptureLogger so emitted Julia nodes can capture and persist warnings. *)
    | "Julia" -> "using DataFrames, CSV, StatsModels, JSON, Logging, Serialization"
    | "R" -> ""
    | "Python" -> ""
    | _ -> ""
  in

  (* Runtime specific build command *)
  let run_cmd = match runtime with
    | "R" -> "Rscript node_script.R"
    | "Python" -> "python node_script.py"
    | "Julia" -> "julia node_script.jl"
    | "Quarto" ->
        let args = if quarto_cli_args_block = "" then "" else quarto_cli_args_block ^ "\n" in
        Printf.sprintf {|
      rm -rf .quarto-output
      export HOME=$TMPDIR
      export QUARTO_R=${r-env}/bin/R
      export QUARTO_PYTHON=${py-env}/bin/python
      
      # Provision the tlang extension
      mkdir -p _extensions/tlang
      cp -r ${tBin}/share/tlang/quarto/tlang/* _extensions/tlang/
      export TLANG_BIN=${tBin}/bin/t

      cli_args=()
%s      quarto "''${cli_args[@]}"
      if [ -d .quarto-output ]; then
        cp -r .quarto-output $out/artifact
      elif [ -d "$(dirname "%s")/.quarto-output" ]; then
        cp -r "$(dirname "%s")/.quarto-output" $out/artifact
      else
        echo "ERROR: .quarto-output not found."
        find . -name ".quarto-output" -type d
        ls -R
        exit 1
      fi
      echo "QuartoOutput" > $out/class|} args (match script with Some s -> s | None -> ".") (match script with Some s -> s | None -> ".")
    | "sh" ->
        let shell_cmd = match shell with Some s -> s | None -> "sh" in
        let launcher =
          if shell_uses_command_string shell_args_tokens then
            String.concat " "
              (shell_single_quote shell_cmd
               :: List.map shell_single_quote shell_args_tokens
               @ [ shell_single_quote ". ./node_script.sh" ])
          else
            String.concat " "
              (shell_single_quote shell_cmd
               :: List.map shell_single_quote shell_args_tokens
               @ [ shell_single_quote "node_script.sh" ])
        in
        let hermetic_env =
          let node_env =
            env_vars
            |> List.filter_map (fun (key, value) ->
              if not (is_valid_env_var_name key) then
                None
              else
              match env_value_to_string value with
              | Some s -> Some (Printf.sprintf "%s=%s" key (shell_single_quote s))
              | None -> None)
          in
          let dep_env =
            deps
            |> List.fold_left (fun acc dep ->
              let env_name = dep_env_var_name dep in
              let input_env_name = dep_input_env_var_name dep in
              acc @ [
                Printf.sprintf "%s=\"$%s\"" env_name env_name;
                Printf.sprintf "%s=\"$%s/artifact\"" input_env_name env_name
              ]) []
          in
          String.concat " "
            ([ "env -i"; "HOME=\"$TMPDIR\""; "PATH=\"$PATH\""; "TMPDIR=\"$TMPDIR\"" ]
             @ dep_env @ node_env)
        in
        Printf.sprintf "%s %s > $out/artifact\n      echo ShellOutput > $out/class" hermetic_env launcher
    | _ -> "t run --unsafe --mode repl node_script.t"
  in

  (* UV workspaces (mkVirtualEnv) need system BLAS/Fortran at run time, but
     nixpkgs withPackages nodes must stay pristine: injecting foreign BLAS
     breaks scipy (MemoryError) and seaborn (segfault). Custom-flake nodes
     resolve their own env, so they stay pristine too. *)
  let ld_extra =
    match flake_env_name with
    | None -> "${if pyResolver == \"uv\" then \":${pkgs.openblas}/lib:${pkgs.gfortran.cc.lib}/lib\" else \"\"}"
    | Some _ -> ""
  in
  let output = Printf.sprintf {|
  %s = stdenv.mkDerivation {
    name = "%s";
    buildInputs = [ tBin %s%s ] ++ globalBuildInputs;
%s    T_JPMML_STATSMODELS_JAR = "${tBin}/share/java/jpmml-statsmodels.jar";
    T_JPMML_EVALUATOR_JAR = "${tBin}/share/java/jpmml-evaluator.jar";
    JULIA_COPY_STACKS = "1";
    MPLCONFIGDIR = ".";
    HOME = ".";
    LD_LIBRARY_PATH = "${pkgs.gcc.cc.lib}/lib:${pkgs.avahi}/lib%s";
    PYTHONPATH = "${tBin}/share/tlang/py-package/src";
    JULIA_LOAD_PATH = ":${tlangJl}";
%s
%s
%s
    buildCommand = ''
      cp -r $src/* . || true
      chmod -R u+w .
%s
__TLANG_CONTRACT_PRE__
      cat << EOF > node_script.%s
%s
EOF
%s
%s
%s
%s
%s
%s
%s
%s
%s
%s
%s
%s
%s
%s
%s
      mkdir -p $out
      %s
    '';
  };
 |} target_drv_name target_drv_name deps_inputs raw_extra_inputs raw_na_env ld_extra src_block env_var_block deps_nix_attrs deps_exports ext runtime_base_packages error_injection visualization_injection json_injection csv_injection ipc_injection parquet_injection pmml_injection onnx_injection pickle_injection imports_echo source_files hoisted_imports deps_script_lines quarto_read_node_substitutions assign_script_lines run_cmd
  in
  let replace_edge_literal ~from_end s needle repl =
    let n = String.length needle in
    let slen = String.length s in
    let rec find_first i =
      if i + n > slen then None
      else if String.sub s i n = needle then Some i
      else find_first (i + 1)
    in
    let rec find_last i =
      if i < 0 then None
      else if String.sub s i n = needle then Some i
      else find_last (i - 1)
    in
    let idx = if from_end then find_last (slen - n) else find_first 0 in
    match idx with
    | None -> s
    | Some i ->
        String.sub s 0 i ^ repl ^ String.sub s (i + n) (slen - i - n)
  in
  let replace_pre_guard s =
    let repl = if raw_pre_guard = "" then "" else "\n" ^ raw_pre_guard in
    replace_edge_literal ~from_end:false s "\n__TLANG_CONTRACT_PRE__" repl
  in
  let raw_output =
    match flake_env_name with
    | None -> replace_pre_guard output
    | Some env ->
        let prefix = env ^ "." in
        (* Word-boundary-aware replacement to prevent e.g. "pkgs" matching
           inside "rPackages". Uses a character-level scan because OCaml's
           Str module lacks \b word-boundary support. The mutable ref is
           local to this string scan and avoids the complexity of a
           recursive index-tracking approach. *)
        let replace_var v input =
          let len_v = String.length v in
          let len = String.length input in
          let is_id_char c =
            (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
            || (c >= '0' && c <= '9') || c = '_' || c = '-'
          in
          let buf = Buffer.create len in
          let i = ref 0 in
          while !i < len do
            if !i + len_v <= len && String.sub input !i len_v = v then
              let preceded = !i > 0 && is_id_char input.[!i - 1] in
              let followed = !i + len_v < len && is_id_char input.[!i + len_v] in
              if preceded || followed then begin
                Buffer.add_char buf input.[!i];
                i := !i + 1
              end else begin
                Buffer.add_string buf (prefix ^ v);
                i := !i + len_v
              end
            else begin
              Buffer.add_char buf input.[!i];
              i := !i + 1
            end
          done;
          Buffer.contents buf
        in
        output |> replace_var "tBin" |> replace_var "r-env" |> replace_var "py-env"
               |> replace_var "juliaPkg" |> replace_var "pkgs" |> replace_var "tlangJl"
               |> replace_var "stdenv"
               |> replace_pre_guard
  in
  pre_contract_drv ^ raw_output ^ verify_contract_drv
