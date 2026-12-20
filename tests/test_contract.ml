(* tests/test_contract.ml *)
(* Node-level contracts: T values, canonical JSON, static entailment,
   artifact verification, and Nix-emitted verification steps. *)

open Ast

let run_tests pass_count fail_count failures _eval_string eval_string_env test test_env test_equal =
  Printf.printf "=== Node contracts ===\n";
  let check name cond =
    if cond then begin
      incr pass_count;
      Printf.printf "  SUCCESS %s\n" name
    end else begin
      incr fail_count;
      let msg = Printf.sprintf "  FAILURE %s\n" name in
      failures := msg :: !failures;
      Printf.printf "%s" msg
    end
  in

  (* ---- T-level contract/col construction ---- *)
  let env = Packages.init_env () in
  let eval_v expr = fst (eval_string_env expr env) in
  let has_sub s sub =
    let n = String.length sub in
    let rec loop i =
      if i + n > String.length s then false
      else if String.sub s i n = sub then true
      else loop (i + 1)
    in
    loop 0
  in
  let check_t name expr pred =
    match eval_v expr with
    | v -> check name (pred v)
    | exception e -> check (name ^ " (exception " ^ Printexc.to_string e ^ ")") false
  in
  check_t "col normalizes integer to int"
    {|contract_to_json(contract(columns = [a: col("integer", na_allowed = false, min = 0)]))|}
    (function VString s -> has_sub s "\"type\":\"int\"" | _ -> false);
  check_t "col normalizes float to double"
    {|contract_to_json(contract(columns = [a: col("float")]))|}
    (function VString s -> has_sub s "\"type\":\"double\"" | _ -> false);
  check_t "contract serializes in_set"
    {|contract_to_json(contract(columns = [g: col("string", in_set = ["low", "high"])]))|}
    (function VString s -> has_sub s "\"in_set\":[\"low\",\"high\"]" | _ -> false);
  check_t "contract serializes row_count_preserved invariant"
    {|contract_to_json(contract(invariants = [row_count_preserved(from = raw)]))|}
    (function VString s -> has_sub s "\"kind\":\"row_count_preserved\",\"from\":\"raw\"" | _ -> false);
  check_t "contract serializes keys_subset_of invariant"
    {|contract_to_json(contract(invariants = [keys_subset_of(from = raw, col = "id")]))|}
    (function VString s -> has_sub s "\"kind\":\"keys_subset_of\",\"from\":\"raw\",\"col\":\"id\"" | _ -> false);
  check_t "contract policy serialized"
    {|contract_to_json(contract(policy = "soft"))|}
    (function VString s -> has_sub s "\"policy\":\"soft\"" | _ -> false);
  test_env env "unknown column type fails explicitly"
    {|col("widget")|}
    "Unknown contract column type";
  test_env env "unknown contract policy fails explicitly"
    {|contract(policy = "loose")|}
    "Unknown contract policy";
  test_env env "duplicate column fails explicitly"
    {|contract(columns = [a: col("int"), a: col("int")])|}
    "more than once";
  test_env env "col rejects min > max"
    {|col("int", min = 5, max = 1)|}
    "requires min <= max";
  check_t "contract_check reports pass on valid frame"
    {|get(contract_check(to_dataframe([a: [1, 2, 3]]), contract(columns = [a: col("int", na_allowed = false, min = 0)])), "status")|}
    (function VString "pass" -> true | _ -> false);
  check_t "contract_check reports fail on NA violation"
    {|get(contract_check(to_dataframe([a: [1, NA, 3]]), contract(columns = [a: col("int", na_allowed = false)])), "status")|}
    (function VString "fail" -> true | _ -> false);

  (* ---- JSON roundtrip ---- *)
  let c : contract = {
    c_name = Some "clean";
    c_columns = [
      { cc_name = "age"; cc_type = "int"; cc_na_allowed = false;
        cc_min = Some 0.0; cc_max = Some 120.0; cc_in_set = None; cc_unique = true };
      { cc_name = "grp"; cc_type = "string"; cc_na_allowed = false;
        cc_min = None; cc_max = None; cc_in_set = Some ["low"; "high"]; cc_unique = false };
    ];
    c_invariants = [ InvRowCountPreserved { from_node = Some "raw" } ];
    c_policy = PolicyStrict;
  } in
  let json = Contract.to_string c in
  check "canonical JSON is deterministic"
    (json = Contract.to_string c);
  (match Contract.of_string json with
   | Error e ->
       incr fail_count;
       failures := ("  FAILURE contract JSON roundtrip: " ^ e) :: !failures;
       Printf.printf "  FAILURE contract JSON roundtrip: %s\n" e
   | Ok c2 ->
       check "JSON roundtrip preserves contract" (c2 = c));

  (* ---- Static entailment ---- *)
  let producer_nullable : contract = {
    c_name = None;
    c_columns = [
      { cc_name = "age"; cc_type = "double"; cc_na_allowed = true;
        cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false };
    ];
    c_invariants = []; c_policy = PolicyStrict;
  } in
  let consumer_strict : contract = {
    c_name = None;
    c_columns = [
      { cc_name = "age"; cc_type = "int"; cc_na_allowed = false;
        cc_min = Some 0.0; cc_max = None; cc_in_set = None; cc_unique = false };
    ];
    c_invariants = []; c_policy = PolicyStrict;
  } in
  let errors = Contract.check_entailment ~producer:producer_nullable ~consumer:consumer_strict in
  check "entailment catches nullable-to-non-nullable" (List.length errors = 3);
  check "entailment passes compatible contracts"
    (Contract.check_entailment ~producer:consumer_strict ~consumer:consumer_strict = []);
  let missing_col : contract = {
    consumer_strict with c_columns = [
      { cc_name = "income"; cc_type = "double"; cc_na_allowed = true;
        cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false };
    ];
  } in
  check "entailment catches missing required column"
    (List.length (Contract.check_entailment ~producer:producer_nullable ~consumer:missing_col) = 1);

  (* ---- Artifact verification ---- *)
  let tbl_ok = Arrow_table.create [
    ("id", Arrow_table.IntColumn [| Some 1; Some 2 |]);
    ("grp", Arrow_table.StringColumn [| Some "low"; Some "high" |]);
  ] 2 in
  let good_contract : contract = {
    c_name = None;
    c_columns = [
      { cc_name = "id"; cc_type = "int"; cc_na_allowed = false;
        cc_min = Some 1.0; cc_max = Some 2.0; cc_in_set = None; cc_unique = true };
      { cc_name = "grp"; cc_type = "string"; cc_na_allowed = false;
        cc_min = None; cc_max = None; cc_in_set = Some ["low"; "high"]; cc_unique = false };
    ];
    c_invariants = []; c_policy = PolicyStrict;
  } in
  let v_ok = Contract.verify_table ~authority:"t_verified" good_contract tbl_ok in
  check "verify_table passes valid table" (v_ok.ver_status = "pass");
  let tbl_bad = Arrow_table.create [
    ("id", Arrow_table.IntColumn [| Some 1; None |]);
    ("grp", Arrow_table.StringColumn [| Some "low"; Some "other" |]);
  ] 2 in
  let v_bad = Contract.verify_table ~authority:"t_verified" good_contract tbl_bad in
  check "verify_table fails NA violation" (v_bad.ver_status = "fail");
  let v_assume =
    Contract.verify_table ~authority:"t_verified" { good_contract with c_policy = PolicyAssume } tbl_bad
  in
  check "assume policy is unverified" (v_assume.ver_status = "unverified" && v_assume.ver_authority = "assumed");

  (* ---- Nix emission includes verification + sidecars ---- *)
  let mk_e s = Ast.mk_expr (Ast.Value (Ast.VString s)) in
  let node_expr = Ast.mk_expr (Ast.RawCode { raw_text = "x = 1"; raw_identifiers = [] }) in
  let emitted =
    Nix_emit_node.emit_node ("raw", node_expr) [] ["raw"] []
      "T" (mk_e "default") (mk_e "default") [] [] [] [] false None None []
      [] (Some good_contract) ~flake_env_name:None
  in
  check "nix emission writes contract.json sidecar"
    (String.length emitted > 0
     && has_sub emitted "contract.json");
  check "nix emission invokes t verify"
    (has_sub emitted "t verify");
  check "nix emission writes evidence.json"
    (has_sub emitted "evidence.json");
  check "nix emission embeds point-free canonical contract"
    (has_sub emitted "\"columns\"");

  (* ---- Regression: in_set entailment direction (producer subset of consumer) ---- *)
  let make_set_contract s = {
    c_name = None;
    c_columns = [
      { cc_name = "grp"; cc_type = "string"; cc_na_allowed = false;
        cc_min = None; cc_max = None; cc_in_set = Some s; cc_unique = false };
    ];
    c_invariants = []; c_policy = PolicyStrict;
  } in
  check "in_set entailment allows narrower producer"
    (Contract.check_entailment
       ~producer:(make_set_contract ["low"])
       ~consumer:(make_set_contract ["low"; "high"]) = []);
  check "in_set entailment rejects wider producer"
    (List.length (Contract.check_entailment
       ~producer:(make_set_contract ["low"; "high"; "extra"])
       ~consumer:(make_set_contract ["low"; "high"])) = 1);

  (* ---- Regression: NaN bounds, non-numeric bounds, na_allowed message ---- *)
  let tbl_nan = Arrow_table.create [
    ("x", Arrow_table.FloatColumn [| Some 1.0; Some Float.nan |]);
  ] 2 in
  let c_bounds : contract = {
    c_name = None;
    c_columns = [
      { cc_name = "x"; cc_type = "double"; cc_na_allowed = false;
        cc_min = Some 0.0; cc_max = Some 10.0; cc_in_set = None; cc_unique = false };
    ];
    c_invariants = []; c_policy = PolicyStrict;
  } in
  let v_nan = Contract.verify_table ~authority:"t_verified" c_bounds tbl_nan in
  check "verify_table rejects NaN against numeric bounds" (v_nan.ver_status = "fail");
  let v_na_pass = Contract.verify_table ~authority:"t_verified" good_contract tbl_ok in
  check "passing na_allowed=false uses success wording"
    (List.exists (fun chk ->
       chk.Contract.chk_name = "column:id:na_allowed"
       && chk.chk_passed
       && has_sub chk.chk_message "has no NA values") v_na_pass.ver_checks);
  test_env env "col rejects bounds on string type"
    {|col("string", min = 0)|}
    "only supports `min`/`max` bounds on numeric types";
  check "col rejects NaN bound"
    (match T_contract.make_col_contract [(None, VString "double"); (Some "min", VFloat Float.nan)] with
     | VError e -> has_sub e.message "finite number"
     | _ -> false);
  check_t "contract_check returns structured checks list"
    {|type(get(contract_check(to_dataframe([a: [1, 2]]), contract(columns = [a: col("int")])), "checks"))|}
    (function VString "List" -> true | _ -> false);

  (* ---- Regression: policy variable lookup, VError propagation, shadowing ---- *)
  check_t "contract policy accepts variable binding"
    {|my_pol = "warn"; contract_to_json(contract(policy = my_pol))|}
    (function VString s -> has_sub s "\"policy\":\"warn\"" | _ -> false);
  test_env env "contract propagates inner col error"
    {|contract(columns = [a: col("widget")])|}
    "Unknown contract column type";
  check_t "user-defined function named col is not shadowed"
    {|col = \(x) x + 10; col(5)|}
    (function VInt 15 -> true | _ -> false);
  check_t "user-defined function named contract is not shadowed"
    {|contract = \(x) x * 3; contract(4)|}
    (function VInt 12 -> true | _ -> false);

  (* ---- Regression: detect_format rejects binary/gzip RDS, JSON keeps int ---- *)
  let tmp_dir = Filename.temp_file "t_contract_test_" "" in
  Sys.remove tmp_dir;
  Unix.mkdir tmp_dir 0o700;
  let write_tmp name content =
    let p = Filename.concat tmp_dir name in
    let oc = open_out_bin p in
    output_string oc content;
    close_out oc;
    p
  in
  let rds_path = write_tmp "model.rds" "\x1f\x8b\x08\x00\x00\x00\x00\x00" in
  check "detect_format rejects gzip/RDS binary"
    (match Contract.detect_format rds_path with Error msg -> has_sub msg "gzip" | Ok _ -> false);
  let marshal_path = write_tmp "val.tobj" "TLANG_SERIALIZED:0.53.2\n" in
  check "detect_format rejects T binary serializer"
    (match Contract.detect_format marshal_path with Error msg -> has_sub msg "default binary" | Ok _ -> false);
  let bin_path = write_tmp "blob.bin" "\x01\x02\x00\x03\x04\x05" in
  check "detect_format rejects unknown binary instead of assuming csv"
    (match Contract.detect_format bin_path with Error _ -> true | Ok _ -> false);
  let json_int_path = write_tmp "ints.json" {|[{"a": 1, "b": 1.5}, {"a": 2, "b": 2.5}]|} in
  let c_json_types : contract = {
    c_name = None;
    c_columns = [
      { cc_name = "a"; cc_type = "int"; cc_na_allowed = false;
        cc_min = None; cc_max = None; cc_in_set = None; cc_unique = true };
      { cc_name = "b"; cc_type = "double"; cc_na_allowed = false;
        cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false };
    ];
    c_invariants = []; c_policy = PolicyStrict;
  } in
  check "load_json_table preserves int vs double"
    (match Contract.verify_contract_against_artifact ~authority:"t_verified" c_json_types ~format:"auto" ~artifact:json_int_path with
     | Ok (v, _) -> v.ver_status = "pass"
     | Error _ -> false);
  (* Cleanup temp files *)
  List.iter (fun f -> try Sys.remove (Filename.concat tmp_dir f) with _ -> ())
    (Array.to_list (Sys.readdir tmp_dir));
  (try Unix.rmdir tmp_dir with _ -> ());

  (* ---- Regression: Julia syntax + lowercase, Python date32, Nix escaping,
          invariant --dep, flake replace_var, ordering, no double input verify ---- *)
  let emitted_jl =
    Nix_emit_node.emit_node ("j", node_expr) [] ["j"] []
      "Julia" (mk_e "^csv") (mk_e "^csv") [] [] [] [] false None None []
      [] None ~flake_env_name:None
  in
  check "julia jl_save_meta uses valid function syntax and lowercase checks"
    (has_sub emitted_jl "function norm_dt(T)"
     && has_sub emitted_jl "occursin(\"datetime\", s)"
     && not (has_sub emitted_jl "occursin(\"Date\", s)")
     && not (has_sub emitted_jl "norm_dt = function"));
  let emitted_py =
    Nix_emit_node.emit_node ("p", node_expr) [] ["p"] []
      "Python" (mk_e "^csv") (mk_e "^csv") [] [] [] [] false None None []
      [] None ~flake_env_name:None
  in
  check "python _tlang_norm_dtype maps date32/date64 to date not datetime"
    (has_sub emitted_py "def _tlang_norm_dtype"
     && not (has_sub emitted_py "if \"datetime\" in t or \"timestamp\" in t or \"date32\" in t or \"date64\" in t:"));
  let inv_only_contract : contract = {
    c_name = Some "pkgs";
    c_columns = [
      { cc_name = "pkgs"; cc_type = "string"; cc_na_allowed = false;
        cc_min = None; cc_max = None; cc_in_set = Some ["${evil}"; "a''b"]; cc_unique = false };
    ];
    c_invariants = [ InvRowCountPreserved { from_node = Some "raw" } ];
    c_policy = PolicyStrict;
  } in
  let emitted_inv =
    Nix_emit_node.emit_node ("clean", node_expr) ["raw"] ["raw"; "clean"] []
      "R" (mk_e "^csv") (mk_e "^csv") [] [] [] [] false None None []
      [] (Some inv_only_contract) ~flake_env_name:(Some "env_custom")
  in
  check "nix emission passes --dep for invariant-only out_contract"
    (has_sub emitted_inv "--dep 'raw='\"$T_INPUT_raw\"");
  check "nix emission escapes ${ in contract JSON"
    (has_sub emitted_inv "${\"$\"}{evil}");
  check "nix emission does not rewrite contract JSON under custom flake"
    (not (has_sub emitted_inv "\"name\":\"env_custom.pkgs\"")
     && has_sub emitted_inv "\"name\":\"pkgs\"");
  let emitted_both =
    Nix_emit_node.emit_node ("clean", node_expr) ["raw"] ["raw"; "clean"] []
      "R" (mk_e "^csv") (mk_e "^csv") [] [] [] [] false None None []
      [(Some "raw", good_contract)] (Some inv_only_contract) ~flake_env_name:None
  in
  let idx_of s sub =
    let n = String.length sub in
    let rec loop i =
      if i + n > String.length s then -1
      else if String.sub s i n = sub then i
      else loop (i + 1)
    in
    loop 0
  in
  check "contract pre block runs in separate __contract_pre drv"
    (has_sub emitted_both "clean__contract_pre = stdenv.mkDerivation"
     && has_sub emitted_both "clean__unverified = stdenv.mkDerivation"
     && has_sub emitted_both "--phase pre");
  check "contract post block uses --pre-evidence and skips --in-contract"
    (let post_i = idx_of emitted_both "--phase post" in
     post_i >= 0 &&
     let post_tail = String.sub emitted_both post_i (String.length emitted_both - post_i) in
     has_sub post_tail "--pre-evidence"
     && not (has_sub post_tail "--in-contract")
     && has_sub post_tail "cat \"$out/evidence.json\" >&2");
  check "editing out_contract keeps __unverified derivation identical"
    (let extract_raw s =
       let start_i = idx_of s "clean__unverified = stdenv.mkDerivation" in
       let end_i = idx_of s "\n  clean = stdenv.mkDerivation" in
       if start_i >= 0 && end_i > start_i then String.sub s start_i (end_i - start_i) else ""
     in
     let alt_contract = { inv_only_contract with c_policy = PolicyWarn } in
     let emitted_alt =
       Nix_emit_node.emit_node ("clean", node_expr) ["raw"] ["raw"; "clean"] []
         "R" (mk_e "^csv") (mk_e "^csv") [] [] [] [] false None None []
         [(Some "raw", good_contract)] (Some alt_contract) ~flake_env_name:None
     in
     let r1 = extract_raw emitted_both in
     let r2 = extract_raw emitted_alt in
     r1 <> "" && r1 = r2);

  (* ---- Regression: schema_of_meta_json supports object and array dtypes + date/datetime ---- *)
  let meta_r = {|{"columns":["a","d","ts"],"dtypes":{"a":"int","d":"date","ts":"datetime"}}|} in
  check "schema_of_meta_json parses R object dtypes with date/datetime"
    (match Schema_check.schema_of_meta_json meta_r with
     | Some cols ->
         List.length cols = 3
         && Schema_check.schema_find_type "a" cols = Some "int"
         && Schema_check.schema_find_type "d" cols = Some "date"
         && Schema_check.schema_find_type "ts" cols = Some "datetime"
     | None -> false);
  let meta_py = {|{"columns":["a","b","d"],"dtypes":["int","double","date"]}|} in
  check "schema_of_meta_json parses Python/Julia array dtypes"
    (match Schema_check.schema_of_meta_json meta_py with
     | Some cols ->
         List.length cols = 3
         && Schema_check.schema_find_type "a" cols = Some "int"
         && Schema_check.schema_find_type "b" cols = Some "double"
         && Schema_check.schema_find_type "d" cols = Some "date"
     | None -> false);

  (* ---- Regression: schema_check checks Contract_mismatch, typo in_contract, and out_contract propagation ---- *)
  let raw_node_expr = Ast.mk_expr (Ast.RawCode { raw_text = "x = 1"; raw_identifiers = [] }) in
  let make_test_pipeline p_exprs p_deps p_runtimes p_in_contracts p_out_contracts : pipeline_result = {
    p_nodes = []; p_exprs; p_deps; p_imports = []; p_runtimes;
    p_serializers = []; p_deserializers = []; p_env_vars = []; p_args = [];
    p_shells = []; p_shell_args = []; p_functions = []; p_includes = [];
    p_noops = []; p_scripts = []; p_explicit_deps = [];
    p_node_diagnostics = []; p_has_patterns = false; p_patterns = [];
    p_iterations = []; p_flakes = []; p_in_contracts; p_out_contracts;
    p_provenance = [];
  } in
  let p_mismatch = make_test_pipeline
    [("raw", raw_node_expr); ("model", raw_node_expr)]
    [("raw", []); ("model", ["raw"])]
    [("raw", "R"); ("model", "Python")]
    [("raw", []); ("model", [(Some "raw", make_set_contract ["low"])])]
    [("raw", Some (make_set_contract ["low"; "high"])); ("model", None)]
  in
  let diags_mismatch = Schema_check.check_pipeline_schemas ~file:"test.t" p_mismatch in
  check "schema_check reports Contract_mismatch for incompatible in_set"
    (List.exists (fun (d : Diagnostics.diagnostic) ->
       d.diag_error_class = Diagnostics.Contract_mismatch) diags_mismatch);
  let p_typo = make_test_pipeline
    [("raw", raw_node_expr); ("model", raw_node_expr)]
    [("raw", []); ("model", ["raw"])]
    [("raw", "R"); ("model", "Python")]
    [("raw", []); ("model", [(Some "raw_typo", make_set_contract ["low"])])]
    [("raw", None); ("model", None)]
  in
  let diags_typo = Schema_check.check_pipeline_schemas ~file:"test.t" p_typo in
  check "schema_check flags unknown dep in in_contract"
    (List.exists (fun (d : Diagnostics.diagnostic) ->
       d.diag_error_class = Diagnostics.Contract_mismatch
       && has_sub d.diag_message "unknown node") diags_typo);

  (* ---- Regression: DAG ops (rename_node, swap, rewire) preserve/rewire contracts ---- *)
  check_t "rename_node rewrites dep references in in_contracts and invariants"
    {|
      c = contract(columns = [a: col("int")], invariants = [row_count_preserved(from = raw)])
      p = pipeline {
        raw = rn(command = <{ data.frame(a = 1L) }>, serializer = ^csv, out_contract = c)
        mid = pyn(command = <{ df }>, deps = [raw], serializer = ^csv, deserializer = ^csv, in_contract = [raw: c], out_contract = c)
      }
      p2 = rename_node(p, "raw", "src")
      type(p2)
    |}
    (function VString "Pipeline" -> true | _ -> false);
  let p_renamed =
    match eval_v {|
      c = contract(columns = [a: col("int")], invariants = [row_count_preserved(from = raw)])
      p = pipeline {
        raw = rn(command = <{ data.frame(a = 1L) }>, serializer = ^csv, out_contract = c)
        mid = pyn(command = <{ df }>, deps = [raw], serializer = ^csv, deserializer = ^csv, in_contract = [raw: c], out_contract = c)
      }
      rename_node(p, "raw", "src")
    |} with VPipeline p -> Some p | _ -> None
  in
  check "rename_node updates contract references to new node name"
    (match p_renamed with
     | None -> false
     | Some p ->
         (match List.assoc_opt "mid" p.p_in_contracts, List.assoc_opt "mid" p.p_out_contracts with
          | Some [(Some "src", c_in)], Some (Some c_out) ->
              List.exists (function InvRowCountPreserved { from_node = Some "src" } -> true | _ -> false) c_in.c_invariants
              && List.exists (function InvRowCountPreserved { from_node = Some "src" } -> true | _ -> false) c_out.c_invariants
          | _ -> false));
  let p_swapped =
    match eval_v {|
      c_new = contract(columns = [z: col("string")])
      p = pipeline {
        raw = rn(command = <{ data.frame(a = 1L) }>, serializer = ^csv, out_contract = contract(columns = [a: col("int")]))
      }
      swap(p, "raw", rn(command = <{ data.frame(z = "hi") }>, serializer = ^csv, out_contract = c_new))
    |} with VPipeline p -> Some p | _ -> None
  in
  check "swap replaces node out_contract"
    (match p_swapped with
     | Some p ->
         (match List.assoc_opt "raw" p.p_out_contracts with
          | Some (Some c) -> List.exists (fun col -> col.cc_name = "z") c.c_columns
          | _ -> false)
     | None -> false);
  let p_rewired =
    match eval_v {|
      c = contract(columns = [a: col("int")], invariants = [row_count_preserved(from = raw1)])
      p = pipeline {
        raw1 = rn(command = <{ data.frame(a = 1L) }>, serializer = ^csv)
        raw2 = rn(command = <{ data.frame(a = 2L) }>, serializer = ^csv)
        mid = pyn(command = <{ df }>, deps = [raw1], serializer = ^csv, deserializer = ^csv, in_contract = [raw1: c], out_contract = c)
      }
      rewire(p, "mid", replace = [raw1: "raw2"])
    |} with VPipeline p -> Some p | _ -> None
  in
  check "rewire updates contract dep references"
    (match p_rewired with
     | Some p ->
         (match List.assoc_opt "mid" p.p_in_contracts, List.assoc_opt "mid" p.p_out_contracts with
          | Some [(Some "raw2", _)], Some (Some c_out) ->
              List.exists (function InvRowCountPreserved { from_node = Some "raw2" } -> true | _ -> false) c_out.c_invariants
          | _ -> false)
     | None -> false);

  (* ---- Review regressions: #1 nullable checks, #3 uncontracted cleanliness,
          #5 IPC stream, #6 JSON single-row & ArrowNA, #7 non-dep/in_contract invariants,
          #8 extra positional on col, #9 T out_contract vs inferred, #11 no to_pandas,
          #13 float in_set formatting, schema_version validation ---- *)
  let nullable_rules : contract = {
    c_name = None;
    c_columns = [
      { cc_name = "id"; cc_type = "int"; cc_na_allowed = true;
        cc_min = Some 1.0; cc_max = Some 5.0; cc_in_set = None; cc_unique = true };
      { cc_name = "grp"; cc_type = "string"; cc_na_allowed = true;
        cc_min = None; cc_max = None; cc_in_set = Some ["low"; "high"]; cc_unique = false };
    ];
    c_invariants = []; c_policy = PolicyStrict;
  } in
  let tbl_nullable_dup = Arrow_table.create [
    ("id", Arrow_table.IntColumn [| Some 1; Some 1; None |]);
    ("grp", Arrow_table.StringColumn [| Some "low"; None; Some "high" |]);
  ] 3 in
  let v_dup = Contract.verify_table ~authority:"t_verified" nullable_rules tbl_nullable_dup in
  check "nullable column still enforces unique"
    (v_dup.ver_status = "fail"
     && List.exists (fun chk -> chk.Contract.chk_name = "column:id:unique" && not chk.chk_passed) v_dup.ver_checks);
  let tbl_nullable_set = Arrow_table.create [
    ("id", Arrow_table.IntColumn [| Some 1; None |]);
    ("grp", Arrow_table.StringColumn [| Some "bad"; None |]);
  ] 2 in
  let v_set = Contract.verify_table ~authority:"t_verified" nullable_rules tbl_nullable_set in
  check "nullable column still enforces in_set"
    (v_set.ver_status = "fail"
     && List.exists (fun chk -> chk.Contract.chk_name = "column:grp:in_set" && not chk.chk_passed) v_set.ver_checks);
  let tbl_nullable_bounds = Arrow_table.create [
    ("id", Arrow_table.IntColumn [| Some 99; None |]);
    ("grp", Arrow_table.StringColumn [| Some "low"; None |]);
  ] 2 in
  let v_bnd = Contract.verify_table ~authority:"t_verified" nullable_rules tbl_nullable_bounds in
  check "nullable column still enforces min/max bounds"
    (v_bnd.ver_status = "fail"
     && List.exists (fun chk -> chk.Contract.chk_name = "column:id:bounds" && not chk.chk_passed) v_bnd.ver_checks);

  let tbl_all_na = Arrow_table.create [
    ("id", Arrow_table.NAColumn 2);
  ] 2 in
  let v_all_na = Contract.verify_table ~authority:"t_verified"
    { nullable_rules with c_columns = [List.hd nullable_rules.c_columns] } tbl_all_na in
  check "ArrowNA reports all-NA instead of non-tabular"
    (List.exists (fun chk -> chk.Contract.chk_name = "column:id:type" && has_sub chk.chk_message "all-NA") v_all_na.ver_checks);

  let emitted_plain =
    Nix_emit_node.emit_node ("plain", node_expr) [] ["plain"] []
      "T" (mk_e "default") (mk_e "default") [] [] [] [] false None None []
      [] None ~flake_env_name:None
  in
  check "uncontracted node has no contract placeholders or extra blank lines"
    (not (has_sub emitted_plain "__TLANG_CONTRACT_")
     && not (has_sub emitted_plain "t verify")
     && not (has_sub emitted_plain "contract.json")
     && has_sub emitted_plain "mkdir -p $out\n      t run --unsafe --mode repl node_script.t\n    '';");
  let literal_expr = Ast.mk_expr (Ast.RawCode { raw_text = "s = \"__TLANG_CONTRACT_POST__\""; raw_identifiers = [] }) in
  let emitted_lit =
    Nix_emit_node.emit_node ("lit", literal_expr) [] ["lit"] []
      "T" (mk_e "default") (mk_e "default") [] [] [] [] false None None []
      [] (Some good_contract) ~flake_env_name:None
  in
  check "user literal __TLANG_CONTRACT_POST__ is untouched"
    (has_sub emitted_lit "s = \"__TLANG_CONTRACT_POST__\""
     && has_sub emitted_lit "t verify");

  check "python _tlang_df_meta does not call to_pandas"
    (let start_i = idx_of emitted_py "def _tlang_df_meta" in
     let end_i = idx_of emitted_py "def py_save_meta" in
     start_i >= 0 && end_i > start_i &&
     let body = String.sub emitted_py start_i (end_i - start_i) in
     not (has_sub body "to_pandas()"));

  let tmp_dir2 = Filename.temp_file "t_contract_rev_" "" in
  Sys.remove tmp_dir2;
  Unix.mkdir tmp_dir2 0o700;
  let write_tmp2 name content =
    let p = Filename.concat tmp_dir2 name in
    let oc = open_out_bin p in
    output_string oc content;
    close_out oc;
    p
  in
  let stream_path = write_tmp2 "data.arrows" "\xff\xff\xff\xff\x10\x00\x00\x00" in
  check "detect_format recognizes Arrow IPC stream format"
    (Contract.detect_format stream_path = Ok "ipc_stream");
  check "load_artifact dispatches Arrow IPC stream to read_ipc_stream"
    (match Contract.load_artifact stream_path with
     | Error msg -> has_sub msg "Arrow IPC stream read failed"
     | Ok _ -> false);
  let single_row_json = write_tmp2 "one.json" {|{"tags":["a","b"]}|} in
  check "load_json_table keeps single-row list field as 1 row"
    (match Contract.load_json_table single_row_json with
     | Ok tbl -> tbl.Arrow_table.nrows = 1
     | Error _ -> false);
  List.iter (fun f -> try Sys.remove (Filename.concat tmp_dir2 f) with _ -> ())
    (Array.to_list (Sys.readdir tmp_dir2));
  (try Unix.rmdir tmp_dir2 with _ -> ());

  check "col rejects extra positional argument"
    (match T_contract.make_col_contract [(None, VString "int"); (None, VBool false)] with
     | VError e -> e.code = ArityError
     | _ -> false);
  check "of_string rejects unsupported schema_version"
    (match Contract.of_string {|{"schema_version":"9.9","policy":"strict","columns":[],"invariants":[]}|} with
     | Error msg -> has_sub msg "schema_version"
     | Ok _ -> false);
  check "column_of_json formats float 1.0 as 1 for in_set"
    (match Contract.of_string {|{"schema_version":"1.0","policy":"strict","columns":[{"name":"x","type":"double","na_allowed":true,"in_set":[1.0]}],"invariants":[]}|} with
     | Ok c -> (match c.c_columns with [col] -> col.cc_in_set = Some ["1"] | _ -> false)
     | Error _ -> false);

  let inv_non_dep_contract : contract = {
    c_name = None; c_columns = []; c_policy = PolicyStrict;
    c_invariants = [ InvRowCountPreserved { from_node = Some "raw" } ];
  } in
  let p_inv_non_dep = make_test_pipeline
    [("raw", raw_node_expr); ("mid", raw_node_expr); ("leaf", raw_node_expr)]
    [("raw", []); ("mid", ["raw"]); ("leaf", ["mid"])]
    [("raw", "R"); ("mid", "R"); ("leaf", "R")]
    [("raw", []); ("mid", []); ("leaf", [])]
    [("raw", None); ("mid", None); ("leaf", Some inv_non_dep_contract)]
  in
  let diags_non_dep = Schema_check.check_pipeline_schemas ~file:"test.t" p_inv_non_dep in
  check "schema_check rejects invariant from non-direct dependency"
    (List.exists (fun (d : Diagnostics.diagnostic) ->
       d.diag_error_class = Diagnostics.Contract_mismatch
       && has_sub d.diag_message "not a direct dependency") diags_non_dep);
  let p_in_inv = make_test_pipeline
    [("raw", raw_node_expr); ("mid", raw_node_expr)]
    [("raw", []); ("mid", ["raw"])]
    [("raw", "R"); ("mid", "R")]
    [("raw", []); ("mid", [(Some "raw", inv_non_dep_contract)])]
    [("raw", None); ("mid", None)]
  in
  let diags_in_inv = Schema_check.check_pipeline_schemas ~file:"test.t" p_in_inv in
  check "schema_check rejects relational invariants inside in_contract"
    (List.exists (fun (d : Diagnostics.diagnostic) ->
       d.diag_error_class = Diagnostics.Contract_mismatch
       && has_sub d.diag_message "in_contract") diags_in_inv);

  (* ---- Follow-up regressions: counts+samples, gated na_counts, warning append ---- *)
  let tbl_multi_bad = Arrow_table.create [
    ("id", Arrow_table.IntColumn [| Some 1; Some 1; Some 1; Some 99; Some 100 |]);
    ("grp", Arrow_table.StringColumn [| Some "bad1"; Some "bad2"; Some "bad1"; Some "low"; Some "high" |]);
  ] 5 in
  let v_multi = Contract.verify_table ~authority:"t_verified" nullable_rules tbl_multi_bad in
  check "unique failure reports count and sample"
    (List.exists (fun chk ->
       chk.Contract.chk_name = "column:id:unique"
       && has_sub chk.chk_message "2 duplicate"
       && has_sub chk.chk_message "samples: 1") v_multi.ver_checks);
  check "bounds failure reports count and samples"
    (List.exists (fun chk ->
       chk.Contract.chk_name = "column:id:bounds"
       && has_sub chk.chk_message "2 value(s)"
       && has_sub chk.chk_message "99") v_multi.ver_checks);
  check "in_set failure reports count and samples"
    (List.exists (fun chk ->
       chk.Contract.chk_name = "column:grp:in_set"
       && has_sub chk.chk_message "3 value(s)"
       && has_sub chk.chk_message "bad1, bad2") v_multi.ver_checks);
  check "contracted node sets T_COLLECT_NA_COUNTS"
    (has_sub emitted_both "T_COLLECT_NA_COUNTS = \"1\"");
  check "uncontracted node does not set T_COLLECT_NA_COUNTS"
    (not (has_sub emitted_plain "T_COLLECT_NA_COUNTS"));
  check "python warnings writer preserves existing warnings"
    (has_sub emitted_py "existing + cleaned");
  check "julia warnings writer preserves existing warnings"
    (has_sub emitted_jl "vcat(existing, cleaned)");

  (* ---- Polyglot R -> Python -> Julia contract chain (static + Nix emission) ---- *)
  let p_poly_ok =
    match eval_v {|
      c_raw = contract(columns = [
        id: col("int", na_allowed = false, unique = true),
        group: col("string", na_allowed = false, in_set = ["low", "mid", "high"])
      ])
      c_r_out = contract(
        columns = [
          id: col("int", na_allowed = false, unique = true),
          group: col("string", na_allowed = false, in_set = ["low", "mid", "high"])
        ],
        invariants = [row_count_preserved(from = raw)]
      )
      c_py_out = contract(
        columns = [
          id: col("int", na_allowed = false, unique = true),
          group: col("string", na_allowed = false, in_set = ["low", "mid", "high"]),
          score: col("double", na_allowed = false, min = 0.0)
        ],
        invariants = [row_count_preserved(from = r_clean)]
      )
      c_py_schema = contract(
        columns = [
          id: col("int", na_allowed = false, unique = true),
          group: col("string", na_allowed = false, in_set = ["low", "mid", "high"]),
          score: col("double", na_allowed = false, min = 0.0)
        ]
      )
      c_jl_out = contract(
        columns = [
          group: col("string", na_allowed = false, in_set = ["low", "mid", "high"]),
          avg_score: col("double", na_allowed = false, min = 0.0)
        ],
        invariants = [keys_subset_of(from = py_score, col = "group")]
      )
      pipeline {
        raw = node(command = read_csv("data.csv"), serializer = ^csv, out_contract = c_raw)
        r_clean = rn(command = <{ raw }>, deps = [raw], deserializer = ^csv, serializer = ^csv, in_contract = [raw: c_raw], out_contract = c_r_out)
        py_score = pyn(command = <{ r_clean }>, deps = [r_clean], deserializer = ^csv, serializer = ^csv, in_contract = [r_clean: c_raw], out_contract = c_py_out)
        jl_summary = jln(command = <{ py_score }>, deps = [py_score], deserializer = ^csv, serializer = ^csv, in_contract = [py_score: c_py_schema], out_contract = c_jl_out)
      }
    |} with VPipeline p -> Some p | _ -> None
  in
  check "R -> Python -> Julia contract chain passes schema_check"
    (match p_poly_ok with
     | Some p ->
         let diags = Schema_check.check_pipeline_schemas ~file:"poly.t" p in
         not (List.exists (fun (d : Diagnostics.diagnostic) ->
           d.diag_error_class = Diagnostics.Contract_mismatch) diags)
     | None -> false);
  check "R -> Python -> Julia Nix emission splits derivations across all runtimes"
    (match p_poly_ok with
     | Some p ->
         let nix = Nix_emit_pipeline.emit_pipeline p in
         has_sub nix "r_clean__contract_pre = stdenv.mkDerivation"
         && has_sub nix "r_clean__unverified = stdenv.mkDerivation"
         && has_sub nix "py_score__contract_pre = stdenv.mkDerivation"
         && has_sub nix "py_score__unverified = stdenv.mkDerivation"
         && has_sub nix "jl_summary__contract_pre = stdenv.mkDerivation"
         && has_sub nix "jl_summary__unverified = stdenv.mkDerivation"
         && has_sub nix "keys_subset_of"
         && has_sub nix "row_count_preserved"
     | None -> false);
  let p_poly_bad =
    match eval_v {|
      c_r_out = contract(columns = [
        group: col("string", na_allowed = true, in_set = ["low", "mid", "high"])
      ])
      c_py_in = contract(columns = [
        group: col("string", na_allowed = false, in_set = ["low", "mid"])
      ])
      c_py_out = contract(columns = [
        score: col("double", na_allowed = false, min = -1.0)
      ])
      c_jl_in = contract(columns = [
        score: col("double", na_allowed = false, min = 0.0)
      ])
      pipeline {
        r_clean = rn(command = <{ data.frame(group = "low") }>, serializer = ^csv, out_contract = c_r_out)
        py_score = pyn(command = <{ r_clean }>, deps = [r_clean], deserializer = ^csv, serializer = ^csv, in_contract = [r_clean: c_py_in], out_contract = c_py_out)
        jl_summary = jln(command = <{ py_score }>, deps = [py_score], deserializer = ^csv, serializer = ^csv, in_contract = [py_score: c_jl_in])
      }
    |} with VPipeline p -> Some p | _ -> None
  in
  check "schema_check catches mismatches across both R->Python and Python->Julia edges"
    (match p_poly_bad with
     | Some p ->
         let diags =
           Schema_check.check_pipeline_schemas ~file:"poly_bad.t" p
           |> List.filter (fun (d : Diagnostics.diagnostic) ->
                d.diag_error_class = Diagnostics.Contract_mismatch)
         in
         let has_node n =
           List.exists (fun (d : Diagnostics.diagnostic) -> d.diag_node_id = Some n) diags
         in
         has_node "py_score" && has_node "jl_summary"
     | None -> false);

  (* ---- End-to-end `t verify` CLI tests (run automatically in CI) ---- *)
  let find_repl_exe () =
    let candidates = [
      "../src/repl.exe";
      "_build/default/src/repl.exe";
      Filename.concat (Filename.dirname Sys.executable_name) "../src/repl.exe";
    ] in
    List.find_opt Sys.file_exists candidates
  in
  let read_all path =
    let ic = open_in_bin path in
    Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
      really_input_string ic (in_channel_length ic))
  in
  let run_verify repl argv =
    let devnull = Unix.openfile "/dev/null" [Unix.O_WRONLY] 0o644 in
    Fun.protect ~finally:(fun () -> Unix.close devnull) (fun () ->
      let full_argv = Array.of_list (repl :: "verify" :: argv) in
      let pid = Unix.create_process repl full_argv Unix.stdin devnull devnull in
      match Unix.waitpid [] pid with
      | _, Unix.WEXITED code -> code
      | _, _ -> -1)
  in
  (match find_repl_exe () with
   | None ->
       check "t verify CLI binary found for end-to-end tests" false
   | Some repl ->
       let cli_dir = Filename.temp_file "t_verify_cli_" "" in
       Sys.remove cli_dir;
       Unix.mkdir cli_dir 0o700;
       let write_cli name content =
         let p = Filename.concat cli_dir name in
         let oc = open_out_bin p in
         output_string oc content;
         close_out oc;
         p
       in
       Fun.protect
         ~finally:(fun () ->
           let rec rm_rf path =
             if Sys.file_exists path then begin
               if Sys.is_directory path then begin
                 Array.iter (fun entry -> rm_rf (Filename.concat path entry)) (Sys.readdir path);
                 (try Unix.rmdir path with _ -> ())
               end else
                 (try Sys.remove path with _ -> ())
             end
           in
           rm_rf cli_dir)
         (fun () ->
           let raw_csv = write_cli "raw.csv" "id,grp\n1,low\n2,high\n" in
           let ok_csv = write_cli "ok.csv" "id,grp\n1,low\n2,high\n" in
           let bad_csv = write_cli "bad.csv" "id,grp\n1,low\n3,other\n" in
           let strict_json = write_cli "strict.json"
             {|{"schema_version":"1.0","name":"s","policy":"strict","columns":[{"name":"id","type":"int","na_allowed":false,"min":1,"max":2,"in_set":null,"unique":true},{"name":"grp","type":"string","na_allowed":false,"min":null,"max":null,"in_set":["low","high"],"unique":false}],"invariants":[{"kind":"row_count_preserved","from":"raw"},{"kind":"keys_subset_of","from":"raw","col":"id"}]}|} in
           let ev_ok = Filename.concat cli_dir "ev_ok.json" in
           let rc1 = run_verify repl ["--node"; "clean"; "--phase"; "post"; "--out-contract"; strict_json; "--artifact"; ok_csv; "--dep"; "raw=" ^ raw_csv; "-o"; ev_ok] in
           check "t verify CLI: strict pass with invariants"
             (rc1 = 0 && has_sub (read_all ev_ok) "\"status\": \"pass\"");
           let ev_bad = Filename.concat cli_dir "ev_bad.json" in
           let rc2 = run_verify repl ["--node"; "clean"; "--phase"; "post"; "--out-contract"; strict_json; "--artifact"; bad_csv; "--dep"; "raw=" ^ raw_csv; "-o"; ev_bad] in
           check "t verify CLI: strict fail exits 1"
             (rc2 = 1 && has_sub (read_all ev_bad) "\"status\": \"fail\"");

           let soft_dir = Filename.concat cli_dir "soft_out" in
           Unix.mkdir soft_dir 0o700;
           let soft_art = write_cli "soft_out/artifact" "id,grp\n1,low\n3,other\n" in
           let soft_meta = write_cli "soft_out/meta" {|{"kind":"dataframe","dimensions":[2,2]}|} in
           let soft_class = Filename.concat soft_dir "class" in
           let soft_ev = Filename.concat soft_dir "evidence.json" in
           let soft_json = write_cli "soft.json"
             {|{"schema_version":"1.0","name":"s","policy":"soft","columns":[{"name":"id","type":"int","na_allowed":false,"min":1,"max":2,"in_set":null,"unique":true},{"name":"grp","type":"string","na_allowed":false,"min":null,"max":null,"in_set":["low","high"],"unique":false}],"invariants":[{"kind":"row_count_preserved","from":"raw"},{"kind":"keys_subset_of","from":"raw","col":"id"}]}|} in
           let rc3 = run_verify repl ["--node"; "clean"; "--phase"; "post"; "--out-contract"; soft_json; "--artifact"; soft_art; "--dep"; "raw=" ^ raw_csv; "-o"; soft_ev] in
           check "t verify CLI: soft fail writes VError, class, and error meta"
             (rc3 = 0
              && String.trim (read_all soft_class) = "VError"
              && has_sub (read_all soft_art) "\"ContractError\""
              && has_sub (read_all soft_meta) "\"kind\":\"error\"");

           let warn_dir = Filename.concat cli_dir "warn_out" in
           Unix.mkdir warn_dir 0o700;
           let warn_content = "id,grp\n1,low\n3,other\n" in
           let warn_art = write_cli "warn_out/artifact" warn_content in
           let warn_file = Filename.concat warn_dir "warnings" in
           let warn_ev = Filename.concat warn_dir "evidence.json" in
           let warn_json = write_cli "warn.json"
             {|{"schema_version":"1.0","name":"s","policy":"warn","columns":[{"name":"id","type":"int","na_allowed":false,"min":1,"max":2,"in_set":null,"unique":true}],"invariants":[]}|} in
           let rc4 = run_verify repl ["--node"; "clean"; "--phase"; "post"; "--out-contract"; warn_json; "--artifact"; warn_art; "-o"; warn_ev] in
           check "t verify CLI: warn fail writes ContractWarning and keeps artifact"
             (rc4 = 0
              && Sys.file_exists warn_file
              && has_sub (read_all warn_file) "ContractWarning"
              && read_all warn_art = warn_content);

           let assume_json = write_cli "assume.json"
             {|{"schema_version":"1.0","name":"s","policy":"assume","columns":[{"name":"id","type":"int","na_allowed":false}],"invariants":[{"kind":"row_count_preserved","from":"raw"}]}|} in
           let assume_ev = Filename.concat cli_dir "ev_assume.json" in
           let rc5 = run_verify repl ["--node"; "clean"; "--phase"; "post"; "--out-contract"; assume_json; "--artifact"; bad_csv; "--dep"; "raw=" ^ raw_csv; "-o"; assume_ev] in
           check "t verify CLI: assume skips invariants"
             (rc5 = 0
              && has_sub (read_all assume_ev) "\"status\": \"unverified\""
              && has_sub (read_all assume_ev) "\"invariants\": []");

           let err_dir = Filename.concat cli_dir "err_out" in
           Unix.mkdir err_dir 0o700;
           let _ = write_cli "err_out/class" "VError" in
           let err_art = write_cli "err_out/artifact" {|{"type":"VError","code":"RuntimeError","message":"boom","na_count":0,"context":{},"location":null}|} in
           let err_ev = Filename.concat err_dir "evidence.json" in
           let rc6 = run_verify repl ["--node"; "clean"; "--phase"; "post"; "--out-contract"; strict_json; "--artifact"; err_art; "-o"; err_ev] in
           check "t verify CLI: existing VError artifact is preserved"
             (rc6 = 0 && has_sub (read_all err_art) "boom");

           let warn_raw = write_cli "warn_raw.csv" "id,grp\n1,low\n2,bad\n" in
           let in_warn = write_cli "in_warn.json"
             {|{"schema_version":"1.0","name":null,"policy":"warn","columns":[{"name":"grp","type":"string","na_allowed":true,"in_set":["low","high"]}],"invariants":[]}|} in
           let out_ok = write_cli "out_ok.json"
             {|{"schema_version":"1.0","name":null,"policy":"strict","columns":[{"name":"grp","type":"string","na_allowed":true,"in_set":["low","high"]}],"invariants":[]}|} in
           let pre_ev = Filename.concat cli_dir "pre_ev.json" in
           let post_ev = Filename.concat cli_dir "post_ev.json" in
           let rc7a = run_verify repl ["--node"; "clean"; "--phase"; "pre"; "--in-contract"; "raw=" ^ in_warn; "--dep"; "raw=" ^ warn_raw; "-o"; pre_ev] in
           let rc7b = run_verify repl ["--node"; "clean"; "--phase"; "post"; "--pre-evidence"; pre_ev; "--out-contract"; out_ok; "--artifact"; ok_csv; "-o"; post_ev] in
           let post_txt = read_all post_ev in
           check "t verify CLI: --pre-evidence merge recomputes status=fail"
             (rc7a = 0 && rc7b = 0
              && has_sub post_txt "\"status\": \"fail\""
              && has_sub post_txt "\"authority\": \"t_verified\"");

           let rc8 = run_verify repl ["--phase"; "bogus"] in
           check "t verify CLI: --phase bogus exits 1" (rc8 = 1);

           let types_json = write_cli "types.json" {|[{"a":1,"b":1.5},{"a":2,"b":2.5}]|} in
           let types_c = write_cli "types_c.json"
             {|{"schema_version":"1.0","name":null,"policy":"strict","columns":[{"name":"a","type":"int","na_allowed":false,"unique":true},{"name":"b","type":"double","na_allowed":false}],"invariants":[]}|} in
           let ev_types = Filename.concat cli_dir "ev_types.json" in
           let rc9 = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; types_c; "--artifact"; types_json; "-o"; ev_types] in
           check "t verify CLI: JSON preserves int vs double"
             (rc9 = 0 && has_sub (read_all ev_types) "\"status\": \"pass\"");

           let rds_path = write_cli "model.rds" "\x1f\x8b\x08\x00\x00\x00\x00\x00" in
           let ev_rds = Filename.concat cli_dir "ev_rds.json" in
           let rc10 = run_verify repl ["--node"; "m"; "--phase"; "post"; "--out-contract"; types_c; "--artifact"; rds_path; "-o"; ev_rds] in
           check "t verify CLI: gzip/RDS rejected explicitly"
             (rc10 = 1 && has_sub (String.lowercase_ascii (read_all ev_rds)) "gzip");

           let tobj_path = write_cli "val.tobj" "TLANG_SERIALIZED:0.53.2\n" in
           let ev_tobj = Filename.concat cli_dir "ev_tobj.json" in
           let rc11 = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; types_c; "--artifact"; tobj_path; "-o"; ev_tobj] in
           check "t verify CLI: TLANG_SERIALIZED rejected explicitly"
             (rc11 = 1 && has_sub (String.lowercase_ascii (read_all ev_tobj)) "default binary");

           let big_csv = write_cli "big.csv" "id,grp\n1,low\n2,high\n3,low\n" in
           let ev_big = Filename.concat cli_dir "ev_big.json" in
           let rc12 = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; out_ok; "--artifact"; big_csv; "--max-bytes"; "8"; "-o"; ev_big] in
           let big_txt = read_all ev_big in
           check "t verify CLI: --max-bytes reports unverified artifact_too_large and exits 0"
             (rc12 = 0
              && has_sub big_txt "\"status\": \"unverified\""
              && has_sub big_txt "artifact_too_large"
              && has_sub big_txt "size cap");

           let out_ok_inv = write_cli "out_ok_inv.json"
             {|{"schema_version":"1.0","name":null,"policy":"strict","columns":[{"name":"grp","type":"string","na_allowed":true}],"invariants":[{"kind":"nrow_between","min":1,"max":10}]}|} in
           let ev_big_inv = Filename.temp_file "ev_big_inv" ".json" in
           let rc12_inv = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; out_ok_inv; "--artifact"; big_csv; "--max-bytes"; "8"; "-o"; ev_big_inv] in
           let big_inv_txt = read_all ev_big_inv in
           (try Sys.remove ev_big_inv with _ -> ());
           check "t verify CLI: oversized artifact with invariants stays unverified (no fake parse error)"
             (rc12_inv = 0
              && has_sub big_inv_txt "\"status\": \"unverified\""
              && has_sub big_inv_txt "artifact_too_large"
              && not (has_sub big_inv_txt "not a readable table"));

           let inv_dep_c = write_cli "inv_dep.json"
             {|{"schema_version":"1.0","name":null,"policy":"strict","columns":[],"invariants":[{"kind":"row_count_preserved","from":"raw"}]}|} in
           let small_out = write_cli "small.csv" "id,grp\n1,low\n" in
           let big_dep = write_cli "big_dep.csv" "id,grp\n1,low\n2,high\n3,low\n" in
           let ev_dep_big = Filename.concat cli_dir "ev_dep_big.json" in
           let rc12b = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; inv_dep_c; "--artifact"; small_out; "--dep"; "raw=" ^ big_dep; "--max-bytes"; "18"; "-o"; ev_dep_big] in
           let dep_big_txt = read_all ev_dep_big in
           check "t verify CLI: oversized dep surfaces size cap error in invariant check"
             (rc12b = 1
              && has_sub dep_big_txt "size cap"
              && not (has_sub dep_big_txt "no upstream dep artifact"));

           let rc13 = run_verify repl ["--max-bytes"; "0"] in
           check "t verify CLI: --max-bytes 0 exits 1" (rc13 = 1);

           let big_json = write_cli "big.json" {|[{"a":1,"b":2},{"a":3,"b":4}]|} in
           check "load_json_table reports size cap message instead of generic read failure"
             (match Contract.load_json_table ~max_bytes:8 big_json with
              | Error msg -> has_sub msg "size cap"
              | Ok _ -> false);

           let inv_csv = write_cli "inv.csv" "t,val\n1,10\n2,20\n3,15\n" in
           let inv_ok_c = write_cli "inv_ok.json"
             {|{"schema_version":"1.0","name":null,"policy":"strict","columns":[],"invariants":[{"kind":"nrow_between","min":2,"max":5},{"kind":"ncol_between","min":2,"max":2},{"kind":"monotonic","col":"t","direction":"asc"}]}|} in
           let ev_inv_ok = Filename.concat cli_dir "ev_inv_ok.json" in
           let rc14 = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; inv_ok_c; "--artifact"; inv_csv; "-o"; ev_inv_ok] in
           check "t verify CLI: nrow_between, ncol_between, monotonic asc pass"
             (rc14 = 0 && has_sub (read_all ev_inv_ok) "\"status\": \"pass\"");

           let inv_bad_c = write_cli "inv_bad.json"
             {|{"schema_version":"1.0","name":null,"policy":"strict","columns":[],"invariants":[{"kind":"nrow_between","min":10,"max":20},{"kind":"ncol_between","min":5,"max":null},{"kind":"monotonic","col":"val","direction":"asc"}]}|} in
           let ev_inv_bad = Filename.concat cli_dir "ev_inv_bad.json" in
           let rc15 = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; inv_bad_c; "--artifact"; inv_csv; "-o"; ev_inv_bad] in
           let bad_txt = read_all ev_inv_bad in
           check "t verify CLI: nrow_between, ncol_between, monotonic failures reported"
             (rc15 = 1
              && has_sub bad_txt "invariant:nrow_between:[10,20]"
              && has_sub bad_txt "invariant:ncol_between:>=5"
              && has_sub bad_txt "invariant:monotonic:val"
              && has_sub bad_txt "20 -> 15");

           let ev_inv_red = Filename.concat cli_dir "ev_inv_red.json" in
           let rc16 = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; inv_bad_c; "--artifact"; inv_csv; "--redact-samples"; "-o"; ev_inv_red] in
           let red_txt = read_all ev_inv_red in
           check "t verify CLI: --redact-samples hides offending sample values"
             (rc16 = 1
              && has_sub red_txt "redacted"
              && not (has_sub red_txt "20 -> 15"));

           let mono_csv = write_cli "mono.csv" "t\n1\n2\n3\n" in
           let mono_c = write_cli "mono_c.json"
             {|{"schema_version":"1.0","name":null,"policy":"strict","columns":[],"invariants":[{"kind":"monotonic","col":"t","direction":"asc"}]}|} in
           let proofs_ok = write_cli "proofs_ok.json" {|["invariant:monotonic:t"]|} in
           let ev_proof = Filename.concat cli_dir "ev_proof.json" in
           let rc17 = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; mono_c; "--artifact"; mono_csv; "--proofs"; proofs_ok; "-o"; ev_proof] in
           let proof_txt = read_all ev_proof in
           check "t verify CLI: --proofs upgrades authority to proven when all checks match"
             (rc17 = 0
              && has_sub proof_txt "\"authority\": \"proven\""
              && has_sub proof_txt "\"proven_claims\"");

           let bad_mono_csv = write_cli "bad_mono.csv" "t\n3\n1\n" in
           let ev_proof_bad = Filename.concat cli_dir "ev_proof_bad.json" in
           let rc18 = run_verify repl ["--node"; "t"; "--phase"; "post"; "--out-contract"; mono_c; "--artifact"; bad_mono_csv; "--proofs"; proofs_ok; "-o"; ev_proof_bad] in
           check "t verify CLI: disagreeing runtime check overrides static proof and fails"
             (rc18 = 1 && has_sub (read_all ev_proof_bad) "\"status\": \"fail\"")));

  (* ---- New unary invariants: JSON round-trip, DESC, NA skipping, invalid dir, REPL ---- *)
  let inv_c : contract = {
    c_name = Some "shape_and_order";
    c_columns = [];
    c_policy = PolicyStrict;
    c_invariants = [
      InvNrowBetween { min_rows = Some 1; max_rows = Some 10 };
      InvNcolBetween { min_cols = Some 2; max_cols = Some 4 };
      InvMonotonic { col = "x"; direction = "desc" };
    ];
  } in
  check "new invariants JSON round-trip"
    (match Contract.of_string (Contract.to_string inv_c) with
     | Ok c2 -> c2.c_invariants = inv_c.c_invariants
     | Error _ -> false);
  check "monotonic invalid direction rejected in JSON"
    (match Contract.of_string {|{"schema_version":"1.0","policy":"strict","columns":[],"invariants":[{"kind":"monotonic","col":"x","direction":"sideways"}]}|} with
     | Error msg -> has_sub msg "direction"
     | Ok _ -> false);
  let tbl_desc = Arrow_table.create [
    ("x", Arrow_table.FloatColumn [| Some 5.0; None; Some 3.0; Some 3.0; Some 1.0 |]);
    ("y", Arrow_table.IntColumn [| Some 1; Some 2; Some 3; Some 4; Some 5 |]);
  ] 5 in
  let desc_checks = Contract.verify_invariants ~out_table:tbl_desc ~dep_tables:[] inv_c in
  check "monotonic desc skips NA and allows ties"
    (List.for_all (fun (e : Contract.check_entry) -> e.chk_passed) desc_checks);
  let repl_inv_res =
    Ast.Utils.value_to_string
      (eval_v {|df = to_dataframe([x: [1, 2, 3], y: [3, 2, 1]]); c = contract(invariants = [nrow_between(min = 2, max = 5), ncol_between(min = 2, max = 2), monotonic(col = "x", direction = "asc"), monotonic(col = "y", direction = "desc")]); contract_check(df, c)|})
  in
  check "contract_check evaluates unary invariants in REPL"
    (has_sub repl_inv_res "\"pass\"" && has_sub repl_inv_res "invariant:monotonic:x");

  (* ---- LSP evidence hover formatting & pipeline_overview contract column ---- *)
  let ev_pass_json = Yojson.Safe.from_string
    {|{"schema_version":"1.0","node":"clean","policy":"strict","status":"pass","authority":"t_verified","inputs":[],"output":{"contract":null,"verification":{"status":"pass","authority":"t_verified","checks":[{"name":"c1","passed":true,"message":"ok","expected":null,"actual":null}]}},"invariants":[{"name":"inv1","passed":true,"message":"ok","expected":null,"actual":null}]}|}
  in
  let hover_pass = String.concat "\n" (Lsp_support.format_evidence_lines ev_pass_json) in
  check "LSP format_evidence_lines renders passing summary"
    (has_sub hover_pass "**Contract**: `pass`"
     && has_sub hover_pass "`t_verified`"
     && has_sub hover_pass "2/2 checks passed");
  let ev_fail_json = Yojson.Safe.from_string
    {|{"schema_version":"1.0","node":"clean","policy":"warn","status":"fail","authority":"t_verified","inputs":[],"output":{"contract":null,"verification":{"status":"fail","authority":"t_verified","checks":[{"name":"c1","passed":false,"message":"Column `age` has 2 NA(s)","expected":null,"actual":null}]}},"invariants":[]}|}
  in
  let hover_fail = String.concat "\n" (Lsp_support.format_evidence_lines ev_fail_json) in
  check "LSP format_evidence_lines renders failure detail and escapes backticks"
    (has_sub hover_fail "**Contract**: `fail`"
     && has_sub hover_fail "**Contract Failure**:"
     && has_sub hover_fail "Column 'age' has 2 NA(s)");
  let ev_unv_json = Yojson.Safe.from_string
    {|{"schema_version":"1.0","node":"big","policy":"strict","status":"unverified","authority":"assumed","inputs":[],"output":{"contract":null,"verification":{"status":"unverified","authority":"assumed","checks":[{"name":"artifact_too_large","passed":false,"message":"Artifact exceeded size cap","expected":"<= 64 bytes","actual":"exceeded size cap"}]}},"invariants":[]}|}
  in
  let hover_unv = String.concat "\n" (Lsp_support.format_evidence_lines ev_unv_json) in
  check "LSP format_evidence_lines renders unverified size-cap as Contract Note"
    (has_sub hover_unv "**Contract**: `unverified`"
     && has_sub hover_unv "**Contract Note**:"
     && not (has_sub hover_unv "**Contract Failure**:"));
  let ev_rt_json = Yojson.Safe.from_string
    {|{"schema_version":"1.0","node":"fit_py","policy":"strict","status":"pass","authority":"runtime_verified","trust":{"runtime":"Python","runtime_version":"3.14.10","packages":{}},"inputs":[],"output":{"contract":null,"verification":{"status":"pass","authority":"runtime_verified","checks":[{"name":"has_coef","passed":true,"message":"ok","expected":null,"actual":null}]}},"invariants":[]}|}
  in
  let hover_rt = String.concat "\n" (Lsp_support.format_evidence_lines ev_rt_json) in
  check "LSP format_evidence_lines renders runtime_verified trust runtime"
    (has_sub hover_rt "`runtime_verified`"
     && has_sub hover_rt "via `Python 3.14.10`");

  (* ---- High/medium review regressions: int64 precision, NaN, types, bounds, schema, IPC stream ---- *)
  let tbl_i64 = Arrow_table.create [
    ("ts", Arrow_table.IntColumn [| Some 9007199254740993; Some 9007199254740992 |]);
  ] 2 in
  let c_i64 : contract = {
    c_name = None; c_columns = []; c_policy = PolicyStrict;
    c_invariants = [ InvMonotonic { col = "ts"; direction = "asc" } ];
  } in
  let v_i64 = Contract.verify_table_full ~authority:"t_verified" c_i64 tbl_i64 in
  check "monotonic compares int64 without float64 precision loss"
    (v_i64.ver_status = "fail"
     && List.exists (fun (e : Contract.check_entry) -> has_sub e.chk_message "9007199254740993 -> 9007199254740992") v_i64.ver_checks);

  let tbl_nan = Arrow_table.create [
    ("x", Arrow_table.FloatColumn [| Some 1.0; Some Float.nan; Some 2.0 |]);
  ] 3 in
  let c_nan : contract = {
    c_name = None; c_columns = []; c_policy = PolicyStrict;
    c_invariants = [ InvMonotonic { col = "x"; direction = "asc" } ];
  } in
  let v_nan = Contract.verify_table_full ~authority:"t_verified" c_nan tbl_nan in
  check "monotonic counts a single NaN as one violation (not two)"
    (v_nan.ver_status = "fail"
     && List.exists (fun (e : Contract.check_entry) -> has_sub e.chk_message "1 transition(s)" && has_sub e.chk_message "NaN") v_nan.ver_checks);

  let tbl_types_m = Arrow_table.create [
    ("s", Arrow_table.StringColumn [| Some "a"; Some "b"; Some "b" |]);
    ("b", Arrow_table.BoolColumn [| Some false; Some false; Some true |]);
    ("d", Arrow_table.DateColumn [| Some 19000; Some 19001; Some 19002 |]);
  ] 3 in
  let c_types_m : contract = {
    c_name = None; c_columns = []; c_policy = PolicyStrict;
    c_invariants = [
      InvMonotonic { col = "s"; direction = "asc" };
      InvMonotonic { col = "b"; direction = "asc" };
      InvMonotonic { col = "d"; direction = "asc" };
    ];
  } in
  let v_types_m = Contract.verify_table_full ~authority:"t_verified" c_types_m tbl_types_m in
  check "monotonic supports strings, bools, and dates"
    (v_types_m.ver_status = "pass");

  check "nrow_between rejects min > max in JSON"
    (match Contract.of_string {|{"schema_version":"1.0","policy":"strict","columns":[],"invariants":[{"kind":"nrow_between","min":10,"max":5}]}|} with
     | Error msg -> has_sub msg ">"
     | Ok _ -> false);
  check "nrow_between rejects negative bound in JSON"
    (match Contract.of_string {|{"schema_version":"1.0","policy":"strict","columns":[],"invariants":[{"kind":"nrow_between","min":-1,"max":5}]}|} with
     | Error msg -> has_sub msg ">= 0"
     | Ok _ -> false);
  check "nrow_between rejects both bounds null in JSON"
    (match Contract.of_string {|{"schema_version":"1.0","policy":"strict","columns":[],"invariants":[{"kind":"nrow_between","min":null,"max":null}]}|} with
     | Error msg -> has_sub msg "at least one"
     | Ok _ -> false);
  let eval_float_bound =
    Ast.Utils.value_to_string (eval_v {|contract(invariants = [nrow_between(min = 1, max = 1e6)]) |> contract_to_json|})
  in
  check "nrow_between accepts integral float 1e6 in eval"
    (has_sub eval_float_bound "1000000");

  let rel_skip_res =
    Ast.Utils.value_to_string
      (eval_v {|df = to_dataframe([x: [1, 2]]); contract_check(df, contract(invariants = [row_count_preserved(from = raw)]))|})
  in
  check "contract_check marks skipped relational invariant as unverified"
    (has_sub rel_skip_res "\"unverified\"" && has_sub rel_skip_res "skipped");

  check "invariant_check_name suffixes all invariant kinds consistently"
    (Contract.invariant_check_name (InvRowCountPreserved { from_node = Some "raw" }) = "invariant:row_count_preserved:raw"
     && Contract.invariant_check_name (InvRowCountPreserved { from_node = None }) = "invariant:row_count_preserved"
     && Contract.invariant_check_name (InvKeysSubsetOf { from_node = Some "raw"; col = "id" }) = "invariant:keys_subset_of:id"
     && Contract.invariant_check_name (InvNrowBetween { min_rows = Some 1; max_rows = Some 5 }) = "invariant:nrow_between:[1,5]"
     && Contract.invariant_check_name (InvNcolBetween { min_cols = Some 2; max_cols = None }) = "invariant:ncol_between:>=2"
     && Contract.invariant_check_name (InvMonotonic { col = "ts"; direction = "asc" }) = "invariant:monotonic:ts");

  let v_red_tbl = Contract.verify_table ~authority:"t_verified" ~redact_samples:true nullable_rules tbl_multi_bad in
  let red_msgs = String.concat " | " (List.map (fun (e : Contract.check_entry) -> e.chk_message) v_red_tbl.ver_checks) in
  check "verify_table ~redact_samples omits offending values for unique/bounds/in_set"
    (has_sub red_msgs "samples redacted"
     && not (has_sub red_msgs "bad1")
     && not (has_sub red_msgs "bad2"));

  (* ---- Stage 6a: propcraft bridge (contract_to_gen_spec + contract_gen_df) ---- *)
  let gen_spec_res =
    Ast.Utils.value_to_string
      (eval_v {|c_gen = contract(columns = [id: col("int", na_allowed = false, min = 1, max = 100, unique = true), score: col("double", na_allowed = false, min = 0.0, max = 1.0), flag: col("bool", na_allowed = false), grp: col("string", na_allowed = false, in_set = ["low", "mid", "high"]), d: col("date", na_allowed = false), ts: col("datetime", na_allowed = false)], invariants = [nrow_between(min = 5, max = 50), ncol_between(min = 6, max = 6), monotonic(col = "id", direction = "asc")]); contract_to_gen_spec(c_gen, nrows = 10, na_prob = 0.0) |> prop_show_spec|})
  in
  check "contract_to_gen_spec produces valid propcraft df spec"
    (has_sub gen_spec_res "prop_gen_df"
     && has_sub gen_spec_res "prop_gen_int_range(1, 100)"
     && has_sub gen_spec_res "prop_gen_float_range");

  let gen_check_res =
    Ast.Utils.value_to_string
      (eval_v {|c_gen = contract(columns = [id: col("int", na_allowed = false, min = 1, max = 100, unique = true), score: col("double", na_allowed = false, min = 0.0, max = 1.0), flag: col("bool", na_allowed = false), grp: col("string", na_allowed = false, in_set = ["low", "mid", "high"]), d: col("date", na_allowed = false), ts: col("datetime", na_allowed = false)], invariants = [nrow_between(min = 5, max = 50), ncol_between(min = 6, max = 6), monotonic(col = "id", direction = "asc")]); df_gen = contract_gen_df(c_gen, nrows = 15, na_prob = 0.0, seed = 42); contract_check(df_gen, c_gen)|})
  in
  check "contract_gen_df output satisfies full contract including monotonic and unique"
    (has_sub gen_check_res "\"pass\"");

  let gen_repro_res =
    Ast.Utils.value_to_string
      (eval_v {|c_gen = contract(columns = [id: col("int", na_allowed = false, min = 1, max = 100, unique = true), score: col("double", na_allowed = false, min = 0.0, max = 1.0), flag: col("bool", na_allowed = false), grp: col("string", na_allowed = false, in_set = ["low", "mid", "high"]), d: col("date", na_allowed = false), ts: col("datetime", na_allowed = false)], invariants = [nrow_between(min = 5, max = 50), ncol_between(min = 6, max = 6), monotonic(col = "id", direction = "asc")]); identical(contract_gen_df(c_gen, nrows = 10, seed = 99), contract_gen_df(c_gen, nrows = 10, seed = 99))|})
  in
  check "contract_gen_df with same seed is deterministic" (gen_repro_res = "true");

  let gen_pfa_res =
    Ast.Utils.value_to_string
      (eval_v {|c_pfa = contract(columns = [x: col("int", na_allowed = false, min = 10, max = 20)]); prop_for_all(contract_to_gen_spec(c_pfa, nrows = 5, na_prob = 0.0), \(df) nrow(df) == 5, n = 5)|})
  in
  check "contract_to_gen_spec works inside prop_for_all" (has_sub gen_pfa_res "PASS");

  check "contract_gen_df rejects unsatisfiable unique in_set"
    (match eval_v {|contract_gen_df(contract(columns = [g: col("string", na_allowed = false, in_set = ["a", "b"], unique = true)]), nrows = 5, na_prob = 0.0)|} with
     | VError e -> has_sub e.message "unique"
     | _ -> false);
  check "contract_gen_df rejects unsatisfiable unique int range"
    (match eval_v {|contract_gen_df(contract(columns = [i: col("int", na_allowed = false, min = 1, max = 2, unique = true)]), nrows = 5, na_prob = 0.0)|} with
     | VError e -> has_sub e.message "unique"
     | _ -> false);
  check "contract_gen_df rejects unsatisfiable unique bool"
    (match eval_v {|contract_gen_df(contract(columns = [b: col("bool", na_allowed = false, unique = true)]), nrows = 3, na_prob = 0.0)|} with
     | VError e -> has_sub e.message "unique"
     | _ -> false);
  check "contract_gen_df rejects nrows violating nrow_between"
    (match eval_v {|contract_gen_df(contract(columns = [x: col("int")], invariants = [nrow_between(min = 10)]), nrows = 5)|} with
     | VError e -> has_sub e.message "nrow_between"
     | _ -> false);
  check "contract_gen_df rejects ncols violating ncol_between"
    (match eval_v {|contract_gen_df(contract(columns = [x: col("int")], invariants = [ncol_between(min = 3)]), nrows = 5)|} with
     | VError e -> has_sub e.message "ncol_between"
     | _ -> false);

  (* ---- Stage 6b: static colcraft proofs (contract_proofs) ---- *)
  let proof_res =
    Ast.Utils.value_to_string
      (eval_v {|c_in = contract(columns = [id: col("int", na_allowed = false, unique = true), age: col("int", na_allowed = true)]); c_out = contract(columns = [id: col("int", na_allowed = false, unique = true), age: col("int", na_allowed = false)], invariants = [row_count_preserved(from = raw), monotonic(col = "id", direction = "asc")]); p_pr = pipeline { raw = node(command = 1, out_contract = c_in); clean = node(command = raw |> mutate($flag = 1) |> arrange($id), deps = [raw], out_contract = c_out) }; contract_proofs(p_pr)|})
  in
  check "contract_proofs proves row_count_preserved, monotonic, and inherited unique on pure colcraft chain"
    (has_sub proof_res "invariant:row_count_preserved:raw"
     && has_sub proof_res "invariant:monotonic:id"
     && has_sub proof_res "\"proven\""
     && has_sub proof_res "\"unproven\"");

  let proof_drop_na =
    Ast.Utils.value_to_string
      (eval_v {|c_d = contract(columns = [age: col("int", na_allowed = false)], invariants = [row_count_preserved(from = raw)]); p_d = pipeline { raw = node(command = 1); clean = node(command = raw |> drop_na($age), deps = [raw], out_contract = c_d) }; contract_proofs(p_d)|})
  in
  check "contract_proofs proves na_allowed=false after drop_na and leaves row_count_preserved unproven"
    (has_sub proof_drop_na "column:age:na_allowed"
     && has_sub proof_drop_na "\"proven\""
     && has_sub proof_drop_na "\"unproven\"");

  let proof_foreign =
    Ast.Utils.value_to_string
      (eval_v {|c_f = contract(columns = [x: col("int", na_allowed = false)]); p_f = pipeline { rnode = rn(command = <{ data.frame(x = 1) }>, out_contract = c_f) }; contract_proofs(p_f)|})
  in
  check "contract_proofs marks foreign R node claims as unproven"
    (has_sub proof_foreign "\"unproven\"" && not (has_sub proof_foreign "\"proven\""));

  let proof_replace_na =
    Ast.Utils.value_to_string
      (eval_v {|c_r = contract(columns = [age: col("int", na_allowed = false)], invariants = [row_count_preserved(from = raw)]); p_r = pipeline { raw = node(command = 1); clean = node(command = raw |> replace_na($age = 0), deps = [raw], out_contract = c_r) }; contract_proofs(p_r)|})
  in
  check "contract_proofs proves both na_allowed=false and row_count_preserved after replace_na"
    (has_sub proof_replace_na "\"proven\"" && not (has_sub proof_replace_na "\"unproven\""));

  (* ---- Cross-column predicate: col_compare ---- *)
  let cc_inv : contract = {
    c_name = None; c_columns = []; c_policy = PolicyStrict;
    c_invariants = [ InvColCompare { left = "lo"; op = "<="; right = "hi" } ];
  } in
  check "col_compare JSON round-trip"
    (match Contract.of_string (Contract.to_string cc_inv) with
     | Ok c2 -> c2.c_invariants = cc_inv.c_invariants
     | Error _ -> false);
  check "col_compare rejects invalid operator in JSON"
    (match Contract.of_string {|{"schema_version":"1.0","policy":"strict","columns":[],"invariants":[{"kind":"col_compare","left":"a","op":"===","right":"b"}]}|} with
     | Error msg -> has_sub msg "invalid op"
     | Ok _ -> false);
  check "invariant_check_name formats col_compare"
    (Contract.invariant_check_name (InvColCompare { left = "start"; op = "<="; right = "end" }) = "invariant:col_compare:start<=end");
  let cc_tbl_ok = Arrow_table.create [
    ("lo", Arrow_table.IntColumn [| Some 1; None; Some 9007199254740992 |]);
    ("hi", Arrow_table.IntColumn [| Some 2; Some 0; Some 9007199254740993 |]);
  ] 3 in
  check "col_compare passes with NA skipping and int64 precision"
    ((Contract.verify_table_full ~authority:"t_verified" cc_inv cc_tbl_ok).ver_status = "pass");
  let cc_tbl_bad = Arrow_table.create [
    ("lo", Arrow_table.IntColumn [| Some 1; Some 9007199254740993 |]);
    ("hi", Arrow_table.IntColumn [| Some 2; Some 9007199254740992 |]);
  ] 2 in
  let cc_bad_res = Contract.verify_table_full ~authority:"t_verified" cc_inv cc_tbl_bad in
  let cc_red_res = Contract.verify_table_full ~authority:"t_verified" ~redact_samples:true cc_inv cc_tbl_bad in
  check "col_compare fails with row sample and respects redact_samples"
    (cc_bad_res.ver_status = "fail"
     && List.exists (fun (e : Contract.check_entry) -> has_sub e.chk_message "row 2:") cc_bad_res.ver_checks
     && cc_red_res.ver_status = "fail"
     && List.exists (fun (e : Contract.check_entry) -> has_sub e.chk_message "samples redacted" && not (has_sub e.chk_message "9007199254740993")) cc_red_res.ver_checks);
  let cc_repl =
    Ast.Utils.value_to_string
      (eval_v {|df = to_dataframe([start: [1, 2], stop: [1, 3]]); contract_check(df, contract(invariants = [col_compare(left = "start", op = "<=", right = "stop")]))|})
  in
  check "col_compare works in contract_check"
    (has_sub cc_repl "\"pass\"" && has_sub cc_repl "invariant:col_compare:start<=stop");
  let c_cc_typo : contract = {
    c_name = None;
    c_columns = [
      { cc_name = "start"; cc_type = "int"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false };
      { cc_name = "stop"; cc_type = "int"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false };
    ];
    c_policy = PolicyStrict;
    c_invariants = [ InvColCompare { left = "start"; op = "<="; right = "end_typo" } ];
  } in
  let p_cc_typo = make_test_pipeline
    [("a", raw_node_expr)] [("a", [])] [("a", "R")] [("a", [])] [("a", Some c_cc_typo)]
  in
  check "schema_check flags col_compare column typo against out_contract"
    (List.exists (fun (d : Diagnostics.diagnostic) ->
       d.diag_error_class = Diagnostics.Contract_mismatch && has_sub d.diag_message "end_typo")
       (Schema_check.check_pipeline_schemas ~file:"test.t" p_cc_typo));
  check "contract_gen_df explicitly rejects col_compare"
    (match eval_v {|contract_gen_df(contract(columns = [a: col("int"), b: col("int")], invariants = [col_compare(left = "a", op = "<", right = "b")]), nrows = 5)|} with
     | VError e -> has_sub e.message "col_compare"
     | _ -> false);

  (* ---- Nix --proofs emission ---- *)
  let mono_out_c : contract = {
    c_name = None; c_columns = []; c_policy = PolicyStrict;
    c_invariants = [ InvMonotonic { col = "id"; direction = "asc" } ];
  } in
  let id_non_na_c : contract = {
    c_name = None;
    c_columns = [{ cc_name = "id"; cc_type = "int"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false }];
    c_policy = PolicyStrict;
    c_invariants = [];
  } in
  let p_nix_proof = make_test_pipeline
    [("raw", raw_node_expr); ("sorted", Ast.mk_expr (Ast.BinOp { op = Ast.Pipe; left = Ast.mk_expr (Ast.Var "raw"); right = Ast.mk_expr (Ast.Call { fn = Ast.mk_expr (Ast.Var "arrange"); args = [(None, Ast.mk_expr (Ast.ColumnRef "id"))] }) }))]
    [("raw", []); ("sorted", ["raw"])]
    [("raw", "R"); ("sorted", "T")]
    [("raw", []); ("sorted", [])]
    [("raw", Some id_non_na_c); ("sorted", Some mono_out_c)]
  in
  let nix_proof = Nix_emit_pipeline.emit_pipeline p_nix_proof in
  check "nix_emit_pipeline emits _contract_proofs.json and --proofs for proven T node only"
    (has_sub nix_proof "_contract_proofs.json"
     && has_sub nix_proof "--proofs _contract_proofs.json"
     && has_sub nix_proof "invariant:monotonic:id");

  (* Real Nix syntax check: nix-instantiate --parse on emitted pipeline with contracts + special chars *)
  let special_c : contract = {
    c_name = Some "s'p${e}";
    c_columns = [{ cc_name = "g"; cc_type = "string"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = Some ["a'b"; "${x}"; "c''d"]; cc_unique = false }];
    c_policy = PolicyStrict;
    c_invariants = [ InvRowCountPreserved { from_node = Some "raw" } ];
  } in
  let p_nix_parse = make_test_pipeline
    [("raw", raw_node_expr); ("clean", raw_node_expr)]
    [("raw", []); ("clean", ["raw"])]
    [("raw", "R"); ("clean", "Python")]
    [("raw", []); ("clean", [(Some "raw", special_c)])]
    [("raw", Some special_c); ("clean", Some special_c)]
  in
  let nix_parse_src = Nix_emit_pipeline.emit_pipeline p_nix_parse in
  let nix_tmp = Filename.temp_file "t_contract_parse" ".nix" in
  let oc = open_out nix_tmp in
  output_string oc nix_parse_src;
  close_out oc;
  let parse_rc = Sys.command (Printf.sprintf "nix-instantiate --parse %s >/dev/null 2>&1" (Filename.quote nix_tmp)) in
  (try Sys.remove nix_tmp with _ -> ());
  check "emitted Nix with contracts, ${...}, and '' escapes parses with nix-instantiate --parse"
    (parse_rc = 0);

  (* Regression tests for high/medium review findings *)
  check "scalar_to_string uses %.17g so 0.1+0.2 and 0.3 stay distinct in unique"
    (let tbl_f = Arrow_table.create [("x", Arrow_table.FloatColumn [| Some (0.1 +. 0.2); Some 0.3 |])] 2 in
     let c_f : contract = {
       c_name = None; c_policy = PolicyStrict; c_invariants = [];
       c_columns = [{ cc_name = "x"; cc_type = "double"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = true }];
     } in
     (Contract.verify_table ~authority:"t_verified" c_f tbl_f).ver_status = "pass");

  check "na_allowed = false flags NaN floats"
    (let tbl_n = Arrow_table.create [("x", Arrow_table.FloatColumn [| Some 1.0; Some Float.nan |])] 2 in
     let c_n : contract = {
       c_name = None; c_policy = PolicyStrict; c_invariants = [];
       c_columns = [{ cc_name = "x"; cc_type = "double"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false }];
     } in
     (Contract.verify_table ~authority:"t_verified" c_n tbl_n).ver_status = "fail");

  check "col_compare rejects incompatible date vs datetime comparison"
    (let tbl_t = Arrow_table.create [
       ("d", Arrow_table.DateColumn [| Some 19000 |]);
       ("ts", Arrow_table.DatetimeColumn ([| Some 1641081600_000_000L |], Some "UTC"));
     ] 1 in
     let c_t : contract = { c_name = None; c_columns = []; c_policy = PolicyStrict; c_invariants = [InvColCompare { left = "d"; op = "<"; right = "ts" }] } in
     let v_t = Contract.verify_table_full ~authority:"t_verified" c_t tbl_t in
     v_t.ver_status = "fail" && List.exists (fun (e : Contract.check_entry) -> has_sub e.chk_message "incompatible temporal") v_t.ver_checks);

  check "column_of_json rejects non-bool na_allowed and non-scalar in_set"
    (Result.is_error (Contract.of_string {|{"schema_version":"1.0","policy":"strict","columns":[{"name":"x","type":"int","na_allowed":"false"}],"invariants":[]}|})
     && Result.is_error (Contract.of_string {|{"schema_version":"1.0","policy":"strict","columns":[{"name":"x","type":"string","in_set":[["bad"]]}],"invariants":[]}|}));

  check "load_json_table does not silently turn bool in int column into NA"
    (let jt = Filename.temp_file "t_bool_int" ".json" in
     let oc = open_out jt in
     output_string oc {|[{"a":1},{"a":true}]|};
     close_out oc;
     let ok = match Contract.load_json_table jt with
       | Ok tbl -> (match Arrow_table.get_column tbl "a" with Some (Arrow_table.StringColumn _) -> true | _ -> false)
       | Error _ -> false
     in
     (try Sys.remove jt with _ -> ());
     ok);

  check "partial out_contract preserves undeclared inferred columns for downstream T nodes"
    (let partial_c : contract = {
       c_name = None; c_policy = PolicyStrict; c_invariants = [];
       c_columns = [{ cc_name = "a"; cc_type = "int"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false }];
     } in
     let src_e = Ast.mk_expr (Ast.Call { fn = Ast.mk_expr (Ast.Var "to_dataframe"); args = [(None, Ast.mk_expr (Ast.DictLit [("a", Ast.mk_expr (Ast.ListLit [(None, Ast.mk_expr (Ast.Value (Ast.VInt 1)))])); ("b", Ast.mk_expr (Ast.ListLit [(None, Ast.mk_expr (Ast.Value (Ast.VInt 2)))]))]))] }) in
     let use_b = Ast.mk_expr (Ast.BinOp { op = Ast.Pipe; left = Ast.mk_expr (Ast.Var "n1"); right = Ast.mk_expr (Ast.Call { fn = Ast.mk_expr (Ast.Var "select"); args = [(None, Ast.mk_expr (Ast.ColumnRef "b"))] }) }) in
     let p_part = make_test_pipeline [("n1", src_e); ("n2", use_b)] [("n1", []); ("n2", ["n1"])] [("n1", "T"); ("n2", "T")] [("n1", []); ("n2", [])] [("n1", Some partial_c); ("n2", None)] in
     let ds = Schema_check.check_pipeline_schemas ~file:"part.t" p_part in
     not (List.exists (fun (d : Diagnostics.diagnostic) -> has_sub d.diag_message "column `b`") ds));

  check "proof engine clears unique on fill/slice/slice_sample and rejects shadowed source"
    (let c_u : contract = {
       c_name = None; c_policy = PolicyStrict; c_invariants = [];
       c_columns = [{ cc_name = "id"; cc_type = "int"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = true }];
     } in
     let c_r : contract = { c_name = None; c_policy = PolicyStrict; c_columns = []; c_invariants = [InvRowCountPreserved { from_node = Some "raw" }] } in
     let fill_e = Ast.mk_expr (Ast.BinOp { op = Ast.Pipe; left = Ast.mk_expr (Ast.Var "raw"); right = Ast.mk_expr (Ast.Call { fn = Ast.mk_expr (Ast.Var "fill"); args = [(None, Ast.mk_expr (Ast.ColumnRef "id"))] }) }) in
     let slice_e = Ast.mk_expr (Ast.BinOp { op = Ast.Pipe; left = Ast.mk_expr (Ast.Var "raw"); right = Ast.mk_expr (Ast.Call { fn = Ast.mk_expr (Ast.Var "slice"); args = [(None, Ast.mk_expr (Ast.Value (Ast.VInt 1)))] }) }) in
     let shadow_e = Ast.mk_expr (Ast.Block [
       { Ast.loc = None; node = Ast.Assignment { name = "raw"; typ = None; expr = Ast.mk_expr (Ast.Value (Ast.VInt 1)) } };
       { Ast.loc = None; node = Ast.Expression (Ast.mk_expr (Ast.Var "raw")) };
     ]) in
     let unique_unproven items =
       List.exists (fun (it : Schema_check.proof_item) -> it.pi_claim = "column:id:unique" && it.pi_status = "unproven") items
     in
     let row_unproven items =
       List.exists (fun (it : Schema_check.proof_item) -> it.pi_claim = "invariant:row_count_preserved:raw" && it.pi_status = "unproven") items
     in
     unique_unproven (Schema_check.prove_contract_on_expr ~deps:["raw"] ~input_contracts:[("raw", c_u)] fill_e c_u)
     && unique_unproven (Schema_check.prove_contract_on_expr ~deps:["raw"] ~input_contracts:[("raw", c_u)] slice_e c_u)
     && row_unproven (Schema_check.prove_contract_on_expr ~deps:["raw"] ~input_contracts:[("raw", c_u)] shadow_e c_r));

  check "proof engine ignores non-strict upstream contracts"
    (let c_warn : contract = {
       c_name = None; c_policy = PolicyWarn; c_invariants = [];
       c_columns = [{ cc_name = "id"; cc_type = "int"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = true }];
     } in
     let c_out : contract = { c_warn with c_policy = PolicyStrict } in
     let pass_e = Ast.mk_expr (Ast.Var "raw") in
     List.for_all (fun (it : Schema_check.proof_item) -> it.pi_status = "unproven")
       (Schema_check.prove_contract_on_expr ~deps:["raw"] ~input_contracts:[("raw", c_warn)] pass_e c_out));

  let ev_partial =
    Contract.evidence_to_json ~proven_claims:["invariant:monotonic:id"] ~node:"s" ~inputs:[]
      ~out_contract:(Some mono_out_c)
      ~out_verification:(Some { Contract.ver_status = "pass"; ver_authority = "t_verified"; ver_checks = [{ Contract.chk_name = "column:id:type"; chk_passed = true; chk_message = "ok"; chk_expected = None; chk_actual = None }] })
      ~invariant_checks:[{ Contract.chk_name = "invariant:monotonic:id"; chk_passed = true; chk_message = "ok"; chk_expected = None; chk_actual = None }]
      ~policy:PolicyStrict
  in
  check "evidence_to_json keeps authority=t_verified when only a subset of checks is proven"
    (has_sub (Yojson.Safe.to_string ev_partial) "\"authority\":\"t_verified\""
     && has_sub (Yojson.Safe.to_string ev_partial) "\"proven_claims\"");

  (* ---- Live LSP contract_mismatch diagnostics ---- *)
  let lsp_bad_src = {|
c_out = contract(columns = [income: col("double", na_allowed = true)])
c_in = contract(columns = [income: col("double", na_allowed = false)])
p = pipeline {
  raw = rn(command = <{ data.frame(income = 1.0) }>, out_contract = c_out)
  fit = pyn(command = <{ raw }>, deps = [raw], in_contract = [raw: c_in])
}
|} in
  let lsp_diags = Lsp_support.static_diagnostics_of_text ~filename:"pipe.t" lsp_bad_src in
  check "LSP static_diagnostics_of_text flags NA contract_mismatch"
    (List.exists (fun (d : Diagnostics.diagnostic) ->
       d.diag_error_class = Diagnostics.Contract_mismatch && has_sub d.diag_message "income") lsp_diags);
  let lsp_ok_src = {|
c_ok = contract(columns = [income: col("double", na_allowed = false)])
p = pipeline {
  raw = rn(command = <{ data.frame(income = 1.0) }>, out_contract = c_ok)
  fit = pyn(command = <{ raw }>, deps = [raw], in_contract = [raw: c_ok])
}
|} in
  let lsp_ok_diags = Lsp_support.static_diagnostics_of_text ~filename:"pipe.t" lsp_ok_src in
  check "LSP static_diagnostics_of_text emits zero contract diagnostics when compatible"
    (not (List.exists (fun (d : Diagnostics.diagnostic) ->
       d.diag_error_class = Diagnostics.Contract_mismatch) lsp_ok_diags));
  let lsp_inv_src = {|
p = pipeline {
  raw = rn(command = <{ data.frame(a = 1, b = 2) }>, out_contract = contract(columns = [a: col("int"), b: col("int")], invariants = [col_compare(left = "a", op = "<=", right = "typo_col")]))
}
|} in
  let lsp_inv_diags = Lsp_support.static_diagnostics_of_text ~filename:"pipe.t" lsp_inv_src in
  check "LSP static_diagnostics_of_text flags inline col_compare column typo"
    (List.exists (fun (d : Diagnostics.diagnostic) ->
       d.diag_error_class = Diagnostics.Contract_mismatch && has_sub d.diag_message "typo_col") lsp_inv_diags);

  let c_mono_typo : contract = {
    c_name = None;
    c_columns = [{ cc_name = "date"; cc_type = "date"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false }];
    c_policy = PolicyStrict;
    c_invariants = [ InvMonotonic { col = "dte"; direction = "asc" } ];
  } in
  let p_mono_typo = make_test_pipeline
    [("a", raw_node_expr)] [("a", [])] [("a", "R")] [("a", [])] [("a", Some c_mono_typo)]
  in
  let diags_mono_typo = Schema_check.check_pipeline_schemas ~file:"test.t" p_mono_typo in
  check "schema_check flags monotonic column typo against out_contract"
    (List.exists (fun (d : Diagnostics.diagnostic) ->
       d.diag_error_class = Diagnostics.Contract_mismatch && has_sub d.diag_message "dte") diags_mono_typo);

  let stream_tmp = Filename.temp_file "t_ipc_stream" ".arrows" in
  let stream_tbl = Arrow_table.create [
    ("id", Arrow_table.IntColumn [| Some 1; Some 2; Some 3 |]);
    ("val", Arrow_table.FloatColumn [| Some 1.0; Some 2.5; Some 3.0 |]);
  ] 3 in
  (match Arrow_io.write_ipc_stream stream_tbl stream_tmp with
   | Error msg -> check ("Arrow IPC stream round-trip write failed: " ^ msg) false
   | Ok () ->
       let fmt_ok = Contract.detect_format stream_tmp = Ok "ipc_stream" in
       let c_stream : contract = {
         c_name = None;
         c_columns = [
           { cc_name = "id"; cc_type = "int"; cc_na_allowed = false; cc_min = Some 1.0; cc_max = None; cc_in_set = None; cc_unique = true };
           { cc_name = "val"; cc_type = "double"; cc_na_allowed = false; cc_min = None; cc_max = None; cc_in_set = None; cc_unique = false };
         ];
         c_policy = PolicyStrict;
         c_invariants = [ InvMonotonic { col = "id"; direction = "asc" } ];
       } in
       let verify_ok =
         match Contract.verify_contract_against_artifact ~authority:"t_verified" c_stream ~format:"auto" ~artifact:stream_tmp with
         | Ok (v, Some tbl) ->
             let vf = Contract.verify_table_full ~authority:"t_verified" c_stream tbl in
             v.ver_status = "pass" && vf.ver_status = "pass" && tbl.Arrow_table.nrows = 3
         | _ -> false
       in
       check "real Arrow IPC stream round-trip detects, reads, and verifies" (fmt_ok && verify_ok));
  (try Sys.remove stream_tmp with _ -> ());
  let ov_res =
    Ast.Utils.value_to_string
      (eval_v {|p = pipeline { a = node(command = 1, out_contract = contract(columns = [x: col("int")])); b = node(command = 2) }; pipeline_overview(p) |> pull($contract)|})
  in
  check "pipeline_overview contract column reports declared and NA"
    (has_sub ov_res "declared" && has_sub ov_res "NA");
  let ov_md_res =
    Ast.Utils.value_to_string
      (eval_v {|p = pipeline { a = node(command = 1, out_contract = contract(columns = [x: col("int")])); b = node(command = 2) }; pipeline_overview_markdown(p)|})
  in
  check "pipeline_overview_markdown includes contract column"
    (has_sub ov_md_res "| contract |" && has_sub ov_md_res "| declared |");

  (* Test helpers supplied by test_runner are intentionally exercised through env. *)
  let _ = eval_string_env in
  let _ = test in
  let _ = test_equal in
  ()
