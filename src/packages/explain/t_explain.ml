open Ast

let dataframe_hint =
  "Use explain(df).storage_backend, explain(df).native_path_active, explain(df).performance_note, explain(df).schema, explain(df).na_stats, and explain(df).example_rows for details"

let contains_sub s sub =
  let len_s = String.length s in
  let len_sub = String.length sub in
  if len_sub > len_s then false
  else
    let rec check i =
      if i + len_sub > len_s then false
      else if String.sub s i len_sub = sub then true
      else check (i + 1)
    in
    check 0

(*
--# Explain Value
--#
--# Returns a dictionary describing the structure and content of a value.
--#
--# For primitive types, collections, and DataFrames, `explain()` provides structural summaries:
--# data dimensions, schema columns, NA counts, and example rows.
--#
--# For pipeline node results from `read_node(...)`, `explain()` returns a node wrapper with
--# `kind`, `node_name`, `diagnostics`, and the explained payload under `contents`.
--#
--# For computed pipeline nodes (e.g. `explain(p.node)`), `explain()` exposes the read-time
--# `foreign_meta` sidecar dictionary recorded during Nix derivation execution for R, Python, and Julia
--# nodes, avoiding artifact deserialization or initializing foreign runtimes.
--#
--# Supported `foreign_meta` fields include:
--# - `kind`: Value kind ("dataframe", "matrix", "vector", "array", "factor", "series", "table", "model", "test", "data", "transformer", "distribution", "forecast", "chain", "dist", "graph", "dataset", "image", "optimization", "ode", "other", or "unknown")
--# - `class`: Runtime type name (e.g. "lm", "DataFrame", "ARIMA", "SimpleGraph")
--# - `task`: Model task ("regression", "classification", "clustering", "time_series", "dim_reduction", "density", "anomaly_detection", "ranking", "survival")
--# - `dimensions`: Shape as an integer list, e.g. [32, 11] for frames, [4, 3] for matrices
--# - `n_obs`: Training row count
--# - `n_features`: Number of features or predictor columns
--# - `n_groups`, `groups`: Grouping counts for mixed-effects and panel models (e.g. `nlme` `lme`/`gls`)
--# - `n_trees`, `n_rounds`: Tree count and boosting rounds (e.g. Random Forest, XGBoost, CatBoost, gbm)
--# - `n_clusters`: Cluster count (e.g. k-means, Mclust, dbscan, Clustering.jl)
--# - `n_nodes`, `n_edges`: Graph vertex and edge counts (igraph, networkx, Graphs.jl) or decision tree nodes (`rpart`, `party::BinaryTree`, `partykit::ctree`)
--# - `n_components`: Dimensionality reduction components (PCA, ICA, FactorAnalysis, LDA)
--# - `n_params`, `n_layers`: Total parameter and layer counts (PyTorch, Keras, Flux, neuralnet, R6 torch/keras)
--# - `n_chains`, `n_draws`: MCMC chain and draw counts (Julia `Chains`, coda `mcmc`/`mcmc.list`)
--# - `n_lambda`: Regularization path length (`glmnet`, `cv.glmnet`)
--# - `n_equations`: Endogenous series count for VAR/VECM models
--# - `dtype`: Element data type (e.g. "float64")
--# - `n_levels`, `levels`: Categorical level counts and values (R factors, Julia `CategoricalArray`)
--# - `start`, `end`: Time-series bounds (R `ts`, `zoo`/`xts`)
--# - `order`, `seasonal_order`, `seasonal_period`: Time-series specifications (ARIMA, SARIMA, ETS, BATS/TBATS, Prophet, NNETAR, pmdarima)
--# - `horizon`: Forecast horizon (forecast results, fable, sktime, statsforecast)
--# - `changepoints`: Changepoint counts (Prophet)
--# - `method`: Algorithm variant, linkage method, ETS letters, or test name
--# - `target`, `formula`: Response variable and model formula
--# - `metrics`: Free numeric metrics (e.g. aic, bic, loglik, r_squared, rmse, deviance)
--# - `artifact_size`: Materialized artifact size in bytes
--#
--# Explaining a pipeline (`explain(p)`) lists per-node `dependencies` (direct inputs)
--# and `children` (direct dependents) plus the transitive `ancestors`
--# and `descendants` closures (nearest-first, de-duplicated).
--#
--# @name explain
--# @param x :: Any The value to explain.
--# @return :: Dict A structured description of the value.
--# @example
--#   explain(mtcars)
--#   explain(p.fit).foreign_meta
--#   explain(p.forecast_node).foreign_meta.horizon
--#   explain(p.nn_model).foreign_meta.n_params
--#   explain(p)
--# @family explain
--# @seealso type, str
--# @export
*)
let register ?(ensure_docs=ignore) env =
  (* Fields that belong to the outer node wrapper and should therefore be
     excluded from passthrough when copying non-conflicting payload fields. *)
  let passthrough_exclusions =
    ["kind"; "node_name"; "diagnostics"; "contents"; "_display_keys"]
  in
  let make_display_keys keys =
    VList (List.map (fun key -> (None, VString key)) keys)
  in
  let make_explain_dict ?display_keys fields =
    let keys =
      match display_keys with
      | Some keys -> keys
      | None -> List.map fst fields
    in
    VDict (fields @ [("_display_keys", make_display_keys keys)])
  in
  (* Foreign-node metadata sidecar (`$out/meta`, written at build time by
     r_save_meta / py_save_meta / jl_save_meta). Best effort: a missing or
     malformed file yields no fields, never an error. Full `features` and
     `formula` values stay in the dict; the tree display only shows the
     `features_preview` / `formula_preview` short forms. *)
  let meta_path_of_cn cn =
    if cn.cn_runtime <> "R" && cn.cn_runtime <> "Python" && cn.cn_runtime <> "Julia" then None
    else if cn.cn_path = "" || cn.cn_path = Ast.unbuilt_path then None
    else
      (* Artifact paths are usually files with the sidecar next door, but
         some runtimes produce directory artifacts holding meta inside. *)
      (try
         if Sys.is_directory cn.cn_path then Some (Filename.concat cn.cn_path "meta")
         else Some (Filename.concat (Filename.dirname cn.cn_path) "meta")
       with _ -> None)
  in
  let read_small_file path =
    try
      let ch = open_in_bin path in
      Fun.protect ~finally:(fun () -> close_in_noerr ch)
        (fun () ->
          let n = in_channel_length ch in
          if n > 1048576 then None
          else Some (really_input_string ch n))
    with _ -> None
  in
  let meta_pairs_of_cn cn =
    match meta_path_of_cn cn with
    | None -> []
    | Some path ->
        (match read_small_file path with
         | None -> []
         | Some s ->
             (match (try Some (Yojson.Safe.from_string s) with _ -> None) with
              | Some (`Assoc pairs) -> pairs
              | Some _ -> []
              | None -> []))
  in
  let assoc_string key pairs =
    match List.assoc_opt key pairs with
    | Some (`String s) -> Some s
    | Some _ -> None
    | None -> None
  in
  let finite_float f =
    match Float.classify_float f with
    | FP_nan | FP_infinite -> None
    | _ -> Some f
  in
  let assoc_int key pairs =
    match List.assoc_opt key pairs with
    | Some (`Int i) -> Some i
    | Some (`Intlit s) -> (try Some (int_of_string s) with _ -> None)
    | Some (`Float f) ->
        (match finite_float f with
         | None -> None
         | Some _ -> Some (int_of_float f))
    | Some _ -> None
    | None -> None
  in
  let assoc_string_list key pairs =
    match List.assoc_opt key pairs with
    | Some (`List items) ->
        let names = List.filter_map (function `String s -> Some s | _ -> None) items in
        (match names with [] -> None | _ -> Some names)
    | Some _ -> None
    | None -> None
  in
  let assoc_int_list key pairs =
    let to_int = function
      | `Int i -> Some i
      | `Intlit s -> (try Some (int_of_string s) with _ -> None)
      | `Float f ->
          (match finite_float f with
           | None -> None
           | Some _ -> Some (int_of_float f))
      | _ -> None
    in
    match List.assoc_opt key pairs with
    | Some (`List items) ->
        let ns = List.filter_map to_int items in
        (match ns with [] -> None | _ -> Some ns)
    | Some _ -> None
    | None -> None
  in
  let assoc_num_list key pairs =
    let to_num = function
      | `Int i -> Some (VInt i)
      | `Intlit s -> (try Some (VInt (int_of_string s)) with _ -> None)
      | `Float f ->
          (match finite_float f with
           | None -> None
           | Some g ->
               if Float.is_integer g && g >= float_of_int min_int && g <= float_of_int max_int then
                 Some (VInt (int_of_float g))
               else
                 Some (VFloat g))
      | _ -> None
    in
    match List.assoc_opt key pairs with
    | Some (`List items) ->
        let ns = List.filter_map to_num items in
        (match ns with [] -> None | _ -> Some ns)
    | Some _ -> None
    | None -> None
  in
  let assoc_groups pairs =
    match List.assoc_opt "groups" pairs with
    | Some (`Assoc m) ->
        let fields = List.filter_map (fun (k, v) ->
          match v with
          | `Int i -> Some (k, VInt i)
          | `Intlit s -> (try Some (k, VInt (int_of_string s)) with _ -> None)
          | `Float f ->
              (match finite_float f with
               | None -> None
               | Some _ -> Some (k, VInt (int_of_float f)))
          | _ -> None) m in
        (match fields with [] -> None | _ -> Some fields)
    | Some _ -> None
    | None -> None
  in
  let assoc_metrics pairs =
    match List.assoc_opt "metrics" pairs with
    | Some (`Assoc m) ->
        (* Numbers only; anything else (including strings) is dropped. *)
        let fields = List.filter_map (fun (k, v) ->
          match v with
          | `Float f ->
              (match finite_float f with
               | None -> None
               | Some g -> Some (k, VFloat g))
          | `Int i -> Some (k, VInt i)
          | `Intlit s -> (try Some (k, VInt (int_of_string s)) with _ -> None)
          | _ -> None) m in
        (match fields with [] -> None | _ -> Some fields)
    | Some _ -> None
    | None -> None
  in
  let truncate_string n s =
    (* Byte-based cut, backed off over UTF-8 continuation bytes so the
       result is never a split codepoint. *)
    if String.length s > n then begin
      let stop = ref n in
      while !stop > 0 &&
            Char.code s.[!stop] >= 0x80 && Char.code s.[!stop] < 0xC0 do
        decr stop
      done;
      String.sub s 0 !stop ^ "..."
    end else s
  in
  let features_preview_of names =
    match names with
    | [] -> "[]"
    | _ when List.length names <= 4 ->
        "[" ^ String.concat ", " (List.map (fun s -> "\"" ^ s ^ "\"") names) ^ "]"
    | _ ->
        let rec take n acc rest =
          match n, rest with
          | 0, _ -> (List.rev acc, rest)
          | _, [] -> (List.rev acc, [])
          | _, x :: xs -> take (n - 1) (x :: acc) xs
        in
        let (first, rest) = take 3 [] names in
        "[" ^ String.concat ", " (List.map (fun s -> "\"" ^ s ^ "\"") first)
        ^ Printf.sprintf ", ... +%d more]" (List.length rest)
  in
  let contract_evidence_of_cn cn =
    match Artifact_meta.read_evidence_json_of_artifact cn.cn_path with
    | Some j -> Serialization.yojson_to_value j
    | None -> VNA NAGeneric
  in
  let foreign_meta_of_cn cn =
    (* Only foreign runtimes produce a meta sidecar; anything else
       (including built T-native nodes) reports NA. *)
    if cn.cn_runtime <> "R" && cn.cn_runtime <> "Python" && cn.cn_runtime <> "Julia" then
      VNA NAGeneric
    else begin
    let pairs = meta_pairs_of_cn cn in
    let fields = ref [] in
    let add k v = fields := (k, v) :: !fields in
    (match assoc_string "kind" pairs with Some k -> add "kind" (VString k) | None -> ());
    (* cn_class is canonical (plot-aware: e.g. plotnine/ggplot); the
       sidecar class is only a fallback so the two never disagree. *)
    (match cn.cn_class with
     | "" | "Unknown" ->
         (match assoc_string "class" pairs with Some c -> add "class" (VString c) | None -> ())
     | c -> add "class" (VString c));
    (match assoc_string "task" pairs with Some t -> add "task" (VString t) | None -> ());
    (match assoc_int_list "dimensions" pairs with
     | Some ns -> add "dimensions" (VList (List.map (fun n -> (None, VInt n)) ns))
     | None -> ());
    (match assoc_int "n_obs" pairs with Some n -> add "n_obs" (VInt n) | None -> ());
    (match assoc_int "n_groups" pairs with Some n -> add "n_groups" (VInt n) | None -> ());
    (match assoc_groups pairs with Some g -> add "groups" (VDict g) | None -> ());
    (match assoc_int "n_features" pairs with Some n -> add "n_features" (VInt n) | None -> ());
    (match assoc_int "n_trees" pairs with Some n -> add "n_trees" (VInt n) | None -> ());
    (match assoc_int "n_rounds" pairs with Some n -> add "n_rounds" (VInt n) | None -> ());
    (match assoc_int "n_clusters" pairs with Some n -> add "n_clusters" (VInt n) | None -> ());
    (match assoc_int "n_nodes" pairs with Some n -> add "n_nodes" (VInt n) | None -> ());
    (match assoc_int "n_edges" pairs with Some n -> add "n_edges" (VInt n) | None -> ());
    (match assoc_int "n_levels" pairs with Some n -> add "n_levels" (VInt n) | None -> ());
    (match assoc_int "n_params" pairs with Some n -> add "n_params" (VInt n) | None -> ());
    (match assoc_int "n_layers" pairs with Some n -> add "n_layers" (VInt n) | None -> ());
    (match assoc_int "n_chains" pairs with Some n -> add "n_chains" (VInt n) | None -> ());
    (match assoc_int "n_draws" pairs with Some n -> add "n_draws" (VInt n) | None -> ());
    (match assoc_int "n_lambda" pairs with Some n -> add "n_lambda" (VInt n) | None -> ());
    (match assoc_string_list "levels" pairs with
     | Some names ->
         add "levels" (VList (List.map (fun s -> (None, VString s)) names));
         add "levels_preview" (VString (features_preview_of names))
     | None -> ());
    (match assoc_string "start" pairs with Some t -> add "start" (VString t) | None -> ());
    (match assoc_string "end" pairs with Some t -> add "end" (VString t) | None -> ());
    (match assoc_int "n_components" pairs with Some n -> add "n_components" (VInt n) | None -> ());
    (match assoc_string "dtype" pairs with Some t -> add "dtype" (VString t) | None -> ());
    (match assoc_string "method" pairs with Some t -> add "method" (VString t) | None -> ());
    (match assoc_string "target" pairs with Some t -> add "target" (VString t) | None -> ());
    (match assoc_int_list "order" pairs with
     | Some ns -> add "order" (VList (List.map (fun n -> (None, VInt n)) ns))
     | None -> ());
    (match assoc_int_list "seasonal_order" pairs with
     | Some ns -> add "seasonal_order" (VList (List.map (fun n -> (None, VInt n)) ns))
     | None -> ());
    (match assoc_num_list "seasonal_period" pairs with
     | Some ns -> add "seasonal_period" (VList (List.map (fun v -> (None, v)) ns))
     | None -> ());
    (match assoc_int "horizon" pairs with Some n -> add "horizon" (VInt n) | None -> ());
    (match assoc_int "changepoints" pairs with Some n -> add "changepoints" (VInt n) | None -> ());
    (match assoc_int "n_equations" pairs with Some n -> add "n_equations" (VInt n) | None -> ());
    (match assoc_string_list "features" pairs with
     | Some names ->
         add "features" (VList (List.map (fun s -> (None, VString s)) names));
         add "features_preview" (VString (features_preview_of names))
     | None -> ());
    (match assoc_string "formula" pairs with
     | Some f when String.length f > 0 ->
         add "formula" (VString f);
         add "formula_preview" (VString (truncate_string 80 f))
     | Some _ -> ()
     | None -> ());
    (* Metrics accept numbers only; anything else is dropped, never an error. *)
    (match assoc_metrics pairs with Some m -> add "metrics" (VDict m) | None -> ());
    (match cn.cn_path with
     | "" -> ()
     | p ->
         (try
            if Sys.file_exists p then begin
              (* Regular files report st_size; directories (e.g. Quarto
                 sites) sum their regular files, symlinks excluded. *)
              let rec dir_size acc path =
                try
                  let st = Unix.lstat path in
                  match st.Unix.st_kind with
                  | Unix.S_REG -> acc + st.Unix.st_size
                  | Unix.S_DIR ->
                      Array.fold_left (fun a e ->
                        if e = "." || e = ".." then a
                        else dir_size a (Filename.concat path e)
                      ) acc (Sys.readdir path)
                  | _ -> acc
                with _ -> acc
              in
              add "artifact_size" (VInt (dir_size 0 p))
            end
          with _ -> ()));
    let ordered = List.rev !fields in
    (match ordered with
    | [] -> VNA NAGeneric
    | _ ->
        let display = ["kind"; "class"; "task"; "method"; "dimensions"; "n_obs"; "n_groups"; "groups"; "n_features";
                       "n_trees"; "n_rounds"; "n_clusters"; "n_nodes"; "n_edges"; "n_components"; "n_levels";
                       "n_params"; "n_layers"; "n_chains"; "n_draws"; "n_lambda";
                       "dtype";
                       "target"; "order"; "seasonal_order"; "seasonal_period"; "horizon"; "changepoints"; "n_equations";
                       "start"; "end";
                       "features_preview"; "levels_preview"; "formula_preview"; "metrics"; "artifact_size"] in
        let shown = List.filter (fun k -> List.mem_assoc k ordered) display in
        make_explain_dict ~display_keys:shown ordered)
    end
  in
  let rec do_explain v =
    match v with
    | VNodeResult nr ->
        let contents = do_explain nr.v in
        let diagnostics = ("diagnostics", Ast.Utils.node_diagnostics_to_value nr.diagnostics) in
        let node_name = ("node_name", VString nr.node_name) in
        let passthrough_fields =
          match contents with
          | VDict fields ->
              List.filter
                (fun (k, _) ->
                  not (List.mem k passthrough_exclusions))
                fields
          | _ -> []
        in
        make_explain_dict
          ~display_keys:["kind"; "node_name"; "diagnostics"; "contents"]
          ([
             ("kind", VString "node");
             node_name;
             diagnostics;
             ("contents", contents);
           ]
           @ passthrough_fields)
    | VInt _ | VFloat _ | VBool _ | VString _ ->
        make_explain_dict [
          ("kind", VString "value");
          ("type", VString (Utils.type_name v));
          ("value", v);
        ]
    | VNA na_t ->
        make_explain_dict [
          ("kind", VString "value");
          ("type", VString "NA");
          ("na_type", VString (Utils.na_type_to_string na_t));
        ]
    | VVector arr ->
        let len = Array.length arr in
        let type_counts = Hashtbl.create 4 in
        let na_count = ref 0 in
        Array.iter (fun v ->
          let t = Utils.type_name v in
          if t = "NA" then incr na_count
          else begin
            let count = try Hashtbl.find type_counts t with Not_found -> 0 in
            Hashtbl.replace type_counts t (count + 1)
          end
        ) arr;
        let types = Hashtbl.fold (fun k _v acc -> k :: acc) type_counts [] in
        let type_str = String.concat ", " (List.sort String.compare types) in
        let example_n = min 5 len in
        let examples = VList (List.init example_n (fun i -> (None, arr.(i)))) in
        make_explain_dict [
          ("kind", VString "value");
          ("type", VString "Vector");
          ("length", VInt len);
          ("element_types", VString type_str);
          ("na_count", VInt !na_count);
          ("examples", examples);
        ]
    | VList items ->
        let len = List.length items in
        let na_count = List.fold_left (fun acc (_, v) ->
          match v with VNA _ -> acc + 1 | _ -> acc
        ) 0 items in
        let example_n = min 5 len in
        let examples = VList (List.filteri (fun i _ -> i < example_n) items) in
        make_explain_dict [
          ("kind", VString "value");
          ("type", VString "List");
          ("length", VInt len);
          ("na_count", VInt na_count);
          ("examples", examples);
        ]
    | VDataFrame df ->
        let value_columns = Arrow_bridge.table_to_value_columns df.arrow_table in
        let nrows = Arrow_table.num_rows df.arrow_table in
        let is_collect_exceptions_df =
          match List.map fst value_columns with
          | ["node"; "status"; "code"; "message"] -> true
          | _ -> false
        in
        if is_collect_exceptions_df then
          let node_col = match List.assoc_opt "node" value_columns with Some c -> c | None -> [||] in
          let status_col = match List.assoc_opt "status" value_columns with Some c -> c | None -> [||] in
          let code_col = match List.assoc_opt "code" value_columns with Some c -> c | None -> [||] in
          let message_col = match List.assoc_opt "message" value_columns with Some c -> c | None -> [||] in
          let get_str_val col row =
            match col.(row) with
            | VString s -> s
            | _ -> ""
          in
          let explain_exception_row node_val status_val code_val message_val =
            if status_val = "Error" then
              make_explain_dict [
                ("kind", VString "value");
                ("type", VString "Error");
                ("error_code", VString code_val);
                ("error_message", VString message_val);
                ("node", VString node_val);
              ]
            else
              make_explain_dict [
                ("kind", VString "value");
                ("type", VString "Warning");
                ("warning_code", VString code_val);
                ("warning_message", VString message_val);
                ("node", VString node_val);
              ]
          in
          if nrows = 1 then
            let node_val = get_str_val node_col 0 in
            let status_val = get_str_val status_col 0 in
            let code_val = get_str_val code_col 0 in
            let message_val = get_str_val message_col 0 in
            explain_exception_row node_val status_val code_val message_val
          else
            let elements = List.init nrows (fun i ->
              let node_val = get_str_val node_col i in
              let status_val = get_str_val status_col i in
              let code_val = get_str_val code_col i in
              let message_val = get_str_val message_col i in
              (None, explain_exception_row node_val status_val code_val message_val)
            ) in
            make_explain_dict [
              ("kind", VString "exceptions_list");
              ("type", VString "exceptions_list");
              ("description", VString "A list of exceptions and warnings captured from the pipeline build.");
              ("count", VInt nrows);
              ("exceptions", VList elements);
            ]
        else
          let native_path_active = Arrow_table.is_native_backed df.arrow_table in
          let storage_backend =
            if native_path_active then "native_arrow" else "pure_ocaml"
          in
          let performance_note =
          if native_path_active then
            "Native Arrow handle is active; eligible operations can use the vectorized Arrow path."
          else
            "This DataFrame is materialized in OCaml/T storage because native Arrow backing could not be preserved for its current columns or structure."
        in
        let schema = VList (List.map (fun (name, col) ->
          let col_type = ref "Unknown" in
          Array.iter (fun v ->
            if !col_type = "Unknown" then
              match v with VNA _ -> () | _ -> col_type := Utils.type_name v
          ) col;
          (None, VDict [("name", VString name); ("type", VString !col_type)])
        ) value_columns) in
        let na_stats = VDict (List.map (fun (name, col) ->
          let na_count = Array.fold_left (fun acc v ->
            match v with VNA _ -> acc + 1 | _ -> acc
          ) 0 col in
          (name, VInt na_count)
        ) value_columns) in
        let example_n = min 5 nrows in
        let example_rows = VList (List.init example_n (fun i ->
          (None, VDict (Arrow_bridge.row_to_dict df.arrow_table i))
        )) in
        let grouped_info =
          if df.group_keys = [] then []
          else [("group_keys", VList (List.map (fun k -> (None, VString k)) df.group_keys))]
        in
        let display_key_names = [
          "kind"; "nrow"; "ncol";
          "storage_backend"; "native_path_active";
          "performance_note"; "hint"
        ] @ (if df.group_keys = [] then [] else ["group_keys"]) in
        make_explain_dict
          ~display_keys:display_key_names
          ([
             ("kind", VString "to_dataframe");
             ("nrow", VInt nrows);
             ("ncol", VInt (Arrow_table.num_columns df.arrow_table));
             ("storage_backend", VString storage_backend);
             ("native_path_active", VBool native_path_active);
             ("performance_note", VString performance_note);
             ("hint", VString dataframe_hint);
             ("schema", schema);
             ("na_stats", na_stats);
             ("example_rows", example_rows);
           ] @ grouped_info)
    | VPipeline ({ p_deps; _ } as pipeline) ->
        let p_nodes =
          Builder.merge_pipeline_nodes_with_latest_log pipeline
        in
        let p_node_diagnostics =
          Builder.merge_pipeline_node_diagnostics_with_latest_log pipeline
        in
        (* Direct children (dependents): nodes listing this one as a
           dependency. Computed from the same dep map as dependencies,
           so the two always agree. The index is built once per explain
           call, so every per-node closure below stays linear. *)
        let idx = Lineage.index p_deps in
        let children_of target =
          List.map (fun n -> (None, VString n))
            (Lineage.children_of idx target)
        in
        let direct_parents = Lineage.parents_of idx in
        let direct_children = Lineage.children_of idx in
        let str_list names =
          VList (List.map (fun s -> (None, VString s)) names)
        in
        let nodes_info = VList (List.map (fun (name, v) ->
          let deps = match List.assoc_opt name p_deps with
            | Some d -> str_list (Lineage.dedup d)
            | None -> VList []
          in
          let diagnostics =
            match List.assoc_opt name p_node_diagnostics with
            | Some diagnostics -> Ast.Utils.node_diagnostics_to_value diagnostics
            | None -> Ast.Utils.node_diagnostics_to_value Ast.Utils.empty_node_diagnostics
          in
          (None, VDict [
            ("name", VString name);
            ("output_kind", VString (Utils.type_name v));
            ("dependencies", deps);
            ("children", VList (children_of name));
            ("ancestors", str_list (Lineage.closure direct_parents name));
            ("descendants", str_list (Lineage.closure direct_children name));
            ("diagnostics", diagnostics);
          ])
        ) p_nodes) in
        make_explain_dict [
          ("kind", VString "pipeline");
          ("node_count", VInt (List.length p_nodes));
          ("nodes", nodes_info);
          ("diagnostics", Ast.Utils.pipeline_diagnostics_to_value p_node_diagnostics);
        ]
    | VIntent { intent_fields } ->
        make_explain_dict [
          ("kind", VString "intent");
          ("fields", VDict (List.map (fun (k, v) -> (k, VString v)) intent_fields));
        ]
    | VDict pairs when List.mem_assoc "kind" pairs
                      && (match List.assoc_opt "kind" pairs with
                          | Some (VString k) -> k = "dataframe_diff" || k = "model_diff"
                                                || k = "scalar_diff" || k = "generic_diff"
                                                || k = "python_object_diff"
                                                || k = "julia_object_diff"
                                                || k = "r_object_diff"
                                                || k = "pipeline_diff"
                          | _ -> false) ->
        (* VDiff envelope — explain renders a structured summary *)
        let get_str k = match List.assoc_opt k pairs with Some (VString s) -> s | _ -> "" in
        let get_bool k = match List.assoc_opt k pairs with Some (VBool b) -> b | _ -> false in
        let kind = get_str "kind" in
        let identical = get_bool "identical" in
        if kind = "pipeline_diff" then
          let rewired_count = match List.assoc_opt "rewired_edges" pairs with Some (VList items) -> List.length items | _ -> 0 in
          make_explain_dict
            ~display_keys:["kind"; "identical"; "added_nodes"; "removed_nodes"; "changed_nodes"; "rewired_edges"]
            [
              ("kind", VString "VDiff (pipeline_diff)");
              ("identical", VBool identical);
              ("added_nodes", match List.assoc_opt "added_nodes" pairs with Some v -> v | None -> VList []);
              ("removed_nodes", match List.assoc_opt "removed_nodes" pairs with Some v -> v | None -> VList []);
              ("changed_nodes", match List.assoc_opt "changed_nodes" pairs with Some v -> v | None -> VList []);
              ("rewired_edges", VInt rewired_count);
            ]
        else
          let node_a = get_str "node_a" in
          let node_b = get_str "node_b" in
          let log_a = get_str "log_a" in
          let log_b = get_str "log_b" in
          let value_type = get_str "value_type" in
          let summary = match List.assoc_opt "summary" pairs with Some v -> v | None -> VNA NAGeneric in
          let hunks = match List.assoc_opt "hunks" pairs with Some (VList h) -> List.length h | _ -> 0 in
          make_explain_dict
            ~display_keys:["kind"; "nodes"; "builds"; "value_type"; "identical"; "summary"; "hunks_count"]
            [
              ("kind", VString ("VDiff (" ^ kind ^ ")"));
              ("nodes", VString (node_a ^ " → " ^ node_b));
              ("builds", VString (log_a ^ " → " ^ log_b));
              ("value_type", VString value_type);
              ("identical", VBool identical);
              ("summary", summary);
              ("hunks_count", VInt hunks);
            ]
    | VDict pairs ->
        make_explain_dict [
          ("kind", VString "value");
          ("type", VString "Dict");
          ("length", VInt (List.length pairs));
          ("keys", VList (List.map (fun (k, _) -> (None, VString k)) pairs));
        ]
    | VError { code; message; context; location; na_count } ->
        let base = [
          ("kind", VString "value");
          ("type", VString "Error");
          ("error_code", VString (Utils.error_code_to_string code));
          ("error_message", VString message);
          ("na_count", VInt na_count);
        ] in
        let loc_fields = 
          match location with
          | Some { file; line; column } ->
              [("file", match file with Some f -> VString f | None -> (VNA NAGeneric));
               ("line", VInt line);
               ("column", VInt column)]
          | None -> []
        in
        make_explain_dict (base @ loc_fields @ context)
    | VSymbol s ->
        make_explain_dict [
          ("kind", VString "symbol");
          ("name", VString s);
          ("hint", VString "This is a bare symbol/name. It might be an undefined variable or a column reference.");
        ]
    | VFormula { response; predictors; _ } ->
        make_explain_dict [
          ("kind", VString "formula");
          ("response", VList (List.map (fun s -> (None, VString s)) response));
          ("predictors", VList (List.map (fun s -> (None, VString s)) predictors));
        ]
    | VLambda l ->
        let rec zip params param_types =
          match params, param_types with
          | p :: ps, pt :: pts ->
              let type_str =
                match pt with
                | Some t -> Ast.Utils.typ_to_string t
                | None -> "Any"
              in
              let arg_dict = make_explain_dict [
                ("name", VString p);
                ("type", VString type_str);
                ("default", VNA NAGeneric);
              ] in
              (None, arg_dict) :: zip ps pts
          | p :: ps, [] ->
              let arg_dict = make_explain_dict [
                ("name", VString p);
                ("type", VString "Any");
                ("default", VNA NAGeneric);
              ] in
              (None, arg_dict) :: zip ps []
          | [], _ -> []
        in
        let arguments = VList (zip l.params l.param_types) in
        make_explain_dict [
          ("kind", VString "value");
          ("type", VString "Function");
          ("arguments", arguments);
        ]
    | VBuiltin b ->
        let rec map_params params =
          match params with
          | (p : Tdoc_types.param_doc) :: ps ->
              let type_str = match p.Tdoc_types.type_info with Some t -> t | None -> "Any" in
              let default_str =
                let text = String.lowercase_ascii (type_str ^ " " ^ p.Tdoc_types.description) in
                if contains_sub text "optional" || contains_sub text "default = na" then
                  VString "NA"
                else if contains_sub text "default =" then
                  match String.split_on_char '=' text with
                  | _ :: right :: _ ->
                      let cleaned = String.trim (match String.split_on_char ' ' (String.trim right) with h :: _ -> h | [] -> "") in
                      VString cleaned
                  | _ -> VNA NAGeneric
                else if contains_sub text "defaults to" then
                  VString "NA"
                else
                  VNA NAGeneric
              in
              let arg_dict = make_explain_dict [
                ("name", VString p.Tdoc_types.name);
                ("type", VString type_str);
                ("default", default_str);
              ] in
              (None, arg_dict) :: map_params ps
          | [] -> []
        in
        let arguments =
          match b.b_name with
          | Some name ->
              (match Tdoc_registry.lookup name with
               | Some doc -> VList (map_params doc.Tdoc_types.params)
               | None ->
                   let args_list = List.init b.b_arity (fun i ->
                     let name = Printf.sprintf "arg%d" (i + 1) in
                     (None, make_explain_dict [
                       ("name", VString name);
                       ("type", VString "Any");
                       ("default", VNA NAGeneric);
                     ])
                   ) in
                   VList args_list)
          | None ->
              let args_list = List.init b.b_arity (fun i ->
                let name = Printf.sprintf "arg%d" (i + 1) in
                (None, make_explain_dict [
                  ("name", VString name);
                  ("type", VString "Any");
                  ("default", VNA NAGeneric);
                ])
              ) in
              VList args_list
        in
        make_explain_dict [
          ("kind", VString "value");
          ("type", VString "Function");
          ("arguments", arguments);
        ]
    | VComputedNode cn ->
        let cn = !Ast.computed_node_resolver cn in
        let src_str = Ast.Utils.option_source_to_string in
        let serializer_str e =
          match e.Ast.node with
          | Ast.Value (Ast.VString s) -> s
          | Ast.Value (Ast.VSerializer s) -> s.Ast.s_format
          | Ast.Var v -> v
          | _ -> Nix_unparse.unparse_expr e
        in
        let expr_str e = Utils.value_to_string (Ast.Utils.expr_to_display_value e) in
        let is_global = function Source_global -> true | _ -> false in
        let grouped_entries entries =
          let globals, nodes = List.partition (fun (_, s) -> is_global s) entries in
          VDict [
            ("global", VList (List.map (fun (v, _) -> (None, VString v)) globals));
            ("node", VList (List.map (fun (v, _) -> (None, VString v)) nodes));
          ]
        in
        let config_value =
          match cn.cn_config with
          | Some cfg ->
              let config_fields =
                (if cfg.nc_functions = [] then []
               else [("functions", grouped_entries (List.map (fun (e, s) -> (expr_str e, s)) cfg.nc_functions))]) @
              (if cfg.nc_includes = [] then []
               else [("includes", grouped_entries (List.map (fun (e, s) -> (expr_str e, s)) cfg.nc_includes))]) @
              (if cfg.nc_env_vars = [] then []
               else [("env_vars", VDict (List.map (fun (k, v, s) ->
                        (k, VDict [("value", v); ("source", VString (src_str s))])) cfg.nc_env_vars))]) @
              (if cfg.nc_args = [] then []
               else [("args", VDict (List.map (fun (k, v, s) ->
                        (k, VDict [("value", v); ("source", VString (src_str s))])) cfg.nc_args))]) @
              (match cfg.nc_shell with
               | Some (s, src) -> [("shell", VDict [("value", VString s); ("source", VString (src_str src))])]
               | None -> []) @
              (if cfg.nc_shell_args = [] then []
               else [("shell_args", grouped_entries (List.map (fun (e, s) -> (expr_str e, s)) cfg.nc_shell_args))]) @
              (match cfg.nc_flake with
               | Some (f, src) -> [("flake", VDict [("value", VString f); ("source", VString (src_str src))])]
               | None -> []) @
              (match cfg.nc_noop with
               | Some (b, src) -> [("noop", VDict [("value", VBool b); ("source", VString (src_str src))])]
               | None -> []) @
              (match cfg.nc_serializer with
               | Some (e, src) -> [("serializer", VDict [("value", VString (serializer_str e)); ("source", VString (src_str src))])]
               | None -> []) @
              (match cfg.nc_deserializer with
               | Some (e, src) -> [("deserializer", VDict [("value", VString (serializer_str e)); ("source", VString (src_str src))])]
               | None -> []) @
              (if cfg.nc_deps = [] then []
               else [("dependencies", grouped_entries (List.map (fun (d, s) -> (d, s)) cfg.nc_deps))])
              in
              VDict config_fields
          | None -> VNA NAGeneric
        in
        make_explain_dict [
          ("kind", VString "computed_node");
          ("name", VString cn.cn_name);
          ("runtime", VString cn.cn_runtime);
          ("path", VString cn.cn_path);
          ("serializer", VString cn.cn_serializer);
          ("class", VString cn.cn_class);
          ("dependencies", VList (List.map (fun d -> (None, VString d)) cn.cn_dependencies));
          ("config", config_value);
          ("foreign_meta", foreign_meta_of_cn cn);
          ("contract_evidence", contract_evidence_of_cn cn);
        ]
    | VNode un ->
        make_explain_dict [
          ("kind", VString "node");
          ("runtime", VString un.un_runtime);
          ("command", VString (Nix_unparse.unparse_expr un.un_command));
          ("noop", VBool un.un_noop);
        ]
    | v ->
        make_explain_dict [
          ("kind", VString "value");
          ("type", VString (Utils.type_name v));
          ("hint", VString "Internal structure not exposed for this type.");
        ]
  in
  Env.add "explain"
    (make_builtin ~name:"explain" ~unwrap:false 1 (fun args _env ->
      match args with
      | [v] -> ensure_docs (); do_explain v
      | _ -> Error.arity_error_named "explain" 1 (List.length args)))
  env
