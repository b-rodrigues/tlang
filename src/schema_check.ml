(* src/schema_check.ml *)
(* Static schema propagation and column reference validation for t check --schema (tier 2) *)

open Ast

(* A schema tracks column names with optional type information.
   Types are inferred from CSV headers and propagated through pipe chains. *)
type schema_col = { sc_name : string; sc_type : string option }
type schema = schema_col list

let schema_names (s : schema) : string list = List.map (fun c -> c.sc_name) s

let schema_has_col (col : string) (s : schema) : bool =
  List.exists (fun c -> c.sc_name = col) s

let schema_find_type (col : string) (s : schema) : string option =
  match List.find_opt (fun c -> c.sc_name = col) s with
  | Some c -> c.sc_type
  | None -> None

let make_schema ?(typed=[]) (cols : string list) : schema =
  List.map (fun name ->
    let sc_type = List.assoc_opt name typed in
    { sc_name = name; sc_type }
  ) cols

(* ---------- AST column reference extraction ---------- *)

(* Extract all column references from an AST expression.
   Handles ColumnRef ($col), DotAccess (df.col), and recursively
   enters lambdas, calls, binary ops, etc. *)
let rec extract_col_refs ?(param="row") expr =
  match expr.node with
  | ColumnRef field -> [field]
  | DotAccess { target = { node = Var p; _ }; field } when p = param -> [field]
  | DotAccess { target; _ } -> extract_col_refs ~param target
  | BinOp { left; right; _ } ->
      extract_col_refs ~param left @ extract_col_refs ~param right
  | BroadcastOp { left; right; _ } ->
      extract_col_refs ~param left @ extract_col_refs ~param right
  | UnOp { operand; _ } -> extract_col_refs ~param operand
  | Call { fn; args } ->
      extract_col_refs ~param fn @
      List.concat_map (fun (_, e) -> extract_col_refs ~param e) args
  | Lambda { params; body; _ } ->
      let inner_param = match params with p :: _ -> p | [] -> param in
      extract_col_refs ~param:inner_param body
  | IfElse { cond; then_; else_ } ->
      extract_col_refs ~param cond @
      extract_col_refs ~param then_ @
      extract_col_refs ~param else_
  | ListLit items -> List.concat_map (fun (_, e) -> extract_col_refs ~param e) items
  | DictLit pairs -> List.concat_map (fun (_, e) -> extract_col_refs ~param e) pairs
  | Value _ | Var _ | ShellExpr _ | RawCode _ -> []
  | Block stmts ->
      List.concat_map (fun s ->
        match s.node with
        | Expression e -> extract_col_refs ~param e
        | Assignment { expr; _ } | Reassignment { expr; _ } ->
            extract_col_refs ~param expr
        | _ -> []
      ) stmts
  | Match { scrutinee; cases } ->
      extract_col_refs ~param scrutinee @
      List.concat_map (fun (_, body) -> extract_col_refs ~param body) cases
  | _ -> []

(* ---------- read_csv path extraction ---------- *)

(* Try to extract the file path from a read_csv("path") call expression *)
let extract_read_csv_path expr =
  match expr.node with
  | Call { fn = { node = Var ("read_csv" | "t_read_csv"); _ }; args } ->
      (match args with
       | (_, { node = Value (VString path); _ }) :: _ -> Some path
       | _ -> None)
  | _ -> None

(* ---------- CSV schema reading with type inference ---------- *)

(* Strip quotes and whitespace from a CSV cell *)
let clean_csv_cell s =
  let s = String.trim s in
  if String.length s >= 2 && s.[0] = '"' && s.[String.length s - 1] = '"'
  then String.sub s 1 (String.length s - 2)
  else s

(* Split a CSV line into fields, respecting quoted strings that may contain commas.
   Does not handle escaped quotes within quoted fields. *)
let split_csv_line line =
  let buf = Buffer.create 64 in
  let cols = ref [] in
  let in_quotes = ref false in
  String.iter (fun c ->
    match c with
    | '"' -> in_quotes := not !in_quotes
    | ',' when not !in_quotes ->
        cols := Buffer.contents buf :: !cols;
        Buffer.clear buf
    | c -> Buffer.add_char buf c
  ) line;
  List.rev (Buffer.contents buf :: !cols)

(* Infer basic arrow type from a cell value string *)
let infer_type_from_cell value =
  let trimmed = String.trim value in
  try let _ = int_of_string trimmed in "int"
  with Failure _ ->
    try let _ = float_of_string trimmed in "double"
    with Failure _ -> "string"

(* Read the first line of a CSV file to extract column names (fast, no types).
   Kept for backward compatibility — prefer read_csv_schema for typed schemas. *)
let read_csv_header path =
  try
    let ic = open_in path in
    let line = input_line ic in
    close_in ic;
    let cols = split_csv_line line in
    Some (List.map clean_csv_cell cols)
  with _ -> None

(* Read CSV header + sample up to 5 data rows to infer column types.
   Peeks past empty/NA cells in the first row to find non-empty values per column.
   Fast (~ms) and doesn't require Nix. *)
let read_csv_schema path =
  try
    let ic = open_in path in
    Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
      let header_line = input_line ic in
      let header_cols = split_csv_line header_line |> List.map clean_csv_cell in
      let num_cols = List.length header_cols in
      if num_cols = 0 then Some []
      else begin
        let samples = Array.init num_cols (fun _ -> "") in
        let remaining = ref num_cols in
        let max_peek = 5 in
        (try
           for _row = 1 to max_peek do
             if !remaining = 0 then raise Exit;
             (match try Some (input_line ic) with End_of_file -> None with
              | None -> raise Exit
              | Some line ->
                  let vals = split_csv_line line |> List.map clean_csv_cell in
                  let n = min num_cols (List.length vals) in
                  for i = 0 to n - 1 do
                    if String.length samples.(i) = 0 then begin
                      let v = String.trim (List.nth vals i) in
                      if String.length v > 0 then begin
                        samples.(i) <- v;
                        decr remaining
                      end
                    end
                  done)
           done
         with Exit -> ());
        let cols = List.mapi (fun i name ->
          let sc_type =
            if String.length samples.(i) > 0
            then Some (infer_type_from_cell samples.(i))
            else None
          in
          { sc_name = name; sc_type }
        ) header_cols in
        Some cols
      end
    )
  with _ -> None

(* ---------- Foreign node schema hydration from _pipeline/ meta sidecars ---------- *)

let normalize_foreign_dtype raw =
  let s = String.lowercase_ascii (String.trim raw) in
  if s = "int" || s = "integer" || s = "int64" || s = "int32" || s = "int16" || s = "int8" || s = "long" then Some "int"
  else if s = "double" || s = "numeric" || s = "float" || s = "float64" || s = "float32" || s = "real" then Some "double"
  else if s = "character" || s = "string" || s = "str" || s = "object" || s = "utf8" || s = "factor" then Some "string"
  else if s = "logical" || s = "bool" || s = "boolean" then Some "bool"
  else if s = "datetime" || s = "timestamp" then Some "datetime"
  else if s = "date" then Some "date"
  else None

let schema_of_meta_json (json_str : string) : schema option =
  try
    match Yojson.Safe.from_string json_str with
    | `Assoc pairs ->
        let col_names =
          match List.assoc_opt "columns" pairs with
          | Some (`List items) -> Some items
          | _ ->
              (match List.assoc_opt "features" pairs with
               | Some (`List items) -> Some items
               | _ -> None)
        in
        let parsed_col_names =
          match col_names with
          | Some items ->
              List.filter_map (function
                | `String c when String.trim c <> "" -> Some (String.trim c)
                | _ -> None) items
          | None -> []
        in
        let dtypes =
          match List.assoc_opt "dtypes" pairs with
          | Some (`Assoc dt) ->
              List.filter_map (fun (k, v) ->
                match v with
                | `String t ->
                    (match normalize_foreign_dtype t with
                     | Some nt -> Some (k, nt)
                     | None -> None)
                | _ -> None
              ) dt
          | Some (`List dt_list) ->
              let rec zip acc names types =
                match names, types with
                | n :: ns, `String t :: ts ->
                    let acc' =
                      match normalize_foreign_dtype t with
                      | Some nt -> (n, nt) :: acc
                      | None -> acc
                    in
                    zip acc' ns ts
                | _ :: ns, _ :: ts -> zip acc ns ts
                | _ -> List.rev acc
              in
              zip [] parsed_col_names dt_list
          | _ -> []
        in
        if parsed_col_names <> [] then
          Some (List.map (fun name -> { sc_name = name; sc_type = List.assoc_opt name dtypes }) parsed_col_names)
        else
          (match List.assoc_opt "schema" pairs with
           | Some (`Assoc fields) ->
               let cols =
                 List.filter_map (fun (k, v) ->
                   let ty = match v with `String t -> normalize_foreign_dtype t | _ -> None in
                   if String.trim k <> "" then Some { sc_name = String.trim k; sc_type = ty } else None
                 ) fields
               in
               if cols <> [] then Some cols else None
           | _ -> None)
    | _ -> None
  with Yojson.Json_error _ -> None

let schema_of_artifact_path artifact_path =
  let from_meta =
    match Artifact_meta.meta_path_of_artifact artifact_path with
    | None -> None
    | Some mp ->
        (match Artifact_meta.read_small_file ~max_bytes:1048576 mp with
         | Some raw -> schema_of_meta_json raw
         | None -> None)
  in
  match from_meta with
  | Some _ -> from_meta
  | None ->
      if String.ends_with ~suffix:".csv" (String.lowercase_ascii artifact_path)
         && (try Sys.file_exists artifact_path with Sys_error _ -> false) then
        read_csv_schema artifact_path
      else None

let read_foreign_node_schema ~file ~node_name : schema option =
  let candidate_dirs =
    let dir = Filename.dirname file in
    let base = [Filename.concat dir "_pipeline"; "_pipeline"] in
    try
      let root = Builder_utils.get_project_root () in
      Filename.concat root "_pipeline" :: base
    with _ -> base
  in
  List.find_map (fun pdir ->
    match Artifact_meta.find_node_entry_in_dir ~pipeline_dir:pdir ~node_name with
    | None -> None
    | Some entry ->
        (match Artifact_meta.assoc_str "path" entry with
         | None -> None
         | Some art_path -> schema_of_artifact_path art_path)
  ) candidate_dirs

(* ---------- Schema inference for colcraft verbs ---------- *)

(* Determine the colcraft function being called in a pipe's right side *)
type verb =
  | Select
  | Filter
  | Mutate
  | Rename
  | Arrange
  | GroupBy
  | Summarize
  | Ungroup
  | Distinct
  | Slice
  | Count
  | DataSource
  | Other of string

let classify_verb expr =
  match expr.node with
  | Call { fn = { node = Var name; _ }; _ } ->
      (match name with
       | "select" -> Select
       | "filter" | "t_filter" -> Filter
       | "mutate" -> Mutate
       | "rename" -> Rename
       | "arrange" -> Arrange
       | "group_by" -> GroupBy
       | "summarize" -> Summarize
       | "ungroup" -> Ungroup
       | "distinct" -> Distinct
       | "slice" | "slice_min" | "slice_max" | "slice_sample" -> Slice
       | "count" -> Count
       | "read_csv" | "t_read_csv" -> DataSource
       | _ -> Other name)
  | _ -> Other "unknown"

(* Extract column names from a select() call's arguments *)
let extract_select_cols args =
  List.filter_map (fun (_, e) ->
    match e.node with
    | ColumnRef col -> Some col
    | _ -> None
  ) args

(* Extract the new column name and optionally its reported type from a mutate() arg.
   mutate(df, $new = expr) → Some ("new", expr_type)
   Detects as.TYPE() calls to propagate the target type.
   Best-effort: also treats a bare positional $col as a new column assignment,
   which may produce false positives on unusual mutate signatures. *)
let extract_mutate_new_cols args =
  let detect_coercion_type e =
    match e.node with
    | Call { fn = { node = Var fn_name; _ }; _ } ->
        (match fn_name with
         | "as.int" -> Some "int"
         | "as.double" | "as_numeric" -> Some "double"
         | "as.string" | "as_character" -> Some "string"
         | "as_logical" | "as_bool" -> Some "bool"
         | _ -> None)
    | Call { fn = { node = DotAccess { target = { node = Var "as"; _ }; field }; _ }; _ } ->
        (match field with
         | "int" -> Some "int"
         | "double" -> Some "double"
         | "string" -> Some "string"
         | "character" -> Some "string"
         | "logical" | "bool" -> Some "bool"
         | _ -> None)
    | _ -> None
  in
  List.filter_map (fun (name, e) ->
    let inferred_type = detect_coercion_type e in
    match name with
    | Some col -> Some (col, inferred_type)
    | None ->
        (match e.node with
         | ColumnRef col -> Some (col, None)
         | _ -> None)
  ) args

(* Infer types for summarize() aggregation columns.
   mean()/median() → double, n()/first()/last() → depends, others → None
   Returns the column name and its inferred type. *)
let extract_summarize_cols_with_types args =
  let detect_agg_type e =
    match e.node with
    | Call { fn = { node = Var fn_name; _ }; _ } ->
        (match fn_name with
         | "mean" | "median" | "sd" | "var" -> Some "double"
         | "n" | "n_distinct" | "first" | "last" -> Some "int"
         | "min" | "max" | "sum" -> None  (* depends on input type *)
         | _ -> None)
    | _ -> None
  in
  List.filter_map (fun (name, e) ->
    match name with
    | Some col -> Some (col, detect_agg_type e)
    | None -> None
  ) args

(* Infer the output schema of a node given its input schema and expression *)
let infer_output_schema input_schema expr =
  match classify_verb expr with
  | Select ->
      let cols = extract_select_cols
          (match expr.node with Call { args; _ } -> args | _ -> []) in
      if cols = [] then input_schema
      (* limitation: exclusion syntax (-$col, -c(...), and selections helpers like
         everything()/starts_with()) are not parsed — falls back to full input schema *)
      else List.map (fun c ->
        if schema_has_col c input_schema then
          { sc_name = c; sc_type = schema_find_type c input_schema }
        else
          { sc_name = c; sc_type = None }
      ) cols
  | Filter | Ungroup | Slice | Arrange | GroupBy | DataSource ->
      input_schema
  | Mutate ->
      let new_cols = extract_mutate_new_cols
          (match expr.node with Call { args; _ } -> args | _ -> []) in
      let new_col_names = List.map fst new_cols in
      let new_col_types = List.map (fun (n, t) -> (n, t)) new_cols in
      (* Remove any input cols being overwritten, then append new *)
      let old_cols = List.filter (fun c -> not (List.mem c.sc_name new_col_names)) input_schema in
      old_cols @ List.map (fun (name, t) -> { sc_name = name; sc_type = t }) new_col_types
  | Rename ->
      let args = match expr.node with Call { args; _ } -> args | _ -> [] in
      let mapping = List.filter_map (fun (name_opt, e) ->
        match name_opt, e.node with
        | Some new_name, ColumnRef old_name -> Some (old_name, new_name)
        | _ -> None
      ) args in
      if mapping = [] then input_schema
      else
        let old_names = List.map fst mapping in
        let preserved = List.filter (fun c -> not (List.mem c.sc_name old_names)) input_schema in
        let renamed = List.map (fun (old, new_) ->
          let sc_type = schema_find_type old input_schema in
          { sc_name = new_; sc_type }
        ) mapping in
        preserved @ renamed
  | Summarize ->
      let cols = extract_summarize_cols_with_types
          (match expr.node with Call { args; _ } -> args | _ -> []) in
      List.map (fun (name, t) -> { sc_name = name; sc_type = t }) cols
  | Distinct ->
      input_schema
  | Count ->
      (* approximation: real count() collapses to group-by columns + n.
         Keeping full input schema is overly permissive but safe. *)
      let named = extract_summarize_cols_with_types
          (match expr.node with Call { args; _ } -> args | _ -> []) in
      if named <> [] then
        List.map (fun (name, t) -> { sc_name = name; sc_type = t }) named
      else input_schema @ [{ sc_name = "n"; sc_type = Some "int" }]
  | Other _ ->
      (* Unknown function — schema is unknown *)
      []

(* ---------- Pipe analysis ---------- *)

(* Unwrap a pipe chain: raw |> filter(...) |> mutate(...)
   Returns the list of operations left-to-right *)
let rec unwrap_pipe expr =
  match expr.node with
  | BinOp { op = Pipe; left; right } ->
      unwrap_pipe left @ [right]
  | _ -> [expr]

(* Check if an expression looks like a read_csv call *)
let is_read_csv expr =
  Option.is_some (extract_read_csv_path expr)

(* Apply a single pipe-chain operation, advancing the schema.
   Skips Var references (data sources) since they don't transform the schema. *)
let apply_pipe_op schema op =
  match op.node with
  | Var _ -> schema
  | _ -> infer_output_schema schema op

(* ---------- Column reference validation ---------- *)

(* Extract the (old_name, new_name) mapping from a rename() call *)
let extract_rename_mapping expr =
  match classify_verb expr with
  | Rename ->
    (match expr.node with
     | Call { args; _ } ->
       List.filter_map (fun (name_opt, e) ->
         match name_opt, e.node with
         | Some new_name, ColumnRef old_name -> Some (old_name, new_name)
         | _ -> None
       ) args
     | _ -> [])
  | _ -> []

(* Validate that all column references in an expression exist in the schema *)
let validate_col_refs ~node_name ~(file : string option) ~schema ?(rename_mapping = []) expr =
  let refs = extract_col_refs expr in
  let seen = Hashtbl.create 8 in
  List.filter_map (fun col ->
    if Hashtbl.mem seen col then None
    else begin
      Hashtbl.add seen col ();
      if schema_has_col col schema then None
      else
        let suggested_fix = match List.assoc_opt col rename_mapping with
          | Some new_name ->
              let line = match expr.loc with Some l -> Some l.line | None -> None in
              (* structural rename, not a typo match — distance/uniqueness fields unused *)
              Diagnostics.make_rename_column_fix ~old_name:col ~new_name ~edit_distance:0 ~is_unique:true ~confidence:High ~target_node:node_name ?file ?line ()
          | None -> Diagnostics.no_fix
        in
        Some (Diagnostics.{
          diag_id = Diagnostics.gen_id ();
          diag_error_class = Schema_mismatch;
          diag_severity = Error;
          diag_phase = Schema;
          diag_node_id = Some node_name;
          diag_node_lang = None;
          diag_file = file;
          diag_line = (match expr.loc with Some l -> Some l.line | None -> None);
          diag_column = (match expr.loc with Some l -> Some l.column | None -> None);
          diag_end_line = None;
          diag_end_column = None;
          diag_message = Printf.sprintf "Column '%s' referenced in node '%s' not found in input schema [%s]"
            col node_name (String.concat ", " (schema_names schema));
          diag_expected = None;
          diag_actual = None;
          diag_caused_by = [];
          diag_suggested_fix = suggested_fix;
        })
    end
  ) refs

let schema_of_contract (c : contract) : schema =
  List.map (fun (col : column_contract) ->
    { sc_name = col.cc_name; sc_type = Some col.cc_type }
  ) c.c_columns

(* ---------- Main entry point ---------- *)

(* Check schemas for a pipeline. Returns Schema-phase diagnostics.
   [hydrate_foreign] (default false) opts into reading cached _pipeline/ meta
   sidecars for non-T (R/Python/Julia) nodes so default `t check --schema`
   remains strictly static and reproducible across dev and CI. *)
let check_pipeline_schemas ?(hydrate_foreign=false) ~(file : string) (p : pipeline_result) : Diagnostics.diagnostic list =
  let p_exprs = p.p_exprs in
  let p_deps = p.p_deps in
  let p_noops = p.p_noops in

  (* Topological order from deps *)
  let node_names = List.map fst p_exprs in
  let dep_of name =
    List.assoc_opt name p_deps
    |> Option.value ~default:[]
    |> List.filter (fun d -> List.mem d node_names)
  in

  (* Compute topological order *)
  let topo_order =
    let visited = Hashtbl.create 16 in
    let order = ref [] in
    let rec visit name =
      if not (Hashtbl.mem visited name) then begin
        Hashtbl.add visited name ();
        List.iter visit (dep_of name);
        order := name :: !order
      end
    in
    List.iter visit node_names;
    List.rev !order
  in

  (* Propagate schemas through the DAG *)
  let schemas : (string, schema) Hashtbl.t = Hashtbl.create 16 in
  let broken_nodes : (string, bool) Hashtbl.t = Hashtbl.create 16 in
  let diagnostics = ref [] in

  List.iter (fun name ->
    let is_noop = try List.assoc name p_noops with Not_found -> false in
    if is_noop then begin
      Hashtbl.add schemas name [];
      Hashtbl.add broken_nodes name false
    end else begin
      let expr = try List.assoc name p_exprs with Not_found -> mk_expr (Value (VNA NAGeneric)) in

      (* Determine if any dependency's schema was broken *)
      let dep_is_broken =
        List.exists (fun dep ->
          try Hashtbl.find broken_nodes dep with Not_found -> false
        ) (dep_of name)
      in

      (* Determine if the current node expression contains unrecognized verbs *)
      let ops = unwrap_pipe expr in
      let has_custom_verb = List.exists (fun op ->
        match op.node with
        | Var _ -> false
        | _ ->
            (match classify_verb op with
             | Other _ -> true
             | _ -> false)
      ) ops in

      let current_chain_broken = dep_is_broken || has_custom_verb in
      Hashtbl.add broken_nodes name current_chain_broken;

      (* First, try to read CSV header for root nodes *)
      let root_schema =
        if is_read_csv expr then
          match extract_read_csv_path expr with
          | Some path ->
              let dir = Filename.dirname file in
              let full_path = Filename.concat dir path in
              (match read_csv_schema full_path with
               | Some cols -> Some cols
               | None ->
                   let proj_schema =
                     try
                       let project_root = Builder_utils.get_project_root () in
                       let proj_path = Filename.concat project_root path in
                       read_csv_schema proj_path
                     with _ -> None
                   in
                   (match proj_schema with
                    | Some cols -> Some cols
                    | None ->
                        match read_csv_schema path with
                        | Some cols -> Some cols
                        | None -> None))
          | None -> None
        else None
      in

      (* Determine input schema from dependencies *)
      let input_schema = match dep_of name with
        | [] -> (match root_schema with Some s -> s | None -> [])
        | primary :: _ ->
            (* Use the schema of the primary dependency (the piped-from node) *)
            (try Hashtbl.find schemas primary with Not_found -> [])
      in
      (* Infer output schema; when static inference yields empty (e.g. a foreign
         R/Python/Julia node or custom verb), hydrate from _pipeline/ build-log
         meta sidecar so downstream T nodes still get column checks. *)
      let inferred_schema = match root_schema with
        | Some cols -> cols
        | None ->
            if List.length ops > 1 then
              List.fold_left apply_pipe_op input_schema ops
            else
              infer_output_schema input_schema expr
      in
      let node_runtime =
        match List.assoc_opt name p.p_runtimes with
        | Some r -> r
        | None -> "T"
      in
      let is_foreign_runtime =
        node_runtime = "R" || node_runtime = "Python" || node_runtime = "Julia"
      in
      let out_contract_schema =
        match List.assoc_opt name p.p_out_contracts with
        | Some (Some c) ->
            let s = schema_of_contract c in
            if s <> [] then Some s else None
        | _ -> None
      in
      (* If a native T node has both a statically inferred schema and an
         out_contract, verify that the declared contract agrees with what T
         inferred instead of silently discarding the inferred schema. *)
      (match out_contract_schema with
       | Some contract_cols when inferred_schema <> [] && not is_foreign_runtime ->
           List.iter (fun (col : schema_col) ->
             match List.find_opt (fun sc -> sc.sc_name = col.sc_name) inferred_schema with
             | None ->
                 diagnostics := (Diagnostics.{
                   diag_id = Diagnostics.gen_id ();
                   diag_error_class = Contract_mismatch;
                   diag_severity = Error;
                   diag_phase = Schema;
                   diag_node_id = Some name;
                   diag_node_lang = None;
                   diag_file = Some file;
                   diag_line = None;
                   diag_column = None;
                   diag_end_line = None;
                   diag_end_column = None;
                   diag_message = Printf.sprintf
                     "Node `%s` out_contract declares column `%s`, which is missing from its inferred schema (available: %s)."
                     name col.sc_name (String.concat ", " (schema_names inferred_schema));
                   diag_expected = None;
                   diag_actual = None;
                   diag_caused_by = [];
                   diag_suggested_fix = Diagnostics.no_fix;
                 } : Diagnostics.diagnostic) :: !diagnostics
             | Some sc ->
                 (match col.sc_type, sc.sc_type with
                  | Some expected_ty, Some actual_ty
                    when not (Contract.contract_type_matches ~expected:expected_ty ~actual:actual_ty) ->
                      diagnostics := (Diagnostics.{
                        diag_id = Diagnostics.gen_id ();
                        diag_error_class = Contract_mismatch;
                        diag_severity = Error;
                        diag_phase = Schema;
                        diag_node_id = Some name;
                        diag_node_lang = None;
                        diag_file = Some file;
                        diag_line = None;
                        diag_column = None;
                        diag_end_line = None;
                        diag_end_column = None;
                        diag_message = Printf.sprintf
                          "Node `%s` out_contract declares column `%s` as `%s`, but its inferred type is `%s`."
                          name col.sc_name expected_ty actual_ty;
                        diag_expected = Some expected_ty;
                        diag_actual = Some actual_ty;
                        diag_caused_by = [];
                        diag_suggested_fix = Diagnostics.no_fix;
                      } : Diagnostics.diagnostic) :: !diagnostics
                  | _ -> ())) contract_cols
       | _ -> ());
      (* Merge declared out_contract columns with inferred schema so a partial
         out_contract never hides undeclared columns downstream. Contract wins on types. *)
      let output_schema =
        match out_contract_schema with
        | Some cols ->
            Hashtbl.replace broken_nodes name false;
            if inferred_schema = [] || is_foreign_runtime then cols
            else
              let declared_names = List.map (fun c -> c.sc_name) cols in
              let extra = List.filter (fun c -> not (List.mem c.sc_name declared_names)) inferred_schema in
              cols @ extra
        | None ->
            if inferred_schema <> [] then inferred_schema
            else if hydrate_foreign && is_foreign_runtime then
              match read_foreign_node_schema ~file ~node_name:name with
              | Some foreign_cols ->
                  Hashtbl.replace broken_nodes name false;
                  foreign_cols
              | None -> []
            else []
      in

      (* Store the schema *)
      if output_schema <> [] then
        Hashtbl.add schemas name output_schema;

      (* Check for type mismatches between input and output schemas *)
      if input_schema <> [] && output_schema <> [] then begin
        let mismatches = List.filter_map (fun in_col ->
          match in_col.sc_type with
          | Some expected_type ->
              (match List.find_opt (fun out_col -> out_col.sc_name = in_col.sc_name) output_schema with
               | Some out_col ->
                   (match out_col.sc_type with
                    | Some actual_type when actual_type <> expected_type ->
                        Some (in_col.sc_name, expected_type, actual_type)
                    | _ -> None)
               | None -> None)
          | None -> None
        ) input_schema in
        List.iter (fun (col_name, expected_type, actual_type) ->
          diagnostics := (Diagnostics.{
            diag_id = Diagnostics.gen_id ();
            diag_error_class = Schema_mismatch;
            diag_severity = Warning;
            diag_phase = Schema;
            diag_node_id = Some name;
            diag_node_lang = None;
            diag_file = Some file;
            diag_line = (match expr.loc with Some l -> Some l.line | None -> None);
            diag_column = (match expr.loc with Some l -> Some l.column | None -> None);
            diag_end_line = None;
            diag_end_column = None;
            diag_message =
              Printf.sprintf "Column '%s' type changed from '%s' to '%s' in node '%s'"
                col_name expected_type actual_type name;
            diag_expected = Some expected_type;
            diag_actual = Some actual_type;
            diag_caused_by = [];
            diag_suggested_fix = Diagnostics.no_fix;
          } : Diagnostics.diagnostic) :: !diagnostics
        ) mismatches
      end;

      (* Validate column references in the expression, tracking intermediate
         schemas through pipe chains so that rename() |> select() works correctly. *)
      let all_refs = unwrap_pipe expr in
      let current_validation_schema = ref input_schema in
      (* Note: last_rename_mapping only covers the immediately preceding pipe op.
         A rename earlier in a longer chain (with intervening non-rename ops) will
         still emit a schema_mismatch error, but the suggested_fix will be NoFix
         since the mapping is lost.  The error detection is schema-based and always
         correct; only the automatic fix attachment is affected. *)
      let last_rename_mapping = ref [] in
      List.iter (fun op ->
        let validation_schema =
          if !current_validation_schema <> [] then !current_validation_schema
          else match dep_of name with
            | d :: _ -> (try Hashtbl.find schemas d with Not_found -> [])
            | [] -> []
        in
        if validation_schema <> [] then begin
          let errors = validate_col_refs ~node_name:name ~file:(Some file) ~schema:validation_schema ~rename_mapping:!last_rename_mapping op in
          diagnostics := errors @ !diagnostics
        end;
        last_rename_mapping := extract_rename_mapping op;
        current_validation_schema := apply_pipe_op !current_validation_schema op
      ) all_refs;

      (* Also validate formula variables if this is a lm() or similar call *)
      match expr.node with
      | Call { fn = { node = Var ("lm" | "predict" | "add_diagnostics" as fn_name); _ };
               args } ->
          (* Extract the formula argument *)
          let formula_arg = List.find_map (fun (_, e) ->
            match e.node with
            | BinOp { op = Formula; left; right } -> Some (left, right)
            | _ -> None
          ) args in
          (match formula_arg with
           | Some (lhs, rhs) ->
               let lhs_vars = extract_col_refs lhs in
               let rhs_vars = extract_col_refs rhs in
               let all_vars = lhs_vars @ rhs_vars in
               let validation_schema =
                 if input_schema <> [] then input_schema
                 else match dep_of name with
                   | d :: _ -> (try Hashtbl.find schemas d with Not_found -> [])
                   | [] -> []
               in
                if validation_schema <> [] then begin
                  let errors = List.filter_map (fun var ->
                    if not (schema_has_col var validation_schema) then
                      Some (Diagnostics.{
                        diag_id = Diagnostics.gen_id ();
                        diag_error_class = Schema_mismatch;
                        diag_severity = Error;
                        diag_phase = Schema;
                        diag_node_id = Some name;
                        diag_node_lang = None;
                        diag_file = Some file;
                        diag_line = (match expr.loc with Some l -> Some l.line | None -> None);
                        diag_column = (match expr.loc with Some l -> Some l.column | None -> None);
                        diag_end_line = None;
                        diag_end_column = None;
                        diag_message = Printf.sprintf "Formula variable '%s' in %s() not found in input schema [%s]"
                          var fn_name (String.concat ", " (schema_names validation_schema));
                        diag_expected = None;
                        diag_actual = None;
                        diag_caused_by = [];
                        diag_suggested_fix = Diagnostics.no_fix;
                      })
                    else None
                  ) all_vars in
                 diagnostics := errors @ !diagnostics
               end
           | None -> ())
      | _ -> ()
    end
  ) topo_order;

  (* -------------------- Node contract checks -------------------- *)
  let contract_diags = ref [] in
  let add_contract_diag node msg =
    contract_diags := (Diagnostics.{
      diag_id = Diagnostics.gen_id ();
      diag_error_class = Contract_mismatch;
      diag_severity = Error;
      diag_phase = Schema;
      diag_node_id = Some node;
      diag_node_lang = None;
      diag_file = Some file;
      diag_line = None;
      diag_column = None;
      diag_end_line = None;
      diag_end_column = None;
      diag_message = msg;
      diag_expected = None;
      diag_actual = None;
      diag_caused_by = [];
      diag_suggested_fix = Diagnostics.no_fix;
    } : Diagnostics.diagnostic) :: !contract_diags
  in
  List.iter (fun (name, in_contracts) ->
    if in_contracts <> [] then begin
      let deps = dep_of name in
      List.iter (fun (dep_opt, consumer) ->
        if consumer.c_invariants <> [] then
          add_contract_diag name
            (Printf.sprintf
               "Node `%s` has relational invariants inside `in_contract`, which are ignored at runtime. Put relational invariants on the producer's `out_contract` (or a separate contract without invariants for `in_contract`)."
               name);
        let producer_name =
          match dep_opt with
          | Some d -> Some d
          | None -> (match deps with d :: _ -> Some d | [] -> None)
        in
        match producer_name with
        | None ->
            add_contract_diag name
              (Printf.sprintf "Node `%s` declares an in_contract but has no upstream dependency to verify it against." name)
        | Some producer ->
            if not (List.mem producer node_names) then
              add_contract_diag name
                (Printf.sprintf "Node `%s` declares an in_contract for unknown node `%s`." name producer)
            else if not (List.mem producer deps) then
              add_contract_diag name
                (Printf.sprintf "Node `%s` declares an in_contract for `%s`, which is not a dependency of `%s`." name producer name)
            else
              match List.assoc_opt producer p.p_out_contracts with
              | Some (Some producer_contract) ->
                  let errors = Contract.check_entailment ~producer:producer_contract ~consumer in
                  List.iter (fun msg ->
                    add_contract_diag name
                      (Printf.sprintf "Contract mismatch between `%s` and `%s`: %s" producer name msg)) errors
              | _ ->
                  (match Hashtbl.find_opt schemas producer with
                   | Some inferred when inferred <> [] ->
                       List.iter (fun (req : column_contract) ->
                         match List.find_opt (fun sc -> sc.sc_name = req.cc_name) inferred with
                         | None ->
                             add_contract_diag name
                               (Printf.sprintf "Contract mismatch between `%s` and `%s`: required column `%s` is missing from `%s`'s inferred schema (available: %s)."
                                  producer name req.cc_name producer
                                  (String.concat ", " (schema_names inferred)))
                         | Some sc ->
                             (match sc.sc_type with
                              | Some actual_ty when not (Contract.contract_type_matches ~expected:req.cc_type ~actual:actual_ty) ->
                                  add_contract_diag name
                                    (Printf.sprintf "Contract mismatch between `%s` and `%s`: column `%s` infers as `%s`, consumer requires `%s`."
                                       producer name req.cc_name actual_ty req.cc_type)
                              | _ -> ())) consumer.c_columns
                   | _ -> ())
      ) in_contracts
    end
  ) p.p_in_contracts;
  (* Also validate that contract invariants name direct dependencies of the node
     and that monotonic(col = ...) names a column present in the declared contract. *)
  List.iter (fun (name, contract_opt) ->
    match contract_opt with
    | None -> ()
    | Some c ->
        let deps = dep_of name in
        let declared_cols = List.map (fun (cc : column_contract) -> cc.cc_name) c.c_columns in
        List.iter (function
          | InvRowCountPreserved { from_node = Some src }
          | InvKeysSubsetOf { from_node = Some src; _ } ->
              if not (List.mem src node_names) then
                add_contract_diag name
                  (Printf.sprintf "Contract invariant on node `%s` references unknown node `%s`." name src)
              else if not (List.mem src deps) then
                add_contract_diag name
                  (Printf.sprintf "Contract invariant on node `%s` references `%s`, which is not a direct dependency of `%s`." name src name)
          | InvMonotonic { col; _ } when declared_cols <> [] && not (List.mem col declared_cols) ->
              add_contract_diag name
                (Printf.sprintf "Contract invariant `monotonic` on node `%s` references column `%s`, which is not declared in `out_contract` columns [%s]."
                   name col (String.concat ", " declared_cols))
          | InvColCompare { left; op; right } when declared_cols <> [] ->
              if not (List.mem left declared_cols) then
                add_contract_diag name
                  (Printf.sprintf "Contract invariant `col_compare` (%s %s %s) on node `%s` references column `%s`, which is not declared in `out_contract` columns [%s]."
                     left op right name left (String.concat ", " declared_cols));
              if not (List.mem right declared_cols) then
                add_contract_diag name
                  (Printf.sprintf "Contract invariant `col_compare` (%s %s %s) on node `%s` references column `%s`, which is not declared in `out_contract` columns [%s]."
                     left op right name right (String.concat ", " declared_cols))
          | _ -> ()) c.c_invariants
  ) p.p_out_contracts;
  !contract_diags @ !diagnostics

(* ---------- Stage 6b: Static proofs for pure colcraft subsets ---------- *)

type proof_item = {
  pi_claim : string;
  pi_status : string;    (* "proven" | "unproven" *)
  pi_authority : string; (* "proven" | "t_verified" *)
  pi_reason : string;
}

type proof_state = {
  ps_row_src : string option;
  ps_non_na : string list;
  ps_unique : string list;
  ps_monotonic : (string * string) list; (* (col, "asc" | "desc") *)
  ps_known_cols : string list option;
}

let is_non_na_literal (e : Ast.expr) =
  match e.node with
  | Value (VInt _ | VBool _ | VString _ | VDate _ | VDatetime _) -> true
  | Value (VFloat f) -> not (Float.is_nan f)
  | _ -> false

let apply_rename_to_list mapping lst =
  List.map (fun col ->
    match List.find_opt (fun (old_n, _) -> old_n = col) mapping with
    | Some (_, new_n) -> new_n
    | None -> col) lst

let apply_rename_to_mono mapping lst =
  List.map (fun (col, dir) ->
    match List.find_opt (fun (old_n, _) -> old_n = col) mapping with
    | Some (_, new_n) -> (new_n, dir)
    | None -> (col, dir)) lst

let extract_col_name_opt (e : Ast.expr) =
  match e.node with
  | ColumnRef c -> Some c
  | Value (VString s) -> Some s
  | _ -> None

let extract_named_or_col_args args =
  List.concat_map (fun (k_opt, e) ->
    match k_opt with
    | Some k -> [(Utils.strip_dollar k, e)]
    | None ->
        (match e.node with
         | ListLit items ->
             List.filter_map (fun (lk, lv) ->
               match lk with
               | Some k -> Some (Utils.strip_dollar k, lv)
               | None -> None) items
         | _ -> [])) args

let is_true_arg = function
  | Some { node = Value (VBool true); _ } -> true
  | _ -> false

let step_proof_state (st : proof_state) (op : Ast.expr) : proof_state =
  match op.node with
  | Var _ -> st
  | Call { fn = { node = Var name; _ }; args } ->
      (match name with
       | "mutate" ->
           let new_cols = List.map fst (extract_mutate_new_cols args) in
           let known =
             match st.ps_known_cols with
             | Some ks -> Some (List.fold_left (fun acc c -> if List.mem c acc then acc else acc @ [c]) ks new_cols)
             | None -> None
           in
           { ps_row_src = st.ps_row_src;
             ps_non_na = List.filter (fun c -> not (List.mem c new_cols)) st.ps_non_na;
             ps_unique = List.filter (fun c -> not (List.mem c new_cols)) st.ps_unique;
             ps_monotonic = List.filter (fun (c, _) -> not (List.mem c new_cols)) st.ps_monotonic;
             ps_known_cols = known }
       | "rename" ->
           let mapping = extract_rename_mapping op in
           let known = Option.map (apply_rename_to_list mapping) st.ps_known_cols in
           { ps_row_src = st.ps_row_src;
             ps_non_na = apply_rename_to_list mapping st.ps_non_na;
             ps_unique = apply_rename_to_list mapping st.ps_unique;
             ps_monotonic = apply_rename_to_mono mapping st.ps_monotonic;
             ps_known_cols = known }
       | "select" ->
           let cols = extract_select_cols args in
           if cols = [] then
             { ps_row_src = st.ps_row_src; ps_non_na = []; ps_unique = []; ps_monotonic = []; ps_known_cols = None }
           else
             { ps_row_src = st.ps_row_src;
               ps_non_na = List.filter (fun c -> List.mem c cols) st.ps_non_na;
               ps_unique = List.filter (fun c -> List.mem c cols) st.ps_unique;
               ps_monotonic = List.filter (fun (c, _) -> List.mem c cols) st.ps_monotonic;
               ps_known_cols = Some cols }
       | "relocate" | "group_by" | "ungroup" -> st
       | "fill" -> { st with ps_unique = []; ps_monotonic = [] }
       | "replace_na" ->
           let pairs = extract_named_or_col_args args in
           let filled =
             List.filter_map (fun (k, rhs) -> if is_non_na_literal rhs then Some k else None) pairs
           in
           let non_na =
             List.fold_left (fun acc c -> if List.mem c acc then acc else c :: acc) st.ps_non_na filled
           in
           (* Replacing NA can introduce duplicate values, so drop filled cols from unique. *)
           let uniq = List.filter (fun c -> not (List.mem c filled)) st.ps_unique in
           let mono = List.filter (fun (c, _) -> not (List.mem c filled)) st.ps_monotonic in
           { st with ps_non_na = non_na; ps_unique = uniq; ps_monotonic = mono }
       | "drop_na" ->
           let cols = List.filter_map (fun (k, e) -> if k = None then extract_col_name_opt e else None) args in
           let added =
             if cols <> [] then cols
             else Option.value ~default:[] st.ps_known_cols
           in
           let non_na =
             List.fold_left (fun acc c -> if List.mem c acc then acc else c :: acc) st.ps_non_na added
           in
           { st with ps_row_src = None; ps_non_na = non_na }
       | "filter" | "t_filter" ->
           { st with ps_row_src = None }
       | "slice" ->
           { st with ps_row_src = None; ps_unique = []; ps_monotonic = [] }
       | "slice_min" | "slice_max" ->
           { st with ps_row_src = None; ps_monotonic = [] }
       | "slice_sample" ->
           { st with ps_row_src = None; ps_unique = []; ps_monotonic = [] }
       | "distinct" ->
           let pos_cols = List.filter_map (fun (k, e) -> if k = None then extract_col_name_opt e else None) args in
           let keep_all = is_true_arg (List.assoc_opt (Some ".keep_all") args) in
           let uniq =
             match pos_cols with
             | [c] -> [c]
             | _ -> st.ps_unique
           in
           let non_na =
             if keep_all || pos_cols = [] then st.ps_non_na
             else List.filter (fun c -> List.mem c pos_cols) st.ps_non_na
           in
           let known =
             if keep_all || pos_cols = [] then st.ps_known_cols
             else Some pos_cols
           in
           { ps_row_src = None; ps_non_na = non_na; ps_unique = uniq; ps_monotonic = []; ps_known_cols = known }
       | "arrange" ->
           let pos_args = List.filter_map (fun (k, e) -> if k = None then Some e else None) args in
           let mono =
             match pos_args with
             | [{ node = ColumnRef c; _ }] ->
                 if List.mem c st.ps_non_na then [(c, "asc")] else []
             | [{ node = Call { fn = { node = Var "desc"; _ }; args = [(_, { node = ColumnRef c; _ })] }; _ }] ->
                 if List.mem c st.ps_non_na then [(c, "desc")] else []
             | _ -> []
           in
           { st with ps_monotonic = mono }
       | _ ->
           { ps_row_src = None; ps_non_na = []; ps_unique = []; ps_monotonic = []; ps_known_cols = None })
  | _ ->
      { ps_row_src = None; ps_non_na = []; ps_unique = []; ps_monotonic = []; ps_known_cols = None }

let rec unwrap_trailing_expr_with_shadows (e : Ast.expr) =
  match e.node with
  | Block stmts ->
      let rev = List.rev stmts in
      (match rev with
       | { node = Expression inner; _ } :: earlier ->
           let shadowed =
             List.filter_map (fun (s : Ast.stmt) ->
               match s.node with
               | Assignment { name; _ } | Reassignment { name; _ } -> Some name
               | _ -> None) earlier
           in
           let (tail, inner_shadows) = unwrap_trailing_expr_with_shadows inner in
           (tail, shadowed @ inner_shadows)
       | _ -> (e, []))
  | _ -> (e, [])

let prove_contract_on_expr ~(deps : string list) ~(input_contracts : (string * contract) list)
    (expr : Ast.expr) (c : contract) : proof_item list =
  let (tail_expr, shadowed_names) = unwrap_trailing_expr_with_shadows expr in
  let chain = unwrap_pipe tail_expr in
  let start_src =
    match chain with
    | { node = Var v; _ } :: _ when not (List.mem v shadowed_names) -> Some v
    | _ -> None
  in
  let start_contract =
    match start_src with
    | Some s ->
        (match List.assoc_opt s input_contracts with
         (* Only strictly enforced upstream contracts are sound proof premises. *)
         | Some sc when sc.c_policy = PolicyStrict -> Some sc
         | _ -> None)
    | None -> None
  in
  let init_state =
    match start_contract with
    | Some sc ->
        { ps_row_src = start_src;
          ps_non_na = List.filter_map (fun (col : column_contract) -> if not col.cc_na_allowed then Some col.cc_name else None) sc.c_columns;
          ps_unique = List.filter_map (fun (col : column_contract) -> if col.cc_unique then Some col.cc_name else None) sc.c_columns;
          ps_monotonic = List.filter_map (function InvMonotonic { col; direction } -> Some (col, direction) | _ -> None) sc.c_invariants;
          ps_known_cols = (if sc.c_columns = [] then None else Some (List.map (fun (col : column_contract) -> col.cc_name) sc.c_columns)); }
    | None ->
        { ps_row_src = start_src; ps_non_na = []; ps_unique = []; ps_monotonic = []; ps_known_cols = None }
  in
  let final_state = List.fold_left step_proof_state init_state chain in
  let first_dep = match deps with d :: _ -> Some d | [] -> None in
  let col_proofs =
    List.concat_map (fun (col : column_contract) ->
      let na_item =
        if col.cc_na_allowed then []
        else if List.mem col.cc_name final_state.ps_non_na then
          [{ pi_claim = "column:" ^ col.cc_name ^ ":na_allowed";
             pi_status = "proven"; pi_authority = "proven";
             pi_reason = Printf.sprintf "Non-NA guarantee on `%s` is preserved/established by pure colcraft verbs." col.cc_name }]
        else
          [{ pi_claim = "column:" ^ col.cc_name ^ ":na_allowed";
             pi_status = "unproven"; pi_authority = "t_verified";
             pi_reason = Printf.sprintf "Cannot statically prove `%s` has no NA values." col.cc_name }]
      in
      let uniq_item =
        if not col.cc_unique then []
        else if List.mem col.cc_name final_state.ps_unique then
          [{ pi_claim = "column:" ^ col.cc_name ^ ":unique";
             pi_status = "proven"; pi_authority = "proven";
             pi_reason = Printf.sprintf "Uniqueness on `%s` is preserved/established by pure colcraft verbs." col.cc_name }]
        else
          [{ pi_claim = "column:" ^ col.cc_name ^ ":unique";
             pi_status = "unproven"; pi_authority = "t_verified";
             pi_reason = Printf.sprintf "Cannot statically prove `%s` values are unique." col.cc_name }]
      in
      na_item @ uniq_item
    ) c.c_columns
  in
  let inv_proofs =
    List.map (fun inv ->
      let claim = Contract.invariant_check_name inv in
      match inv with
      | InvRowCountPreserved { from_node } ->
          let target = match from_node with Some _ -> from_node | None -> first_dep in
          (match target, final_state.ps_row_src with
           | Some want, Some got when want = got ->
               { pi_claim = claim; pi_status = "proven"; pi_authority = "proven";
                 pi_reason = Printf.sprintf "All verbs from `%s` preserve row count." want }
           | _ ->
               { pi_claim = claim; pi_status = "unproven"; pi_authority = "t_verified";
                 pi_reason = "Pipe chain contains a verb that may change row count or starts from a different source." })
      | InvMonotonic { col; direction } ->
          (match List.assoc_opt col final_state.ps_monotonic with
           | Some got when got = direction ->
               { pi_claim = claim; pi_status = "proven"; pi_authority = "proven";
                 pi_reason = Printf.sprintf "Column `%s` is ordered (%s) by arrange() and preserved downstream." col direction }
           | _ ->
               { pi_claim = claim; pi_status = "unproven"; pi_authority = "t_verified";
                 pi_reason = Printf.sprintf "Cannot statically prove `%s` is monotonic (%s)." col direction })
      | InvKeysSubsetOf _ ->
          { pi_claim = claim; pi_status = "unproven"; pi_authority = "t_verified";
            pi_reason = "Static proof for keys_subset_of is not implemented; verified at runtime." }
      | InvNrowBetween _ ->
          { pi_claim = claim; pi_status = "unproven"; pi_authority = "t_verified";
            pi_reason = "Row-count bounds require runtime verification." }
      | InvNcolBetween _ ->
          { pi_claim = claim; pi_status = "unproven"; pi_authority = "t_verified";
            pi_reason = "Column-count bounds require runtime verification." }
      | InvColCompare _ ->
          { pi_claim = claim; pi_status = "unproven"; pi_authority = "t_verified";
            pi_reason = "Cross-column predicates require runtime verification." }
    ) c.c_invariants
  in
  col_proofs @ inv_proofs

let prove_pipeline_contracts (p : pipeline_result) : (string * proof_item list) list =
  let out_contract_of name =
    match List.assoc_opt name p.p_out_contracts with
    | Some c -> c
    | None -> None
  in
  let runtime_of name =
    match List.assoc_opt name p.p_runtimes with
    | Some r -> r
    | None -> "T"
  in
  let deps_of name =
    match List.assoc_opt name p.p_deps with
    | Some ds -> ds
    | None -> []
  in
  let producer_contracts =
    List.filter_map (fun (n, c_opt) ->
      match c_opt with Some c -> Some (n, c) | None -> None) p.p_out_contracts
  in
  List.filter_map (fun (name, expr) ->
    match out_contract_of name with
    | None -> None
    | Some c ->
        if runtime_of name <> "T" then
          Some (name, List.map (fun claim ->
            { pi_claim = claim; pi_status = "unproven"; pi_authority = "t_verified";
              pi_reason = Printf.sprintf "Node runtime is `%s`; static colcraft proofs apply only to T nodes." (runtime_of name) })
            (List.concat_map (fun (col : column_contract) ->
               (if not col.cc_na_allowed then ["column:" ^ col.cc_name ^ ":na_allowed"] else [])
               @ (if col.cc_unique then ["column:" ^ col.cc_name ^ ":unique"] else [])) c.c_columns
             @ List.map Contract.invariant_check_name c.c_invariants))
        else
          let deps = deps_of name in
          let in_contracts =
            match List.assoc_opt name p.p_in_contracts with
            | Some cs ->
                List.filter_map (fun (dep_opt, ic) ->
                  match dep_opt with
                  | Some d -> Some (d, ic)
                  | None -> (match deps with d :: _ -> Some (d, ic) | [] -> None)) cs
            | None -> []
          in
          let available_inputs =
            List.fold_left (fun acc (d, pc) ->
              if List.mem_assoc d acc then acc else (d, pc) :: acc) in_contracts producer_contracts
          in
          Some (name, prove_contract_on_expr ~deps ~input_contracts:available_inputs expr c)
  ) p.p_exprs
