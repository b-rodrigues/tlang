(* src/lsp_support.ml *)
(* Pure, testable LSP helpers: static diagnostics, quick-fix edits, pipeline
   binding discovery, and live artifact hover from _pipeline/ build logs and
   foreign_meta sidecars. *)

type text_edit = {
  start_line : int;
  start_char : int;
  end_line : int;
  end_char : int;
  new_text : string;
}

type quick_fix = {
  qf_title : string;
  qf_edits : text_edit list;
}

let hex_digit = function
  | '0'..'9' as c -> Some (Char.code c - Char.code '0')
  | 'a'..'f' as c -> Some (Char.code c - Char.code 'a' + 10)
  | 'A'..'F' as c -> Some (Char.code c - Char.code 'A' + 10)
  | _ -> None

let uri_to_file_path uri_str =
  let prefix = "file://" in
  let raw =
    if String.starts_with ~prefix uri_str then
      String.sub uri_str (String.length prefix) (String.length uri_str - String.length prefix)
    else uri_str
  in
  let buf = Buffer.create (String.length raw) in
  let n = String.length raw in
  let rec loop i =
    if i >= n then ()
    else if raw.[i] = '%' && i + 2 < n then
      (match hex_digit raw.[i + 1], hex_digit raw.[i + 2] with
       | Some hi, Some lo ->
           Buffer.add_char buf (Char.chr ((hi lsl 4) lor lo));
           loop (i + 3)
       | _ ->
           Buffer.add_char buf raw.[i];
           loop (i + 1))
    else begin
      Buffer.add_char buf raw.[i];
      loop (i + 1)
    end
  in
  loop 0;
  Buffer.contents buf

(* Count UTF-16 code units in [text] from byte [from_idx] up to byte [to_idx].
   LSP positions use UTF-16 code units: 1..3-byte UTF-8 sequences = 1 unit,
   4-byte UTF-8 sequences (supplementary planes) = 2 units (surrogate pair). *)
let utf16_len_between text from_idx to_idx =
  let units = ref 0 in
  let i = ref from_idx in
  while !i < to_idx do
    let b = Char.code text.[!i] in
    if b < 0x80 then begin
      incr units;
      incr i
    end else if b land 0xE0 = 0xC0 then begin
      incr units;
      i := !i + 2
    end else if b land 0xF0 = 0xE0 then begin
      incr units;
      i := !i + 3
    end else if b land 0xF8 = 0xF0 then begin
      units := !units + 2;
      i := !i + 4
    end else begin
      incr units;
      incr i
    end
  done;
  !units

(* Convert a byte offset in [text] into 0-based (line, UTF-16 character) for LSP. *)
let offset_to_line_char text offset =
  let n = min (max 0 offset) (String.length text) in
  let line = ref 0 in
  let line_start = ref 0 in
  for i = 0 to n - 1 do
    if text.[i] = '\n' then begin
      incr line;
      line_start := i + 1
    end
  done;
  (!line, utf16_len_between text !line_start n)

(* Pure AST extractor for literal contract(...) bindings and pipeline node
   contracts, enabling live LSP contract_mismatch diagnostics without evaluating
   arbitrary user code. *)
let lsp_contract_of_expr (env_contracts : (string * Ast.contract) list) (e : Ast.expr) : Ast.contract option =
  let parse_num (ne : Ast.expr) =
    match ne.Ast.node with
    | Ast.Value (Ast.VInt i) -> Some (float_of_int i)
    | Ast.Value (Ast.VFloat f) -> Some f
    | Ast.UnOp { op = Ast.Neg; operand = { node = Ast.Value (Ast.VInt i); _ } } -> Some (-. float_of_int i)
    | Ast.UnOp { op = Ast.Neg; operand = { node = Ast.Value (Ast.VFloat f); _ } } -> Some (-. f)
    | _ -> None
  in
  let parse_int (ne : Ast.expr) =
    match parse_num ne with
    | Some f when Float.is_finite f && Float.is_integer f -> Some (int_of_float f)
    | _ -> None
  in
  let parse_bool (be : Ast.expr) =
    match be.Ast.node with
    | Ast.Value (Ast.VBool b) -> Some b
    | _ -> None
  in
  let parse_str (se : Ast.expr) =
    match se.Ast.node with
    | Ast.Value (Ast.VString s) | Ast.Value (Ast.VSymbol s) | Ast.Var s -> Some (Ast.Utils.strip_dollar s)
    | _ -> None
  in
  let parse_col name (ce : Ast.expr) : Ast.column_contract option =
    match ce.Ast.node with
    | Ast.Call { fn = { node = Ast.Var "col"; _ }; args } ->
        let pos = List.filter_map (fun (k, v) -> if k = None then Some v else None) args in
        let named k = List.find_map (fun (ko, v) -> if ko = Some k then Some v else None) args in
        let ty_opt = match named "type" with Some t -> Some t | None -> List.nth_opt pos 0 in
        (match Option.bind ty_opt parse_str with
         | None -> None
         | Some raw_ty ->
             (match Contract.normalize_type raw_ty with
              | Error _ -> None
              | Ok cc_type ->
                  let cc_na_allowed = Option.value ~default:true (Option.bind (named "na_allowed") parse_bool) in
                  let cc_unique = Option.value ~default:false (Option.bind (named "unique") parse_bool) in
                  let cc_min = Option.bind (named "min") parse_num in
                  let cc_max = Option.bind (named "max") parse_num in
                  let cc_in_set =
                    match named "in_set" with
                    | Some { node = Ast.ListLit items; _ } ->
                        Some (List.filter_map (fun (_, v) ->
                          match v.Ast.node with
                          | Ast.Value (Ast.VString s) -> Some s
                          | Ast.Value (Ast.VInt i) -> Some (string_of_int i)
                          | Ast.Value (Ast.VFloat f) -> Some (Printf.sprintf "%.15g" f)
                          | Ast.Value (Ast.VBool b) -> Some (string_of_bool b)
                          | _ -> None) items)
                    | _ -> None
                  in
                  Some { Ast.cc_name = name; cc_type; cc_na_allowed; cc_min; cc_max; cc_in_set; cc_unique }))
    | _ -> None
  in
  let parse_inv (ie : Ast.expr) : Ast.contract_invariant option =
    match ie.Ast.node with
    | Ast.Call { fn = { node = Ast.Var kind; _ }; args } ->
        let pos = List.filter_map (fun (k, v) -> if k = None then Some v else None) args in
        let named k = List.find_map (fun (ko, v) -> if ko = Some k then Some v else None) args in
        let dep_opt idx =
          let expr_opt = match named "from" with Some x -> Some x | None -> List.nth_opt pos idx in
          Option.bind expr_opt parse_str
        in
        (match kind with
         | "row_count_preserved" -> Some (Ast.InvRowCountPreserved { from_node = dep_opt 0 })
         | "keys_subset_of" ->
             (match Option.bind (match named "col" with Some x -> Some x | None -> List.nth_opt pos 1) parse_str with
              | Some col -> Some (Ast.InvKeysSubsetOf { from_node = dep_opt 0; col })
              | None -> None)
         | "nrow_between" ->
             let min_rows = Option.bind (match named "min" with Some x -> Some x | None -> List.nth_opt pos 0) parse_int in
             let max_rows = Option.bind (match named "max" with Some x -> Some x | None -> List.nth_opt pos 1) parse_int in
             if min_rows = None && max_rows = None then None else Some (Ast.InvNrowBetween { min_rows; max_rows })
         | "ncol_between" ->
             let min_cols = Option.bind (match named "min" with Some x -> Some x | None -> List.nth_opt pos 0) parse_int in
             let max_cols = Option.bind (match named "max" with Some x -> Some x | None -> List.nth_opt pos 1) parse_int in
             if min_cols = None && max_cols = None then None else Some (Ast.InvNcolBetween { min_cols; max_cols })
         | "monotonic" ->
             let col_opt = Option.bind (match named "col" with Some x -> Some x | None -> List.nth_opt pos 0) parse_str in
             let dir = Option.value ~default:"asc" (Option.map String.lowercase_ascii (Option.bind (match named "direction" with Some x -> Some x | None -> List.nth_opt pos 1) parse_str)) in
             (match col_opt with
              | Some col when dir = "asc" || dir = "desc" -> Some (Ast.InvMonotonic { col; direction = dir })
              | _ -> None)
         | "col_compare" ->
             let l = Option.bind (match named "left" with Some x -> Some x | None -> List.nth_opt pos 0) parse_str in
             let o = Option.bind (match named "op" with Some x -> Some x | None -> List.nth_opt pos 1) parse_str in
             let r = Option.bind (match named "right" with Some x -> Some x | None -> List.nth_opt pos 2) parse_str in
             (match l, o, r with
              | Some left, Some (("==" | "!=" | "<" | "<=" | ">" | ">=") as op), Some right ->
                  Some (Ast.InvColCompare { left; op; right })
              | _ -> None)
         | _ -> None)
    | _ -> None
  in
  match e.Ast.node with
  | Ast.Var name -> List.assoc_opt name env_contracts
  | Ast.Call { fn = { node = Ast.Var "contract"; _ }; args } ->
      let named k = List.find_map (fun (ko, v) -> if ko = Some k then Some v else None) args in
      let c_columns =
        match named "columns" with
        | Some { node = Ast.ListLit items; _ } ->
            List.filter_map (fun (ko, v) ->
              match ko with
              | Some col_name -> parse_col (Ast.Utils.strip_dollar col_name) v
              | None -> None) items
        | Some { node = Ast.DictLit pairs; _ } ->
            List.filter_map (fun (col_name, v) ->
              parse_col (Ast.Utils.strip_dollar col_name) v) pairs
        | _ -> []
      in
      let c_invariants =
        match named "invariants" with
        | Some { node = Ast.ListLit items; _ } ->
            List.filter_map (fun (_, v) -> parse_inv v) items
        | _ -> []
      in
      let c_policy =
        match Option.bind (named "policy") parse_str with
        | Some ps -> (match Contract.policy_of_string ps with Ok p -> p | Error _ -> Ast.PolicyStrict)
        | None -> Ast.PolicyStrict
      in
      let c_name = Option.bind (named "name") parse_str in
      Some { Ast.c_name; c_columns; c_invariants; c_policy }
  | _ -> None

let contract_diagnostics_of_program ~filename (program : Ast.program) : Diagnostics.diagnostic list =
  let node_runtime = function
    | "rn" -> Some "R" | "pyn" -> Some "Python" | "jln" -> Some "Julia"
    | "qn" -> Some "Quarto" | "shn" -> Some "sh" | "node" -> Some "T"
    | _ -> None
  in
  let env_contracts = ref [] in
  let diags = ref [] in
  List.iter (fun (s : Ast.stmt) ->
    match s.Ast.node with
    | Ast.Assignment { name; expr; _ } ->
        (match lsp_contract_of_expr !env_contracts expr with
         | Some c -> env_contracts := (name, c) :: !env_contracts
         | None -> ());
        (match expr.Ast.node with
         | Ast.PipelineDef node_defs ->
             let exprs = ref [] and deps = ref [] and runtimes = ref [] in
             let in_cs = ref [] and out_cs = ref [] in
             List.iter (fun (nname, nexpr) ->
               let rt, nd, n_in, n_out, cmd_expr =
                 match nexpr.Ast.node with
                 | Ast.Call { fn = { node = Ast.Var ctor; _ }; args } when node_runtime ctor <> None ->
                     let default_rt = Option.value ~default:"T" (node_runtime ctor) in
                     let named k = List.find_map (fun (ko, v) -> if ko = Some k then Some v else None) args in
                     let rt =
                       match named "runtime" with
                       | Some { node = Ast.Value (Ast.VString r) | Ast.Value (Ast.VSymbol r) | Ast.Var r; _ } -> r
                       | _ -> default_rt
                     in
                     let nd =
                       match named "deps" with
                       | Some { node = Ast.ListLit items; _ } ->
                           List.filter_map (fun (_, v) ->
                             match v.Ast.node with
                             | Ast.Var d | Ast.Value (Ast.VSymbol d) | Ast.Value (Ast.VString d) -> Some d
                             | _ -> None) items
                       | _ -> []
                     in
                     let n_out = Option.bind (named "out_contract") (lsp_contract_of_expr !env_contracts) in
                     let n_in =
                       match named "in_contract" with
                       | Some { node = Ast.ListLit items; _ } ->
                           List.filter_map (fun (ko, v) ->
                             match lsp_contract_of_expr !env_contracts v with
                             | Some c -> Some (ko, c)
                             | None -> None) items
                       | Some { node = Ast.DictLit pairs; _ } ->
                           List.filter_map (fun (k, v) ->
                             match lsp_contract_of_expr !env_contracts v with
                             | Some c -> Some (Some k, c)
                             | None -> None) pairs
                       | Some other ->
                           (match lsp_contract_of_expr !env_contracts other with
                            | Some c -> [(None, c)]
                            | None -> [])
                       | None -> []
                     in
                     let cmd_expr = Option.value ~default:nexpr (named "command") in
                     (rt, nd, n_in, n_out, cmd_expr)
                 | _ -> ("T", [], [], None, nexpr)
               in
               exprs := (nname, cmd_expr) :: !exprs;
               deps := (nname, nd) :: !deps;
               runtimes := (nname, rt) :: !runtimes;
               in_cs := (nname, n_in) :: !in_cs;
               out_cs := (nname, n_out) :: !out_cs
             ) node_defs;
             let has_any_contract =
               List.exists (fun (_, cs) -> cs <> []) !in_cs
               || List.exists (fun (_, co) -> co <> None) !out_cs
             in
             if has_any_contract then begin
               let p : Ast.pipeline_result = {
                 p_nodes = [];
                 p_exprs = List.rev !exprs;
                 p_deps = List.rev !deps;
                 p_imports = [];
                 p_runtimes = List.rev !runtimes;
                 p_serializers = [];
                 p_deserializers = [];
                 p_env_vars = [];
                 p_args = [];
                 p_shells = [];
                 p_shell_args = [];
                 p_functions = [];
                 p_includes = [];
                 p_noops = [];
                 p_scripts = [];
                 p_explicit_deps = [];
                 p_node_diagnostics = [];
                 p_has_patterns = false;
                 p_patterns = [];
                 p_iterations = [];
                 p_flakes = [];
                 p_in_contracts = List.rev !in_cs;
                 p_out_contracts = List.rev !out_cs;
                 p_provenance = [];
               } in
               let cm_diags =
                 Schema_check.check_pipeline_schemas ~file:filename p
                 |> List.filter (fun (d : Diagnostics.diagnostic) ->
                      d.diag_error_class = Diagnostics.Contract_mismatch)
               in
               diags := !diags @ cm_diags
             end
         | _ -> ())
    | _ -> ()
  ) program;
  !diags

let static_diagnostics_of_program ~filename (program : Ast.program) : Diagnostics.diagnostic list =
  Check_utils.dead_inspect_diagnostics program filename
  @ Check_utils.read_log_string_diagnostics program filename
  @ contract_diagnostics_of_program ~filename program

let diagnostic_of_invalid_type_decl ~filename msg (pos : Lexing.position) : Diagnostics.diagnostic =
  let loc : Ast.source_location = {
    file = Some filename;
    line = pos.Lexing.pos_lnum;
    column = pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1;
  } in
  let err_info : Ast.error_info = {
    code = Ast.SyntaxError;
    message = msg;
    context = [];
    location = Some loc;
    na_count = 0;
  } in
  Diagnostics.of_verror ~file:filename err_info

let static_diagnostics_of_text ~filename text : Diagnostics.diagnostic list =
  let lexbuf = Lexing.from_string text in
  lexbuf.Lexing.lex_curr_p <- { lexbuf.Lexing.lex_curr_p with pos_fname = filename };
  try
    let program = Parser.program Lexer.token lexbuf in
    static_diagnostics_of_program ~filename program
  with
  | Ast.Invalid_type_declaration (msg, pos_opt) ->
      let pos =
        match pos_opt with
        | Some p -> p
        | None -> Lexing.lexeme_start_p lexbuf
      in
      [diagnostic_of_invalid_type_decl ~filename msg pos]
  | _ -> []

(* Collect variable names bound to pipelines in a parsed program so hover only
   treats `p.node` as a pipeline node when `p` is actually a pipeline binding. *)
let pipeline_bindings_of_program (program : Ast.program) : string list =
  let pipeline_producing_fns = [
    "build_pipeline"; "populate_pipeline"; "pipeline_copy"; "filter_node";
    "mutate_node"; "rename_node"; "select_node"; "arrange_node"; "expand_pipeline";
    "set_pipeline_global_options"; "union"; "difference"; "intersect"; "patch";
    "swap"; "rewire"; "prune"; "upstream_of"; "downstream_of"; "subgraph";
    "chain"; "parallel"; "meta_flatten";
  ] in
  let is_pipeline_expr (e : Ast.expr) =
    match e.Ast.node with
    | Ast.PipelineDef _ | Ast.PipelineOfDef _ -> true
    | Ast.Call { fn = { Ast.node = Ast.Var fn_name; _ }; _ } ->
        List.mem fn_name pipeline_producing_fns
    | _ -> false
  in
  let names = ref [] in
  List.iter (fun (s : Ast.stmt) ->
    match s.Ast.node with
    | Ast.Assignment { name; expr; _ } when is_pipeline_expr expr ->
        if not (List.mem name !names) then names := name :: !names
    | _ -> ()
  ) program;
  List.rev !names

let diag_overlaps_lines ~range_start_line ~range_end_line (d : Diagnostics.diagnostic) =
  match d.diag_line with
  | None -> true
  | Some l ->
      let l0 = max 0 (l - 1) in
      l0 >= range_start_line && l0 <= range_end_line

let quick_fixes_for_range ~text ~range_start_line ~range_end_line (diags : Diagnostics.diagnostic list) : quick_fix list =
  let seen = Hashtbl.create 8 in
  List.filter_map (fun (d : Diagnostics.diagnostic) ->
    if not (diag_overlaps_lines ~range_start_line ~range_end_line d) then None
    else
      match d.diag_suggested_fix with
      | Diagnostics.Replace_text { old_text; new_text; line; column; _ } ->
          let positions = Fix.replace_positions ~content:text ~old_text ~line ?column () in
          (match positions with
           | [] -> None
           | _ ->
               let title = Printf.sprintf "Replace '%s' with '%s'" old_text new_text in
               let key = Printf.sprintf "rt:%s:%s:%d" title (String.concat "," (List.map string_of_int positions)) (List.length positions) in
               if Hashtbl.mem seen key then None
               else begin
                 Hashtbl.add seen key ();
                 let m = String.length old_text in
                 let edits =
                   List.map (fun pos ->
                     let (sl, sc) = offset_to_line_char text pos in
                     let (el, ec) = offset_to_line_char text (pos + m) in
                     { start_line = sl; start_char = sc; end_line = el; end_char = ec; new_text }
                   ) positions
                 in
                 Some { qf_title = title; qf_edits = edits }
               end)
      | _ -> None
  ) diags

let is_ident_start = function
  | 'a'..'z' | 'A'..'Z' | '_' -> true
  | _ -> false

(* Check whether byte index [pos] in [line_text] is inside a string literal
   or after a `--` line comment. *)
let in_string_or_comment line_text pos =
  let n = min pos (String.length line_text) in
  let in_str = ref false in
  let in_comment = ref false in
  let i = ref 0 in
  while !i < n && not !in_comment do
    let c = line_text.[!i] in
    if !in_str then begin
      if c = '\\' && !i + 1 < n then i := !i + 2
      else begin
        if c = '"' then in_str := false;
        incr i
      end
    end else if c = '"' then begin
      in_str := true;
      incr i
    end else if c = '-' && !i + 1 < n && line_text.[!i + 1] = '-' then begin
      in_comment := true
    end else incr i
  done;
  !in_str || !in_comment

(* Extract (target, field) when cursor is on [field] in `target.field`,
   rejecting numeric literals (e.g. 1.5), comments, and string literals. *)
let extract_dot_member line_text character =
  let line_len = String.length line_text in
  if line_len = 0 then None
  else
    let clamped = max 0 (min character (line_len - 1)) in
    if in_string_or_comment line_text clamped then None
    else if not (Lexer.is_ident_char line_text.[clamped]) then None
    else
      let rec find_start idx =
        if idx < 0 || not (Lexer.is_ident_char line_text.[idx]) then idx + 1
        else find_start (idx - 1)
      in
      let rec find_end idx =
        if idx >= line_len || not (Lexer.is_ident_char line_text.[idx]) then idx
        else find_end (idx + 1)
      in
      let field_start = find_start clamped in
      let field_end = find_end clamped in
      if field_start < 2 || line_text.[field_start - 1] <> '.' then None
      else
        let target_end = field_start - 1 in
        if not (Lexer.is_ident_char line_text.[target_end - 1]) then None
        else
          let target_start = find_start (target_end - 1) in
          let target = String.sub line_text target_start (target_end - target_start) in
          let field = String.sub line_text field_start (field_end - field_start) in
          if not (is_ident_start target.[0]) || not (is_ident_start field.[0]) then None
          else Some (target, field)

let format_meta_lines meta_pairs =
  let lines = ref [] in
  let add s = lines := s :: !lines in
  (match Artifact_meta.assoc_str "kind" meta_pairs, Artifact_meta.assoc_str "task" meta_pairs with
   | Some k, Some t -> add (Printf.sprintf "- **Kind**: `%s` (`%s`)" k t)
   | Some k, None -> add (Printf.sprintf "- **Kind**: `%s`" k)
   | None, Some t -> add (Printf.sprintf "- **Task**: `%s`" t)
   | None, None -> ());
  (match Artifact_meta.assoc_str "method" meta_pairs with
   | Some m -> add (Printf.sprintf "- **Method**: `%s`" m)
   | None -> ());
  (match List.assoc_opt "n_obs" meta_pairs with
   | Some v ->
       (match Artifact_meta.json_to_int v with
        | Some n -> add (Printf.sprintf "- **Observations**: `%d`" n)
        | None -> ())
   | None -> ());
  (match List.assoc_opt "columns" meta_pairs with
   | Some (`List cols) ->
       let names = List.filter_map (function `String s -> Some s | _ -> None) cols in
       if names <> [] then
         let total = List.length names in
         let preview =
           if total <= 8 then String.concat ", " names
           else
             let rec take k acc = function
               | [] -> List.rev acc
               | _ when k <= 0 -> List.rev acc
               | x :: xs -> take (k - 1) (x :: acc) xs
             in
             String.concat ", " (take 8 [] names) ^ Printf.sprintf ", ... (+%d more)" (total - 8)
         in
         add (Printf.sprintf "- **Columns (%d)**: `%s`" total preview)
   | _ -> ());
  (match List.assoc_opt "metrics" meta_pairs with
   | Some (`Assoc ms) ->
       let parts =
         List.filter_map (fun (k, v) ->
           match Artifact_meta.json_to_float v with
           | Some f -> Some (Printf.sprintf "%s=%.4g" k f)
           | None -> None
         ) ms
       in
       if parts <> [] then
         add (Printf.sprintf "- **Metrics**: `%s`" (String.concat ", " parts))
   | _ -> ());
  List.rev !lines

let escape_inline_code s =
  let b = Buffer.create (String.length s) in
  String.iter (fun c ->
    match c with
    | '`' -> Buffer.add_char b '\''
    | '\n' | '\r' -> Buffer.add_char b ' '
    | c -> Buffer.add_char b c
  ) s;
  Buffer.contents b

let format_evidence_lines (ev_json : Yojson.Safe.t) : string list =
  match ev_json with
  | `Assoc pairs ->
      let status = Option.value ~default:"unknown" (Artifact_meta.assoc_str "status" pairs) in
      let authority = Artifact_meta.assoc_str "authority" pairs in
      let policy = Artifact_meta.assoc_str "policy" pairs in
      let total = ref 0 in
      let passed = ref 0 in
      let first_fail = ref None in
      let record_check = function
        | `Assoc cp ->
            incr total;
            let ok = match List.assoc_opt "passed" cp with Some (`Bool b) -> b | _ -> false in
            if ok then incr passed
            else if !first_fail = None then
              first_fail := Artifact_meta.assoc_str "message" cp
        | _ -> ()
      in
      let record_ver = function
        | `Assoc vp ->
            (match List.assoc_opt "checks" vp with
             | Some (`List cs) -> List.iter record_check cs
             | _ -> ())
        | _ -> ()
      in
      (match List.assoc_opt "inputs" pairs with
       | Some (`List ins) ->
           List.iter (function
             | `Assoc ip ->
                 (match List.assoc_opt "verification" ip with
                  | Some v -> record_ver v
                  | None -> ())
             | _ -> ()) ins
       | _ -> ());
      (match List.assoc_opt "output" pairs with
       | Some (`Assoc op) ->
           (match List.assoc_opt "verification" op with
            | Some v -> record_ver v
            | None -> ())
       | _ -> ());
      (match List.assoc_opt "invariants" pairs with
       | Some (`List invs) -> List.iter record_check invs
       | _ -> ());
      let details =
        let parts = ref [] in
        (match List.assoc_opt "trust" pairs with
         | Some (`Assoc tp) ->
             let rt = Artifact_meta.assoc_str "runtime" tp in
             let rv = Artifact_meta.assoc_str "runtime_version" tp in
             (match rt, rv with
              | Some r, Some v -> parts := (Printf.sprintf "via `%s %s`" r v) :: !parts
              | Some r, None -> parts := (Printf.sprintf "via `%s`" r) :: !parts
              | _ -> ())
         | _ -> ());
        (match authority with Some a -> parts := ("`" ^ a ^ "`") :: !parts | None -> ());
        (match policy with Some p -> parts := ("policy `" ^ p ^ "`") :: !parts | None -> ());
        if !total > 0 then
          parts := (Printf.sprintf "%d/%d checks passed" !passed !total) :: !parts;
        match List.rev !parts with
        | [] -> ""
        | ps -> " (" ^ String.concat ", " ps ^ ")"
      in
      let lines = [Printf.sprintf "- **Contract**: `%s`%s" status details] in
      (match !first_fail with
       | Some msg when status = "unverified" ->
           lines @ [Printf.sprintf "- **Contract Note**: `%s`" (escape_inline_code msg)]
       | Some msg -> lines @ [Printf.sprintf "- **Contract Failure**: `%s`" (escape_inline_code msg)]
       | None -> lines)
  | _ -> []

let artifact_hover_markdown ~file_path ~node_name : string option =
  let dir = Filename.dirname file_path in
  let parent = Filename.dirname dir in
  let candidate_dirs =
    if parent = dir then [Filename.concat dir "_pipeline"]
    else [Filename.concat dir "_pipeline"; Filename.concat parent "_pipeline"]
  in
  match List.find_map (fun d -> Artifact_meta.find_node_entry_in_dir ~pipeline_dir:d ~node_name) candidate_dirs with
  | None -> None
  | Some entry ->
      let status = Option.value ~default:"Unknown" (Artifact_meta.assoc_str "status" entry) in
      let runtime = Option.value ~default:"T" (Artifact_meta.assoc_str "runtime" entry) in
      let serializer = Option.value ~default:"default" (Artifact_meta.assoc_str "serializer" entry) in
      let klass = Artifact_meta.assoc_str "class" entry in
      let path = Artifact_meta.assoc_str "path" entry in
      let err_msg = Artifact_meta.assoc_str "error_message" entry in
      let lines = ref [
        Printf.sprintf "**Pipeline Node `%s`**" node_name;
        "";
        Printf.sprintf "- **Status**: `%s` | **Runtime**: `%s` | **Serializer**: `%s`" status runtime serializer;
      ] in
      (match klass with
       | Some c -> lines := !lines @ [Printf.sprintf "- **Class**: `%s`" c]
       | None -> ());
      (match err_msg with
       | Some m -> lines := !lines @ [Printf.sprintf "- **Error**: `%s`" (escape_inline_code m)]
       | None -> ());
      (match path with
       | Some p ->
           (match Artifact_meta.read_meta_assoc_of_artifact p with
            | Some mp -> lines := !lines @ format_meta_lines mp
            | None -> ());
           (match Artifact_meta.read_evidence_json_of_artifact p with
            | Some ev -> lines := !lines @ format_evidence_lines ev
            | None -> ())
       | None -> ());
      Some (String.concat "\n" !lines)
