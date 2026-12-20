(* src/eval.ml *)
(* Tree-walking evaluator for the T language — Phase 1 Alpha *)

open Ast

(* --- Error Construction Helpers --- *)

(** Create a structured error value *)
let rec desugar_nse_expr (expr : Ast.expr) : Ast.expr =
  let loc = expr.loc in
  match expr.node with
  | ColumnRef field ->
      (* $field → row.field *)
      Ast.mk_expr ?loc (DotAccess { target = Ast.mk_expr ?loc (Var "row"); field })
  | BinOp { op; left; right } ->
      (* Recursively transform both sides *)
      Ast.mk_expr ?loc (BinOp { op; left = desugar_nse_expr left; right = desugar_nse_expr right })
  | BroadcastOp { op; left; right } ->
      Ast.mk_expr ?loc (BroadcastOp { op; left = desugar_nse_expr left; right = desugar_nse_expr right })
  | UnOp { op; operand } ->
      Ast.mk_expr ?loc (UnOp { op; operand = desugar_nse_expr operand })
  | Call { fn; args } ->
      Ast.mk_expr ?loc (Call { fn = desugar_nse_expr fn; 
             args = List.map (fun (n, e) -> (n, desugar_nse_expr e)) args })
  | IfElse { cond; then_; else_ } ->
      Ast.mk_expr ?loc (IfElse { 
        cond = desugar_nse_expr cond;
        then_ = desugar_nse_expr then_;
        else_ = desugar_nse_expr else_ 
      })
  | Match { scrutinee; cases } ->
      Ast.mk_expr ?loc (Match {
        scrutinee = desugar_nse_expr scrutinee;
        cases = List.map (fun (pattern, body) -> (pattern, desugar_nse_expr body)) cases;
      })
  | ListLit items ->
      Ast.mk_expr ?loc (ListLit (List.map (fun (n, e) -> (n, desugar_nse_expr e)) items))
  | DictLit entries ->
      Ast.mk_expr ?loc (DictLit (List.map (fun (k, v) -> (k, desugar_nse_expr v)) entries))
  | DotAccess { target; field } ->
      Ast.mk_expr ?loc (DotAccess { target = desugar_nse_expr target; field })
  | Block stmts ->
      (* We need to desugar inside statements too *)
      Ast.mk_expr ?loc (Block (List.map desugar_nse_stmt stmts))
  | RawCode _ -> expr  (* Foreign code, opaque *)
  | Unquote e -> Ast.mk_expr ?loc (Unquote (desugar_nse_expr e))
  | UnquoteSplice e -> Ast.mk_expr ?loc (UnquoteSplice (desugar_nse_expr e))
  | _ -> expr

and desugar_nse_stmt stmt =
  let loc = stmt.loc in
  match stmt.node with
  | Expression e -> Ast.mk_stmt ?loc (Expression (desugar_nse_expr e))
  | Assignment { name; typ; expr } -> Ast.mk_stmt ?loc (Assignment { name; typ; expr = desugar_nse_expr expr })
  | Reassignment { name; expr } -> Ast.mk_stmt ?loc (Reassignment { name; expr = desugar_nse_expr expr })
  (* Type declarations hold static annotations only; nothing to desugar. *)
  | TypeDecl _ -> stmt
  | Import _ | ImportPackage _ | ImportFrom _ | ImportFileFrom _ -> stmt

let rec expr_uses_named_scope_fields fields (expr : Ast.expr) : bool =
  let uses_var name = List.mem name fields in
  match expr.node with
  | Var name -> uses_var name
  | ColumnRef _ -> false
  | BinOp { left; right; _ } | BroadcastOp { left; right; _ } ->
      expr_uses_named_scope_fields fields left || expr_uses_named_scope_fields fields right
  | UnOp { operand; _ } -> expr_uses_named_scope_fields fields operand
  | Call { fn; args } ->
      expr_uses_named_scope_fields fields fn
      || List.exists (fun (_, arg) -> expr_uses_named_scope_fields fields arg) args
  | IfElse { cond; then_; else_ } ->
      expr_uses_named_scope_fields fields cond
      || expr_uses_named_scope_fields fields then_
      || expr_uses_named_scope_fields fields else_
  | Match { scrutinee; cases } ->
      expr_uses_named_scope_fields fields scrutinee
      || List.exists (fun (_, body) -> expr_uses_named_scope_fields fields body) cases
  | ListLit items ->
      List.exists (fun (_, item) -> expr_uses_named_scope_fields fields item) items
  | DictLit pairs ->
      List.exists (fun (_, value) -> expr_uses_named_scope_fields fields value) pairs
  | DotAccess { target; _ } -> expr_uses_named_scope_fields fields target
  | Block stmts ->
      List.exists (fun stmt ->
        match stmt.node with
        | Expression e -> expr_uses_named_scope_fields fields e
        | Assignment { expr; _ } | Reassignment { expr; _ } ->
            expr_uses_named_scope_fields fields expr
        (* Static annotations never reference row scopes. *)
        | TypeDecl _ -> false
        | Import _ | ImportPackage _ | ImportFrom _ | ImportFileFrom _ -> false
      ) stmts
  | Lambda _ | Value _ | RawCode _ | ShellExpr _ -> false
  | Unquote e | UnquoteSplice e -> expr_uses_named_scope_fields fields e
  | PipelineDef _ | PipelineOfDef _ | IntentDef _ -> false

(** Rewrite bare field names from a scoped predicate to [root.field], while
    leaving all other variables unchanged.

    [root] is the record variable to target (for example ["node"]) and
    [fields] lists the bare names that should be rewritten. For example,
    with [root = "node"] and [fields = ["name"; "diagnostics"]],
    [name == "x"] becomes [node.name == "x"]. *)
let rec desugar_named_scope_expr ~root ~fields (expr : Ast.expr) : Ast.expr =
  let loc = expr.loc in
  let wrap_field name =
    Ast.mk_expr ?loc (DotAccess { target = Ast.mk_expr ?loc (Var root); field = name })
  in
  match expr.node with
  | Var name when List.mem name fields -> wrap_field name
  | Var _ -> expr (* Non-scoped variable or other identifier — preserve unchanged (exhaustive fallback) *)
  | BinOp { op; left; right } ->
      Ast.mk_expr ?loc
        (BinOp {
           op;
           left = desugar_named_scope_expr ~root ~fields left;
           right = desugar_named_scope_expr ~root ~fields right;
         })
  | BroadcastOp { op; left; right } ->
      Ast.mk_expr ?loc
        (BroadcastOp {
           op;
           left = desugar_named_scope_expr ~root ~fields left;
           right = desugar_named_scope_expr ~root ~fields right;
         })
  | UnOp { op; operand } ->
      Ast.mk_expr ?loc
        (UnOp { op; operand = desugar_named_scope_expr ~root ~fields operand })
  | Call { fn; args } ->
      Ast.mk_expr ?loc
        (Call {
           fn = desugar_named_scope_expr ~root ~fields fn;
           args =
             List.map
               (fun (name, arg) -> (name, desugar_named_scope_expr ~root ~fields arg))
               args;
         })
  | IfElse { cond; then_; else_ } ->
      Ast.mk_expr ?loc
        (IfElse {
           cond = desugar_named_scope_expr ~root ~fields cond;
           then_ = desugar_named_scope_expr ~root ~fields then_;
           else_ = desugar_named_scope_expr ~root ~fields else_;
         })
  | Match { scrutinee; cases } ->
      Ast.mk_expr ?loc
        (Match {
           scrutinee = desugar_named_scope_expr ~root ~fields scrutinee;
           cases =
             List.map
               (fun (pattern, body) -> (pattern, desugar_named_scope_expr ~root ~fields body))
               cases;
         })
  | ListLit items ->
      Ast.mk_expr ?loc
        (ListLit
           (List.map
              (fun (name, item) -> (name, desugar_named_scope_expr ~root ~fields item))
              items))
  | DictLit entries ->
      Ast.mk_expr ?loc
        (DictLit
           (List.map
              (fun (key, value) -> (key, desugar_named_scope_expr ~root ~fields value))
              entries))
  | DotAccess { target; field } ->
      Ast.mk_expr ?loc
        (DotAccess { target = desugar_named_scope_expr ~root ~fields target; field })
  | Block stmts ->
      Ast.mk_expr ?loc
        (Block
           (List.map
              (fun stmt ->
                let stmt_loc = stmt.loc in
                match stmt.node with
                | Expression e ->
                    Ast.mk_stmt ?loc:stmt_loc
                      (Expression (desugar_named_scope_expr ~root ~fields e))
                | Assignment { name; typ; expr } ->
                    Ast.mk_stmt ?loc:stmt_loc
                      (Assignment {
                         name;
                         typ;
                         expr = desugar_named_scope_expr ~root ~fields expr;
                       })
                | Reassignment { name; expr } ->
                    Ast.mk_stmt ?loc:stmt_loc
                      (Reassignment {
                         name;
                         expr = desugar_named_scope_expr ~root ~fields expr;
                       })
                (* Static annotations need no scope rewrite. *)
                | TypeDecl _ -> stmt
                | Import _ | ImportPackage _ | ImportFrom _ | ImportFileFrom _ -> stmt)
              stmts))
  | Unquote e ->
      Ast.mk_expr ?loc (Unquote (desugar_named_scope_expr ~root ~fields e))
  | UnquoteSplice e ->
      Ast.mk_expr ?loc (UnquoteSplice (desugar_named_scope_expr ~root ~fields e))
  | Lambda _ | Value _ | RawCode _ | ShellExpr _ | ColumnRef _ | PipelineDef _ | PipelineOfDef _ | IntentDef _ ->
      expr

(** Field names exposed on read-pipeline node records and available for
    concise NSE predicate auto-wrapping in [which_nodes].

    This is an alias to the canonical definition in {!Ast.Utils} to avoid
    drift between the evaluator and the pipeline package. *)
let node_record_scope_fields = Ast.Utils.node_record_scope_fields

(** Global flag to control warning output (e.g., for tests) *)
let show_warnings = ref true

(** Global warning accumulator — captures warnings emitted outside pipeline eval
    (e.g. during standalone `t run` in Nix builds). *)
let global_warnings : Ast.node_warning list ref = ref []

(** Default warning emitter — accumulates warnings in the global list so they
    can be flushed to `$out/warnings` after a standalone script run. *)
let default_warning_emitter warning =
  global_warnings := warning :: !global_warnings

let current_node_warning_emitter : (Ast.node_warning -> unit) option ref = ref (Some default_warning_emitter)

(** Diagnostics from the most recently evaluated pipeline.  Used by [cmd_run]
    to flush warnings to [$out/warnings] during Nix builds. *)
let last_node_diagnostics : (string * Ast.node_diagnostics) list ref = ref []
let last_pipeline_exprs : (string * Ast.expr) list option ref = ref None
let last_evaluated_node_name : string option ref = ref None
let current_node_suppression_requested = ref false

(** Flag to signal that we are inside a pipeline block construction.
    Functions like fetchurl check this to decide whether to create
    a VNode (pipeline mode) or execute immediately (REPL mode). *)
let pipeline_construction_mode = ref false

let request_warning_suppression () =
  current_node_suppression_requested := true

let emit_node_warning warning =
  match !current_node_warning_emitter with
  | Some emit -> emit warning
  | None -> ()

(** Temporarily capture structured node warnings emitted while evaluating [f].
    Restores the previous emitter even if [f] raises. *)
let capture_node_warnings f =
  let warnings = ref [] in
  current_node_suppression_requested := false;
  let previous = !current_node_warning_emitter in
  current_node_warning_emitter :=
    Some (fun warning -> warnings := warning :: !warnings);
  Fun.protect
    (fun () ->
      let value = f () in
      (value, List.rev !warnings))
    ~finally:(fun () -> current_node_warning_emitter := previous)

let source_location ?file pos : Ast.source_location =
  {
    file;
    line = pos.Lexing.pos_lnum;
    column = max 1 (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1);
  }

let attach_location location value =
  match value, location with
  | VError err, Some loc when err.location = None -> VError { err with location = Some loc }
  | _ -> value

let attach_expr_location (expr : Ast.expr) value =
  attach_location expr.loc value

let strip_dollar_prefix s =
  if String.length s <= 1 then
    s
  else if s.[0] = '$' then
    String.sub s 1 (String.length s - 1)
  else
    s

let take_prefix n xs =
  List.filteri (fun i _ -> i < n) xs

let drop_prefix n xs =
  List.filteri (fun i _ -> i >= n) xs

let attach_stmt_location (stmt : Ast.stmt) value =
  attach_location stmt.loc value

let pipeline_error_message ~node_name ~detail =
  let prefix = Printf.sprintf "Pipeline node `%s` failed" node_name in
  if String.starts_with ~prefix detail then detail
  else prefix ^ ": " ^ detail

let annotate_pipeline_error ?runtime node_name = function
  | VError err ->
      let context = match runtime with
        | Some r -> if List.mem_assoc "runtime" err.context then err.context else ("runtime", VString r) :: err.context
        | None -> err.context
      in
      VError { err with message = pipeline_error_message ~node_name ~detail:err.message; context }
  | value -> value

(** Parse error text shaped like ["Function `name` ..."] and return the
    extracted function name. Returns [fallback] when no such fragment exists. *)
let extract_function_name_from_error fallback message =
  let prefix = "Function `" in
  let prefix_len = String.length prefix in
  let len = String.length message in
  let rec find idx =
    if idx + prefix_len > len then fallback
    else if String.sub message idx prefix_len = prefix then
      let start = idx + prefix_len in
      match String.index_from_opt message start '`' with
      | Some stop when stop > start -> String.sub message start (stop - start)
      | _ -> fallback
    else find (idx + 1)
  in
  find 0

(** Convert a node value into structured node-error metadata when it is a [VError]. *)
let node_error_of_value node_name = function
  | VError err ->
      Some {
        Ast.ne_kind = Ast.Utils.error_code_to_string err.code;
        ne_fn = extract_function_name_from_error node_name err.message;
        ne_message = err.message;
        ne_na_count = err.na_count;
      }
  | _ -> None

(** Inherit a warning from a dependency and mark its source as upstream.
    If the warning was already upstream, its original source is preserved
    to maintain the full provenance of the issue. *)
let inherit_warning dep_name warning =
  let inherited_source =
    match warning.Ast.nw_source with
    | Ast.WarningOwn -> Ast.WarningUpstream dep_name
    | Ast.WarningUpstream origin -> Ast.WarningUpstream origin
  in
  { warning with Ast.nw_source = inherited_source }

(** Remove duplicate warnings from a list.
    Duplicates are identified by comparing all structural fields (kind, function,
    NA count, affected indices, message, and source). Only the first occurrence
     of any distinct warning is retained to keep diagnostics reports concise. *)
let dedupe_warnings warnings =
  let seen = Hashtbl.create (List.length warnings) in
  let warning_dedup_key warning =
    let source_key =
      match warning.Ast.nw_source with
      | Ast.WarningOwn -> "own"
      | Ast.WarningUpstream node -> "upstream:" ^ node
    in
    (* Use a record-like string representation for the key to ensure uniqueness *)
    Printf.sprintf "k:%s|f:%s|n:%d|i:%s|m:%s|s:%s"
      warning.Ast.nw_kind
      warning.Ast.nw_fn
      warning.Ast.nw_na_count
      (String.concat "," (List.map string_of_int warning.Ast.nw_na_indices))
      warning.Ast.nw_message
      source_key
  in
  warnings
  |> List.fold_left (fun acc warning ->
       let key = warning_dedup_key warning in
       if Hashtbl.mem seen key then acc
       else begin
         Hashtbl.add seen key ();
         warning :: acc
       end
     ) []
  |> List.rev

(** Build the diagnostics for a node by combining freshly emitted warnings,
    inherited dependency warnings, and structured error metadata derived from
    the node value when it is a [VError]. *)
let build_node_diagnostics node_name node_deps own_warnings diagnostics_so_far value =
  let upstream_warnings =
    node_deps
    |> List.concat_map (fun dep_name ->
         match List.assoc_opt dep_name diagnostics_so_far with
         | Some diagnostics ->
             List.map (inherit_warning dep_name) diagnostics.Ast.nd_warnings
         | None -> [])
  in
  let upstream_errors =
    node_deps
    |> List.filter (fun dep_name ->
         match List.assoc_opt dep_name diagnostics_so_far with
         | Some diagnostics -> diagnostics.Ast.nd_error <> None
         | None -> false)
  in
  let suppressed = !current_node_suppression_requested in
  current_node_suppression_requested := false;
  let is_error = match value with VError _ -> true | _ -> false in
  {
    Ast.nd_warnings = dedupe_warnings (own_warnings @ upstream_warnings);
    nd_error = node_error_of_value node_name value;
    nd_warnings_suppressed = suppressed;
    nd_recovered = (upstream_errors <> [] && not is_error);
    nd_upstream_errors = upstream_errors;
  }

(** Print a compact stderr summary of warning and error diagnostics for a
    materialized pipeline when warning output is enabled. *)
let print_pipeline_diagnostics_summary node_diagnostics =
  let warning_nodes =
    node_diagnostics
    |> List.filter_map (fun (name, diagnostics) ->
         if Ast.Utils.node_has_own_warnings diagnostics then Some (name, diagnostics) else None)
  in
  let error_nodes =
    node_diagnostics
    |> List.filter_map (fun (name, diagnostics) ->
         match diagnostics.Ast.nd_error with
         | Some error -> Some (name, error)
         | None -> None)
  in
  let recovered_nodes =
    node_diagnostics
    |> List.filter (fun (_, diagnostics) -> diagnostics.Ast.nd_recovered)
  in
  if !show_warnings && (warning_nodes <> [] || error_nodes <> [] || recovered_nodes <> []) then begin
    flush stdout;
    Printf.eprintf
      "Pipeline summary: %d node(s) with warnings, %d error(s), %d recovered\n%!"
      (List.length warning_nodes)
      (List.length error_nodes)
      (List.length recovered_nodes);
    List.iter (fun (name, diagnostics) ->
      let own_warnings =
        diagnostics.Ast.nd_warnings
        |> List.filter (fun warning ->
             match warning.Ast.nw_source with
             | Ast.WarningOwn -> true
             | Ast.WarningUpstream _ -> false)
      in
      let na_total =
        List.fold_left (fun acc warning -> acc + warning.Ast.nw_na_count) 0 own_warnings
      in
      if own_warnings <> [] then
        if diagnostics.Ast.nd_warnings_suppressed then
          Printf.eprintf "  ○  %s — warnings suppressed by caller (%d NAs ignored)\n%!"
            name
            na_total
        else
          Printf.eprintf "  ⚠  %s — %d warning(s), %d affected NA slot(s)\n%!"
            name
            (List.length own_warnings)
            na_total
    ) warning_nodes;
    List.iter (fun (name, diagnostics) ->
      match diagnostics.Ast.nd_error with
      | Some error -> Printf.eprintf "  ✖  %s — %s\n%!" name error.Ast.ne_message
      | None -> ()
    ) node_diagnostics;
    List.iter (fun (name, _) ->
      Printf.eprintf "  ❍  %s — Recovered from upstream failure.\n%!" name
    ) recovered_nodes
  end

(** Check if an expression uses NSE (contains $field references) *)
let rec uses_nse (expr : Ast.expr) : bool =
  match expr.node with
  | ColumnRef _ -> true
  | BinOp { left; right; _ } -> uses_nse left || uses_nse right
  | BroadcastOp { left; right; _ } -> uses_nse left || uses_nse right
  | UnOp { operand; _ } -> uses_nse operand
  | Call { fn; args } -> uses_nse fn || List.exists (fun (_, e) -> uses_nse e) args
  | IfElse { cond; then_; else_ } ->
      uses_nse cond || uses_nse then_ || uses_nse else_
  | Match { scrutinee; cases } ->
      uses_nse scrutinee || List.exists (fun (_, body) -> uses_nse body) cases
  | ListLit items -> List.exists (fun (_, e) -> uses_nse e) items
  | DictLit pairs -> List.exists (fun (_, e) -> uses_nse e) pairs
  | DotAccess { target; _ } -> uses_nse target
  | RawCode _ -> false
  | Block stmts -> List.exists uses_nse_stmt stmts
  | Unquote e -> uses_nse e
  | UnquoteSplice e -> uses_nse e
  | _ -> false

and uses_nse_stmt stmt =
  match stmt.node with
  | Expression e -> uses_nse e
  | Assignment { expr; _ } -> uses_nse expr
  | Reassignment { expr; _ } -> uses_nse expr
  (* Static annotations contain no column references. *)
  | TypeDecl _ -> false
  | Import _ | ImportPackage _ | ImportFrom _ | ImportFileFrom _ -> false

let is_standard_package = function
  | "core"
  | "strcraft"
  | "base"
  | "chrono"
  | "math"
  | "stats"
  | "dataframe"
  | "to_dataframe"
  | "colcraft"
  | "pipeline"
  | "explain" -> true
  | _ -> false

(* --- Scalar and Broadcasting Logic --- *)

(** Evaluate scalar binary operations.
    Strictly handles scalar values (Int, Float, Bool, String).
    Does NOT handle lists, vectors, or broadcasting. *)
let eval_scalar_binop op v1 v2 =
  match (op, v1, v2) with
  (* Propagate errors first *)
  | (_, VError _, _) -> v1
  | (_, _, VError _) -> v2
  | ((Plus | Minus), (VDate _ | VDatetime _), VNA _) -> (VNA NAGeneric)
  | ((Plus | Minus), VNA _, (VDate _ | VDatetime _ | VPeriod _)) -> (VNA NAGeneric)
  | ((Plus | Minus), (VDate _ | VDatetime _), VPeriod p) ->
      if op = Plus then Chrono.add_period_to_value v1 p
      else Chrono.add_period_to_value v1 (Chrono.negate_period p)
  | (Plus, VPeriod p1, VPeriod p2) ->
      VPeriod {
        p_years = p1.p_years + p2.p_years;
        p_months = p1.p_months + p2.p_months;
        p_days = p1.p_days + p2.p_days;
        p_hours = p1.p_hours + p2.p_hours;
        p_minutes = p1.p_minutes + p2.p_minutes;
        p_seconds = p1.p_seconds + p2.p_seconds;
        p_micros = p1.p_micros + p2.p_micros;
      }
  | (Minus, (VDate _ | VDatetime _), (VDate _ | VDatetime _)) ->
      Chrono.date_diff_period v1 v2
  (* Then handle NA *)
  | (_, VNA _, _) | (_, _, VNA _) ->
      Error.na_predicate_error "Operation on NA: NA values do not propagate implicitly. Handle missingness explicitly."
  (* Arithmetic *)
  | (Plus, VInt a, VInt b) -> VInt (a + b)
  | (Plus, VFloat a, VFloat b) -> VFloat (a +. b)
  | (Plus, VInt a, VFloat b) -> VFloat (float_of_int a +. b)
  | (Plus, VFloat a, VInt b) -> VFloat (a +. float_of_int b)
  | (Plus, VString _, VString _) ->
      Error.type_error "String concatenation with '+' is not supported. Use 'str_join([a, b], sep)' or 'paste(a, b, sep)' instead."

  | (Minus, VInt a, VInt b) -> VInt (a - b)
  | (Minus, VFloat a, VFloat b) -> VFloat (a -. b)
  | (Minus, VInt a, VFloat b) -> VFloat (float_of_int a -. b)
  | (Minus, VFloat a, VInt b) -> VFloat (a -. float_of_int b)

  | (Mul, VInt a, VInt b) -> VInt (a * b)
  | (Mul, VFloat a, VFloat b) -> VFloat (a *. b)
  | (Mul, VInt a, VFloat b) -> VFloat (float_of_int a *. b)
  | (Mul, VFloat a, VInt b) -> VFloat (a *. float_of_int b)

  | (Div, VInt _, VInt 0) -> Error.division_by_zero ()
  | (Div, VInt a, VInt b) -> VFloat (float_of_int a /. float_of_int b)
  | (Div, VFloat _, VFloat b) when Float.equal b 0.0 -> Error.division_by_zero ()
  | (Div, VFloat a, VFloat b) -> VFloat (a /. b)
  | (Div, VInt a, VFloat b) -> if Float.equal b 0.0 then Error.division_by_zero () else VFloat (float_of_int a /. b)
  | (Div, VFloat a, VInt b) -> if b = 0 then Error.division_by_zero () else VFloat (a /. float_of_int b)

  | (Mod, VInt a, VInt b) -> if b = 0 then Error.division_by_zero () else VInt (a mod b)
  | (Mod, VFloat a, VFloat b) -> if Float.equal b 0.0 then Error.division_by_zero () else VFloat (mod_float a b)
  | (Mod, VInt a, VFloat b) -> if Float.equal b 0.0 then Error.division_by_zero () else VFloat (mod_float (float_of_int a) b)
  | (Mod, VFloat a, VInt b) -> if b = 0 then Error.division_by_zero () else VFloat (mod_float a (float_of_int b))

  (* Comparison *)
  | (Eq, VInt a, VFloat b) -> VBool (Float.equal (float_of_int a) b)
  | (Eq, VFloat a, VInt b) -> VBool (Float.equal a (float_of_int b))
  | (Eq, VFactor (idx, levels, _), VString s)
  | (Eq, VString s, VFactor (idx, levels, _)) ->
      (match List.nth_opt levels idx with
       | Some fs -> VBool (fs = s)
       | None -> VBool false)
  | (Eq, VComputedNode cna, VComputedNode cnb) ->
      VBool (
        cna.cn_name = cnb.cn_name
        && cna.cn_runtime = cnb.cn_runtime
        && cna.cn_path = cnb.cn_path
        && cna.cn_serializer = cnb.cn_serializer
        && cna.cn_class = cnb.cn_class
        && cna.cn_dependencies = cnb.cn_dependencies
      )
  | (NEq, VComputedNode cna, VComputedNode cnb) ->
      VBool (not (
        cna.cn_name = cnb.cn_name
        && cna.cn_runtime = cnb.cn_runtime
        && cna.cn_path = cnb.cn_path
        && cna.cn_serializer = cnb.cn_serializer
        && cna.cn_class = cnb.cn_class
        && cna.cn_dependencies = cnb.cn_dependencies
      ))
  | (Eq, a, b) -> VBool (a = b)

  | (NEq, VInt a, VFloat b) -> VBool (not (Float.equal (float_of_int a) b))
  | (NEq, VFloat a, VInt b) -> VBool (not (Float.equal a (float_of_int b)))
  | (NEq, VFactor (idx, levels, _), VString s)
  | (NEq, VString s, VFactor (idx, levels, _)) ->
      (match List.nth_opt levels idx with
       | Some fs -> VBool (fs <> s)
       | None -> VBool true)
  | (NEq, a, b) -> VBool (a <> b)

  | (Lt, VInt a, VInt b) -> VBool (a < b)
  | (Lt, VFloat a, VFloat b) -> VBool (a < b)
  | (Lt, VInt a, VFloat b) -> VBool (float_of_int a < b)
  | (Lt, VFloat a, VInt b) -> VBool (a < float_of_int b)
  | (Lt, VDate a, VDate b) -> VBool (a < b)
  | (Lt, VDatetime (a, _), VDatetime (b, _)) -> VBool (Int64.compare a b < 0)

  | (Gt, VInt a, VInt b) -> VBool (a > b)
  | (Gt, VFloat a, VFloat b) -> VBool (a > b)
  | (Gt, VInt a, VFloat b) -> VBool (float_of_int a > b)
  | (Gt, VFloat a, VInt b) -> VBool (a > float_of_int b)
  | (Gt, VDate a, VDate b) -> VBool (a > b)
  | (Gt, VDatetime (a, _), VDatetime (b, _)) -> VBool (Int64.compare a b > 0)

  | (LtEq, VInt a, VInt b) -> VBool (a <= b)
  | (LtEq, VFloat a, VFloat b) -> VBool (a <= b)
  | (LtEq, VInt a, VFloat b) -> VBool (float_of_int a <= b)
  | (LtEq, VFloat a, VInt b) -> VBool (a <= float_of_int b)
  | (LtEq, VDate a, VDate b) -> VBool (a <= b)
  | (LtEq, VDatetime (a, _), VDatetime (b, _)) -> VBool (Int64.compare a b <= 0)

  | (GtEq, VInt a, VInt b) -> VBool (a >= b)
  | (GtEq, VFloat a, VFloat b) -> VBool (a >= b)
  | (GtEq, VInt a, VFloat b) -> VBool (float_of_int a >= b)
  | (GtEq, VFloat a, VInt b) -> VBool (a >= float_of_int b)
  | (GtEq, VDate a, VDate b) -> VBool (a >= b)
  | (GtEq, VDatetime (a, _), VDatetime (b, _)) -> VBool (Int64.compare a b >= 0)

  (* Boolean / Bitwise *)
  | (BitAnd, VInt a, VInt b) -> VInt (a land b)
  | (BitOr, VInt a, VInt b) -> VInt (a lor b)
  | (BitAnd, VBool a, VBool b) -> VBool (a && b)
  | (BitOr, VBool a, VBool b) -> VBool (a || b)

  (* Error handling *)
  | (And, _, _) | (Or, _, _) ->
      Error.internal_error "Short-circuit operators should not reach eval_scalar_binop"




  (* Improved Error Messages for Bitwise Ops *)
  | (BitOr, _, _) | (BitAnd, _, _) as op_tuple ->
      let (op, l, r) = op_tuple in
      (* Check if we have a vector/list involved to give a helpful hint *)
      let is_sequence v = match v with VList _ | VVector _ -> true | _ -> false in
      
      if is_sequence l || is_sequence r then
        let op_str = if op = BitOr then "|" else "&" in
        let elem_op_str = if op = BitOr then ".|" else ".&" in
        let hint = Printf.sprintf "Use `%s` for element-wise boolean operations." elem_op_str in
        Error.op_type_error_with_hint op_str "Bool" "Bool" hint
      else
        (* Fallback for other invalid types (e.g. 1 | "a") *)
        let op_name = if op = BitOr then "|" else "&" in
        Error.op_type_error op_name (Utils.type_name l) (Utils.type_name r)

  | (op, l, r) ->
      let op_name = match op with
        | Plus -> "+" | Minus -> "-" | Mul -> "*" | Div -> "/"
        | Lt -> "<" | Gt -> ">" | LtEq -> "<=" | GtEq -> ">=" | Eq -> "==" | NEq -> "!="
        | BitAnd -> "&" | BitOr -> "|"
        | _ -> "operator"
      in
      match Ast.type_conversion_hint (Utils.type_name l) (Utils.type_name r) with
      | Some hint -> Error.op_type_error_with_hint op_name (Utils.type_name l) (Utils.type_name r) hint
      | None -> Error.op_type_error op_name (Utils.type_name l) (Utils.type_name r)

(** Broadcasting engine.
    Applies eval_scalar_binop across lists/vectors. *)
let rec broadcast2 op v1 v2 =
  match v1, v2 with
  (* Propagate errors *)
  | VError _, _ -> v1
  | _, VError _ -> v2

  (* List-List *)
  | VList l1, VList l2 ->
      let len1 = List.length l1 in
      let len2 = List.length l2 in
      if len1 <> len2 then
        Error.broadcast_length_error len1 len2
      else
        let res = List.map2 (fun (n1, x) (n2, y) ->
          let name = match n1, n2 with Some s, _ -> Some s | _, Some s -> Some s | _ -> None in
          (name, broadcast2 op x y)
        ) l1 l2 in
        VList res

  (* Vector-Vector *)
  | VVector arr1, VVector arr2 ->
      let len1 = Array.length arr1 in
      let len2 = Array.length arr2 in
      if len1 <> len2 then
        Error.broadcast_length_error len1 len2
      else
        VVector (Array.map2 (fun x y -> broadcast2 op x y) arr1 arr2)

  (* Vector-Scalar *)
  | VVector arr, scalar ->
      VVector (Array.map (fun x -> broadcast2 op x scalar) arr)

  (* Scalar-Vector *)
  | scalar, VVector arr ->
      VVector (Array.map (fun x -> broadcast2 op scalar x) arr)

  (* List-Scalar *)
  | VList l, scalar ->
      VList (List.map (fun (n, x) -> (n, broadcast2 op x scalar)) l)

  (* Scalar-List *)
  | scalar, VList l ->
      VList (List.map (fun (n, x) -> (n, broadcast2 op scalar x)) l)

  (* NDArray-NDArray elementwise *)
  | VNDArray a1, VNDArray a2 ->
      if a1.shape <> a2.shape then
        Error.make_error ValueError "NDArray shapes must match for element-wise operations."
      else
        let first_error = ref None in
        let out = Array.init (Array.length a1.data) (fun i ->
          match eval_scalar_binop op (VFloat a1.data.(i)) (VFloat a2.data.(i)) with
          | VInt n -> float_of_int n
          | VFloat f -> f
          | VBool b -> if b then 1.0 else 0.0
          | VError _ as err ->
              first_error := Some err;
              nan
          | _ -> nan
        ) in
        begin match !first_error with
        | Some err -> err
        | None ->
            if Array.exists Float.is_nan out then
              Error.type_error "NDArray element-wise operation produced non-numeric results."
            else VNDArray { shape = Array.copy a1.shape; data = out }
        end

  (* NDArray-Scalar *)
  | VNDArray arr, scalar ->
      (match scalar with
       | VError _ -> scalar
       | _ ->
           let first_error = ref None in
           let out = Array.init (Array.length arr.data) (fun i ->
             match eval_scalar_binop op (VFloat arr.data.(i)) scalar with
             | VInt n -> float_of_int n
             | VFloat f -> f
             | VBool b -> if b then 1.0 else 0.0
             | VError _ as err ->
                 first_error := Some err;
                 nan
             | _ -> nan
           ) in
           match !first_error with
           | Some err -> err
           | None ->
               if Array.exists Float.is_nan out then
                 Error.type_error "NDArray operation requires numeric scalar values."
               else VNDArray { shape = Array.copy arr.shape; data = out })

  (* Scalar-NDArray *)
  | scalar, VNDArray arr ->
      (match scalar with
       | VError _ -> scalar
       | _ ->
           let first_error = ref None in
           let out = Array.init (Array.length arr.data) (fun i ->
             match eval_scalar_binop op scalar (VFloat arr.data.(i)) with
             | VInt n -> float_of_int n
             | VFloat f -> f
             | VBool b -> if b then 1.0 else 0.0
             | VError _ as err ->
                 first_error := Some err;
                 nan
             | _ -> nan
           ) in
           match !first_error with
           | Some err -> err
           | None ->
               if Array.exists Float.is_nan out then
                 Error.type_error "NDArray operation requires numeric scalar values."
               else VNDArray { shape = Array.copy arr.shape; data = out })

  (* Scalar-Scalar *)
  | s1, s2 ->
      eval_scalar_binop op s1 s2

let uniq_preserve (items : string list) : string list =
  let seen = Hashtbl.create (List.length items) in
  List.filter
    (fun item ->
      if Hashtbl.mem seen item then false
      else begin
        Hashtbl.add seen item ();
        true
      end)
    items

let combinations_of_size size lst =
  let rec aux k prefix rest acc =
    match k, rest with
    | 0, _ ->
        let combo = List.rev prefix in
        combo :: acc
    | _, [] ->
        acc
    | k, x :: xs ->
        let acc = aux (k - 1) (x :: prefix) xs acc in
        aux k prefix xs acc
  in
  aux size [] lst [] |> List.rev

let expand_formula_interaction (factors : string list) : string list =
  let factors = uniq_preserve factors in
  let n = List.length factors in
  let rec loop size acc =
    if size > n then
      List.rev acc
    else
      let terms =
        combinations_of_size size factors
        |> List.map (String.concat ":")
      in
      loop (size + 1) (List.rev_append terms acc)
  in
  loop 1 []

let rec extract_formula_product_factors (expr : Ast.expr) : string list option =
  match expr.node with
  | Var s -> Some [ s ]
  | BinOp { op = Mul; left; right } ->
      (match extract_formula_product_factors left, extract_formula_product_factors right with
       | Some lhs, Some rhs -> Some (lhs @ rhs)
       | _ -> None)
  | _ -> None

(** Extract variable names from a formula expression.
    Supports additive terms and interaction expansion via `*`.
    Returns predictor/response names in model-matrix order. *)
let rec extract_formula_vars (expr : Ast.expr) : string list =
  match expr.node with
  | Var s -> [ s ]
  | BinOp { op = Plus; left; right } ->
      uniq_preserve (extract_formula_vars left @ extract_formula_vars right)
  | BinOp { op = Mul; _ } ->
      (match extract_formula_product_factors expr with
       | Some factors -> expand_formula_interaction factors
       | None -> [])
  | Value (VInt 1) -> []  (* Intercept term: y ~ x + 1 *)
  | _ -> []  (* Unsupported formula syntax *)

(* Module-level mutable ref to track accumulated imports for pipeline propagation *)
let current_imports : Ast.stmt list ref = ref []

let dedent = Nix_unparse.dedent

let eval_shell_expr _env_ref cmd =
  let cmd = dedent cmd in
  let stripped = String.trim cmd in
  if stripped = "cd" || String.starts_with ~prefix:"cd " stripped then
    let path = if stripped = "cd" then Sys.getenv_opt "HOME" |> Option.value ~default:"."
               else String.trim (String.sub stripped 3 (String.length stripped - 3)) in
    let path = if String.starts_with ~prefix:"~" path then
                 let home = Sys.getenv_opt "HOME" |> Option.value ~default:"." in
                 if String.length path <= 1 then home
                 else home ^ String.sub path 1 (String.length path - 1)
               else path in
    (try
      Sys.chdir path;
      VShellResult { sr_stdout = ""; sr_stderr = ""; sr_exit_code = 0 }
    with Sys_error msg ->
      VShellResult { sr_stdout = ""; sr_stderr = "No such directory: " ^ path ^ " (" ^ msg ^ ")"; sr_exit_code = 1 })
  else
    try
      let ic, oc, ec = Unix.open_process_full cmd (Unix.environment ()) in
      close_out_noerr oc;
      let stdout_buf = Buffer.create 128 in
      let stderr_buf = Buffer.create 128 in
      (try
        while true do Buffer.add_char stdout_buf (input_char ic) done
      with End_of_file -> ());
      (try
        while true do Buffer.add_char stderr_buf (input_char ec) done
      with End_of_file -> ());
      let status = Unix.close_process_full (ic, oc, ec) in
      let stdout = Buffer.contents stdout_buf in
      let stderr = Buffer.contents stderr_buf |> String.trim in
      let exit_code = match status with
        | Unix.WEXITED n  -> n
        | Unix.WSIGNALED n -> -(abs n)
        | Unix.WSTOPPED n  -> -(abs n)
      in
      VShellResult { sr_stdout = stdout; sr_stderr = stderr; sr_exit_code = exit_code }
    with
    | Unix.Unix_error (Unix.ENOENT, _, _) ->
        VShellResult { sr_stdout = ""; sr_stderr = "command not found"; sr_exit_code = 127 }
    | _ ->
        VShellResult { sr_stdout = ""; sr_stderr = "failed to execute shell command"; sr_exit_code = 1 }

(** Produce a NameError for `name`, lazily computing a "Did you mean …?"
    suggestion only when we need to build the error value.
    This avoids materializing Env.bindings on every unbound-variable access. *)
let name_error_with_lazy_suggestion name env_ref =
  let names = 
    Env.bindings !env_ref 
    |> List.filter (fun (name, v) -> 
        match v with 
        | VSymbol _ -> false 
        | _ -> not (String.starts_with ~prefix:"__" name)
    )
    |> List.map fst 
  in
  match Ast.suggest_name name names with
  | Some suggestion -> Error.name_error_with_suggestion name suggestion
  | None -> Error.name_error name

let vexpr v = match v with
  | VExpr e -> e
  | VQuo { q_expr; _ } -> q_expr   (* strip env; used only for splice/inject *)
  | _ -> Ast.mk_expr (Value v)
let varexpr name = Ast.mk_expr (Var name)

let add_fresh_match_binding bindings name value =
  match List.assoc_opt name bindings with
  | Some _ -> None
  | None -> Some ((name, value) :: bindings)

let merge_match_bindings bindings additions =
  List.fold_left
    (fun acc (name, value) ->
      match acc with
      | None -> None
      | Some current -> add_fresh_match_binding current name value)
    (Some bindings)
    additions

let rec match_pattern (pattern : Ast.match_pattern) (value : Ast.value)
  : (string * Ast.value) list option =
  match pattern, value with
  | PWildcard, _ -> Some []
  | PVar name, matched -> Some [ (name, matched) ]
  | PNA, VNA _ -> Some []
  | PError field, VError err ->
      begin
        match field with
        | Some name -> Some [ (name, VString err.message) ]
        | None -> Some []
      end
  | PUnion { pu_case; pu_args }, VUnion u when u.un_case = pu_case ->
      let rec match_payloads pats vals bindings =
        match pats, vals with
        | [], [] -> Some bindings
        | _ :: _, [] | [], _ :: _ -> None
        | pat :: rest_pats, v :: rest_vals ->
            (match match_pattern pat v with
             | None -> None
             | Some matched ->
                 (match merge_match_bindings bindings matched with
                  | None -> None
                  | Some combined -> match_payloads rest_pats rest_vals combined))
      in
      match_payloads pu_args u.un_payload []
  | PList (patterns, rest_name), VList items ->
      let rec match_list remaining_patterns remaining_items bindings =
        match remaining_patterns, remaining_items with
        | [], rest_items ->
            begin
              match rest_name with
              | Some name -> add_fresh_match_binding bindings name (VList rest_items)
              | None -> if rest_items = [] then Some bindings else None
            end
        | _ :: _, [] -> None
        | pattern :: rest_patterns, (_, item_value) :: rest_items ->
            begin
              match match_pattern pattern item_value with
              | None -> None
              | Some matched_bindings ->
                  begin
                    match merge_match_bindings bindings matched_bindings with
                    | None -> None
                    | Some combined -> match_list rest_patterns rest_items combined
                  end
            end
      in
      match_list patterns items []
  | _ -> None

let rec eval_match (env_ref : environment ref) scrutinee cases =
  let scrutinee_value = eval_expr env_ref scrutinee in
  let rec eval_cases = function
    | [] ->
        begin
          match scrutinee_value with
          (* Preserve the original error when no arm handles it. *)
          | VError _ as err -> err
          | _ -> Error.match_error "Match expression did not match any pattern."
        end
    | (pattern, body) :: rest ->
        begin
          match match_pattern pattern scrutinee_value with
          | None -> eval_cases rest
          | Some bindings ->
              let scoped_env =
                List.fold_left
                  (fun env (name, value) -> Env.add name value env)
                  !env_ref
                  bindings
              in
              eval_expr (ref scoped_env) body
        end
  in
  eval_cases cases

and eval_expr (env_ref : environment ref) (expr : Ast.expr) : value =
  let result =
    match expr.node with
    | Unquote inner -> VUnquote (eval_expr env_ref inner)
    | UnquoteSplice inner -> VUnquoteSplice (eval_expr env_ref inner)
    | ShellExpr cmd -> eval_shell_expr env_ref cmd
    | Value (VSymbol s) when String.length s > 0 && s.[0] = '^' ->
        (match Serialization_registry.lookup (String.sub s 1 (String.length s - 1)) with
         | Some ser -> VSerializer ser
         | None -> VSymbol s)
    | Value v -> v
    | Var s ->
        (match Env.find_opt s !env_ref with
        | Some v -> v
        | None ->
            (match !Ast.node_resolver s with
             | Some v -> v
             | None ->
                 (* First-class union cases: an unbound name owned by exactly
                    one union type resolves to its constructor, so cases pass
                    as values (`map(Circle)`, `f = Circle`). Bound variables
                    always win (normal scoping); shared case names fail
                    naming every owner type, as at call sites. *)
                 (match find_union_case !env_ref s with
                  | [(tname, payload_types)] ->
                      Ast.make_builtin_named ~name:(tname ^ "." ^ s)
                        (List.length payload_types) (fun named_args _env ->
                          if List.exists (fun (n, _) -> n <> None) named_args then
                            Error.make_error Ast.ArityError
                              (Printf.sprintf "Case `%s` of `%s` takes positional arguments only." s tname)
                          else
                            construct_union_case tname s payload_types (List.map snd named_args))
                  | (_, _) :: _ as candidates ->
                      let owners = List.map fst candidates |> List.sort_uniq String.compare in
                      Error.make_error Ast.ArityError
                        (Printf.sprintf "Case `%s` is defined by types %s. Rename one case."
                           s (String.concat ", " owners))
                  | [] -> name_error_with_lazy_suggestion s env_ref)))
    
    | ColumnRef field ->
        (match Env.find_opt ("$" ^ field) !env_ref with
         | Some v -> v
         | None -> VSymbol ("$" ^ field))

    | BinOp { op; left; right } -> eval_binop env_ref op left right
    | BroadcastOp { op; left; right } ->
        let v1 = eval_expr env_ref left in
        let v2 = eval_expr env_ref right in
        broadcast2 op v1 v2
    | UnOp { op; operand } -> eval_unop env_ref op operand

    | IfElse { cond; then_; else_ } ->
        let cond_val = eval_expr env_ref cond in
        (match cond_val with
         | VError _ as e -> e
         | VNA _ -> Error.na_predicate_error "Cannot use NA as a condition"
         | VBool true -> eval_expr env_ref then_
         | VBool false -> eval_expr env_ref else_
         | _ -> Error.type_mismatch ~expected:"Bool" ~actual:(Utils.type_name cond_val) "`if` condition")
    | Match { scrutinee; cases } ->
        eval_match env_ref scrutinee cases

    | Call { fn = { node = Var "to_expr"; _ }; args } ->
        (match args with
         | [(_name, e)] -> VExpr (quote_expr env_ref e)
         | _ -> make_error ArityError "to_expr() expects exactly 1 argument")

    | Call { fn = { node = Var "to_exprs"; _ }; args } ->
        VList (List.map (fun (name, e) -> (name, VExpr (quote_expr env_ref e))) args)

    (* quo/quos capture the expression WITH the current lexical environment (quosure) *)
    | Call { fn = { node = Var "quo"; _ }; args } ->
        (match args with
         | [(_name, e)] -> VQuo { q_expr = quote_expr env_ref e; q_env = !env_ref }
         | _ -> make_error ArityError "quo() expects exactly 1 argument")

    | Call { fn = { node = Var "quos"; _ }; args } ->
        let current_env = !env_ref in
        VList (List.map (fun (name, e) ->
          (name, VQuo { q_expr = quote_expr env_ref e; q_env = current_env })
        ) args)

    | Call { fn = { node = Var "eval"; _ }; args } ->
        (match args with
         | [(_name, e)] ->
             (match eval_expr env_ref e with
              | VExpr quoted -> eval_expr env_ref quoted
              | VQuo { q_expr; q_env } -> eval_expr (ref q_env) q_expr
              | v -> v)
         | _ -> make_error ArityError "eval() expects exactly 1 argument")

    | Call { fn = { node = Var "enquo"; _ }; args } ->
        (match args with
         | [(_, { node = Var name; _ })] ->
             let q_env = match Env.find_opt "__q_caller_env__" !env_ref with
               | Some (VEnv e) -> e
               | _ -> !env_ref
             in
             (match Env.find_opt ("__q_" ^ name) !env_ref with
              | Some (VExpr q) -> VQuo { q_expr = q; q_env }
              | _ -> Error.make_error NameError (Printf.sprintf "enquo: argument `%s` not found in current call context." name))
         | _ -> Error.make_error ArityError "enquo() expects exactly 1 symbol argument")

    | Call { fn = { node = Var "enquos"; _ }; args } ->
        let q_env = match Env.find_opt "__q_caller_env__" !env_ref with
          | Some (VEnv e) -> e
          | _ -> !env_ref
        in
        let wrap_as_quo = fun (name, v) -> match v with
          | VExpr e -> (name, VQuo { q_expr = e; q_env })
          | other -> (name, other)
        in
        (match args with
         | [(_, { node = Var name; _ })] when name = "..." ->
             (match Env.find_opt "__q_dots" !env_ref with
              | Some (VList q_dots) -> VList (List.map wrap_as_quo q_dots)
              | _ -> VList [])
         | [] ->
             (match Env.find_opt "__q_dots" !env_ref with
              | Some (VList q_dots) -> VList (List.map wrap_as_quo q_dots)
              | _ -> VList [])
         | _ -> Error.make_error ArityError "enquos() expects no arguments or `...`")

    | Call { fn = { node = Var "col"; _ }; args }
      when not (Env.mem "col" !env_ref) ->
        (* col(...) is a special form when no user variable named `col` is in scope,
           so it can coexist with user variables/functions named `col`. *)
        let rec eval_args acc = function
          | [] -> Ok (List.rev acc)
          | (name, e) :: rest ->
              (match eval_expr env_ref e with
               | VError _ as err -> Error err
               | v -> eval_args ((name, v) :: acc) rest)
        in
        (match eval_args [] args with
         | Error e -> e
         | Ok evaled -> T_contract.make_col_contract evaled)

    | Call { fn = { node = Var "contract"; _ }; args }
      when not (Env.mem "contract" !env_ref) ->
        (* contract(...) is a special form when not shadowed by a user binding:
           `invariants` reference upstream node names (e.g. row_count_preserved(from = raw))
           that are not bound in the current scope, so they must be captured symbolically. *)
        let allowed = [ "columns"; "invariants"; "policy"; "name" ] in
        let unknown =
          List.find_map (fun (k, _) ->
            match k with
            | Some n when not (List.mem n allowed) -> Some n
            | None -> Some "(positional)"
            | Some _ -> None) args
        in
        (match unknown with
         | Some bad ->
             Error.make_error TypeError
               (Printf.sprintf "Function `contract` received unknown argument `%s`. Supported named arguments: columns, invariants, policy, name." bad)
         | None ->
           let eval_policy () =
             match List.assoc_opt (Some "policy") args with
             | None -> Ok PolicyStrict
             | Some e ->
                 let raw_res =
                   match e.node with
                   | Var s ->
                       (match Env.find_opt s !env_ref with
                        | Some (VString v | VSymbol v) -> Ok v
                        | Some (VError _ as err) -> Error err
                        | Some other ->
                            Error (Error.type_error
                              (Printf.sprintf "Function `contract` expects `policy` to be a String or Symbol, got %s." (Ast.Utils.type_name other)))
                        | None -> Ok s)
                   | Value (VString s | VSymbol s) -> Ok s
                   | _ ->
                       (match eval_expr env_ref e with
                        | VString s | VSymbol s -> Ok s
                        | VError _ as err -> Error err
                        | other ->
                            Error (Error.type_error
                              (Printf.sprintf "Function `contract` expects `policy` to be one of strict, soft, warn, assume, got %s." (Ast.Utils.type_name other))))
                 in
                 (match raw_res with
                  | Error err -> Error err
                  | Ok s ->
                      (match Contract.policy_of_string (String.lowercase_ascii (String.trim s)) with
                       | Ok p -> Ok p
                       | Error msg -> Error (Error.value_error msg)))
           in
           let eval_name () =
             match List.assoc_opt (Some "name") args with
             | None -> Ok None
             | Some e ->
                 (match eval_expr env_ref e with
                  | VString s | VSymbol s -> Ok (Some s)
                  | VError _ as err -> Error err
                  | other ->
                      Error (Error.type_error
                        (Printf.sprintf "Function `contract` expects `name` to be a String or Symbol, got %s." (Ast.Utils.type_name other))))
           in
           let eval_columns () =
             let col_of_value name v =
               match v with
               | VColSpec c -> Ok { c with cc_name = name }
               | VError _ as err -> Error err
               | other ->
                   Error (Error.type_error
                     (Printf.sprintf "Function `contract` expects column `%s` to be built with `col(...)`, got %s."
                        name (Ast.Utils.type_name other)))
             in
             match List.assoc_opt (Some "columns") args with
             | None -> Ok []
             | Some { node = ListLit items; _ } ->
                 let rec go acc = function
                   | [] -> Ok (List.rev acc)
                   | (Some col_name, e) :: rest ->
                       (match eval_expr env_ref e with
                        | VColSpec c -> go ({ c with cc_name = col_name } :: acc) rest
                        | other ->
                            (match col_of_value col_name other with
                             | Ok c -> go (c :: acc) rest
                             | Error _ as err -> err))
                   | (None, _) :: _ ->
                       Error (Error.type_error "Function `contract` expects every entry in `columns` to be named, e.g. age: col(\"int\").")
                 in
                 go [] items
             | Some e ->
                 (match eval_expr env_ref e with
                  | VError _ as err -> Error err
                  | VColSpec _ ->
                      Error (Error.type_error "Function `contract` expects `columns` to be a List of named col(...) specs.")
                  | VList items ->
                      let rec go acc = function
                        | [] -> Ok (List.rev acc)
                        | (Some col_name, v) :: rest ->
                            (match col_of_value col_name v with
                             | Ok c -> go (c :: acc) rest
                             | Error _ as err -> err)
                        | (None, _) :: _ ->
                            Error (Error.type_error "Function `contract` expects every entry in `columns` to be named.")
                      in
                      go [] items
                  | VDict pairs ->
                      let rec go acc = function
                        | [] -> Ok (List.rev acc)
                        | (col_name, v) :: rest ->
                            (match col_of_value col_name v with
                             | Ok c -> go (c :: acc) rest
                             | Error _ as err -> err)
                      in
                      go [] pairs
                  | other ->
                      Error (Error.type_error
                        (Printf.sprintf "Function `contract` expects `columns` to be a List, got %s." (Ast.Utils.type_name other))))
           in
           let eval_invariants_final () =
             let parse_inv e =
               match e.node with
               | Call { fn = { node = Var kind; _ }; args = inv_args } ->
                   let positional = List.filter_map (fun (k, v) -> if k = None then Some v else None) inv_args in
                   let named key = List.find_map (fun (k, v) -> if k = Some key then Some v else None) inv_args in
                   let dep_name_of_expr e =
                     match e.node with
                     | Var s -> Ok (Some s)
                     | Value (VString s) | Value (VSymbol s) ->
                         let s = Utils.strip_dollar s in
                         let s = if String.starts_with ~prefix:"^" s then String.sub s 1 (String.length s - 1) else s in
                         Ok (Some s)
                     | Value (VNA _) -> Ok None
                     | _ -> Error (Error.type_error "Function `contract` expects invariant `from` to be a node name symbol or string.")
                   in
                   (match kind with
                    | "row_count_preserved" ->
                        let from_expr = match named "from" with Some x -> Some x | None -> List.nth_opt positional 0 in
                        (match from_expr with
                         | None -> Ok (InvRowCountPreserved { from_node = None })
                         | Some fe ->
                             (match dep_name_of_expr fe with
                              | Ok from_node -> Ok (InvRowCountPreserved { from_node })
                              | Error _ as err -> err))
                    | "keys_subset_of" ->
                        let from_expr = match named "from" with Some x -> Some x | None -> List.nth_opt positional 0 in
                        let col_expr = match named "col" with Some x -> Some x | None -> List.nth_opt positional 1 in
                        let col_res =
                          match col_expr with
                          | None -> Error (Error.type_error "Invariant `keys_subset_of` requires a `col` argument.")
                          | Some ce ->
                              (match ce.node with
                               | Value (VString s) | Value (VSymbol s) -> Ok s
                               | _ ->
                                   (match eval_expr env_ref ce with
                                    | VString s | VSymbol s -> Ok s
                                    | other -> Error (Error.type_error (Printf.sprintf "Invariant `keys_subset_of` expects `col` to be a string, got %s." (Ast.Utils.type_name other)))))
                        in
                        let from_res = match from_expr with None -> Ok None | Some fe -> dep_name_of_expr fe in
                        (match from_res, col_res with
                         | Error e, _ -> Error e
                         | _, Error e -> Error e
                         | Ok from_node, Ok col -> Ok (InvKeysSubsetOf { from_node; col }))
                    | "nrow_between" | "ncol_between" ->
                        let int_opt key pos_idx =
                          let expr_opt = match named key with Some x -> Some x | None -> List.nth_opt positional pos_idx in
                          match expr_opt with
                          | None -> Ok None
                          | Some e ->
                              (match eval_expr env_ref e with
                               | VInt i -> Ok (Some i)
                               | VFloat f when Float.is_finite f && Float.is_integer f -> Ok (Some (int_of_float f))
                               | VNA _ -> Ok None
                               | other -> Error (Error.type_error (Printf.sprintf "Invariant `%s` expects `%s` to be an Int (or integral Float) or NA, got %s." kind key (Ast.Utils.type_name other))))
                        in
                        (match int_opt "min" 0, int_opt "max" 1 with
                         | Error e, _ | _, Error e -> Error e
                         | Ok None, Ok None ->
                             Error (Error.value_error (Printf.sprintf "Invariant `%s` requires at least one of `min` or `max`." kind))
                         | Ok (Some lo), _ when lo < 0 ->
                             Error (Error.value_error (Printf.sprintf "Invariant `%s` requires `min` >= 0." kind))
                         | _, Ok (Some hi) when hi < 0 ->
                             Error (Error.value_error (Printf.sprintf "Invariant `%s` requires `max` >= 0." kind))
                         | Ok (Some lo), Ok (Some hi) when lo > hi ->
                             Error (Error.value_error (Printf.sprintf "Invariant `%s` has `min` (%d) > `max` (%d)." kind lo hi))
                         | Ok lo, Ok hi ->
                             if kind = "nrow_between" then
                               Ok (InvNrowBetween { min_rows = lo; max_rows = hi })
                             else
                               Ok (InvNcolBetween { min_cols = lo; max_cols = hi }))
                    | "monotonic" ->
                        let col_expr = match named "col" with Some x -> Some x | None -> List.nth_opt positional 0 in
                        let dir_expr = match named "direction" with Some x -> Some x | None -> List.nth_opt positional 1 in
                        let col_res =
                          match col_expr with
                          | None -> Error (Error.type_error "Invariant `monotonic` requires a `col` argument.")
                          | Some ce ->
                              (match ce.node with
                               | Value (VString s) | Value (VSymbol s) -> Ok s
                               | _ ->
                                   (match eval_expr env_ref ce with
                                    | VString s | VSymbol s -> Ok s
                                    | other -> Error (Error.type_error (Printf.sprintf "Invariant `monotonic` expects `col` to be a string, got %s." (Ast.Utils.type_name other)))))
                        in
                        let dir_res =
                          match dir_expr with
                          | None -> Ok "asc"
                          | Some de ->
                              let raw =
                                match de.node with
                                | Value (VString s) | Value (VSymbol s) -> Ok s
                                | _ ->
                                    (match eval_expr env_ref de with
                                     | VString s | VSymbol s -> Ok s
                                     | other -> Error (Error.type_error (Printf.sprintf "Invariant `monotonic` expects `direction` to be \"asc\" or \"desc\", got %s." (Ast.Utils.type_name other))))
                              in
                              (match raw with
                               | Error e -> Error e
                               | Ok s ->
                                   let d = String.lowercase_ascii s in
                                   if d = "asc" || d = "desc" then Ok d
                                   else Error (Error.value_error (Printf.sprintf "Invariant `monotonic` invalid direction `%s`. Valid values: \"asc\", \"desc\"." s)))
                        in
                        (match col_res, dir_res with
                         | Error e, _ | _, Error e -> Error e
                         | Ok col, Ok direction -> Ok (InvMonotonic { col; direction }))
                    | "col_compare" ->
                        let str_arg key pos_idx =
                          match (match named key with Some x -> Some x | None -> List.nth_opt positional pos_idx) with
                          | None -> Error (Error.type_error (Printf.sprintf "Invariant `col_compare` requires a `%s` argument." key))
                          | Some e ->
                              (match e.node with
                               | Value (VString s) | Value (VSymbol s) when String.trim s <> "" -> Ok s
                               | _ ->
                                   (match eval_expr env_ref e with
                                    | VString s | VSymbol s when String.trim s <> "" -> Ok s
                                    | VString _ | VSymbol _ -> Error (Error.value_error (Printf.sprintf "Invariant `col_compare` expects non-empty `%s`." key))
                                    | other -> Error (Error.type_error (Printf.sprintf "Invariant `col_compare` expects `%s` to be a string, got %s." key (Ast.Utils.type_name other)))))
                        in
                        (match str_arg "left" 0, str_arg "op" 1, str_arg "right" 2 with
                         | Error e, _, _ | _, Error e, _ | _, _, Error e -> Error e
                         | Ok left, Ok (("==" | "!=" | "<" | "<=" | ">" | ">=") as op), Ok right ->
                             Ok (InvColCompare { left; op; right })
                         | Ok _, Ok bad_op, Ok _ ->
                             Error (Error.value_error (Printf.sprintf "Invariant `col_compare` invalid op `%s`. Valid ops: \"==\", \"!=\", \"<\", \"<=\", \">\", \">=\"." bad_op)))
                    | other ->
                        Error (Error.value_error
                          (Printf.sprintf "Unknown contract invariant `%s`. Valid invariants: row_count_preserved, keys_subset_of, nrow_between, ncol_between, monotonic, col_compare." other)))
               | _ -> Error (Error.type_error "Function `contract` expects `invariants` entries to be invariant calls such as row_count_preserved(...).")
             in
             match List.assoc_opt (Some "invariants") args with
             | None -> Ok []
             | Some { node = ListLit items; _ } ->
                 let rec go acc = function
                   | [] -> Ok (List.rev acc)
                   | (_, e) :: rest ->
                       (match parse_inv e with
                        | Ok inv -> go (inv :: acc) rest
                        | Error _ as err -> err)
                 in
                 go [] items
             | Some e ->
                 (match eval_expr env_ref e with
                  | VNA _ -> Ok []
                  | other ->
                      Error (Error.type_error
                        (Printf.sprintf "Function `contract` expects `invariants` to be a List, got %s." (Ast.Utils.type_name other))))
           in
           (match eval_policy (), eval_name (), eval_columns (), eval_invariants_final () with
            | Error e, _, _, _ | _, Error e, _, _ | _, _, Error e, _ | _, _, _, Error e -> e
            | Ok c_policy, Ok c_name, Ok c_columns, Ok c_invariants ->
                let seen = Hashtbl.create 8 in
                let dup = List.find_opt (fun c ->
                  if Hashtbl.mem seen c.cc_name then true
                  else (Hashtbl.add seen c.cc_name (); false)) c_columns in
                (match dup with
                 | Some c ->
                     Error.make_error TypeError
                       (Printf.sprintf "Contract declares column `%s` more than once." c.cc_name)
                 | None ->
                     VContract { c_name; c_columns; c_invariants; c_policy })))

    | Call { fn = { node = Var name; _ }; args }
      when List.mem name ["node"; "pyn"; "rn"; "jln"; "qn"; "shn"] ->
        let fn_name = name in
        let lookup_arg name default =
          match List.assoc_opt (Some name) args with
          | Some e -> e
          | None ->
              (match name with
               | "command" ->
                   (match List.filter (fun (k, _) -> k = None) args with
                    | [(_, c)] -> c | _ -> default)
               | _ -> default)
        in
        (* Eagerly evaluate serializer/deserializer args in the current env.
           This lets users define serializers as top-level variables or import
           them from .t files. The result is re-wrapped as Value(v) so the Nix
           emitter (which calls eval_expr_safe with empty env) can still
           resolve the value at code-generation time.
           IMPORTANT: only evaluate when the user actually supplied the arg —
           the default sentinels (varexpr "text", varexpr "default") are NOT
           string literals but variable-name look-ups that would fail in env. *)
        let rec validate_no_strings arg_name = function
          | VString s ->
              Some (Error.type_error (Printf.sprintf "String literals are not allowed for `%s` (got \"%s\"). Please use a symbol (e.g., ^%s)." arg_name s s))
          | VList items -> 
              List.fold_left (fun acc (_, v) -> match acc with Some _ -> acc | None -> validate_no_strings arg_name v) None items
          | VDict items -> 
              List.fold_left (fun acc (_, v) -> match acc with Some _ -> acc | None -> validate_no_strings arg_name v) None items
          | _ -> None
        in
        let lookup_serializer_arg name default =
          match List.assoc_opt (Some name) args with
          | Some e ->
            (* Closed strategies: a bare unbound name is never a strategy.
               Bound names (variables holding a strategy, `default`, runtime
               words) evaluate normally; anything unbound fails here naming
               the valid set and the strategy-dict form, instead of
               surfacing as a bare NameError far from the contract. *)
            (match e.node with
             | Var v when Env.find_opt v !env_ref = None && !Ast.node_resolver v = None ->
                 let valid = String.concat ", " (List.map (fun f -> "^" ^ f) Pipeline_validation.known_serializer_formats) in
                 Ast.mk_expr (Ast.Value (Error.type_error
                   (Printf.sprintf "Unknown strategy `%s` for `%s`. Valid built-in formats: %s. For a custom format, define a strategy dict [format: ^name, ...snippets] (see docs/serializers.md)."
                      v name valid)))
             | _ ->
                 let v = eval_expr env_ref e in
                 (match validate_no_strings name v with
                  | Some err -> Ast.mk_expr (Ast.Value err)
                  | None -> Ast.mk_expr (Ast.Value v)))
          | None -> default
        in
        let lookup_out_contract () =
          match List.assoc_opt (Some "out_contract") args with
          | None -> Ok None
          | Some e ->
              (match eval_expr env_ref e with
               | VContract c -> Ok (Some c)
               | VNA _ -> Ok None
               | VError _ as err -> Error err
               | other ->
                   Error (Error.type_error
                     (Printf.sprintf "Function `%s` expects `out_contract` to be a Contract value, got %s."
                        fn_name (Ast.Utils.type_name other))))
        in
        let lookup_in_contract () =
          match List.assoc_opt (Some "in_contract") args with
          | None -> Ok []
          | Some e ->
              (match eval_expr env_ref e with
               | VContract c -> Ok [(None, c)]
               | VNA _ -> Ok []
               | VError _ as err -> Error err
               | VList items ->
                   let rec go acc = function
                     | [] -> Ok (List.rev acc)
                     | (dep_opt, VContract c) :: rest -> go ((dep_opt, c) :: acc) rest
                     | (_, (VError _ as err)) :: _ -> Error err
                     | (_, other) :: _ ->
                         Error (Error.type_error
                           (Printf.sprintf "Function `%s` expects every `in_contract` entry to be a Contract value, got %s."
                              fn_name (Ast.Utils.type_name other)))
                   in
                   go [] items
               | VDict pairs ->
                   let rec go acc = function
                     | [] -> Ok (List.rev acc)
                     | (dep, VContract c) :: rest -> go ((Some dep, c) :: acc) rest
                     | (_, (VError _ as err)) :: _ -> Error err
                     | (_, other) :: _ ->
                         Error (Error.type_error
                           (Printf.sprintf "Function `%s` expects every `in_contract` entry to be a Contract value, got %s."
                              fn_name (Ast.Utils.type_name other)))
                   in
                   go [] pairs
               | other ->
                   Error (Error.type_error
                     (Printf.sprintf "Function `%s` expects `in_contract` to be a Contract or a named List/Dict of Contracts, got %s."
                        fn_name (Ast.Utils.type_name other))))
        in
        let lookup_env_vars () =
          let is_env_value = function
            | VString _ | VSymbol _ | VInt _ | VFloat _ | VBool _ | VNA _ -> true
            | _ -> false
          in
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
          match List.assoc_opt (Some "env_vars") args with
          | None -> Ok []
          | Some e ->
               (match eval_expr env_ref e with
                | VDict pairs ->
                     (match List.find_opt (fun (key, _) -> not (is_valid_env_var_name key)) pairs with
                      | Some (key, _) ->
                          Error (Error.type_error
                                   (Printf.sprintf
                                      "Function `%s` expects `env_vars` key `%s` to be a valid environment variable name ([A-Za-z_][A-Za-z0-9_]*)."
                                      fn_name key))
                      | None ->
                     (match List.find_opt (fun (_, v) -> not (is_env_value v)) pairs with
                      | None -> Ok pairs
                      | Some (key, _) ->
                          Error (Error.type_error
                                   (Printf.sprintf "Function `%s` expects environment variable `%s` to be a String, Symbol, Int, Float, Bool, or NA." fn_name key))))
                | VNA _ -> Ok []
                | _ ->
                    Error (Error.type_error (Printf.sprintf "Function `%s` expects `env_vars` to be a Dict." fn_name)))
        in
        let lookup_dependencies () =
          match List.assoc_opt (Some "deps") args with
          | None -> Ok None
          | Some e ->
              let extract_dep_name expr =
                match expr.node with
                | Var s -> Some s
                | Value (VString s) | Value (VSymbol s) ->
                    if String.starts_with ~prefix:"^" s then
                      Some (String.sub s 1 (String.length s - 1))
                    else Some s
                | _ -> None
              in
              let deps_type_error () =
                Error (Error.type_error (Printf.sprintf "Function `%s` expects `deps` to be a List of identifiers, Strings or Symbols." fn_name))
              in
              let rec extract_dep_names items =
                match items with
                | [] -> Ok []
                | (_, item_e) :: rest ->
                    (match extract_dep_name item_e with
                     | Some dep ->
                         (match extract_dep_names rest with
                          | Ok deps -> Ok (dep :: deps)
                          | Error _ as err -> err)
                     | None -> deps_type_error ())
              in
              (match e.node with
               | ListLit items ->
                   (match extract_dep_names items with
                    | Ok deps -> Ok (Some deps)
                    | Error _ as err -> err)
               | _ ->
                   (match extract_dep_name e with
                    | Some s -> Ok (Some [s])
                    | None -> deps_type_error ()))
        in
        let lookup_pattern () =
          match List.assoc_opt (Some "pattern") args with
          | None -> Ok None
          | Some pattern_expr_ast ->
              let extract_dep_name expr =
                match expr.node with
                | Var s -> Some s
                | Value (VString s) | Value (VSymbol s) ->
                    if String.starts_with ~prefix:"^" s then
                      Some (String.sub s 1 (String.length s - 1))
                    else Some s
                | _ -> None
              in
              let rec parse_pattern ast =
                match ast.node with
                | Call { fn = { node = Var "map_pattern"; _ }; args = call_args } ->
                    let rec extract_deps = function
                      | [] -> Ok []
                      | (_, arg_expr) :: rest ->
                          (match extract_dep_name arg_expr with
                           | Some name ->
                               (match extract_deps rest with
                                | Ok deps -> Ok (name :: deps)
                                | Error _ as err -> err)
                           | None ->
                               Error (Error.type_error "map_pattern expects node name symbols or strings"))
                    in
                    (match extract_deps call_args with
                     | Ok deps ->
                         if deps <> [] then Ok (PatternMap deps)
                         else Error (Error.value_error "map_pattern requires at least one dependency")
                     | Error _ as err -> err)

                 | Call { fn = { node = Var "cross_pattern"; _ }; args = call_args } ->
                    let rec extract_subs = function
                      | [] -> Ok []
                      | (_, arg_expr) :: rest ->
                          (match parse_pattern arg_expr with
                           | Ok sub ->
                               (match extract_subs rest with
                                | Ok subs -> Ok (sub :: subs)
                                | Error _ as err -> err)
                           | Error _ as err -> err)
                    in
                    (match extract_subs call_args with
                     | Ok subs when List.length subs >= 2 -> Ok (PatternCross subs)
                     | Ok _ -> Error (Error.value_error "cross_pattern requires at least two sub-patterns")
                     | Error _ as err -> err)
                | Call { fn = { node = Var "slice_pattern"; _ }; args = call_args } ->
                    (match call_args with
                     | [ (_, dep_expr); (_, list_expr) ] ->
                         (match extract_dep_name dep_expr with
                          | Some dep ->
                              let rec extract_ints = function
                                | [] -> Ok []
                                | (_, item_expr) :: rest ->
                                    (match item_expr.node with
                                     | Value (VInt i) ->
                                         (match extract_ints rest with
                                          | Ok ints -> Ok (i :: ints)
                                          | Error _ as err -> err)
                                     | _ -> Error (Error.type_error "slice_pattern expects a list of integer indices"))
                              in
                              (match list_expr.node with
                               | ListLit items ->
                                   (match extract_ints items with
                                   | Ok ints ->
                                       if ints <> [] then Ok (PatternSlice (dep, ints))
                                       else Error (Error.value_error "slice_pattern requires at least one index")
                                   | Error _ as err -> err)
                               | _ -> Error (Error.type_error "slice_pattern expects a list of integer indices as the second argument"))
                          | None -> Error (Error.type_error "slice_pattern expects a dependency name as the first argument"))
                     | _ -> Error (Error.arity_error_named "slice_pattern" 2 (List.length call_args)))
                 | Call { fn = { node = Var "head_pattern"; _ }; args = call_args } ->
                     (match call_args with
                      | [ (_, dep_expr); (_, n_expr) ] ->
                          (match extract_dep_name dep_expr, n_expr.node with
                           | Some dep, Value (VInt n) when n > 0 -> Ok (PatternHead (dep, n))
                           | Some _, Value (VInt n) -> Error (Error.value_error (Printf.sprintf "head_pattern requires a positive count, got %d" n))
                           | _ -> Error (Error.type_error "head_pattern expects a dependency name and an integer count"))
                      | _ -> Error (Error.arity_error_named "head_pattern" 2 (List.length call_args)))
                 | Call { fn = { node = Var "tail_pattern"; _ }; args = call_args } ->
                     (match call_args with
                      | [ (_, dep_expr); (_, n_expr) ] ->
                          (match extract_dep_name dep_expr, n_expr.node with
                           | Some dep, Value (VInt n) when n > 0 -> Ok (PatternTail (dep, n))
                           | Some _, Value (VInt n) -> Error (Error.value_error (Printf.sprintf "tail_pattern requires a positive count, got %d" n))
                           | _ -> Error (Error.type_error "tail_pattern expects a dependency name and an integer count"))
                      | _ -> Error (Error.arity_error_named "tail_pattern" 2 (List.length call_args)))
                 | Call { fn = { node = Var "sample_pattern"; _ }; args = call_args } ->
                     (match call_args with
                      | [ (_, dep_expr); (_, n_expr) ] ->
                          (match extract_dep_name dep_expr, n_expr.node with
                           | Some dep, Value (VInt n) when n > 0 -> Ok (PatternSample (dep, n))
                           | Some _, Value (VInt n) -> Error (Error.value_error (Printf.sprintf "sample_pattern requires a positive count, got %d" n))
                           | _ -> Error (Error.type_error "sample_pattern expects a dependency name and an integer count"))
                      | _ -> Error (Error.arity_error_named "sample_pattern" 2 (List.length call_args)))
                | other ->
                    Error (Error.type_error
                      (Printf.sprintf "Unsupported pattern= value: expected map_pattern(...), cross_pattern(...), slice_pattern(...), head_pattern(...), tail_pattern(...), or sample_pattern(...), got: %s"
                         (Nix_unparse.expr_to_string (Ast.mk_expr other))))
              in
               (match parse_pattern pattern_expr_ast with
                | Ok pat -> Ok (Some pat)
                | Error _ as err -> err)
         in
         let lookup_iteration () =
           match List.assoc_opt (Some "iteration") args with
           | None -> Ok "vector"
            | Some { node = Value ((VString ("vector" | "list") | VSymbol ("vector" | "list")) as v); _ } ->
               Ok (match v with VString s -> s | VSymbol s -> s | _ -> "vector")
           | Some { node = Value (VString bad | VSymbol bad); _ } ->
               Error (Error.value_error
                 (Printf.sprintf "Function `%s` invalid iteration value \"%s\". Expected \"vector\" or \"list\"." fn_name bad))
           | Some e ->
               (match eval_expr env_ref e with
                | (VString ("vector" | "list") | VSymbol ("vector" | "list")) as v ->
                    Ok (match v with VString s -> s | VSymbol s -> s | _ -> "vector")
                | VString bad | VSymbol bad ->
                    Error (Error.value_error
                      (Printf.sprintf "Function `%s` invalid iteration value \"%s\". Expected \"vector\" or \"list\"." fn_name bad))
                | other ->
                    Error (Error.type_error
                      (Printf.sprintf "Function `%s` expects `iteration` to be a String or Symbol, got %s." fn_name (Ast.Utils.type_name other))))
         in
         let lookup_runtime_args () =
          let rec is_arg_value ~allow_list = function
            | VString _ | VSymbol _ | VInt _ | VFloat _ | VBool _ | VNA _ -> true
            | VList items when allow_list ->
                List.for_all (fun (_, v) -> is_arg_value ~allow_list:false v) items
            | _ -> false
          in
          match List.assoc_opt (Some "args") args with
          | None -> Ok []
          | Some e ->
              (match eval_expr env_ref e with
               | VDict pairs ->
                    (match List.find_opt (fun (_, v) -> not (is_arg_value ~allow_list:true v)) pairs with
                     | None -> Ok pairs
                     | Some (key, _) ->
                         Error (Error.type_error
                                  (Printf.sprintf "Function `%s` expects runtime arg `%s` to be a String, Symbol, Int, Float, Bool, NA, or List of those values." fn_name key)))
               | VList items ->
                    (match List.find_opt (fun (_, v) -> not (is_arg_value ~allow_list:false v)) items with
                     | None -> Ok (List.mapi (fun i (_, v) -> (string_of_int i, v)) items)
                     | Some _ ->
                         Error (Error.type_error
                                  (Printf.sprintf "Function `%s` expects `args` list items to be String, Symbol, Int, Float, Bool, or NA values." fn_name)))
               | VNA _ -> Ok []
               | _ ->
                   Error (Error.type_error (Printf.sprintf "Function `%s` expects `args` to be a Dict or List." fn_name)))
        in
        let lookup_list name =
          match List.assoc_opt (Some name) args with
          | Some { node = ListLit items; _ } -> List.map snd items
          | Some expr -> [expr]
          | None -> []
        in
      let eval_string name default =
        match eval_expr env_ref (lookup_arg name (vexpr (VString default))) with
        | VString s -> s | VSymbol s -> s | _ -> default
      in
      let eval_bool name default =
        match eval_expr env_ref (lookup_arg name (vexpr (VBool default))) with
        | VBool b -> b | _ -> default
      in
      (* Evaluate the optional script argument — must be a string path to a .R, .py, or .qmd file *)
      let explicit_script_path_opt =
        match List.assoc_opt (Some "script") args with
        | Some e ->
            (match eval_expr env_ref e with
             | VString s -> Some s
             | VSymbol s -> Some s
             | _ -> None)
        | None -> None
      in
      let shell_opt =
        match List.assoc_opt (Some "shell") args with
        | Some e -> (match eval_expr env_ref e with VString s -> Some s | VSymbol s -> Some s | _ -> None)
        | None -> None
      in
      let shell_args = lookup_list "shell_args" in
      let command = lookup_arg "command" (vexpr ((VNA NAGeneric))) in
      let un_flake =
        match List.assoc_opt (Some "flake") args with
        | Some e -> (match eval_expr env_ref e with VString s -> Some s | VSymbol s -> Some s | _ -> None)
        | None -> None
      in
      (match lookup_env_vars (), lookup_runtime_args (), lookup_dependencies (), lookup_pattern (), lookup_iteration (), lookup_in_contract (), lookup_out_contract () with
      | Error err, _, _, _, _, _, _ | _, Error err, _, _, _, _, _ | _, _, Error err, _, _, _, _
      | _, _, _, Error err, _, _, _ | _, _, _, _, Error err, _, _
      | _, _, _, _, _, Error err, _ | _, _, _, _, _, _, Error err -> err
      | Ok un_env_vars, Ok un_args, Ok un_dependencies, Ok un_pattern, Ok un_iteration, Ok un_in_contracts, Ok un_out_contract ->
          let arg_path_opt =
            let find_path key =
              match List.assoc_opt key un_args with
              | Some (VString s) -> Some s
              | Some (VSymbol s) -> Some s
              | _ -> None
            in
            List.find_map find_path [ "path"; "file"; "qmd_file"; "input" ]
          in
          let has_command = match command.node with Value ((VNA NAGeneric)) -> false | _ -> true in
          let execution_path_opt =
            match explicit_script_path_opt with
            | Some _ as s -> s
            | None -> if has_command then None else arg_path_opt
          in
          if has_command && explicit_script_path_opt <> None then
            Error.make_error TypeError (Printf.sprintf "%s() cannot use both 'command' and 'script' arguments — choose one." fn_name)
          else
             let default_runtime = match name with
               | "pyn" -> "Python"
               | "rn" -> "R"
               | "jln" -> "Julia"
               | "qn" -> "Quarto"
               | "shn" -> "sh"
               | _ -> "T"
             in
            (* Auto-detect runtime from script/arg extension only if not explicit *)
            let runtime =
              let explicit = eval_string "runtime" "" in
              if explicit <> "" then explicit
              else match explicit_script_path_opt with
                | Some path -> (match Filename.extension path with ".R" -> "R" | ".py" -> "Python" | ".qmd" -> "Quarto" | ".sh" -> "sh" | _ -> default_runtime)
                | None -> (match arg_path_opt with
                    | Some path when not has_command -> (match Filename.extension path with ".R" -> "R" | ".py" -> "Python" | ".qmd" -> "Quarto" | ".sh" -> "sh" | _ -> default_runtime)
                    | _ -> default_runtime)
            in
            if has_command && runtime = "Quarto" then
              Error.make_error TypeError "Quarto nodes require a script and do not support inlined `command` blocks."
            else
              let has_stdout_capture =
                match List.assoc_opt (Some "capture") args with
                | Some e -> (match eval_expr env_ref e with VString "stdout" | VSymbol "stdout" -> true | _ -> false)
                | None -> false
              in
              let default_serializer =
                if has_stdout_capture || runtime = "sh" then varexpr "text"
                else varexpr "default"
              in
              let default_deserializer =
                if has_stdout_capture || runtime = "sh" then varexpr "text"
                else varexpr "default"
              in
              let un_command, un_script =
                match execution_path_opt with
                | Some path ->
                    let ids = try
                      let ic = open_in path in
                      let content = Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
                        let n = in_channel_length ic in
                        let buf = Bytes.create n in
                        really_input ic buf 0 n;
                        Bytes.to_string buf)
                      in Ast.extract_identifiers ~lang:(Some (Ast.lang_of_runtime runtime)) content
                    with Sys_error _ | End_of_file -> []
                    in (Ast.mk_expr (RawCode { raw_text = ""; raw_identifiers = ids }), Some path)
                | None -> (command, None)
              in
              let base_includes = lookup_list "include" in
              let un_includes = match arg_path_opt with
                | Some p when has_command ->
                    let already_included = List.exists (function { node = Value (VString s); _ } | { node = Value (VSymbol s); _ } -> s = p | _ -> false) base_includes in
                    if already_included then base_includes else base_includes @ [vexpr (VString p)]
                | _ -> base_includes
              in
               if runtime = "Quarto" && un_script = None then
                Error.make_error TypeError
                  "Node with runtime `Quarto` requires `script` or `args.path`/`args.file`/`args.qmd_file`/`args.input` to point to a `.qmd` file."
              else
                (* Strategy errors (unknown bare names, string literals)
                   fail the node() call itself so they surface at
                   construction and check time, instead of lying buried
                   inside the serializer field until build time. *)
                let ser_expr = lookup_serializer_arg "serializer" default_serializer in
                let des_expr = lookup_serializer_arg "deserializer" default_deserializer in
                (match ser_expr.node, des_expr.node with
                 | Value (VError e), _ | _, Value (VError e) -> VError e
                 | _ ->
              if runtime <> "T" && runtime <> "Quarto" then
                match un_command.node with
                | RawCode _ ->
                    VNode {
                      un_command; un_script; un_runtime = runtime;
                      un_serializer = ser_expr;
                      un_deserializer = des_expr;
                      un_env_vars; un_args;
                      un_shell = shell_opt;
                      un_shell_args = shell_args;
                      un_functions = lookup_list "functions";
                      un_includes;
                      un_noop = eval_bool "noop" false;
                      un_dependencies;
                      un_pattern;
                      un_iteration;
                      un_flake;
                      un_in_contracts;
                      un_out_contract;


                    }
                | Value (VString _) | Value (VSymbol _) | Value ((VNA NAGeneric)) when runtime = "sh" ->
                    VNode {
                      un_command; un_script; un_runtime = runtime;
                      un_serializer = ser_expr;
                      un_deserializer = des_expr;
                      un_env_vars; un_args;
                      un_shell = shell_opt;
                      un_shell_args = shell_args;
                      un_functions = lookup_list "functions";
                      un_includes;
                      un_noop = eval_bool "noop" false;
                      un_dependencies;
                      un_pattern;
                      un_iteration;
                      un_flake;
                      un_in_contracts;
                      un_out_contract;


                    }
                | _ when Option.is_some un_script ->
                    VNode {
                      un_command; un_script; un_runtime = runtime;
                      un_serializer = ser_expr;
                      un_deserializer = des_expr;
                      un_env_vars; un_args;
                      un_shell = shell_opt;
                      un_shell_args = shell_args;
                      un_functions = lookup_list "functions";
                      un_includes;
                      un_noop = eval_bool "noop" false;
                      un_dependencies;
                      un_pattern;
                      un_iteration;
                      un_flake;
                      un_in_contracts;
                      un_out_contract;


                    }
                | _ ->
                    let msg = Printf.sprintf "Node with runtime `%s` requires command to be wrapped in <{ ... }> blocks (RawCode), or use the 'script' argument to point to a .R, .py, .sh, or .qmd file." runtime in
                    Error.make_error TypeError msg
              else
                VNode {
                  un_command; un_script; un_runtime = runtime;
                  un_serializer = ser_expr;
                  un_deserializer = des_expr;
                  un_env_vars; un_args;
                  un_shell = shell_opt;
                  un_shell_args = shell_args;
                  un_functions = lookup_list "functions";
                  un_includes;
                  un_noop = eval_bool "noop" false;
                  un_dependencies;
                  un_pattern;
                  un_iteration;
                  un_flake;
                  un_in_contracts;
                  un_out_contract;
                })
)
    | Call { fn; args } ->
        (match fn.node with
         | Var fname when not (Env.mem fname !env_ref) ->
             (* Unbound call head: it may be a union case (`Circle(1.0)`).
                Bound names always resolve normally (never reach here), so
                no shadowing surprise. Zero candidate cases fall through to
                the ordinary path (same NameError with suggestions as
                before); several candidates fail naming every owner type. *)
             (match find_union_case !env_ref fname with
              | [] ->
                  let fn_val = Utils.unwrap_value (eval_expr env_ref fn) in
                  eval_call env_ref fn_val args
              | [(tname, payload_types)] ->
                  (* Case payloads are positional (records own the named
                     style). A named argument here names nothing, so it
                     fails instead of silently dropping the name. *)
                  (match List.find_opt (fun (n, _) -> n <> None) args with
                   | Some _ ->
                       Error.make_error Ast.ArityError
                         (Printf.sprintf "Case `%s` of `%s` takes positional arguments only." fname tname)
                   | None ->
                       let arg_vals = List.map (fun (_, e) -> eval_expr env_ref e) args in
                       construct_union_case tname fname payload_types arg_vals)
              | candidates ->
                  let owners = String.concat ", " (List.map fst candidates |> List.sort_uniq String.compare) in
                  Error.make_error Ast.NameError
                    (Printf.sprintf "Case `%s` is defined by types %s. Rename one case." fname owners))
         | _ ->
             let fn_val = Utils.unwrap_value (eval_expr env_ref fn) in
             eval_call env_ref fn_val args)

    | Lambda l -> VLambda { l with env = Some !env_ref } (* Capture the current environment *)


    (* Structural expressions *)
    | ListLit items -> eval_list_lit env_ref items
    | DictLit pairs -> eval_dict_lit env_ref pairs
    | DotAccess { target; field } -> eval_dot_access env_ref target field
    | RawCode { raw_text; _ } -> VRawCode raw_text
    | Block stmts -> eval_block env_ref stmts
    | PipelineDef nodes -> eval_pipeline env_ref nodes
    | PipelineOfDef nodes -> eval_pipeline_of env_ref nodes
    | IntentDef pairs -> eval_intent env_ref pairs
  in
  attach_expr_location expr result

and eval_block env_ref stmts =
  let rec loop () = function
    | [] -> (VNA NAGeneric)
    | [stmt] -> 
        let (v, new_env) = eval_statement !env_ref stmt in
        env_ref := new_env;
        v
    | stmt :: rest ->
        let old_env = !env_ref in
        let (v, new_env) = eval_statement old_env stmt in
        env_ref := new_env;
        (match stmt.node, v with
          | (Assignment _ | Reassignment _), VError _ when new_env == old_env -> v
          | (Assignment _ | Reassignment _), VError _ -> loop () rest
          | _, VError _ -> v
          | _ -> loop () rest)
  in
  loop () stmts

(* --- Phase 6: Intent Block Evaluation --- *)

(** Evaluate an intent block definition *)
and eval_intent env_ref pairs =
  let evaluated = List.map (fun (k, e) ->
    let v = eval_expr env_ref e in
    match v with
    | VString s -> Ok (k, s)
    | VError _ -> Error v
    | _ -> Ok (k, Utils.value_to_string v)
  ) pairs in
  match List.find_opt (fun r -> match r with Error _ -> true | _ -> false) evaluated with
  | Some (Error e) -> e
  | _ ->
    let fields = List.map (fun r -> match r with Ok p -> p | _ -> ("", "")) evaluated in
    VIntent { intent_fields = fields }

(* --- Phase 3: Pipeline Evaluation --- *)

(** Extract free variable names from an expression *)
and free_vars (expr : Ast.expr) : string list =
  let rec collect is_call_target bound = function
    | { node = Value _; _ } -> []
    | { node = Var s; _ } -> if is_call_target || List.mem s bound then [] else [s]
    | { node = ColumnRef _; _ } -> []
    | { node = Call { fn; args }; _ } ->
        collect true bound fn @ List.concat_map (fun (_, e) -> collect false bound e) args
    | { node = Lambda { body; params; _ }; _ } ->
        let bound = params @ bound in
        collect false bound body
    | { node = IfElse { cond; then_; else_ }; _ } ->
        collect false bound cond @ collect false bound then_ @ collect false bound else_
    | { node = Match { scrutinee; cases }; _ } ->
        let collect_case (pattern, body) =
          let rec bound_vars = function
            | PWildcard | PNA -> []
            | PVar name -> [name]
            | PError None -> []
            | PError (Some name) -> [name]
            | PUnion { pu_args; _ } -> List.concat_map bound_vars pu_args
            | PList (patterns, rest) ->
                let names = List.concat_map bound_vars patterns in
                match rest with
                | Some name -> name :: names
                | None -> names
          in
          let bound = bound_vars pattern @ bound in
          collect false bound body
        in
        collect false bound scrutinee @ List.concat_map collect_case cases
    | { node = ListLit items; _ } -> List.concat_map (fun (_, e) -> collect false bound e) items
    | { node = DictLit pairs; _ } -> List.concat_map (fun (_, e) -> collect false bound e) pairs
    | { node = BinOp { left; right; _ }; _ } -> collect false bound left @ collect false bound right
    | { node = UnOp { operand; _ }; _ } -> collect false bound operand
    | { node = BroadcastOp { left; right; _ }; _ } -> collect false bound left @ collect false bound right
    | { node = DotAccess { target; _ }; _ } -> collect false bound target
    | { node = RawCode { raw_identifiers; _ }; _ } -> raw_identifiers  (* Lexically extracted identifiers for dependency detection *)
    | { node = Block stmts; _ } ->
        (* Names bound by assignments earlier in the block are not free variables
           of the block: a later statement may reference them (e.g. `x = 1` then
           `[out: x]`) without creating a pipeline node dependency. *)
        let _, free =
          List.fold_left (fun (bound, acc) stmt ->
            let fv, bound = collect_stmt false bound stmt in
            (bound, acc @ fv)) (bound, []) stmts
        in
        free
    | { node = PipelineDef _; _ } -> []
    | { node = PipelineOfDef nodes; _ } -> List.concat_map (fun (_, e) -> collect false bound e) nodes
    | { node = IntentDef pairs; _ } -> List.concat_map (fun (_, e) -> collect false bound e) pairs
    | { node = Unquote e; _ } | { node = UnquoteSplice e; _ } -> collect false bound e
    | { node = ShellExpr _; _ } -> []

  and collect_stmt is_call_target bound = function
    | { node = Expression e; _ } -> (collect is_call_target bound e, bound)
    | { node = Assignment { name; expr; _ }; _ } ->
        let fv = collect false bound expr in
        (fv, name :: bound)
    | { node = Reassignment { expr; _ }; _ } -> (collect false bound expr, bound)
    (* A type declaration binds its name with no free variables. *)
    | { node = TypeDecl { tname; _ }; _ } -> ([], tname :: bound)
    | { node = Import _ | ImportPackage _ | ImportFrom _ | ImportFileFrom _; _ } -> ([], bound)
  in
  let vars = collect false [] expr in
  List.sort_uniq String.compare vars

(** Topological sort of pipeline nodes based on dependencies *)
and topo_sort (nodes : (string * 'a) list) (deps : (string * string list) list) : (string list, string) result =
  let node_names = List.map fst nodes in
  let visited = Hashtbl.create (List.length nodes) in
  let in_progress = Hashtbl.create (List.length nodes) in
  let order = ref [] in
  let rec visit name =
    if Hashtbl.mem visited name then Ok ()
    else if Hashtbl.mem in_progress name then Error name
    else begin
      Hashtbl.add in_progress name true;
      let node_deps = match List.assoc_opt name deps with Some d -> d | None -> [] in
      let result = List.fold_left (fun acc dep ->
        match acc with
        | Error _ as e -> e
        | Ok () ->
          if List.mem dep node_names then visit dep
          else Ok ()
      ) (Ok ()) node_deps in
      match result with
      | Error _ as e -> e
      | Ok () ->
        Hashtbl.remove in_progress name;
        Hashtbl.add visited name true;
        order := name :: !order;
        Ok ()
    end
  in
  let result = List.fold_left (fun acc name ->
    match acc with
    | Error _ as e -> e
    | Ok () -> visit name
  ) (Ok ()) node_names in
  match result with
  | Error name -> Error name
  | Ok () -> Ok (List.rev !order)

and eval_pipeline_of env_ref (nodes : (string * Ast.expr) list) : value =
  let pipelines = ref [] in
  let error = ref None in
  List.iter (fun (name, expr) ->
    if !error <> None then ()
    else
      let v = eval_expr env_ref expr in
      match v with
      | VError _ as err -> error := Some err
      | VPipeline _ | VMetaPipeline _ ->
          pipelines := (name, v) :: !pipelines
      | _ -> error := Some (Error.type_error (Printf.sprintf "Expected a Pipeline or MetaPipeline for sub-pipeline '%s'" name))
  ) nodes;
  match !error with
  | Some err -> err
  | None ->
      let pipelines = List.rev !pipelines in
      VMetaPipeline { mp_pipelines = pipelines }

(** Evaluate a pipeline definition *)
and eval_pipeline ?(verbose=true) env_ref (nodes : (string * Ast.expr) list) : value =
  (match List.find_opt (fun (name, _) ->
    let parts = String.split_on_char '_' name in
    List.length parts >= 3
    && List.nth parts (List.length parts - 2) = "branch"
    && let last = List.nth parts (List.length parts - 1) in
       String.length last > 0
       && String.for_all (fun c -> c >= '0' && c <= '9') last
  ) nodes with
  | Some (bad_name, _) ->
    Error.make_error NameError
      (Printf.sprintf "Node name `%s` ends with `_branch_N` which is reserved for auto-generated branch nodes from pattern expansion. Choose a different name." bad_name)
  | None ->
  (match List.find_opt (fun (name, _) ->
    Reserved_names.is_reserved_node_name name
  ) nodes with
  | Some (res_name, _) ->
    Error.make_error NameError (Reserved_names.reserved_error_message res_name)
  | None ->
  (match List.find_opt (fun (n, _) ->
    List.length (List.filter (fun (n', _) -> n' = n) nodes) > 1
  ) nodes with
  | Some (dup_name, _) ->
    Error.make_error NameError
      (Printf.sprintf "Duplicate node name `%s` in pipeline." dup_name)
  | None ->
  (* Direct child expressions of each AST form, shared by the substitution
     walk and the reassignment check below: a new expression form is listed
     in exactly one place per function. Both matches are deliberately
     exhaustive (no wildcard) so that adding a constructor to Ast.expr_node
     breaks the build here until both traversals account for it. Binder forms
     (Block, Lambda) return [] because the callers thread scope themselves;
     leaf and nested-pipeline forms return [] because substitution leaves
     them untouched. *)
  let child_exprs expr =
    match expr.node with
    | Call { fn; args } -> fn :: List.map snd args
    | ListLit items -> List.map snd items
    | DictLit pairs -> List.map snd pairs
    | BinOp { left; right; _ } | BroadcastOp { left; right; _ } -> [ left; right ]
    | UnOp { operand; _ } -> [ operand ]
    | DotAccess { target; _ } -> [ target ]
    | IfElse { cond; then_; else_ } -> [ cond; then_; else_ ]
    | Match { scrutinee; cases } -> scrutinee :: List.map snd cases
    | Unquote e | UnquoteSplice e -> [ e ]
    | Value _ | Var _ | ColumnRef _ | Lambda _ | Block _
    | RawCode _ | PipelineDef _ | PipelineOfDef _ | IntentDef _ | ShellExpr _ -> []
  in

  (* Rebuild an expression with each direct child transformed by [f].
     Companion to [child_exprs]: same case list, same exhaustiveness guard,
     so the two cannot drift apart. *)
  let map_children f expr =
    match expr.node with
    | Call { fn; args } ->
        { expr with node = Call { fn = f fn; args = List.map (fun (n, e) -> (n, f e)) args } }
    | ListLit items ->
        { expr with node = ListLit (List.map (fun (n, e) -> (n, f e)) items) }
    | DictLit pairs ->
        { expr with node = DictLit (List.map (fun (k, v) -> (k, f v)) pairs) }
    | BinOp b ->
        { expr with node = BinOp { b with left = f b.left; right = f b.right } }
    | BroadcastOp b ->
        { expr with node = BroadcastOp { b with left = f b.left; right = f b.right } }
    | UnOp u ->
        { expr with node = UnOp { u with operand = f u.operand } }
    | DotAccess d ->
        { expr with node = DotAccess { d with target = f d.target } }
    | IfElse c ->
        { expr with node = IfElse { cond = f c.cond; then_ = f c.then_; else_ = f c.else_ } }
    | Match m ->
        { expr with node = Match { scrutinee = f m.scrutinee; cases = List.map (fun (pat, body) -> (pat, f body)) m.cases } }
    | Unquote e ->
        { expr with node = Unquote (f e) }
    | UnquoteSplice e ->
        { expr with node = UnquoteSplice (f e) }
    | Value _ | Var _ | ColumnRef _ | Lambda _ | Block _
    | RawCode _ | PipelineDef _ | PipelineOfDef _ | IntentDef _ | ShellExpr _ -> expr
  in

  (* Reject reassignment of captured outer variables inside node command
     blocks. Node scripts run in a fresh environment (Nix sandbox), so a
     `x := ...` whose `x` is neither a sibling node nor bound earlier in the
     block would dangle: the target cannot be inlined, and later reads would
     inline the stale outer value (returning e.g. 100 instead of 2).
     Returns [Some name] for the first offending reassignment target. *)
  let block_reassign_error env node_names expr =
    let rec scan names expr =
      match expr.node with
      | Block stmts -> scan_stmts names stmts
      | Lambda l -> scan (l.params @ names) l.body
      (* Quoted code runs later, at runtime, so construction-time
         reassignment rules do not apply inside it. *)
      | Call { fn; _ }
        when (match fn.node with Var ("to_expr" | "quo") -> true | _ -> false) ->
          None
      | _ -> List.find_map (scan names) (child_exprs expr)
    and scan_stmts names = function
      | [] -> None
      | stmt :: rest ->
          (match stmt.node with
           | Assignment a ->
               (match scan names a.expr with
                | Some _ as e -> e
                | None -> scan_stmts (a.name :: names) rest)
           | Reassignment r ->
               (match scan names r.expr with
                | Some _ as e -> e
                | None ->
                    if List.mem r.name names || not (Env.mem r.name env) then
                      scan_stmts (r.name :: names) rest
                    else
                      (* Functions, builtins, and symbols resolve at runtime
                         (closures, reserved-keyword checks); only
                         stale-inlined data needs the construction error. *)
                      (match Env.find_opt r.name env with
                       | Some (VLambda _ | VBuiltin _ | VSymbol _) ->
                           scan_stmts (r.name :: names) rest
                       | _ -> Some r.name))
           | Expression e ->
               (match scan names e with
                | Some _ as e -> e
                | None -> scan_stmts names rest)
           | _ -> scan_stmts names rest)
    in
    scan node_names expr
  in

  let rec substitute_env_vars env node_names expr =
    let sub = substitute_env_vars env node_names in
    match expr.node with
    | Var name ->
        if not (List.mem name node_names) && Env.mem name env then
          let v = Env.find name env in
          (match v with
           | VLambda _ | VBuiltin _ -> expr
           | _ -> { expr with node = Value v })
        else
          expr
    | Lambda l ->
        let inner_node_names = l.params @ node_names in
        { expr with node = Lambda { l with body = substitute_env_vars env inner_node_names l.body } }
    | Block stmts ->
        (* Walk statements left to right, tracking locally assigned names
           so later references resolve to the local binding instead of an
           outer variable with the same name. Reassignment also binds from
           that point on (a reassigned sibling/local name stays local, so a
           trailing read can never inline a stale outer value).
           Reassigning a captured outer variable is rejected at construction
           time (see block_reassign_error), so it cannot reach this walk
           through a valid pipeline. *)
        let rec walk names = function
          | [] -> []
          | stmt :: rest ->
              (match stmt.node with
               | Expression e ->
                   { stmt with node = Expression (substitute_env_vars env names e) }
                   :: walk names rest
               | Assignment a ->
                   let e' = substitute_env_vars env names a.expr in
                   { stmt with node = Assignment { a with expr = e' } }
                   :: walk (a.name :: names) rest
               | Reassignment r ->
                   let e' = substitute_env_vars env names r.expr in
                   { stmt with node = Reassignment { r with expr = e' } }
                   :: walk (r.name :: names) rest
               | _ -> stmt :: walk names rest)
        in
        { expr with node = Block (walk node_names stmts) }
    (* All remaining forms are pure child maps; [map_children] keeps this arm
       and [child_exprs] in lockstep (both exhaustive, no wildcard). *)
    | _ -> map_children sub expr
  in

  let default_un expr = {
    un_command = expr;
    un_script = None;
    un_runtime = "T";
    un_serializer = varexpr "default";
    un_deserializer = varexpr "default";
    un_env_vars = [];
    un_args = [];
    un_shell = None;
    un_shell_args = [];
    un_functions = [];
    un_includes = [];
    un_noop = false;
    un_dependencies = None;
    un_pattern = None;
    un_iteration = "vector";
    un_flake = None;
    un_in_contracts = [];
    un_out_contract = None;
  } in  let wrap_computed_node cn = {
    un_command = vexpr (VComputedNode cn);
    un_script = None;
    un_runtime = cn.cn_runtime;
    un_serializer = vexpr (VString cn.cn_serializer);
    un_deserializer = varexpr "default";
    un_env_vars = [];
    un_args = [];
    un_shell = None;
    un_shell_args = [];
    un_functions = [];
    un_includes = [];
    un_noop = false;
    un_dependencies = None;
    un_pattern = None;
    un_iteration = "vector";
    un_flake = cn.cn_flake;
    un_in_contracts = [];
    un_out_contract = None;
  } in

  (* Desugar nodes into enriched structures with defaults.
     We evaluate potential node expressions early so pre-defined nodes
     (e.g. `p = pipeline { data = data_node }`) are correctly imported.
     If a NameError occurs (e.g. `b = a` referencing an undefined sibling `a`), 
     we catch it and defer it as an unbuilt node so pipeline topological
     sorting can resolve it as an internal dependency.

     node_when/node_fork are handled BEFORE the generic node-call path so
     that errors in their condition expressions (including NameError from
     typos in condition references) propagate immediately rather than being
     misinterpreted as forward-references to sibling nodes. *)
  let desugar_node (name, node_expr) : (string * Ast.unbuilt_node option, value) result =
    let node_names = List.map fst nodes in
    let node_expr = substitute_env_vars !env_ref node_names node_expr in
    (* node_when/node_fork — resolve conditions at construction time;
       any VError (including NameError) propagates immediately. *)
    let when_fork_fn_name = match node_expr.node with
      | Call { fn = { node = Var ("node_when" | "node_fork" as n); _ }; _ } -> Some n
      | _ -> None
    in
    match when_fork_fn_name with
    | Some fn_name ->
        (match eval_expr env_ref node_expr with
         | VNode un -> Ok (name, Some un)
         | VNullNode -> Ok (name, None)
         | VComputedNode cn -> Ok (name, Some (wrap_computed_node cn))
         | VError _ as e ->
             let annotated = match e with
               | VError err when not (List.mem_assoc "node_name" err.context) ->
                   VError { err with context = ("node_name", VString name) :: err.context }
               | _ -> e
             in
             Error annotated
         | other ->
             Error (Error.type_error
               (Printf.sprintf "Function `%s` must return a Node value, got %s."
                  fn_name (Ast.Utils.type_name other))))
    | None ->
        let is_node_call = match node_expr.node with
          | Call { fn = { node = Var ("node" | "pyn" | "rn" | "jln" | "qn" | "shn" | "fetchurl"); _ }; _ }
          | Var _ | ColumnRef _ | DotAccess _ | Value (VNode _) | Value (VComputedNode _) -> true
          | _ -> false
        in
        if is_node_call then
          match eval_expr env_ref node_expr with
          | VNode un -> Ok (name, Some un)
          | VNullNode -> Ok (name, None)
          | VComputedNode cn -> Ok (name, Some (wrap_computed_node cn))
          | VError { code = NameError; _ } -> Ok (name, Some (default_un node_expr))
          | VError _ as e -> Error e
          | _ -> Ok (name, Some (default_un node_expr))
        else
          Ok (name, Some (default_un node_expr))
  in

  let rec desugar_all acc = function
    | [] -> Ok (List.rev acc)
    | node :: rest ->
        (match desugar_node node with
         | Error err -> Error err
         | Ok (name, Some un) -> desugar_all ((name, un) :: acc) rest
         | Ok (_, None) -> desugar_all acc rest)
  in

  let saved_pipeline_construction_mode = !pipeline_construction_mode in
  pipeline_construction_mode := true;
  let result = Fun.protect ~finally:(fun () ->
    pipeline_construction_mode := saved_pipeline_construction_mode)
    (fun () ->
       let all_names = List.map fst nodes in
       match List.find_map (fun (n, e) ->
         match block_reassign_error !env_ref all_names e with
         | Some bad -> Some (n, bad)
         | None -> None) nodes with
       | Some (n, bad) ->
           Error (Error.make_error NameError
             (Printf.sprintf "Cannot reassign variable `%s` inside node `%s`: it is bound outside the pipeline, and node scripts run in a fresh environment. Bind it locally first (e.g. `%s = ...`)." bad n bad))
       | None -> desugar_all [] nodes)
  in
  match result with
  | Error err -> err
  | Ok desugared_nodes ->
  
  (* Compute dependencies based on the 'command' part of the desugared node.
     A free variable counts as a pipeline dependency iff it is:
     (a) the name of another node defined in THIS pipeline block, or
     (b) NOT bound in the outer environment at all — meaning it is an unresolved
         reference intended to be satisfied by another pipeline via `chain`. *)
  let node_names = List.map fst desugared_nodes in
  let rec compute_deps acc = function
    | [] -> Ok (List.rev acc)
    | (name, un) :: rest ->
        (match un.un_dependencies with
         | Some explicit ->
             if List.mem name explicit then
               Error (Error.structural_error (Printf.sprintf
                 "Self-referential node: `%s` lists itself in `deps`." name))
             else
               (* Validate that all explicit deps are known sibling nodes in this pipeline *)
               let unknown = List.filter (fun d -> not (List.mem d node_names)) explicit in
               if unknown <> [] then
                 Error (Error.structural_error (Printf.sprintf
                   "Node `%s`: explicit `deps` contains unknown node(s): %s. All dependencies must be nodes declared in the same pipeline."
                   name (String.concat ", " (List.map (fun d -> "`" ^ d ^ "`") unknown))))
               else
                 compute_deps ((name, explicit) :: acc) rest
         | None ->
             let fv = free_vars un.un_command in
             (* For foreign blocks, subtract only purely shadowed names
                (Ast.extract_shadowed_locals) before matching siblings, so a
                local that shadows a sibling name cannot wire a phantom edge
                (which could surface as a false dependency cycle). Names read
                before (or inside the right-hand side of) their binding keep
                a real edge. Uses inside those locals still count via the
                identifiers pass, and read_node("name") literals are always
                kept (the Quarto emitter rewrites them). Script-file nodes
                carry no text, so they keep the previous behavior. *)
             let fv =
               match un.un_command.node with
               | RawCode { raw_text; _ } when raw_text <> "" ->
                   let code = Ast.extract_code_identifiers
                     ~lang:(Some (Ast.lang_of_runtime un.un_runtime)) raw_text in
                   let shadowed =
                     Ast.extract_shadowed_locals ~runtime:un.un_runtime raw_text
                   in
                   let rnn = Ast.extract_read_node_names raw_text in
                   List.sort_uniq String.compare
                     (List.filter (fun v -> not (List.mem v shadowed)) code @ rnn)
               | _ -> fv
             in
             let is_raw = match un.un_command.node with RawCode _ -> true | _ -> false in
             let has_self_ref = List.exists (fun v -> v = name) fv in
             if has_self_ref && not is_raw then
                let msg = if match un.un_command.node with Var v when v = name -> true | _ -> false then
                  Printf.sprintf "Node `%s` not found. If this is intended to be a cross-pipeline dependency, use `chain` or ensure the node is defined before the pipeline block." name
                else
                  Printf.sprintf "Self-referential node detected in command for node: `%s`." name
                in
                Error (Error.structural_error msg)
             else
               let node_deps = List.filter (fun v ->
                 v <> name && (
                   (* Always: sibling node in the same pipeline *)
                   List.mem v node_names ||
                   (* T expressions only: unresolved names are cross-pipeline deps (chain).
                      For RawCode (R/Python), we can't distinguish foreign identifiers from
                      intended cross-pipeline refs, so we conservatively exclude them. *)
                   (not is_raw && not (Env.mem v !env_ref))
                 )
               ) fv in
               compute_deps ((name, node_deps) :: acc) rest)
  in
  match compute_deps [] desugared_nodes with
  | Error e -> e
  | Ok deps ->

  (* No-op propagation: if a node is noop, all its transitive dependents are noop *)
  let desugared_nodes =
    let rec propagate current =
      let changed = ref false in
      let next = List.map (fun (name, un) ->
        if un.un_noop then (name, un)
        else
          let my_deps = match List.assoc_opt name deps with Some d -> d | None -> [] in
          let has_noop_dep = List.exists (fun d ->
            match List.find_opt (fun (dn_name, _) -> dn_name = d) current with
            | Some (_, dep_un) -> dep_un.Ast.un_noop
            | None -> false
          ) my_deps in
          if has_noop_dep then (changed := true; (name, { un with un_noop = true }))
          else (name, un)
      ) current in
      if !changed then propagate next else next
    in
    propagate desugared_nodes
  in

  (* Validation: Cross-runtime dependencies must have explicit deserializer.
     Shared with pipeline_validate and t check via Pipeline_validation. *)
  let runtime_mapping = List.map (fun (name, un) -> (name, un.un_runtime)) desugared_nodes in
  let validation_errors =
    Pipeline_validation.check_cross_runtime
      ~deps
      ~runtimes:runtime_mapping
      ~deserializers:(List.map (fun (name, un) -> (name, un.un_deserializer)) desugared_nodes)
  in

  match validation_errors with
  | first_err :: _ -> Error.make_error StructuralError first_err.Pipeline_validation.ve_message
  | [] -> begin
  let new_p_exprs = List.map (fun (name, un) -> (name, un.un_command)) desugared_nodes in
  Ast.clear_pipeline_in_memory ~p_exprs:new_p_exprs;

  (* Topological sort *)
  match topo_sort desugared_nodes deps with
  | Error cycle_node ->
    Error.structural_error (Printf.sprintf "Pipeline has a dependency cycle involving node `%s`." cycle_node)
  | Ok exec_order ->
    let node_map = desugared_nodes in
    let eval_or_defer name un _current_env_ref =
      if un.un_noop then VSymbol (Printf.sprintf "<noop:%s>" name)
      else VComputedNode {
        cn_name = name;
        cn_runtime = un.un_runtime;
        cn_path = Ast.unbuilt_path;
        cn_serializer = Nix_unparse.expr_to_string un.un_serializer;
        cn_class = "Unknown";
        cn_dependencies = (match List.assoc_opt name deps with Some d -> d | None -> []);
        cn_p_exprs = Some new_p_exprs;
        cn_flake = un.un_flake;
        cn_config = None;
      }
    in
    let (results, diagnostics, _) = List.fold_left (fun (results, diagnostics, current_env_ref) name ->
      let un = match List.assoc_opt name node_map with Some u -> u | None ->
        { Ast.un_command = Ast.mk_expr (Ast.Value (VNA NAGeneric)); un_script = None; un_runtime = "T";
          un_serializer = Ast.mk_expr (Ast.Var "default"); un_deserializer = Ast.mk_expr (Ast.Var "default");
          un_env_vars = []; un_args = []; un_shell = None; un_shell_args = [];
          un_functions = []; un_includes = []; un_noop = false; un_dependencies = None;
          un_pattern = None; un_iteration = "vector"; un_flake = None; un_in_contracts = []; un_out_contract = None } in
      let node_deps = match List.assoc_opt name deps with Some d -> d | None -> [] in
      let (v, own_warnings) = capture_node_warnings (fun () -> eval_or_defer name un current_env_ref) in
      let node_diagnostics =
        build_node_diagnostics name node_deps own_warnings diagnostics v
      in
      current_env_ref := Env.add name v !current_env_ref;
      ((name, v) :: results, (name, node_diagnostics) :: diagnostics, current_env_ref)
    ) ([], [], ref !env_ref) exec_order in

    let p_nodes = List.rev results in
    let p_node_diagnostics = List.rev diagnostics in
    if verbose then print_pipeline_diagnostics_summary p_node_diagnostics;

    (* Populate in-memory cache with VNodeResult entries so that
       [warning_msg] and [inspect_node] work during the same session. *)
    List.iter (fun (name, diag) ->
      let node_val = match List.assoc_opt name p_nodes with Some v -> v | None -> VNA NAGeneric in
      Ast.set_in_memory_node_value ~p_exprs:new_p_exprs ~node_name:name
        (VNodeResult { v = node_val; node_name = name; diagnostics = diag })
    ) p_node_diagnostics;
    last_node_diagnostics := p_node_diagnostics;
    last_pipeline_exprs := Some new_p_exprs;
    last_evaluated_node_name := (match List.rev exec_order with h :: _ -> Some h | [] -> None);

    let pipeline = {
      p_nodes;
      p_exprs = new_p_exprs;
      p_deps = deps;
      p_imports = !current_imports;
      p_runtimes = runtime_mapping;
      p_serializers = List.map (fun (name, un) -> (name, un.un_serializer)) desugared_nodes;
      p_deserializers = List.map (fun (name, un) -> (name, un.un_deserializer)) desugared_nodes;
      p_env_vars = List.map (fun (name, un) -> (name, un.un_env_vars)) desugared_nodes;
      p_args = List.map (fun (name, un) -> (name, un.un_args)) desugared_nodes;
      p_shells = List.map (fun (name, un) -> (name, un.un_shell)) desugared_nodes;
      p_shell_args = List.map (fun (name, un) -> (name, un.un_shell_args)) desugared_nodes;
      p_functions = List.map (fun (name, un) -> (name, un.un_functions)) desugared_nodes;
      p_includes = List.map (fun (name, un) -> (name, un.un_includes)) desugared_nodes;
      p_noops = List.map (fun (name, un) -> (name, un.un_noop)) desugared_nodes;
      p_scripts = List.map (fun (name, un) -> (name, un.un_script)) desugared_nodes;
      p_explicit_deps = List.map (fun (name, un) -> (name, un.un_dependencies)) desugared_nodes;
      p_node_diagnostics;
      p_has_patterns = List.exists (fun (_, un) -> Option.is_some un.un_pattern) desugared_nodes;
      p_patterns = List.filter_map (fun (name, un) -> match un.un_pattern with Some p -> Some (name, p) | None -> None) desugared_nodes;
      p_iterations = List.map (fun (name, un) -> (name, un.un_iteration)) desugared_nodes;
      p_flakes = List.map (fun (name, un) -> (name, un.un_flake)) desugared_nodes;
      p_in_contracts = List.map (fun (name, un) -> (name, un.un_in_contracts)) desugared_nodes;
      p_out_contracts = List.map (fun (name, un) -> (name, un.un_out_contract)) desugared_nodes;
      p_provenance = List.map (fun (name, un) -> (name, Ast.Utils.build_node_provenance un)) desugared_nodes;
    } in
    let pipeline = Ast.Utils.attach_node_configs pipeline in
    let result = VPipeline pipeline in
    let p_nodes = pipeline.p_nodes in
    (* Re-populate the in-memory cache with the post-attach values so that
       [explain(p.node)] sees the cn_config snapshot populated by
       [attach_node_configs] (provenance, resolved config). *)
    List.iter (fun (name, diag) ->
      let node_val = match List.assoc_opt name p_nodes with Some v -> v | None -> VNA NAGeneric in
      Ast.set_in_memory_node_value ~p_exprs:new_p_exprs ~node_name:name
        (VNodeResult { v = node_val; node_name = name; diagnostics = diag })
    ) p_node_diagnostics;
    result
  end
  )))

(** Deserialize dependencies for a node during eager evaluation.
    Resolves deserialization strategy from the node's deserializer expression,
    then loads artifacts (JSON/PMML) from disk into the environment. *)
and deserialize_deps_for_node env ~deserializer ~node_name deps =
  let get_strategy dep_name =
    let rec lookup_in_list target = function
      | [] -> None | (Some n, e) :: _ when n = target -> Some e | _ :: rest -> lookup_in_list target rest
    in
    let rec lookup_in_dict target = function
      | [] -> None | (n, e) :: _ when n = target -> Some e | _ :: rest -> lookup_in_dict target rest
    in
    let strategy_expr = match deserializer.node with
      | Ast.ListLit items -> (match lookup_in_list dep_name items with Some e -> e | None -> deserializer)
      | Ast.DictLit items -> (match lookup_in_dict dep_name items with Some e -> e | None -> deserializer)
      | _ -> deserializer
    in
    match strategy_expr.node with
    | Ast.Value (Ast.VString s) -> s
    | Ast.Var s -> s
    | _ -> "default"
  in
  List.fold_left (fun acc dname ->
    let strategy = get_strategy dname in
    match Env.find_opt dname acc with
    | Some (VComputedNode cn) when strategy = "json" && cn.cn_serializer = "json" ->
        (match Serialization.read_json cn.cn_path with
         | Ok v -> Env.add dname v acc
         | Error msg ->
             Printf.eprintf "Warning: Automatic JSON deserialization failed for dependency `%s` of node `%s`: %s\n%!" dname node_name msg;
             acc)
    | Some (VComputedNode cn) when strategy = "pmml" && cn.cn_serializer = "pmml" ->
        (match Pmml_utils.read_pmml cn.cn_path with
         | Ok v -> Env.add dname (Pmml_utils.attach_source_path cn.cn_path v) acc
         | Error msg ->
             Printf.eprintf "Warning: Automatic PMML deserialization failed for dependency `%s` of node `%s`: %s\n%!" dname node_name msg;
             acc)
    | _ -> acc
  ) env deps

(** Re-run a pipeline *)
and rerun_pipeline ?(strict=false) ?(verbose=true) env_ref (prev : Ast.pipeline_result) : value =
  if prev.p_has_patterns then
    Error.make_error StructuralError
      "Pipeline contains unexpanded dynamic branching patterns. Use expand_pipeline(p) to resolve branches before rerunning/building. See help(expand_pipeline) for details."
  else
  let node_names = List.map fst prev.p_exprs in
  let desugared_nodes = List.map (fun (name, expr) ->
    (name, {
      Ast.un_command = expr;
      un_script = (match List.assoc_opt name prev.p_scripts with Some s -> s | None -> None);
      un_runtime = (match List.assoc_opt name prev.p_runtimes with Some r -> r | None -> "T");
      un_serializer = (match List.assoc_opt name prev.p_serializers with Some s -> s | None -> Ast.mk_expr (Ast.Var "default"));
      un_deserializer = (match List.assoc_opt name prev.p_deserializers with Some d -> d | None -> Ast.mk_expr (Ast.Var "default"));
      un_env_vars = (match List.assoc_opt name prev.p_env_vars with Some vars -> vars | None -> []);
      un_args = (match List.assoc_opt name prev.p_args with Some runtime_args -> runtime_args | None -> []);
      un_shell = (match List.assoc_opt name prev.p_shells with Some s -> s | None -> None);
      un_shell_args = (match List.assoc_opt name prev.p_shell_args with Some s_args -> s_args | None -> []);
      un_functions = (match List.assoc_opt name prev.p_functions with Some f -> f | None -> []);
      un_includes = (match List.assoc_opt name prev.p_includes with Some i -> i | None -> []);
      un_noop = (match List.assoc_opt name prev.p_noops with Some b -> b | None -> false);
      un_dependencies = (match List.assoc_opt name prev.p_explicit_deps with Some d -> d | None -> None);
      un_pattern = (match List.assoc_opt name prev.p_patterns with Some p -> Some p | None -> None);
      un_iteration = (match List.assoc_opt name prev.p_iterations with Some it -> it | None -> "vector");
      un_flake = (match List.assoc_opt name prev.p_flakes with Some f -> f | None -> None);
      un_in_contracts = (match List.assoc_opt name prev.p_in_contracts with Some c -> c | None -> []);
      un_out_contract = (match List.assoc_opt name prev.p_out_contracts with Some c -> c | None -> None);
    })
  ) prev.p_exprs in

  match topo_sort desugared_nodes prev.p_deps with
  | Error cycle_node ->
    Error.value_error (Printf.sprintf "Pipeline has a dependency cycle involving node `%s`." cycle_node)
  | Ok exec_order ->
    let rerun_eval_or_defer name un _current_env_ref =
      if un.un_noop then VSymbol (Printf.sprintf "<noop:%s>" name)
      else
        let node_deps = match List.assoc_opt name prev.p_deps with Some d -> d | None -> [] in
        if strict then begin
           match List.find_opt (fun d -> not (List.mem d node_names) && not (Env.mem d !env_ref)) node_deps with
           | Some missing -> 
               Error.make_error NameError (Printf.sprintf "Pipeline node `%s` depends on unknown identifier `%s`." name missing)
            | None ->
                VComputedNode {
                  cn_name = name; cn_runtime = un.un_runtime; cn_path = Ast.unbuilt_path;
                  cn_serializer = (match un.un_serializer.node with Ast.Value (Ast.VString s) -> s | _ -> Nix_unparse.expr_to_string un.un_serializer);
                  cn_class = "Unknown"; cn_dependencies = node_deps; cn_p_exprs = Some prev.p_exprs;
                  cn_flake = un.un_flake;
                  cn_config = None;
                }
           end else
            VComputedNode {
              cn_name = name; cn_runtime = un.un_runtime; cn_path = Ast.unbuilt_path;
              cn_serializer = (match un.un_serializer.node with Ast.Value (Ast.VString s) -> s | _ -> Nix_unparse.expr_to_string un.un_serializer);
              cn_class = "Unknown"; cn_dependencies = node_deps; cn_p_exprs = Some prev.p_exprs;
              cn_flake = un.un_flake;
              cn_config = None;
            }
    in
    let (results, diagnostics, _, _) = List.fold_left (fun (results, diagnostics, current_env_ref, changed) name ->
      let un = match List.assoc_opt name desugared_nodes with Some u -> u | None ->
        { Ast.un_command = Ast.mk_expr (Ast.Value (VNA NAGeneric)); un_script = None; un_runtime = "T";
          un_serializer = Ast.mk_expr (Ast.Var "default"); un_deserializer = Ast.mk_expr (Ast.Var "default");
          un_env_vars = []; un_args = []; un_shell = None; un_shell_args = [];
          un_functions = []; un_includes = []; un_noop = false; un_dependencies = None;
          un_pattern = None; un_iteration = "vector"; un_flake = None; un_in_contracts = []; un_out_contract = None } in
      let node_deps = match List.assoc_opt name prev.p_deps with Some d -> d | None -> [] in
      let deps_changed = List.exists (fun d -> List.mem d changed) node_deps in
      let fv = free_vars un.un_command in
      let external_deps = List.filter (fun v -> not (List.mem v node_names)) fv in
      let external_changed = List.exists (fun v ->
        let old_val = Env.find_opt v !env_ref in
        let prev_val = match List.assoc_opt v prev.p_nodes with Some x -> Some x | None -> None in
        old_val <> prev_val
      ) external_deps in
      if deps_changed || external_changed then begin
        let (v, own_warnings) = capture_node_warnings (fun () -> rerun_eval_or_defer name un current_env_ref) in
        let node_diagnostics =
          build_node_diagnostics name node_deps own_warnings diagnostics v
        in
        current_env_ref := Env.add name v !current_env_ref;
        ((name, v) :: results, (name, node_diagnostics) :: diagnostics, current_env_ref, name :: changed)
      end else begin
        let cached = match List.assoc_opt name prev.p_nodes with
          | Some v -> v
          | None -> VNA NAGeneric
        in
        let cached_diagnostics =
          match List.assoc_opt name prev.p_node_diagnostics with
          | Some diagnostics -> diagnostics
          | None -> Ast.Utils.empty_node_diagnostics
        in
        current_env_ref := Env.add name cached !current_env_ref;
        ((name, cached) :: results, (name, cached_diagnostics) :: diagnostics, current_env_ref, changed)
      end
    ) ([], [], ref !env_ref, []) exec_order in
    let p_node_diagnostics = List.rev diagnostics in
    if verbose then print_pipeline_diagnostics_summary p_node_diagnostics;

    (* Populate in-memory cache with VNodeResult entries for the re-evaluated nodes *)
    let prev_p_nodes = List.rev results in
    List.iter (fun (name, diag) ->
      let node_val = match List.assoc_opt name prev_p_nodes with Some v -> v | None -> VNA NAGeneric in
      Ast.set_in_memory_node_value ~p_exprs:prev.p_exprs ~node_name:name
        (VNodeResult { v = node_val; node_name = name; diagnostics = diag })
    ) p_node_diagnostics;
    last_node_diagnostics := p_node_diagnostics;
    last_pipeline_exprs := Some prev.p_exprs;
    last_evaluated_node_name := (match List.rev exec_order with h :: _ -> Some h | [] -> None);

    let result = VPipeline { prev with p_nodes = List.rev results; p_node_diagnostics } in
    (match result with
     | VPipeline p -> VPipeline (Ast.Utils.attach_node_configs p)
     | other -> other)

(** Evaluate a splice operand (!!!) and expand its elements as named pairs.
    Used by quote_expr in Call args, ListLit items, and DictLit pairs. *)
and splice_into_named_pairs env_ref fallback_name e =
  match eval_expr env_ref e with
  | VList items  -> List.map (fun (n, v) -> (n, vexpr v)) items
  | VDict items  -> List.map (fun (k, v) -> (Some k, vexpr v)) items
  | VVector arr  -> Array.to_list arr |> List.map (fun v -> (None, vexpr v))
  | other ->
      let msg = "!!! operand must evaluate to a List, Vector, or Dict, got "
                ^ Utils.type_name other in
      [(fallback_name, vexpr (make_error TypeError msg))]

(** Evaluate a splice operand for DictLit pairs (string-keyed). *)
and splice_into_dict_pairs env_ref fallback_key e =
  match eval_expr env_ref e with
  | VDict items -> List.map (fun (k, v) -> (k, vexpr v)) items
  | VList items ->
      List.map (fun (name, v) ->
        let key = match name with Some n -> n | None -> fallback_key in
        (key, vexpr v)
      ) items
  | other ->
      let msg = "!!! operand must evaluate to a List, Vector, or Dict, got "
                ^ Utils.type_name other in
      [(fallback_key, vexpr (make_error TypeError msg))]

and extract_name_opt v =
  let strip_dollar s =
    if String.length s > 0 && s.[0] = '$' then String.sub s 1 (String.length s - 1) else s
  in
  match v with
  | VString s -> Some s
  | VSymbol s -> Some (strip_dollar s)
  | VExpr e ->
      (match e.node with
       | Var s -> Some s
       | ColumnRef s -> Some s
       | Value (VString s) -> Some s
       | Value (VSymbol s) -> Some (strip_dollar s)
       | _ -> Some (Nix_unparse.unparse_expr e))
  | VQuo { q_expr = e; _ } ->
      (match e.node with
       | Var s -> Some s
       | ColumnRef s -> Some s
       | Value (VString s) -> Some s
       | Value (VSymbol s) -> Some (strip_dollar s)
       | _ -> Some (Nix_unparse.unparse_expr e))
  | _ -> None

(** Expand a !!name := value dynamic argument inside a quoting context.
    @param env_ref  The current evaluation environment reference (for evaluating n_expr).
    @param loc      Source location to attach to any generated error expressions.
    @param n_expr   The expression for the left-hand name (must eval to String/Symbol).
    @param v_expr   The expression for the right-hand value.
    @return A pair of type [(string option * Ast.expr)]:
            [(Some name_str, quoted_value)] on success, or
            [(None, error_expression)] when the name does not evaluate to a
            String or Symbol. The caller should propagate the error expression
            so it surfaces at evaluation time. *)
and quote_dyn_arg env_ref loc n_expr v_expr =
  let q = quote_expr env_ref in
  let name_val = eval_expr env_ref n_expr in
  match extract_name_opt name_val with
  | Some name_str -> (Some name_str, q v_expr)
  | None ->
      (None, Ast.mk_expr ?loc (Value (make_error TypeError
        (Printf.sprintf "!! := requires a String or Symbol as the left-hand name, got %s"
           (Utils.type_name name_val)))))

(** Quote an expression: recursively walk the AST, leaving it unevaluated
    except where !! (unquote) and !!! (unquote-splice) request evaluation. *)
and quote_expr (env_ref : environment ref) (expr : Ast.expr) : Ast.expr =
  let q  = quote_expr env_ref in
  let qs = quote_stmt env_ref in
  let qpair (n, e) = (n, q e) in
  let loc = expr.loc in
  match expr.node with
  (* ── Unquoting ─────────────────────────────────────────────── *)
  | Unquote e ->
      (match eval_expr env_ref e with
       | VExpr ex -> ex
       | VQuo { q_expr; _ } -> q_expr   (* strip env: !! injects just the expression *)
       | v -> Ast.mk_expr ?loc (Value v))

  | UnquoteSplice _ ->
      Ast.mk_expr ?loc (Value (make_error TypeError
        "!!! can only be used inside a Call, List, or Dict literal within to_expr()"))

  (* ── Compound forms that support !!! splicing and !! dynamic names ── *)
  | Call { fn; args } ->
      let quoted_args = List.concat_map (fun (name, arg) ->
        match name, arg.node with
        | None, Call { fn = { node = Var "__dynamic_arg__"; _ }; args = [(_, n_expr); (_, v_expr)] } ->
            [quote_dyn_arg env_ref loc n_expr v_expr]
        | _, UnquoteSplice e -> splice_into_named_pairs env_ref name e
        | _               -> [(name, q arg)]
      ) args in
      Ast.mk_expr ?loc (Call { fn = q fn; args = quoted_args })

  | ListLit items ->
      let quoted = List.concat_map (fun (name, item) ->
        match name, item.node with
        | None, Call { fn = { node = Var "__dynamic_arg__"; _ }; args = [(_, n_expr); (_, v_expr)] } ->
            [quote_dyn_arg env_ref loc n_expr v_expr]
        | _, UnquoteSplice e -> splice_into_named_pairs env_ref name e
        | _               -> [(name, q item)]
      ) items in
      Ast.mk_expr ?loc (ListLit quoted)

  | DictLit pairs ->
      let quoted = List.concat_map (fun (k, v) ->
        match v.node with
        | UnquoteSplice e -> splice_into_dict_pairs env_ref k e
        | Call { fn = { node = Var "__dynamic_arg__"; _ }; args = [(_, n_expr); (_, v_expr)] } ->
            let (opt_name, qv) = quote_dyn_arg env_ref loc n_expr v_expr in
            (* When name extraction failed, opt_name is None and qv is a VError expression.
               Use "__dyn_error__" as the placeholder key so the dict stays structurally valid
               and the error is unambiguous when the dict is evaluated. *)
            let name_str = match opt_name with Some n -> n | None -> "__dyn_error__" in
            [(name_str, qv)]
        | _               -> [(k, q v)]
      ) pairs in
      Ast.mk_expr ?loc (DictLit quoted)

  (* ── Binary / unary operators ──────────────────────────────── *)
  | BinOp { op; left; right }      -> Ast.mk_expr ?loc (BinOp { op; left = q left; right = q right })
  | BroadcastOp { op; left; right } -> Ast.mk_expr ?loc (BroadcastOp { op; left = q left; right = q right })
  | UnOp { op; operand }            -> Ast.mk_expr ?loc (UnOp { op; operand = q operand })

  (* ── Control flow / structure ───────────────────────────────── *)
  | IfElse { cond; then_; else_ } ->
      Ast.mk_expr ?loc (IfElse { cond = q cond; then_ = q then_; else_ = q else_ })
  | Match { scrutinee; cases } ->
      Ast.mk_expr ?loc (Match {
        scrutinee = q scrutinee;
        cases = List.map (fun (pattern, body) -> (pattern, q body)) cases;
      })
  | Block stmts       -> Ast.mk_expr ?loc (Block (List.map qs stmts))
  | Lambda l          -> Ast.mk_expr ?loc (Lambda { l with body = q l.body })
  | DotAccess { target; field } -> Ast.mk_expr ?loc (DotAccess { target = q target; field })

  (* ── Named-pair containers ─────────────────────────────────── *)
  | PipelineDef nodes  -> Ast.mk_expr ?loc (PipelineDef (List.map qpair nodes))
  | PipelineOfDef nodes -> Ast.mk_expr ?loc (PipelineOfDef (List.map qpair nodes))
  | IntentDef fields   -> Ast.mk_expr ?loc (IntentDef (List.map qpair fields))

  (* ── Leaves (Value, Var, ColumnRef, RawCode) pass through ── *)
  | _ -> expr

and quote_stmt (env_ref : environment ref) (stmt : Ast.stmt) : Ast.stmt =
  let q = quote_expr env_ref in
  let loc = stmt.loc in
  match stmt.node with
  | Expression e                   -> Ast.mk_stmt ?loc (Expression (q e))
  | Assignment { name; typ; expr } -> Ast.mk_stmt ?loc (Assignment { name; typ; expr = q expr })
  | Reassignment { name; expr }    -> Ast.mk_stmt ?loc (Reassignment { name; expr = q expr })
  | _ -> stmt

and eval_list_lit env_ref items =
  let rec process_items acc = function
    | [] -> VList (List.rev acc)
    | (name, e) :: rest ->
        let v = match e.node with
          | Call { fn = { node = Var "__dynamic_arg__"; _ }; args = [(_, n_expr); (_, v_expr)] } ->
              let n_val = eval_expr env_ref n_expr in
              (match extract_name_opt n_val with
               | None -> make_error TypeError (Printf.sprintf "!! := requires a String or Symbol as the left-hand name, got %s" (Utils.type_name n_val))
               | Some n -> VDynamicArg (n, eval_expr env_ref v_expr))
          | _ -> eval_expr env_ref e
        in
        match v with
        | VError _ as err -> err
        | VUnquote inner -> process_items ((name, inner) :: acc) rest
        | VUnquoteSplice sv ->
            let units = match sv with
              | VList items -> items
              | VVector vx -> Array.to_list vx |> List.map (fun x -> (None, x))
              | VDict d -> List.map (fun (k, v) -> (Some k, v)) d
              | _ -> [(name, sv)]
            in
            process_items (List.rev_append units acc) rest
        | VDynamicArg (n, v) ->
            process_items ((Some n, v) :: acc) rest
        | _ -> process_items ((name, v) :: acc) rest
  in
  process_items [] items

and eval_dict_lit env_ref items =
  let rec process_pairs acc = function
    | [] -> VDict (List.rev acc)
    | (k, e) :: rest ->
        let v = match e.node with
          | Call { fn = { node = Var "__dynamic_arg__"; _ }; args = [(_, n_expr); (_, v_expr)] } ->
              let n_val = eval_expr env_ref n_expr in
              (match extract_name_opt n_val with
               | None -> make_error TypeError (Printf.sprintf "!! := requires a String or Symbol as the left-hand name, got %s" (Utils.type_name n_val))
               | Some n -> VDynamicArg (n, eval_expr env_ref v_expr))
          | _ -> eval_expr env_ref e
        in
        match v with
        | VError _ as err -> err
        | VUnquote inner -> process_pairs ((k, inner) :: acc) rest
        | VUnquoteSplice sv ->
            let units = match sv with
              | VDict d -> d
              | VList items -> List.map (fun (n, v) -> (match n with Some name -> name | None -> "to_expr"), v) items
              | VVector vx -> Array.to_list vx |> List.mapi (fun i x -> (string_of_int i, x))
              | _ -> [(k, sv)]
            in
            process_pairs (List.rev_append units acc) rest
        | VDynamicArg (n, v) ->
            process_pairs ((n, v) :: acc) rest
        | _ -> process_pairs ((k, v) :: acc) rest
  in
  process_pairs [] items


and eval_dot_access env_ref target_expr field =
  let target_val = eval_expr env_ref target_expr in
  match target_val with
  | VNodeResult { diagnostics; _ } ->
      (match field with
      | "error" ->
          (match Utils.node_diagnostics_to_value diagnostics with
           | VDict p -> (match List.assoc_opt "error" p with Some v -> v | None -> VNA NAGeneric)
           | _ -> VNA NAGeneric)
      | "value" -> Utils.unwrap_value target_val
      | _ -> eval_dot_access_val env_ref (Utils.unwrap_value target_val) field)
  | _ -> eval_dot_access_val env_ref target_val field

and try_lazy_expand_branch (p : Ast.pipeline_result) (env : value Env.t) (field : string) : value option =
  let parse_branch_suffix s =
    let branch_marker = "_branch_" in
    let bm_len = String.length branch_marker in
    let s_len = String.length s in
    let rec find_marker pos =
      if pos < 0 then None
      else if String.sub s pos bm_len = branch_marker then
        let orig = String.sub s 0 pos in
        let suffix = String.sub s (pos + bm_len) (s_len - pos - bm_len) in
        (match int_of_string_opt suffix with
         | Some n when n > 0 -> Some (orig, n)
         | _ -> None)
      else find_marker (pos - 1)
    in
    find_marker (s_len - bm_len)
  in
  let rec eval_dep_len dep =
    let from_expr =
      match List.assoc_opt dep p.Ast.p_exprs with
      | Some expr ->
          (try
             match eval_expr (ref env) expr with
             | Ast.VList items -> Some (List.length items)
             | Ast.VVector arr -> Some (Array.length arr)
             | Ast.VDataFrame df -> Some (Arrow_table.num_rows df.Ast.arrow_table)
             | _ -> None
           with _ -> None)
      | None -> None
    in
    match from_expr with
    | Some _ -> from_expr
    | None ->
        (match List.assoc_opt dep p.Ast.p_patterns with
         | Some pattern ->
             (match pattern with
              | Ast.PatternMap deps ->
                  (match deps with
                   | _ :: _ ->
                       let lens = List.filter_map eval_dep_len deps in
                       (match lens with [] -> None | _ -> Some (List.fold_left min max_int lens))
                   | _ -> None)
              | Ast.PatternCross subs ->
                  let sub_lengths = List.filter_map (fun sub ->
                    match sub with
                    | Ast.PatternMap sub_deps ->
                        let lens = List.filter_map eval_dep_len sub_deps in
                        (match lens with [] -> None | _ -> Some (List.fold_left min max_int lens))
                    | _ -> None
                  ) subs in
                  if List.length sub_lengths <> List.length subs then None
                  else Some (List.fold_left ( * ) 1 sub_lengths)
              | Ast.PatternSlice (_, indices) -> Some (List.length indices)
              | Ast.PatternHead (d, n) | Ast.PatternTail (d, n) | Ast.PatternSample (d, n) ->
                  (match eval_dep_len d with
                   | Some len -> Some (min n len)
                   | None -> None))
         | None -> None)
  in
  let eval_dep_at_index dep index =
    match List.assoc_opt dep p.Ast.p_exprs with
    | Some expr ->
        (try
           match eval_expr (ref env) expr with
           | Ast.VList items ->
               if index >= 0 then
                 (match List.nth_opt items index with
                  | Some (_, v) -> v
                  | None -> Ast.VNA Ast.NAGeneric)
               else Ast.VNA Ast.NAGeneric
           | Ast.VVector arr ->
               if index >= 0 && index < Array.length arr then Array.get arr index
               else Ast.VNA Ast.NAGeneric
           | Ast.VDataFrame df ->
               let n = Arrow_table.num_rows df.Ast.arrow_table in
               if index >= 0 && index < n then
                 Ast.VDataFrame { df with Ast.arrow_table = Arrow_table.slice df.Ast.arrow_table index 1 }
               else Ast.VNA Ast.NAGeneric
           | _ -> Ast.VNA Ast.NAGeneric
         with _ -> Ast.VNA Ast.NAGeneric)
    | None -> Ast.VNA Ast.NAGeneric
  in
  let mk_cn orig_name =
    let cn_runtime = match List.assoc_opt orig_name p.Ast.p_runtimes with Some r -> r | None -> "T" in
    let cn_serializer = match List.assoc_opt orig_name p.Ast.p_serializers with
      | Some e -> Nix_unparse.expr_to_string e | None -> "default"
    in
    let cn_dependencies = match List.assoc_opt orig_name p.Ast.p_deps with Some d -> d | None -> [] in
    Some (Ast.VComputedNode {
      Ast.cn_name = field;
      Ast.cn_runtime;
      Ast.cn_path = Ast.unbuilt_path;
      Ast.cn_serializer;
      Ast.cn_class = "Unknown";
      Ast.cn_dependencies;
      Ast.cn_p_exprs = Some p.Ast.p_exprs;
      Ast.cn_flake = None;
      Ast.cn_config = Some (Ast.Utils.node_config_of_pipeline p orig_name);
    })
  in
  match parse_branch_suffix field with
  | Some (orig_name, branch_num) ->
      (match List.assoc_opt orig_name p.Ast.p_patterns with
       | Some pattern ->
            let validate_deps deps index =
              let concrete = List.filter (fun d -> List.mem_assoc d p.Ast.p_exprs) deps in
              let dep_values = List.map (fun dep -> eval_dep_at_index dep index) concrete in
              if List.exists (fun v -> match v with Ast.VNA _ -> true | _ -> false) dep_values then None
              else mk_cn orig_name
           in
           (match pattern with
            | Ast.PatternMap deps ->
                (match deps with
                 | dep :: _ ->
                     (match eval_dep_len dep with
                      | Some len when branch_num <= len ->
                          validate_deps deps (branch_num - 1)
                      | _ -> None)
                 | _ -> None)
            | Ast.PatternCross subs ->
                let sub_lengths = List.filter_map (fun sub ->
                  match sub with
                  | Ast.PatternMap deps ->
                      let lens = List.filter_map eval_dep_len deps in
                      (match lens with [] -> None | _ -> Some (List.fold_left min max_int lens))
                  | _ -> None
                ) subs in
                if List.length sub_lengths <> List.length subs then None
                else
                  let total = List.fold_left ( * ) 1 sub_lengths in
                  if branch_num <= total then mk_cn orig_name else None
            | Ast.PatternSlice (dep, indices) ->
                if branch_num <= List.length indices then
                  validate_deps [dep] (List.nth indices (branch_num - 1))
                else None
            | Ast.PatternHead (dep, n) ->
                (match eval_dep_len dep with
                 | Some len when branch_num <= min n len ->
                     validate_deps [dep] (branch_num - 1)
                 | _ -> None)
            | Ast.PatternTail (dep, n) ->
                (match eval_dep_len dep with
                 | Some len when branch_num <= min n len ->
                     let offset = max 0 (len - n) in
                     validate_deps [dep] (offset + branch_num - 1)
                 | _ -> None)
            | Ast.PatternSample (dep, n) ->
                (* Note: positional index (branch_num - 1), not Fisher-Yates shuffle.
                   The actual sampled value on expansion may differ — that's fine for
                   validation/display; the full shuffle happens in pipeline_expand.ml. *)
                (match eval_dep_len dep with
                 | Some len when branch_num <= min n len ->
                     validate_deps [dep] (branch_num - 1)
                 | _ -> None))
       | None -> None)
  | _ -> None

and pattern_branch_names_for_error p field pattern =
  let rec eval_dep_len dep =
    let from_expr =
      match List.assoc_opt dep p.Ast.p_exprs with
      | Some expr ->
          (try
             match eval_expr (ref Ast.Env.empty) expr with
             | Ast.VList items -> Some (List.length items)
             | Ast.VVector arr -> Some (Array.length arr)
             | Ast.VDataFrame df -> Some (Arrow_table.num_rows df.Ast.arrow_table)
             | _ -> None
           with _ -> None)
      | None -> None
    in
    match from_expr with
    | Some _ -> from_expr
    | None ->
        (match List.assoc_opt dep p.Ast.p_patterns with
         | Some pattern ->
             (match pattern with
              | Ast.PatternMap deps ->
                  (match deps with
                   | _ :: _ ->
                       let lens = List.filter_map eval_dep_len deps in
                       (match lens with [] -> None | _ -> Some (List.fold_left min max_int lens))
                   | _ -> None)
              | Ast.PatternCross subs ->
                  let sub_lengths = List.filter_map (fun sub ->
                    match sub with
                    | Ast.PatternMap sub_deps ->
                        let lens = List.filter_map eval_dep_len sub_deps in
                        (match lens with [] -> None | _ -> Some (List.fold_left min max_int lens))
                    | _ -> None
                  ) subs in
                  if List.length sub_lengths <> List.length subs then None
                  else Some (List.fold_left ( * ) 1 sub_lengths)
              | Ast.PatternSlice (_, indices) -> Some (List.length indices)
              | Ast.PatternHead (d, n) | Ast.PatternTail (d, n) | Ast.PatternSample (d, n) ->
                  (match eval_dep_len d with
                   | Some len -> Some (min n len)
                   | None -> None))
         | None -> None)
  in
  let branch_count =
    match pattern with
    | Ast.PatternMap deps ->
        (match deps with
         | [dep] -> eval_dep_len dep
         | _ -> None)
    | Ast.PatternCross subs ->
        let sub_lengths = List.filter_map (fun sub ->
          match sub with
          | Ast.PatternMap deps ->
              let lens = List.filter_map eval_dep_len deps in
              (match lens with [] -> None | _ -> Some (List.fold_left min max_int lens))
          | _ -> None
        ) subs in
        if List.length sub_lengths <> List.length subs then None
        else Some (List.fold_left ( * ) 1 sub_lengths)
    | Ast.PatternSlice (_, indices) -> Some (List.length indices)
    | Ast.PatternHead (dep, n) | Ast.PatternTail (dep, n) | Ast.PatternSample (dep, n) ->
        (match eval_dep_len dep with
         | Some len -> Some (min n len)
         | None -> None)
  in
  match branch_count with
  | Some count ->
      let branches = List.init count (fun i -> field ^ "_branch_" ^ string_of_int (i + 1)) in
      Some branches
  | None -> None

and get_pipeline_member p field =
  let resolved_cn p cn =
    let base_cn =
      match Hashtbl.find_opt Ast.pipeline_build_logs p.p_exprs with
      | Some log_path ->
          (match Builder_logs.read_log log_path with
           | Ok entries ->
               (match List.assoc_opt cn.cn_name entries with
                | Some logged_cn ->
                    let cn_path = if cn.cn_path = Ast.unbuilt_path || cn.cn_path = "" then logged_cn.cn_path else cn.cn_path in
                    let cn_class = if cn.cn_class = "Unknown" || cn.cn_class = "" then logged_cn.cn_class else cn.cn_class in
                    let cn_runtime = if cn.cn_runtime = "T" || cn.cn_runtime = "" then logged_cn.cn_runtime else cn.cn_runtime in
                    let cn_serializer = if cn.cn_serializer = "default" || cn.cn_serializer = "" then logged_cn.cn_serializer else cn.cn_serializer in
                    { cn with cn_path; cn_class; cn_runtime; cn_serializer }
                | None -> !Ast.computed_node_resolver cn)
           | _ -> !Ast.computed_node_resolver cn)
      | None -> cn
    in
    (* Chokepoint: re-attach the resolved per-node config snapshot so that
       dot-accessed nodes always reflect the current pipeline configuration. *)
    { base_cn with cn_config = Some (Ast.Utils.node_config_of_pipeline p cn.cn_name) }
  in
  match List.assoc_opt field p.p_nodes with
  | Some (VComputedNode cn) -> Some (VComputedNode (resolved_cn p cn))
  | Some (VSymbol s) -> Some (VSymbol s)
  | Some concrete_val ->
      (* Concrete value stored by lens operation (e.g. node_lens.set, filter_lens.set) *)
      Some concrete_val
  | None ->
      (match List.assoc_opt field p.p_exprs with
       | Some _ ->
           let cn_runtime = match List.assoc_opt field p.p_runtimes with Some r -> r | None -> "T" in
           let cn_serializer =
             match List.assoc_opt field p.p_serializers with
             | Some e -> Nix_unparse.expr_to_string e
             | None -> "default"
           in
            let cn_dependencies = match List.assoc_opt field p.p_deps with Some d -> d | None -> [] in
            let cn_flake = match List.assoc_opt field p.p_flakes with Some f -> f | None -> None in
            let is_noop = match List.assoc_opt field p.p_noops with Some b -> b | None -> false in
            if is_noop then
              Some (VSymbol (Printf.sprintf "<noop:%s>" field))
            else
                Some (VComputedNode (resolved_cn p {
                  cn_name = field;
                  cn_runtime;
                  cn_path = Ast.unbuilt_path;
                  cn_serializer;
                  cn_class = "Unknown";
                  cn_dependencies;
                  cn_p_exprs = Some p.p_exprs;
                  cn_flake;
                  cn_config = None;
                }))
        | None ->
            (* Check if this is a patterned node that expands into branches *)
            (match List.assoc_opt field p.p_patterns with
             | Some pattern ->
                 let pattern_str = match pattern with
                   | Ast.PatternMap deps -> "map_pattern(" ^ String.concat ", " deps ^ ")"
                   | Ast.PatternCross _ -> "cross_pattern(...)"
                   | Ast.PatternSlice (dep, indices) ->
                       "slice_pattern(" ^ dep ^ ", [" ^ String.concat ", " (List.map string_of_int indices) ^ "])"
                   | Ast.PatternHead (dep, n) -> "head_pattern(" ^ dep ^ ", " ^ string_of_int n ^ ")"
                   | Ast.PatternTail (dep, n) -> "tail_pattern(" ^ dep ^ ", " ^ string_of_int n ^ ")"
                   | Ast.PatternSample (dep, n) -> "sample_pattern(" ^ dep ^ ", " ^ string_of_int n ^ ")"
                 in
                 (match pattern_branch_names_for_error p field pattern with
                  | Some branches ->
                      Some (Error.make_error ValueError
                        (Printf.sprintf "Node `%s` has pattern %s and expands into %s.\n\
                          Use read_node(p.<branch_name>) to access individual branches directly."
                          field pattern_str (String.concat ", " branches)))
                  | None ->
                      Some (Error.make_error ValueError
                        (Printf.sprintf "Node `%s` has pattern %s.\n\
                          Build the pipeline first, or use expand_pipeline(p) and access individual branches."
                          field pattern_str)))
              | None -> None))

and pipeline_get_node_value _env_ref p field =
  match get_pipeline_member p field with
  | Some (VComputedNode _ as resolved) ->
      (match Ast.get_in_memory_node_value ~p_exprs:p.p_exprs ~node_name:field with
       | Some (VNodeResult { v; _ }) -> v
       | Some v -> v
       | None -> resolved)
  | Some v -> v
  | None -> VNA NAGeneric

and eval_dot_access_val env_ref target_val field =
  (* Helper: check if any column name in the table starts with the given prefix *)
  let has_column_prefix arrow_table prefix =
    let pfx = prefix ^ "." in
    let pfx_len = String.length pfx in
    List.exists (fun c -> String.length c > pfx_len &&
                          String.sub c 0 pfx_len = pfx)
      (Arrow_table.column_names arrow_table)
  in
  let suggest_closest_column arrow_table field =
    let cols = Arrow_table.column_names arrow_table in
    let lower_cols = List.map (fun c -> (String.lowercase_ascii c, c)) cols in
    let candidates = List.map fst lower_cols in
    let lower_field = String.lowercase_ascii field in
    match Ast.suggest_name lower_field candidates with
    | Some lower_match -> Some (List.assoc lower_match lower_cols)
    | None -> None
  in
  let has_node_prefix p prefix =
    let pfx = prefix ^ "." in
    List.exists (fun (n, _) -> String.starts_with ~prefix:pfx n) p.p_nodes ||
    List.exists (fun (n, _) -> String.starts_with ~prefix:pfx n) p.p_exprs
  in
  let node_candidates p =
    List.map fst p.p_nodes @ List.map fst p.p_exprs
  in
  match target_val with
  | VRecord r ->
      (* Closed record: exactly the declared fields exist. Anything else
         names the valid set instead of guessing. *)
      (match List.assoc_opt field r.rec_fields with
       | Some v -> v
       | None ->
           Error.make_error KeyError
             (Printf.sprintf "Field `%s` not found in `%s`. Valid fields: %s."
                field r.rec_type
                (String.concat ", " (List.map fst r.rec_fields))))
  | VDict pairs ->
      (match List.assoc_opt field pairs with
      | Some v -> v
      | None ->
        (match List.assoc_opt "__partial_dot_df__" pairs with
         | Some (VDataFrame { arrow_table; _ } as df_val) ->
           let prefix = (match List.assoc_opt "__partial_dot_prefix__" pairs with
                         | Some (VString s) -> s | _ -> "") in
           let compound = prefix ^ "." ^ field in
           (match Arrow_column.get_column arrow_table compound with
            | Some col_view -> VVector (Array.of_list (Arrow_column.column_view_to_list col_view))
            | None ->
              if has_column_prefix arrow_table compound
              then VDict [("__partial_dot_df__", df_val);
                          ("__partial_dot_prefix__", VString compound)]
              else Error.index_error (0) (0) (* Placeholder as original did not have index info, using KeyError context *)
                  |> fun _ -> Error.make_error KeyError (Printf.sprintf "Column `%s` not found in DataFrame." compound))
         | _ ->
           (match List.assoc_opt "__partial_dot_pipeline__" pairs with
            | Some (VPipeline p as pipe_val) ->
              let prefix = (match List.assoc_opt "__partial_dot_prefix__" pairs with
                            | Some (VString s) -> s | _ -> "") in
              let compound = prefix ^ "." ^ field in
                (match get_pipeline_member p compound with
                   | Some v -> v
                   | None ->
                       if has_node_prefix p compound
                       then VDict [("__partial_dot_pipeline__", pipe_val);
                                   ("__partial_dot_prefix__", VString compound)]
                       else Ast.missing_node_error compound (node_candidates p))
             | _ ->
               (match List.assoc_opt "__partial_dot_dict__" pairs with
               | Some (VDict orig_pairs) ->
                 let prefix = (match List.assoc_opt "__partial_dot_prefix__" pairs with
                               | Some (VString s) -> s | _ -> "") in
                 let compound = if prefix = "" then field else prefix ^ "." ^ field in
                 (match List.assoc_opt compound orig_pairs with
                  | Some v -> v
                  | None ->
                    let cpfx = compound ^ "." in
                    let cpfx_len = String.length cpfx in
                    if List.exists (fun (k, _) ->
                      String.length k > cpfx_len && String.sub k 0 cpfx_len = cpfx) orig_pairs
                    then VDict [("__partial_dot_dict__", VDict orig_pairs);
                                ("__partial_dot_prefix__", VString compound)]
                    else Error.make_error KeyError (Printf.sprintf "Key `%s` not found in Dict." compound))
               | _ ->
                  let pfx = field ^ "." in
                  let pfx_len = String.length pfx in
                  if List.exists (fun (k, _) ->
                    String.length k > pfx_len && String.sub k 0 pfx_len = pfx) pairs
                  then VDict [("__partial_dot_dict__", VDict pairs);
                              ("__partial_dot_prefix__", VString field)]
                  else Error.make_error KeyError (Printf.sprintf "Key `%s` not found in Dict." field)))))
  | VSymbol s ->
      (match field with
      | "path" ->
          (match !Ast.node_resolver s with
           | Some (VComputedNode cn) -> VString (!Ast.computed_node_resolver cn).cn_path
           | Some (VNode _) -> VString Ast.unbuilt_path
           | _ -> Error.make_error KeyError (Printf.sprintf "Symbol `%s` has no field `path` (and no built node with this name was found)." s))
      | _ -> Error.make_error Ast.KeyError (Printf.sprintf "Symbol has no field `%s`" field))
  | VList named_items ->
      (match List.find_opt (fun (name, _) -> name = Some field) named_items with
      | Some (_, v) -> v
      | None -> Error.make_error KeyError (Printf.sprintf "List has no named element `%s`." field))
  | VDataFrame ({ arrow_table; _ } as df) ->
      (match Arrow_column.get_column arrow_table field with
       | Some col_view -> VVector (Array.of_list (Arrow_column.column_view_to_list col_view))
       | None ->
         if has_column_prefix arrow_table field
         then VDict [("__partial_dot_df__", VDataFrame df);
                     ("__partial_dot_prefix__", VString field)]
         else
           let hint = match suggest_closest_column arrow_table field with
             | Some suggestion -> Printf.sprintf " Did you mean `%s`?" suggestion
             | None -> ""
           in
           Error.make_error KeyError (Printf.sprintf "Column `%s` not found in DataFrame.%s" field hint))
  | VPipeline p ->
       (match get_pipeline_member p field with
        | Some v -> v
        | None ->
            (* Try lazy branch expansion for patterned nodes *)
            (match try_lazy_expand_branch p !env_ref field with
             | Some v -> v
             | None ->
                 if has_node_prefix p field
                 then VDict [("__partial_dot_pipeline__", VPipeline p);
                             ("__partial_dot_prefix__", VString field)]
                 else Ast.missing_node_error field (node_candidates p)))
  | VMetaPipeline mp ->
      (match Pipeline_composition.flatten_meta (VMetaPipeline mp) with
       | VPipeline flat_p -> eval_dot_access_val env_ref (VPipeline flat_p) field
       | e -> e)
  | VBuildLog bl ->
      (match field with
       | "nodes" -> VList (List.map (fun x -> (None, x)) bl.bl_nodes)
       | "duration" -> VFloat bl.bl_duration
       | "failed_nodes" -> VList (List.map (fun s -> (None, VString s)) bl.bl_failed_nodes)
       | "out_path" ->
           (match bl.bl_out_path with
            | Some p -> VString p
            | None -> VNA NAString)
       | _ -> Error.make_error KeyError (Printf.sprintf "BuildLog has no field `%s`." field))
  | VComputedNode cn ->
      let cn = !Ast.computed_node_resolver cn in
      (match field with
      | "name" -> VString cn.cn_name
      | "runtime" -> VString cn.cn_runtime
      | "path" -> VString cn.cn_path
      | "serializer" -> VString cn.cn_serializer
      | "class" -> VString cn.cn_class
      | "dependencies" -> VList (List.map (fun d -> (None, VString d)) cn.cn_dependencies)
      | "warning_msg" ->
          (match Ast.get_in_memory_node_value_for_cn cn with
           | Some (VNodeResult { diagnostics; _ }) ->
               VString (Ast.Utils.format_warning_messages diagnostics.nd_warnings)
           | _ ->
               if cn.cn_path <> "" && cn.cn_path <> Ast.unbuilt_path then
                 let diag = Builder_read_node.logged_node_diagnostics cn.cn_name cn in
                 VString (Ast.Utils.format_warning_messages diag.nd_warnings)
               else VString "")
      | _ -> Error.make_error Ast.KeyError (Printf.sprintf "ComputedNode has no field `%s`" field))
  | VNode un ->
      (match field with
      | "command" -> VString (Nix_unparse.unparse_expr un.un_command)
      | "script" -> (match un.un_script with Some p -> VString p | None -> (VNA NAGeneric))
      | "runtime" -> VString un.un_runtime
      | "path" -> VString Ast.unbuilt_path
      | "serializer" -> VString (Nix_unparse.unparse_expr un.un_serializer)
      | "deserializer" -> VString (Nix_unparse.unparse_expr un.un_deserializer)
      | "args" -> VDict un.un_args
      | "shell" -> (match un.un_shell with Some s -> VString s | None -> (VNA NAGeneric))
      | "shell_args" -> VList (List.map (fun e -> (None, VString (Nix_unparse.unparse_expr e))) un.un_shell_args)
      | "noop" -> VBool un.un_noop
      | _ -> Error.make_error Ast.KeyError (Printf.sprintf "Node has no field `%s`" field))
  | VSerializer s ->
      (match field with
       | "writer" -> s.s_writer
       | "reader" -> s.s_reader
       | "format" -> VString s.s_format
       | "r_writer" -> (match s.s_r_writer with Some sw -> VRawCode sw | None -> (VNA NAGeneric))
       | "r_reader" -> (match s.s_r_reader with Some sr -> VRawCode sr | None -> (VNA NAGeneric))
       | "py_writer" -> (match s.s_py_writer with Some sw -> VRawCode sw | None -> (VNA NAGeneric))
       | "py_reader" -> (match s.s_py_reader with Some sr -> VRawCode sr | None -> (VNA NAGeneric))
       | _ -> Error.make_error Ast.KeyError (Printf.sprintf "Serializer has no field `%s`" field))
  | VLens _ -> Error.make_error Ast.TypeError (Printf.sprintf "Field `%s` not found on Lens." field)
  | VShellResult sr ->
      (match field with
      | "stdout"    -> VString sr.sr_stdout
      | "stderr"    -> VString sr.sr_stderr
      | "exit_code" -> VInt sr.sr_exit_code
      | _ -> Error.make_error Ast.KeyError
               (Printf.sprintf "ShellResult has no field `%s`. Available fields: stdout, stderr, exit_code." field))
  | VError ({ code; message; context; location; na_count } as err) ->
      (* Structured field access for Error values mirrors explain(error):
         error_code, error_msg, context, na_count, and optional
         location-derived file/line/column fields (NA when unavailable).
         Unknown fields preserve prior behavior by returning the original
         error unchanged. *)
      (match field with
       | "error_code" -> VString (Utils.error_code_to_string code)
       | "error_msg" -> VString message
       | "context" -> VDict context
       | "na_count" -> VInt na_count
       | "file" ->
           (match location with
            | Some { file = Some file; _ } -> VString file
            | _ -> VNA NAGeneric)
       | "line" ->
           (match location with
            | Some { line; _ } -> VInt line
            | None -> VNA NAGeneric)
       | "column" ->
           (match location with
            | Some { column; _ } -> VInt column
            | None -> VNA NAGeneric)
       | _ -> VError err)
  | VNA _ -> Error.type_error "Cannot access field on NA."
  | other -> Error.make_error TypeError
      (Printf.sprintf "Cannot access field `%s` on value of type %s" field (Utils.type_name other))

and lambda_arity_error params args =
  Error.arity_error (List.length params) (List.length args)

and autoquote_name_error ?location () =
  make_error ?location TypeError
    "Auto-quoted parameters expect a bare name, $column, String, or Symbol."


and autoquote_name_of_expr (expr : Ast.expr) : (string, value) result =
  let normalize name =
    let trimmed = String.trim name in
    if trimmed = "" then Error (autoquote_name_error ?location:expr.loc ())
    else Ok trimmed
  in
  match expr.node with
  | Var name -> normalize name
  | ColumnRef name -> normalize name
  | Value (VString name) -> normalize name
  | Value (VSymbol name) -> normalize (strip_dollar_prefix name)
  | _ -> Error (autoquote_name_error ?location:expr.loc ())

and autoquote_capture_expr (expr : Ast.expr) : (Ast.expr * value, value) result =
  match autoquote_name_of_expr expr with
  | Ok name ->
      let loc = expr.loc in
      Ok (Ast.mk_expr ?loc (ColumnRef name), VSymbol name)
  | Error _ as err -> err

and expand_autoquoted_unquotes (env_ref : environment ref) (expr : Ast.expr) : Ast.expr =
  let loc = expr.loc in
  let expand = expand_autoquoted_unquotes env_ref in
  let expand_stmt stmt =
    let stmt_loc = stmt.loc in
    match stmt.node with
    | Expression e -> Ast.mk_stmt ?loc:stmt_loc (Expression (expand e))
    | Assignment { name; typ; expr = e } -> Ast.mk_stmt ?loc:stmt_loc (Assignment { name; typ; expr = expand e })
    | Reassignment { name; expr = e } -> Ast.mk_stmt ?loc:stmt_loc (Reassignment { name; expr = expand e })
    (* Type declarations hold static annotations only; nothing to expand. *)
    | TypeDecl _ -> stmt
    | Import _ | ImportPackage _ | ImportFrom _ | ImportFileFrom _ -> stmt
  in
  match expr.node with
  | Unquote { node = Var name; _ } ->
      (match Env.find_opt ("__aq_" ^ name) !env_ref with
       | Some (VExpr captured) -> captured
       | _ -> expr)
  | Call { fn; args } ->
      Ast.mk_expr ?loc (Call { fn = expand fn; args = List.map (fun (name, e) -> (name, expand e)) args })
  | BinOp { op; left; right } ->
      Ast.mk_expr ?loc (BinOp { op; left = expand left; right = expand right })
  | BroadcastOp { op; left; right } ->
      Ast.mk_expr ?loc (BroadcastOp { op; left = expand left; right = expand right })
  | UnOp { op; operand } ->
      Ast.mk_expr ?loc (UnOp { op; operand = expand operand })
  | IfElse { cond; then_; else_ } ->
      Ast.mk_expr ?loc (IfElse { cond = expand cond; then_ = expand then_; else_ = expand else_ })
  | Match { scrutinee; cases } ->
      Ast.mk_expr ?loc (Match { scrutinee = expand scrutinee; cases = List.map (fun (pattern, body) -> (pattern, expand body)) cases })
  | ListLit items ->
      Ast.mk_expr ?loc (ListLit (List.map (fun (name, e) -> (name, expand e)) items))
  | DictLit pairs ->
      Ast.mk_expr ?loc (DictLit (List.map (fun (name, e) -> (name, expand e)) pairs))
  | DotAccess { target; field } ->
      Ast.mk_expr ?loc (DotAccess { target = expand target; field })
  | PipelineDef nodes ->
      Ast.mk_expr ?loc (PipelineDef (List.map (fun (name, e) -> (name, expand e)) nodes))
  | PipelineOfDef nodes ->
      Ast.mk_expr ?loc (PipelineOfDef (List.map (fun (name, e) -> (name, expand e)) nodes))
  | IntentDef pairs ->
      Ast.mk_expr ?loc (IntentDef (List.map (fun (name, e) -> (name, expand e)) pairs))
  | Unquote inner ->
      Ast.mk_expr ?loc (Unquote (expand inner))
  | UnquoteSplice inner ->
      Ast.mk_expr ?loc (UnquoteSplice (expand inner))
  | Lambda l ->
      Ast.mk_expr ?loc (Lambda { l with body = expand l.body })
  | Block stmts ->
      Ast.mk_expr ?loc (Block (List.map expand_stmt stmts))
  | Value _ | Var _ | ColumnRef _ | RawCode _ | ShellExpr _ -> expr

(** Find union types in scope defining `case_name`: every `(type_name,
    payload_types)` pair. Used for union case construction, where an
    unbound call head resolves to a case. Bound variables always win
    (normal scoping); this runs only for names with no binding. *)
and find_union_case (env : environment) (case_name : string)
    : (string * Ast.typ list) list =
  List.filter_map (fun (_, v) ->
    match v with
    | VTypeDef { td_name; td_def = Ast.UnionDef { ud_cases } } ->
        (match List.assoc_opt case_name ud_cases with
         | Some payload -> Some (td_name, payload)
         | None -> None)
    | _ -> None
  ) (Env.bindings env)

(** Coerce an Int payload to Float where the declared field type is Float.
    Construction accepts Int for Float (relaxed numeric matching), but
    storing the raw Int would break later generic-consistency checks that
    treat Int and Float as distinct kinds. Recurses through List, Dict,
    Vector, and Tuple positions; unions keep the payload as given (member
    choice is ambiguous, and a perfect member must never be rewritten). *)
and coerce_value ftyp v =
  match ftyp, v with
  | Ast.TFloat, Ast.VInt n -> Ast.VFloat (float_of_int n)
  | Ast.TList (Some et), Ast.VList items ->
      Ast.VList (List.map (fun (n, ev) -> (n, coerce_value et ev)) items)
  | Ast.TList (Some et), Ast.VVector arr ->
      Ast.VVector (Array.map (fun ev -> coerce_value et ev) arr)
  | Ast.TDict (Some kt, Some vt), Ast.VDict pairs ->
      Ast.VDict (List.map (fun (k, pv) ->
        let k' = match coerce_value kt (Ast.VString k) with
          | Ast.VString s -> s | _ -> k in
        (k', coerce_value vt pv)) pairs)
  | Ast.TTuple ts, Ast.VList items when List.length ts = List.length items ->
      Ast.VList (List.map2 (fun t (_, ev) -> (None, coerce_value t ev)) ts items)
  | _ -> v
and coerce_float_field ftyp v = coerce_value ftyp v

(** Built-in nominal type names: a user declaration with one of these
    names (any case) would satisfy existing annotations through the
    nominal `TCustom` rules — e.g. a user `Model` record would fit
    `Model` parameters. Reject them at declaration instead. *)
and builtin_nominal_names =
  [ "Any"; "NA"; "Function"; "Strategy"; "Pipeline"; "MetaPipeline";
    "Model"; "NDArray"; "Symbol"; "Date"; "Datetime"; "Formula"; "Lens";
    "Expect"; "ComputedNode"; "NodeDef"; "Period"; "Duration"; "Interval";
    "BuildLog"; "Record"; "ShellResult" ]

and is_builtin_nominal tname =
  let lower = String.lowercase_ascii tname in
  List.exists (fun b -> String.lowercase_ascii b = lower) builtin_nominal_names

(** Construct a union case value from evaluated arguments. Payload count
    must equal the declared arity; each payload must satisfy its declared
    type (NA flows through, as everywhere; error payloads fail
    construction instead of building a union that carries the error). *)
and construct_union_case tname cname payload_types (args : Ast.value list) : Ast.value =
  if List.length args <> List.length payload_types then
    Error.make_error Ast.ArityError
      (Printf.sprintf "Case `%s` of `%s` expects %d argument(s), got %d."
         cname tname (List.length payload_types) (List.length args))
  else
    (* Errors are bottom values: a failing payload fails construction
       instead of building a union that carries the error. *)
    (match List.find_opt Error.is_error_value args with
     | Some e -> e
     | None ->
         (match List.find_opt (fun (ptyp, v) -> not (Ast.is_compatible v ptyp))
                  (List.combine payload_types args) with
          | Some (ptyp, v) ->
              Error.type_error
                (Printf.sprintf "Expected %s for `%s` of `%s`, got %s"
                   (Ast.Utils.typ_to_string ptyp) cname tname (Ast.Utils.type_name v))
          | None ->
              Ast.VUnion { un_type = tname; un_case = cname;
                           un_payload = List.map2 coerce_float_field payload_types args }))

(** Construct a nominal closed record from evaluated call arguments.
    Either every argument is positional (matched in field order) or every
    argument is named (matched by field name) — mixing the two is an
    explicit arity error, since a half-named call hides which field each
    position fills. Unknown or missing fields name the valid set. *)
and construct_record tname fields (named_args : (string option * Ast.value) list) : Ast.value =
  let field_names = List.map fst fields in
  let want_list = String.concat ", " field_names in
  let all_positional = List.for_all (fun (n, _) -> n = None) named_args in
  let all_named = List.for_all (fun (n, _) -> n <> None) named_args in
  if not (all_positional || all_named) then
    Error.make_error Ast.ArityError
      (Printf.sprintf "Type `%s` takes either all positional or all named arguments, not a mix. Fields: %s."
         tname want_list)
  else if all_positional then
    if List.length named_args <> List.length fields then
      Error.make_error Ast.ArityError
        (Printf.sprintf "Type `%s` expects %d argument(s) (fields: %s), got %d."
           tname (List.length fields) want_list (List.length named_args))
    else
      let vals = List.map snd named_args in
      (match List.find_opt Error.is_error_value vals with
       | Some e -> e
       | None ->
           (match List.find_opt (fun ((_, ftyp), v) -> not (Ast.is_compatible v ftyp))
                    (List.combine fields vals) with
            | Some ((fname, ftyp), v) ->
                Error.type_error
                  (Printf.sprintf "Expected %s for field `%s` of `%s`, got %s"
                     (Ast.Utils.typ_to_string ftyp) fname tname (Ast.Utils.type_name v))
            | None ->
                let ftyps = List.map snd fields in
                Ast.VRecord { rec_type = tname;
                              rec_fields = List.combine field_names
                                (List.map2 coerce_float_field ftyps vals) }))
  else
    let given =
      List.filter_map (fun (n, v) -> match n with Some s -> Some (s, v) | None -> None) named_args
    in
    (match List.find_opt (fun (n, _) -> not (List.mem n field_names)) given with
     | Some (n, _) ->
         Error.make_error Ast.ArityError
           (Printf.sprintf "Unknown field `%s` for type `%s`. Valid fields: %s." n tname want_list)
     | None ->
         (match List.find_opt (fun n -> not (List.mem_assoc n given)) field_names with
          | Some n ->
              Error.make_error Ast.ArityError
                (Printf.sprintf "Missing field `%s` for type `%s`. Valid fields: %s." n tname want_list)
          | None ->
               let given_vals = List.map (fun n -> List.assoc n given) field_names in
               (match List.find_opt Error.is_error_value given_vals with
                | Some e -> e
                | None ->
                    (match List.find_opt (fun (fname, ftyp) ->
                              not (Ast.is_compatible (List.assoc fname given) ftyp)) fields with
                     | Some (fname, ftyp) ->
                         Error.type_error
                           (Printf.sprintf "Expected %s for field `%s` of `%s`, got %s"
                              (Ast.Utils.typ_to_string ftyp) fname tname
                              (Ast.Utils.type_name (List.assoc fname given)))
                     | None ->
                         let ftyps = List.map snd fields in
                         Ast.VRecord { rec_type = tname;
                                       rec_fields = List.combine field_names
                                         (List.map2 coerce_float_field ftyps given_vals) }))))
and eval_call env_ref fn_val raw_args =
  let current_builtin_name =
    match fn_val with
    | VBuiltin { b_name; _ } -> b_name
    | _ -> None
  in
  let lambda_autoquote_flags =
    match fn_val with
    | VLambda { autoquote_params; _ } -> Some (Array.of_list autoquote_params)
    | _ -> None
  in
  (* We capture canonicalized autoquote expressions while processing arguments so
     the later lambda-application path can expose them through `__aq_<name>`
     without re-walking/evaluating the original argument list. *)
  let autoquote_captured_exprs : (int * Ast.expr) list ref = ref [] in
  let is_autoquoted_fixed_param index =
    match lambda_autoquote_flags with
    | Some flags when index < Array.length flags -> flags.(index)
    | _ -> false
  in
  let make_scoped_lambda param body =
    Ast.mk_expr (Lambda {
      params = [param];
      autoquote_params = [false];
      param_types = [None];
      return_type = None;
      generic_params = [];
      variadic = false;
      body;
      env = None;
    })
  in
  let make_row_lambda body = make_scoped_lambda "row" body in
  let make_node_lambda body = make_scoped_lambda "node" body in
  (* NSE auto-transformation: if an argument is a complex expression containing
     ColumnRef nodes (not a bare ColumnRef), wrap it in a lambda \(row) <desugared>
     before evaluation. Bare ColumnRef stays as-is (evaluates to VSymbol). *)
  let uses_nse_builtin name =
    match name with
    | Some ("mutate" | "mutate_node"
            | "summarize" | "summarize_node"
            | "filter" | "filter_node"
            | "which_nodes"
            | "select" | "select_node"
            | "arrange" | "arrange_node"
            | "group_by" | "group_by_node"
            | "count" | "count_node"
            | "rename" | "rename_node"
           | "pivot_longer" | "pivot_longer_node"
           | "pivot_wider" | "pivot_wider_node"
           | "node" | "pyn" | "rn" | "jln" | "qn" | "shn" | "inspect") -> true
    | _ -> false
  in

  let transform_nse_args args =
    if not (uses_nse_builtin current_builtin_name) then args
    else
    List.map (fun (name, expr) ->
      let expr = expand_autoquoted_unquotes env_ref expr in
      let loc = expr.loc in
      match expr.node with
      | Call { fn = { node = Var "n"; _ }; args = [] }
        when current_builtin_name = Some "summarize" && Option.is_some name ->
          (name, make_row_lambda (Ast.mk_expr (Call { fn = varexpr "n"; args = [(None, varexpr "row")] })))
      | ColumnRef _ -> (name, expr)  (* bare $col → keep, evaluates to VSymbol *)
      | Call { fn = { node = Var "__dynamic_arg__"; _ }; args = [n_arg; (v_name, v_expr)] } ->
          (* Support NSE inside the value part of a dynamic argument (!!name := <NSE>) *)
          if uses_nse v_expr then
            let desugared = desugar_nse_expr v_expr in
            (name, Ast.mk_expr ?loc (Call { fn = Ast.mk_expr ?loc (Var "__dynamic_arg__"); 
                                           args = [n_arg; (v_name, make_row_lambda desugared)] }))
          else
            (name, expr)
      | ListLit items when List.for_all (fun (_, e) -> match e.node with ColumnRef _ -> true | _ -> false) items ->
          (name, expr) (* list of bare $cols → keep as-is *)
      | _ when current_builtin_name = Some "which_nodes"
               && expr_uses_named_scope_fields node_record_scope_fields expr ->
          let desugared = desugar_named_scope_expr ~root:"node" ~fields:node_record_scope_fields expr in
          (name, make_node_lambda desugared)
      | Call { fn = { node = Var vname; _ }; _ }
        when uses_nse_builtin (Some vname) ->
          (* Nested verb call (e.g. select(d, $x) inside mutate(...)) is a
             self-contained value computation returning a DataFrame — keep it
             raw so it evaluates normally instead of being wrapped in a
             row-lambda. *)
          (name, expr)
      | _ when uses_nse expr ->
           (* Complex expression with NSE → wrap in a scoped lambda.
              The only positional Call expressions that stay raw are selector helpers
              passed to select/select_node, where the call itself interprets the NSE
              arguments. Predicate/row expressions such as filter_node(is_na($x))
              must be wrapped so they evaluate against the current row/node scope. *)
           (match name, expr.node with
            | None, Call _
              when current_builtin_name = Some "select"
                || current_builtin_name = Some "select_node" ->
                (name, expr)
            | None, BinOp { op = (Pipe | MaybePipe); _ } -> (name, expr)
             | _ ->
                let desugared = desugar_nse_expr expr in
                (name, make_row_lambda desugared))
      | _ -> (name, expr)
    ) args
  in
  let raw_args = transform_nse_args raw_args in

  (* Special case: rm() needs to capture symbols before evaluation to remove variables by name.
     Without this, rm(x) evaluates x to its value and then tries to remove a variable 
     named with that VALUE (e.g. if x="val", it removes variable "val", not "x").
     This also handles the R-style rm(list = ...) named argument. *)
  if current_builtin_name = Some "rm" then (
    List.iter (fun (arg_name, e) ->
      match arg_name with
      | Some "list" ->
          let v = eval_expr env_ref e in
          (match v with
           | VList items ->
               List.iter (fun (_, item) ->
                 match extract_name_opt item with
                 | Some s -> env_ref := Env.remove s !env_ref
                 | None -> ()) items
           | _ ->
               (match extract_name_opt v with
                | Some s -> env_ref := Env.remove s !env_ref
                | None -> ()))
      | _ ->
          match e.node with
          | Var s -> env_ref := Env.remove s !env_ref
          | ColumnRef s -> env_ref := Env.remove ("$" ^ s) !env_ref
          | _ ->
              let v = eval_expr env_ref e in
              (match extract_name_opt v with
               | Some s -> env_ref := Env.remove s !env_ref
               | None -> ())
    ) raw_args;
    (VNA NAGeneric)
  ) else begin

  let rec process_args_spliced acc param_index = function
    | [] -> acc
    | (name, e) :: rest ->
        if is_autoquoted_fixed_param param_index then
          let next_acc =
            match autoquote_capture_expr e with
            | Ok (captured_expr, captured_value) ->
                autoquote_captured_exprs := (param_index, captured_expr) :: !autoquote_captured_exprs;
                acc @ [(name, (None, captured_value))]
            | Error err ->
                acc @ [(name, (None, err))]
          in
          process_args_spliced next_acc (param_index + 1) rest
        else
        let v = match e.node with
          | _ when current_builtin_name = Some "read_past_node" && (param_index = 0 && name = None || name = Some "node") ->
              (match eval_expr env_ref e with
               | VError _ -> VExpr e
               | evaluated -> evaluated)
          | Call { fn = { node = Var "__dynamic_arg__"; _ }; args = [(_, name_expr); (_, value_expr)] } ->
              let n_val = eval_expr env_ref name_expr in
              (match extract_name_opt n_val with
               | None -> make_error TypeError (Printf.sprintf "!! := requires a String or Symbol as the left-hand name, got %s" (Utils.type_name n_val))
               | Some n -> VDynamicArg (n, eval_expr env_ref value_expr))
          | _ -> eval_expr env_ref e
        in
        match v with
        | VUnquote inner -> 
            let source = match e.node with Var s -> Some s | ColumnRef s -> Some ("$" ^ s) | _ -> None in
            process_args_spliced (acc @ [(name, (source, inner))]) (param_index + 1) rest
        | VUnquoteSplice sv ->
            let units = match sv with
              | VList items -> items |> List.map (fun (n, v) -> (n, (None, v)))
              | VVector vx -> Array.to_list vx |> List.map (fun x -> (None, (None, x)))
              | VDict d -> List.map (fun (k, v) -> (Some k, (None, v))) d
              | _ -> [(name, (None, sv))]
            in
            process_args_spliced (acc @ units) (param_index + List.length units) rest
        | VDynamicArg (n, v) ->
            process_args_spliced (acc @ [(Some n, (None, v))]) (param_index + 1) rest
        | _ -> 
            let source = match e.node with Var s -> Some s | ColumnRef s -> Some ("$" ^ s) | _ -> None in
            process_args_spliced (acc @ [(name, (source, v))]) (param_index + 1) rest
  in

  let named_args_enriched = process_args_spliced [] 0 raw_args in
  let named_args = List.map (fun (n, (_, v)) -> (n, v)) named_args_enriched in

  let enrich_type_error err enriched_args =
    match err with
    | VError info when info.code = TypeError ->
        let arg_idx = 
          match List.assoc_opt "arg_index" info.context with
          | Some (VString s) -> (try Some (int_of_string s) with _ -> None)
          | _ -> None
        in
        (match arg_idx with
         | Some idx when idx > 0 && idx <= List.length enriched_args ->
             let (_, source, v) = 
               let (n, (src, val_)) = List.nth enriched_args (idx - 1) in
               (n, src, val_)
             in
             let source_name =
               match source with
               | Some s -> Some s
               | None -> (match Utils.unwrap_value v with VNodeResult { node_name; _ } -> Some node_name | _ -> None)
             in
             let base_msg = 
               if String.length info.message > 0 && info.message.[String.length info.message - 1] = '.' 
               then String.sub info.message 0 (String.length info.message - 1)
               else info.message
             in
             (match source_name with
              | Some name -> VError { info with message = base_msg ^ " (" ^ name ^ ")" }
              | None -> VError info)
         | _ -> VError info)
    | _ -> err
  in

  (* Apply a user lambda, including the autoquote-specific `__aq_<name>` bindings
     used to re-expand `!!param` inside NSE-aware builtins. *)
  let apply_lambda base_env params autoquote_params param_types return_type variadic body =
    let args_vals = List.map snd named_args in
    let n_params = List.length params in
    let n_args = List.length args_vals in
    if (not variadic && n_params <> n_args) || (variadic && n_args < n_params) then
      lambda_arity_error params args_vals
    else
      let fixed_args = take_prefix n_params args_vals in
      let autoquote_error =
        List.find_map (fun (value, is_autoquoted) ->
          if is_autoquoted then
            match value with
            | VError _ as e -> Some e
            | _ -> None
          else
            None
        ) (List.combine fixed_args autoquote_params)
      in
      match autoquote_error with
      | Some err -> err
      | None ->
          let type_errors = List.filter_map (fun (v, t_opt) ->
            match t_opt with
            | Some t when not (Ast.is_compatible v t) ->
                let expected = Ast.Utils.typ_to_string t in
                let got = Ast.Utils.type_name v in
                Some (Printf.sprintf "Expected %s, got %s" expected got)
            | _ -> None
          ) (List.combine fixed_args param_types) in
          (* Generic consistency: a type variable occurring in several
             parameter positions must receive the same kind of value.
             Compared by type head only (constructors, payloads ignored),
             so the check can never reject two values of the same kind;
             custom types additionally compare by name (`Model` vs
             `Pipeline` differ). Flexible positions (`Any`, including
             reified NA and error values) never constrain and never bind:
             the first *solid* value wins, so the check is order
             independent (`(NA, 1, "s")` and `(1, "s", NA)` agree).
             Nested type variables (e.g. inside List[T]) unify
             structurally (see `consistent`, `unify` below).
             Note: unlike [types_compatible], `Int` vs `Float` is a
             mismatch here by design — widening answers "does this fit",
             consistency asks "are these identical", and silent numeric
             merging would be the wrong default. *)
          let generic_errors =
            let head_of = function
              | Ast.TInt -> 1 | Ast.TFloat -> 2 | Ast.TBool -> 3
              | Ast.TString -> 4 | Ast.TList _ -> 5 | Ast.TDict _ -> 6
              | Ast.TTuple _ -> 7 | Ast.TVar _ -> 8 | Ast.TCustom _ -> 9
              | Ast.TComputedNode -> 10 | Ast.TSerializer -> 11 | Ast.TExpr -> 12
              | Ast.TArrow _ -> 13 | Ast.TDataFrame _ -> 14 | Ast.TUnion _ -> 15
              | Ast.TUnknown -> 16
            in
            (* Flexible positions never bind and never constrain: `Any`,
               `TVar`, and `TUnknown` (including reified NA and error
               values) are wildcards, so the check is order independent. *)
            let flexible t = match t with
              | Ast.TCustom "Any" | Ast.TVar _ | Ast.TUnknown -> true
              | _ -> false
            in
            (* Deep consistency: same head (custom types compare by name;
               `Int` vs `Float` mismatch by design, as before), recursing
               into List/Dict/Tuple positions. Unions, arrows, and frames
               compare by head only, as before. Either side flexible
               always agrees. *)
            let rec consistent a b =
              if flexible a || flexible b then true
              else match a, b with
              | Ast.TCustom s1, Ast.TCustom s2 -> String.equal s1 s2
              | Ast.TList x, Ast.TList y -> opt_consistent x y
              | Ast.TDict (a1, a2), Ast.TDict (b1, b2) ->
                  opt_consistent a1 b1 && opt_consistent a2 b2
              | Ast.TTuple xs, Ast.TTuple ys ->
                  List.length xs = List.length ys && List.for_all2 consistent xs ys
              | _ -> head_of a = head_of b
            and opt_consistent x y = match x, y with
              | None, _ | _, None -> true
              | Some x, Some y -> consistent x y
            in
            (* True only when the two types differ by Int/Float widening at
               corresponding positions. Inspects the ADT instead of the
               formatted type names (so `Interval` is not "Int", and
               `Dict[String, Int]` vs `List[Float]` is not a numeric
               mismatch). *)
            let rec widening a b =
              match a, b with
              | Ast.TInt, Ast.TFloat | Ast.TFloat, Ast.TInt -> true
              | Ast.TList x, Ast.TList y -> opt_widening x y
              | Ast.TDict (a1, a2), Ast.TDict (b1, b2) ->
                  opt_widening a1 b1 || opt_widening a2 b2
              | Ast.TTuple xs, Ast.TTuple ys ->
                  List.length xs = List.length ys && List.exists2 widening xs ys
              | Ast.TArrow (ps1, r1), Ast.TArrow (ps2, r2) ->
                  (List.length ps1 = List.length ps2 && List.exists2 widening ps1 ps2)
                  || widening r1 r2
              | Ast.TUnion xs, t -> List.exists (fun x -> widening x t) xs
              | t, Ast.TUnion ys -> List.exists (fun y -> widening t y) ys
              | _ -> false
            and opt_widening x y = match x, y with
              | Some x, Some y -> widening x y
              | _ -> false
            in
            let typ_of_value v =
              match Symbol_table.value_to_semantic_type v with
              | Some st -> Semantic_type.to_ast_typ st
              | None -> Ast.TCustom "Any"
            in
            (* Structural value type: containers contribute homogeneous
               element structure (`[1, 2]` is `List[Int]`); heterogeneous
               containers keep a union member (`[1, "a"]` is
               `List[Int | String]`); empty containers and non-scalars
               fall back to the shallow mapping. Flexible elements are
               wildcards, so `[1, NA]` is `List[Int]`. Distinct members
               accumulate without a full sort (only a handful of type
               heads exist), keeping large containers linear. *)
            let rec structural_type_of_value v =
              match v with
              | Ast.VList items -> Ast.TList (Some (elements_type (List.map snd items)))
              | Ast.VVector arr -> Ast.TList (Some (elements_type (Array.to_list arr)))
              | Ast.VDict pairs ->
                  Ast.TDict (Some Ast.TString, Some (elements_type (List.map snd pairs)))
              | _ -> typ_of_value v
            and elements_type vs =
              let distinct =
                List.fold_left (fun acc v ->
                  match structural_type_of_value v with
                  | t when flexible t -> acc
                  | t ->
                      if List.exists (consistent t) acc then acc else t :: acc
                ) [] vs
              in
              (match List.sort_uniq compare distinct with
               | [] -> Ast.TCustom "Any"
               | [t] -> t
               | ts -> Ast.TUnion ts)
            in
            (* Bind or compare one variable against a value subtree,
               descending through matching List/Dict/Tuple positions so
               nested variables (e.g. `T` in `List[T]`) unify too.
               Mismatched shapes stop silently: the head check already
               ran, and only variables constrain here. *)
            let bound = Hashtbl.create 4 in
            let errors = ref [] in
            let bind_var name got =
              (match Hashtbl.find_opt bound name with
               | None -> if not (flexible got) then Hashtbl.add bound name got
               | Some prev ->
                   if flexible got then ()
                   else if flexible prev then Hashtbl.replace bound name got
                   else if not (consistent prev got) then
                     let ps = Ast.Utils.typ_to_string prev in
                     let gs = Ast.Utils.typ_to_string got in
                     let suffix =
                       if widening prev got then
                         ". Int is not widened to Float in generic T. Convert explicitly."
                       else ""
                     in
                     errors := Printf.sprintf
                       "Type variable `%s` has inconsistent types: %s vs %s%s"
                       name ps gs suffix
                       :: !errors)
            in
            let rec unify param_t value_t =
              match param_t with
              | Ast.TVar name -> bind_var name value_t
              | Ast.TList (Some p) ->
                  (match value_t with Ast.TList (Some v) -> unify p v | _ -> ())
              | Ast.TDict ((Some kp), (Some vp)) ->
                  (match value_t with
                   | Ast.TDict ((Some kv), (Some vv)) ->
                       unify kp kv; unify vp vv
                   | _ -> ())
              | Ast.TTuple ps ->
                  (match value_t with
                   | Ast.TTuple vs when List.length ps = List.length vs ->
                       List.iter2 unify ps vs
                   | _ -> ())
              | _ -> ()
            in
            let has_tvar =
              let rec go t =
                match t with
                | Ast.TVar _ -> true
                | Ast.TList (Some t) -> go t
                | Ast.TDict (x, y) ->
                    (match x with Some t -> go t | None -> false)
                    || (match y with Some t -> go t | None -> false)
                | Ast.TTuple ts -> List.exists go ts
                | Ast.TUnion ts -> List.exists go ts
                | Ast.TArrow (ps, r) -> List.exists go ps || go r
                | _ -> false
              in
              go
            in
            List.iter (fun (v, t_opt) ->
              match t_opt with
              | Some pt when has_tvar pt ->
                  unify pt (structural_type_of_value v)
              | _ -> ()
            ) (List.combine fixed_args param_types);
            List.rev !errors
          in
          let type_errors = type_errors @ generic_errors in
          if type_errors <> [] then
            Error.type_error (String.concat "; " type_errors)
          else
            let call_env =
              List.fold_left2
                (fun current_env name value -> Env.add name value current_env)
                base_env params fixed_args
            in
            let caller_env = !env_ref in
            let call_raw_args = List.map snd raw_args in
            let fixed_raw_args = take_prefix n_params call_raw_args in
            let call_env = List.fold_left2 (fun acc name e ->
              Env.add ("__q_" ^ name) (VExpr e) acc
            ) call_env params fixed_raw_args in
            let call_env =
              List.fold_left (fun acc (index, captured_expr) ->
                match List.nth_opt params index with
                | Some name -> Env.add ("__aq_" ^ name) (VExpr captured_expr) acc
                | None -> acc
              ) call_env !autoquote_captured_exprs
            in
            let call_env = Env.add "__q_caller_env__" (VEnv caller_env) call_env in
            let call_env = if variadic then
               let dots_vals = if n_args > n_params then drop_prefix n_params args_vals |> List.map (fun v -> (None, v)) else [] in
               let dots_exprs = if n_args > n_params then drop_prefix n_params raw_args |> List.map (fun (n, e) -> (n, VExpr e)) else [] in
               let env = Env.add "..." (VList dots_vals) call_env in
               Env.add "__q_dots" (VList dots_exprs) env
            else call_env in
            let call_env_ref = ref call_env in
            let result = eval_expr call_env_ref body in
            (match return_type with
             | Some t when not (Error.is_error_value result) && not (Ast.is_compatible result t) ->
                 let expected = Ast.Utils.typ_to_string t in
                 let actual = Ast.Utils.type_name result in
                 Error.type_mismatch ~expected ~actual "Function return value"
             | _ -> result)
  in

  match fn_val with
  | VBuiltin { b_name; b_arity; b_variadic; b_func } ->
      let arg_count = List.length named_args in
      if not b_variadic && arg_count <> b_arity then
        match b_name with
        | Some name -> Error.arity_error_named name b_arity arg_count
        | None -> Error.arity_error b_arity arg_count
      else
        let res =
          try b_func named_args env_ref
          with
          | Sys.Break as e -> raise e
          | Out_of_memory as e -> raise e
          | e ->
              (* Builtins must return VError. An escaping exception is a
                 programmer error; surface it as a structured RuntimeError so
                 the user sees a diagnostic instead of a process crash. *)
              let name =
                match b_name with
                | Some n -> " in builtin `" ^ n ^ "`"
                | None -> ""
              in
              Error.make_error RuntimeError
                (Printf.sprintf "Internal error%s: %s" name (Printexc.to_string e))
        in
        enrich_type_error res named_args_enriched

  | VLambda { params; autoquote_params; param_types; return_type; variadic; body; env = Some closure_env; _ } ->
      apply_lambda closure_env params autoquote_params param_types return_type variadic body

  | VLambda { params; autoquote_params; param_types; return_type; variadic; body; env = None; _ } ->
      apply_lambda !env_ref params autoquote_params param_types return_type variadic body

  | VSymbol s ->
      (* Try to look up the symbol in the env — might be a function name *)
      (match Env.find_opt s !env_ref with
       | Some (VSymbol _) ->
           (* Known symbols (R, default, ...) are bound to themselves so they
              can be used as bare-word arguments. Calling one would resolve to
              the same symbol at every step and spin in eval_call forever at
              100% CPU with no output. Fail fast with an explicit error. *)
           Error.type_error (Printf.sprintf "`%s` is a symbol, not a function, and cannot be called." s)
       | Some fn -> eval_call env_ref fn raw_args
       | None ->
           (* Special case: symbols starting with $ are column references.
              Wrap them in a row-accessor lambda so they are callable by verbs (NSE). *)
           if String.length s > 0 && s.[0] = '$' then
             let field = String.sub s 1 (String.length s - 1) in
              let fn = VLambda { params = ["row"]; autoquote_params = [false]; param_types = [None]; return_type = None; generic_params = []; variadic = false;
                                body = Ast.mk_expr (DotAccess { target = Ast.mk_expr (Var "row"); field }); env = Some !env_ref } in
              eval_call env_ref fn raw_args
           else
             let names = 
               Env.bindings !env_ref 
               |> List.filter (fun (name, v) -> 
                   match v with 
                   | VSymbol _ -> false 
                   | _ -> not (String.starts_with ~prefix:"__" name)
               )
               |> List.map fst 
             in
             match Ast.suggest_name s names with
               | Some suggestion -> Error.name_error_with_suggestion s suggestion
               | None -> Error.name_error s)

  (* Propagate the original error — the caller tried to invoke an error
     value as a function.  We keep the original error (not a generic
     TypeError) so that the root cause is visible.  Example:
       x = 1 / 0; x(1)  →  Error(DivisionByZero: ...) *)
  | VExpr e ->
      (* Calling an expression value: evaluate it.
         If exactly one VDict argument is provided, use it as a data mask.
         We add both the plain key and the '$'-prefixed key to support ColumnRef lookup. *)
      let env_to_use = match named_args with
        | [(_, VDict d)] -> 
            let merged = List.fold_left (fun acc (k, v) -> 
              Env.add k v (Env.add ("$" ^ k) v acc)
            ) !env_ref d in
            ref merged
        | _ -> env_ref
      in
      eval_expr env_to_use e
  | VQuo { q_expr; q_env } ->
      (* Calling a quosure: evaluate in its captured environment.
         If exactly one VDict argument is provided, use it as a data mask overlay.
         We add both the plain key and the '$'-prefixed key to support ColumnRef lookup. *)
      let env_to_use = match named_args with
        | [(_, VDict d)] -> 
            let merged = List.fold_left (fun acc (k, v) -> 
              Env.add k v (Env.add ("$" ^ k) v acc)
            ) q_env d in
            ref merged
        | _ -> ref q_env
      in
      eval_expr env_to_use q_expr
  | VError _ as e -> e
  | VNA _ -> Error.type_error "Cannot call NA as a function."
  | VTypeDef { td_name; td_def = Ast.RecordDef { rd_fields } } ->
      construct_record td_name rd_fields named_args
  | VTypeDef { td_name; td_def = Ast.UnionDef { ud_cases } } ->
      (* A union type itself is not constructible; exactly one of its
         cases is. Naming the cases keeps the choice explicit. *)
      Error.type_error
        (Printf.sprintf "Type `%s` is a union and cannot be constructed directly. Construct one of its cases: %s."
           td_name
           (String.concat ", " (List.map fst ud_cases)))
  | _ -> Error.not_callable_error (Utils.type_name fn_val)
  end

and eval_binop env_ref op left right =
  (* Pipe is special: x |> f(y) becomes f(x, y), x |> f becomes f(x) *)
  match op with
  | Formula ->
      (* Formulas are not evaluated - they're data structures *)
      let lhs_vars = extract_formula_vars left in
      let rhs_vars = extract_formula_vars right in
      VFormula {
        response = lhs_vars;
        predictors = rhs_vars;
        raw_lhs = left;
        raw_rhs = right;
      }
  | FatArrow ->
      let lval = eval_expr env_ref left in
      let rval = eval_expr env_ref right in
      VList [ (None, lval); (None, rval) ]
  | Pipe ->
      let lval_raw = eval_expr env_ref left in
      let lval = Utils.unwrap_value lval_raw in
      (* NOTE: the piped value is already evaluated, so it is forwarded
         wrapped in `Value`. Passing it through `vexpr` would strip
         `VExpr`/`VQuo` quotations and `eval_call` would evaluate the
         quoted code a second time, unlike a normal call. *)
      (match lval with
       | VError _ as e ->
           (match lval_raw with
            | VNodeResult _ ->
                Printf.eprintf "\n\
                  \027[1m\u{1F4A1} Tip:\027[0m `read_node()` returned a first-class error value, but `|>` short-circuits on errors.\n\
                  \027[1m   Use `?|>` instead:\027[0m  read_node(p.node) ?|> my_function()\n%!";
                e
            | _ -> e)
       | _ ->
         match right.node with
         | Call { fn; args } ->
             (* Insert pipe value as first argument *)
             let fn_val = eval_expr env_ref fn in
             eval_call env_ref fn_val ((None, Ast.mk_expr (Value lval)) :: args)
         | _ ->
             (* RHS is a bare function name or expression *)
             let fn_val = eval_expr env_ref right in
             eval_call env_ref fn_val [(None, Ast.mk_expr (Value lval))]
      )
  | MaybePipe ->
      let lval = eval_expr env_ref left in
      (* Unconditional pipe — always forward, even errors *)
      (match right.node with
       | Call { fn; args } ->
           let fn_val = eval_expr env_ref fn in
           eval_call env_ref fn_val ((None, Ast.mk_expr (Value lval)) :: args)
       | _ ->
           let fn_val = eval_expr env_ref right in
           eval_call env_ref fn_val [(None, Ast.mk_expr (Value lval))]
      )

  (* Logical (Short-circuiting) *)
  | And ->
      let lval = eval_expr env_ref left in
      (match lval with
       | VError _ as e -> e
       | VBool false -> VBool false
       | VBool true ->
           let rval = eval_expr env_ref right in
           (match rval with
            | VError _ as e -> e
            | VBool b -> VBool b
            | VNA _ -> Error.na_predicate_error "Cannot use NA as a condition in &&"
             | _ -> Error.type_mismatch ~expected:"Bool" ~actual:(Utils.type_name rval) "Right operand of `&&`")
       | VNA _ -> Error.na_predicate_error "Cannot use NA as a condition in &&"
        | _ -> Error.type_mismatch ~expected:"Bool" ~actual:(Utils.type_name lval) "Left operand of `&&`")
  | Or ->
      let lval = eval_expr env_ref left in
      (match lval with
       | VError _ as e -> e
       | VBool true -> VBool true
       | VBool false ->
           let rval = eval_expr env_ref right in
           (match rval with
            | VError _ as e -> e
            | VBool b -> VBool b
            | VNA _ -> Error.na_predicate_error "Cannot use NA as a condition in ||"
             | _ -> Error.type_mismatch ~expected:"Bool" ~actual:(Utils.type_name rval) "Right operand of `||`")
       | VNA _ -> Error.na_predicate_error "Cannot use NA as a condition in ||"
        | _ -> Error.type_mismatch ~expected:"Bool" ~actual:(Utils.type_name lval) "Left operand of `||`")
  (* Membership Operator *)
  | In ->
      let lval = Utils.unwrap_value (eval_expr env_ref left) in
      let rval = Utils.unwrap_value (eval_expr env_ref right) in
      (match (lval, rval) with
      | (VError _, _) -> lval
      | (_, VError _) -> rval
      | _ ->
      (* Helper: check if item is in haystack (handling errors/NA) *)
      let rec find_in item lst =
        match lst with
        | [] -> VBool false
        | h :: t ->
            let res = eval_scalar_binop Eq item h in
            match res with
            | VBool true -> VBool true
            | VBool false -> find_in item t
            | VError _ as err -> err
            | _ -> find_in item t
      in
      (match rval with
       | VList haystack ->
           let haystack_vals = List.map snd haystack in
           (match lval with
            | VList needles ->
                let res = List.map (fun (n, needle) ->
                  (n, find_in needle haystack_vals)
                ) needles in
                VList res
            | needle ->
                find_in needle haystack_vals)
       | _ -> make_error TypeError ("Right operand of 'in' must be a List, got " ^ Utils.type_name rval)))

  (* All other binary operators *)
  | _ ->
  let lval_raw = eval_expr env_ref left in
  let rval_raw = eval_expr env_ref right in
  let lval = Utils.unwrap_value lval_raw in
  let rval = Utils.unwrap_value rval_raw in
  match (op, lval, rval) with
  | _, VError _, _ -> lval
  | _, _, VError _ -> rval
  | (Plus | Minus | Mul | Div | Mod | Lt | Gt | LtEq | GtEq | Eq | NEq | BitAnd | BitOr), _, _ -> 
      (match lval, rval with
       | VNDArray _, _ | _, VNDArray _
       | Ast.VVector _, _ | _, Ast.VVector _
       | Ast.VList _, _ | _, Ast.VList _ -> 
          let op_str = match op with
            | Plus -> "+" | Minus -> "-" | Mul -> "*" | Div -> "/" | Mod -> "%"
            | Lt -> "<" | Gt -> ">" | LtEq -> "<=" | GtEq -> ">="
            | Eq -> "==" | NEq -> "!="
            | BitAnd -> "&" | BitOr -> "|"
            | _ -> "??"
          in
          let dot_op = "." ^ op_str in
          let msg = Printf.sprintf "Operator '%s' is defined for scalars only.\nUse '%s' for element-wise (broadcast) operations." op_str dot_op in
          Error.type_error msg
       | _ -> eval_scalar_binop op lval rval)
  | _ -> eval_scalar_binop op lval rval

and eval_unop env_ref op operand =
  let v = Utils.unwrap_value (eval_expr env_ref operand) in
  match v with VError _ as e -> e | _ ->
  match v with
  | VNA _ -> Error.na_predicate_error "Operation on NA: NA values do not propagate implicitly. Handle missingness explicitly."
  | _ ->
  match (op, v) with
  | (Not, VBool b) -> VBool (not b)
  | (Not, other) -> make_error TypeError (Printf.sprintf "Operand of 'not' must be Bool, got %s" (Utils.type_name other))
  | (Neg, VInt i) -> VInt (-i)
  | (Neg, VFloat f) -> VFloat (-.f)
  | (Neg, other) -> make_error TypeError (Printf.sprintf "Cannot negate %s" (Utils.type_name other))

(* --- Statement & Program Evaluation --- *)

and eval_statement (env : environment) (stmt : stmt) : value * environment =
  let (v, env') =
    match stmt.node with
    | Expression e ->
        let env_ref = ref env in
        let v = eval_expr env_ref e in
        (match e.node with
         | ShellExpr _ ->
             (match v with
              | VShellResult sr -> print_string sr.sr_stdout; flush stdout; ((VNA NAGeneric), !env_ref)
              | _ -> (v, !env_ref))
         | _ -> (v, !env_ref))
    | Assignment { name; typ; expr; _ } ->
        if Import_registry.find_origin env name = Some Import_registry.Builtin then
          let msg = Printf.sprintf "Cannot overwrite %s: it's a reserved keyword!" name in
          (make_error NameError msg, env)
        else if Env.mem name env then
          let msg = Printf.sprintf "Cannot reassign immutable variable '%s'. Use ':=' to overwrite or rm() to delete the variable." name in
          (make_error NameError msg, env)
        else
          let env_ref = ref env in
          let v = eval_expr env_ref expr in
          let type_err = match typ, v with
            | Some t, v when not (Error.is_error_value v) && not (Ast.is_compatible v t) ->
                let expected = Ast.Utils.typ_to_string t in
                let actual = Ast.Utils.type_name v in
                Some (Error.type_mismatch ~expected ~actual (Printf.sprintf "Variable `%s`" name))
            | _ -> None
          in
          let new_env = Env.add name v !env_ref in
            (match type_err, v with
            | Some err, _ -> (err, new_env)
            | None, VError _ -> (v, new_env)
            | None, _ -> ((VNA NAGeneric), new_env))
     | Reassignment { name; expr } ->
        if Import_registry.find_origin env name = Some Import_registry.Builtin then
          let msg = Printf.sprintf "Cannot overwrite %s: it's a reserved keyword!" name in
          (make_error NameError msg, env)
        else if not (Env.mem name env) then
          let msg = Printf.sprintf "Cannot overwrite '%s': variable not defined. Use '=' for first assignment." name in
          (make_error NameError msg, env)
        else
          let env_ref = ref env in
          let v = eval_expr env_ref expr in
          if !show_warnings then begin
            Printf.eprintf "Warning: overwriting variable '%s'\n" name;
            flush stderr
          end;
          let new_env = Env.add name v !env_ref in
            (match v with
             | VError _ -> (v, new_env)
             | _ -> ((VNA NAGeneric), new_env))
     | TypeDecl { tname; tdef } ->
        if is_builtin_nominal tname then
          let msg = Printf.sprintf "Type `%s` uses a built-in type name. Built-in nominal types: %s. Choose another name."
            tname (String.concat ", " builtin_nominal_names) in
          (make_error NameError msg, env)
        else if Env.mem tname env then
          let msg = Printf.sprintf "Type `%s` is already defined and cannot be redefined (existing values keep the old shape). Use rm(`%s`) to remove it first, then declare again." tname tname in
          (make_error NameError msg, env)
        else
          (match tdef with
           | RecordDef { rd_fields } ->
               let names = List.map fst rd_fields in
               let dup =
                 List.find_opt (fun n ->
                   List.length (List.filter (( = ) n) names) > 1
                 ) names
               in
               (match dup with
                | Some n ->
                    (Error.value_error
                       (Printf.sprintf "Duplicate field `%s` in type `%s`." n tname), env)
                | None ->
                    let new_env = Env.add tname (VTypeDef { td_name = tname; td_def = tdef }) env in
                    ((VNA NAGeneric), new_env))
           | UnionDef { ud_cases } ->
               let cnames = List.map fst ud_cases in
               let dup =
                 List.find_opt (fun n ->
                   List.length (List.filter (( = ) n) cnames) > 1
                 ) cnames
               in
               (match dup with
                | Some n ->
                    (Error.value_error
                       (Printf.sprintf "Duplicate case `%s` in type `%s`." n tname), env)
                | None ->
                    (* Cross-type clashes fail here at declaration instead
                       of at first use: a case name already owned by another
                       union would make every call ambiguous. *)
                    let clash =
                      List.find_opt (fun c ->
                        List.exists (fun (_, v) ->
                          match v with
                          | Ast.VTypeDef { td_def = Ast.UnionDef { ud_cases = theirs }; _ } ->
                              List.mem_assoc c theirs
                          | _ -> false
                        ) (Env.bindings env)
                      ) cnames
                    in
                    (match clash with
                     | Some c ->
                         let owners =
                           List.sort_uniq String.compare (tname :: List.filter_map (fun (_, v) ->
                             match v with
                             | Ast.VTypeDef { td_name; td_def = Ast.UnionDef { ud_cases = theirs } }
                               when List.mem_assoc c theirs -> Some td_name
                             | _ -> None
                           ) (Env.bindings env))
                         in
                         (Error.value_error
                            (Printf.sprintf "Case `%s` is defined by types %s. Rename one case."
                               c (String.concat ", " owners)), env)
                     | None ->
                         let new_env = Env.add tname (VTypeDef { td_name = tname; td_def = tdef }) env in
                         ((VNA NAGeneric), new_env))))
    | Import filename ->
        (try
          let ch = open_in filename in
          let content = really_input_string ch (in_channel_length ch) in
          close_in ch;
          let lexbuf = Lexing.from_string content in
          lexbuf.lex_curr_p <- { lexbuf.lex_curr_p with pos_fname = filename };
          (try
            let program = Parser.program Lexer.token lexbuf in
            let (_v, new_env) = eval_program program env in
            current_imports := !current_imports @ [Ast.mk_stmt (Import filename)];
            ((VNA NAGeneric), new_env)
          with
          | Lexer.SyntaxError msg ->
              let pos = Lexing.lexeme_start_p lexbuf in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 (Printf.sprintf "Import syntax error in '%s': %s" filename msg),
               env)
          | Parser.Error ->
              let pos = Lexing.lexeme_start_p lexbuf in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 (Printf.sprintf "Import parse error in '%s'" filename),
               env)
          | Ast.Mixed_bracket_form ->
              let pos = Lexing.lexeme_start_p lexbuf in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 "Mixed bracket literal (found both single elements and key-value pairs)",
               env)
          | Ast.Invalid_match_pattern msg ->
              let pos = Lexing.lexeme_start_p lexbuf in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 msg,
               env)
          | Ast.Invalid_type_declaration (msg, pos_opt) ->
              let pos = match pos_opt with
                | Some p -> p
                | None -> Lexing.lexeme_start_p lexbuf
              in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 msg,
               env))
        with
        | Sys_error msg ->
            (make_error FileError (Printf.sprintf "Import failed: %s" msg), env))
    | ImportPackage pkg_name ->
        if is_standard_package pkg_name then begin
          current_imports := !current_imports @ [Ast.mk_stmt (ImportPackage pkg_name)];
          ((VNA NAGeneric), env)
        end else
        (match Package_loader.load_package ~do_eval_program:eval_program pkg_name env with
         | Ok new_env ->
              current_imports := !current_imports @ [Ast.mk_stmt (ImportPackage pkg_name)];
              ((VNA NAGeneric), new_env)
          | Error msg -> (make_error FileError msg, env))
    | ImportFrom { package; names } ->
        (match Package_loader.load_package_selective ~do_eval_program:eval_program package names env with
         | Ok new_env ->
             current_imports := !current_imports @ [Ast.mk_stmt (ImportFrom { package; names })];
             ((VNA NAGeneric), new_env)
         | Error msg -> (make_error FileError msg, env))
    | ImportFileFrom { filename; names } ->
        (try
          let ch = open_in filename in
          let content = really_input_string ch (in_channel_length ch) in
          close_in ch;
          let lexbuf = Lexing.from_string content in
          lexbuf.lex_curr_p <- { lexbuf.lex_curr_p with pos_fname = filename };
          (try
            let program = Parser.program Lexer.token lexbuf in
            let (_v, temp_env) = eval_program program env in
            let new_bindings = 
              Env.fold (fun name value acc ->
                if Env.mem name env then acc
                else (name, value) :: acc
              ) temp_env []
            in
            
            let result_env_ref = ref env in
            let missing_names = ref [] in
            
            List.iter (fun (spec : Ast.import_spec) ->
              match List.assoc_opt spec.import_name new_bindings with
              | None -> missing_names := spec.import_name :: !missing_names
              | Some value ->
                  let target_name = match spec.import_alias with
                    | Some alias -> alias
                    | None -> spec.import_name
                  in
                  result_env_ref := Env.add target_name value !result_env_ref
            ) names;
            
            if !missing_names <> [] then
              let msg = Printf.sprintf "Name(s) not found in '%s': %s" filename (String.concat ", " (List.rev !missing_names)) in
              (make_error NameError msg, env)
            else begin
              current_imports := !current_imports @ [Ast.mk_stmt (ImportFileFrom { filename; names })];
              ((VNA NAGeneric), !result_env_ref)
            end
          with
          | Lexer.SyntaxError msg ->
              let pos = Lexing.lexeme_start_p lexbuf in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 (Printf.sprintf "Import syntax error in '%s': %s" filename msg),
               env)
          | Parser.Error ->
              let pos = Lexing.lexeme_start_p lexbuf in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 (Printf.sprintf "Import parse error in '%s'" filename),
               env)
          | Ast.Mixed_bracket_form ->
              let pos = Lexing.lexeme_start_p lexbuf in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 "Mixed bracket literal (found both single elements and key-value pairs)",
               env)
          | Ast.Invalid_match_pattern msg ->
              let pos = Lexing.lexeme_start_p lexbuf in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 msg,
               env)
          | Ast.Invalid_type_declaration (msg, pos_opt) ->
              let pos = match pos_opt with
                | Some p -> p
                | None -> Lexing.lexeme_start_p lexbuf
              in
              (make_error
                 ~location:(source_location ~file:filename pos)
                 SyntaxError
                 msg,
               env))
        with
        | Sys_error msg ->
            (make_error FileError (Printf.sprintf "Import failed: %s" msg), env))
  in
  (attach_stmt_location stmt v, env')

and eval_program ?(resilient=true) (program : program) (env : environment) : value * environment =
  let rec go env = function
    | [] -> ((VNA NAGeneric), env)
    | [stmt] -> eval_statement env stmt
    | stmt :: rest ->
        let (v, new_env) = eval_statement env stmt in
        (match v with
         | VError err when not resilient || err.code = StructuralError -> (v, new_env)
         | _ -> go new_env rest)
  in
  go env program

(* --- Built-in Functions --- *)

let flatten_if_meta v =
  match v with
  | VMetaPipeline _ -> Pipeline_composition.flatten_meta v
  | _ -> v

let make_builtin ?name ?(variadic=false) ?(unwrap=true) arity func =
  let arg_proj =
    if unwrap then
      (fun (_, v) -> flatten_if_meta (Ast.Utils.unwrap_value v))
    else
      (fun (_, v) -> flatten_if_meta v)
  in
  VBuiltin { b_name = name; b_arity = arity; b_variadic = variadic;
             b_func = (fun named_args env_ref -> func (List.map arg_proj named_args) !env_ref) }

let make_builtin_named ?name ?(variadic=false) ?(unwrap=true) arity func =
  let arg_proj =
    if unwrap then
      (fun (n, v) -> (n, flatten_if_meta (Ast.Utils.unwrap_value v)))
    else
      (fun (n, v) -> (n, flatten_if_meta v))
  in
  VBuiltin { b_name = name; b_arity = arity; b_variadic = variadic;
             b_func = (fun named_args env_ref -> func (List.map arg_proj named_args) !env_ref) }

let eval_call_immutable env fn_val raw_args =
  eval_call (ref env) fn_val raw_args

let eval_expr_immutable env expr =
  eval_expr (ref env) expr
