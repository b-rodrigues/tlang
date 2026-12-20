open Ast

(*
--# Declarative column contract
--#
--# Builds a column contract used inside `contract(columns = [...])`.
--# Shadowable: if a user variable or function named `col` is in scope, that binding takes priority.
--#
--# @name col
--# @param type :: String Normalized column type: "int", "double", "string", "bool", "date", or "datetime".
--# @param na_allowed :: Bool = true Whether NA values are allowed in this column.
--# @param min :: Float = NA Optional inclusive lower bound (numeric columns).
--# @param max :: Float = NA Optional inclusive upper bound (numeric columns).
--# @param in_set :: List = NA Optional allowed value set.
--# @param unique :: Bool = false Whether values must be unique.
--# @return :: ColSpec The column contract spec.
--# @example
--#   col("int", na_allowed = false, min = 0)
--# @family pipeline
--# @seealso contract
--# @export
*)

(*
--# Build a node-level data contract
--#
--# Declares column guarantees and relational invariants for pipeline nodes,
--# attached via `out_contract` or `in_contract`. Shadowable: if a user binding
--# named `contract` is in scope, that binding takes priority.
--#
--# @name contract
--# @param columns :: List = [] Named `col(...)` specifications.
--# @param invariants :: List = [] Declarative invariants (`row_count_preserved`, `keys_subset_of`, `nrow_between`, `ncol_between`, `monotonic`).
--# @param policy :: String = "strict" Enforcement policy: "strict", "soft", "warn", or "assume".
--# @param name :: String = NA Optional contract name recorded in evidence.
--# @return :: Contract The contract value.
--# @example
--#   contract(columns = [age: col("int", na_allowed = false, min = 0)], policy = "strict")
--# @family pipeline
--# @seealso col, contract_to_json, contract_check
--# @export
*)

(*
--# Row-count preservation invariant
--#
--# Relational invariant for `contract(invariants = [...])` requiring the node output
--# to have the same number of rows as an upstream dependency artifact.
--#
--# @name row_count_preserved
--# @param from :: Symbol = NA Direct upstream dependency node name (defaults to first dependency).
--# @return :: ContractInvariant Declarative invariant entry inside `contract(...)`.
--# @example
--#   contract(invariants = [row_count_preserved(from = raw)])
--# @family pipeline
--# @seealso contract, keys_subset_of
--# @export
*)

(*
--# Key subset invariant
--#
--# Relational invariant for `contract(invariants = [...])` requiring all non-NA values
--# of a column in the node output to appear in the matching column of an upstream dependency.
--#
--# @name keys_subset_of
--# @param from :: Symbol = NA Direct upstream dependency node name (defaults to first dependency).
--# @param col :: String Column name to check.
--# @return :: ContractInvariant Declarative invariant entry inside `contract(...)`.
--# @example
--#   contract(invariants = [keys_subset_of(from = raw, col = "id")])
--# @family pipeline
--# @seealso contract, row_count_preserved
--# @export
*)

(*
--# Output row-count bound invariant
--#
--# Unary invariant for `contract(invariants = [...])` requiring the node output
--# row count to fall within `[min, max]` (inclusive).
--#
--# @name nrow_between
--# @param min :: Int = NA Optional minimum row count (inclusive).
--# @param max :: Int = NA Optional maximum row count (inclusive).
--# @return :: ContractInvariant Declarative invariant entry inside `contract(...)`.
--# @example
--#   contract(invariants = [nrow_between(min = 1, max = 1000)])
--# @family pipeline
--# @seealso contract, ncol_between
--# @export
*)

(*
--# Output column-count bound invariant
--#
--# Unary invariant for `contract(invariants = [...])` requiring the node output
--# column count to fall within `[min, max]` (inclusive).
--#
--# @name ncol_between
--# @param min :: Int = NA Optional minimum column count (inclusive).
--# @param max :: Int = NA Optional maximum column count (inclusive).
--# @return :: ContractInvariant Declarative invariant entry inside `contract(...)`.
--# @example
--#   contract(invariants = [ncol_between(min = 2, max = 20)])
--# @family pipeline
--# @seealso contract, nrow_between
--# @export
*)

(*
--# Monotonic column invariant
--#
--# Unary invariant for `contract(invariants = [...])` requiring non-NA values in
--# `col` to be non-decreasing (`"asc"`) or non-increasing (`"desc"`). Parsed inside
--# `contract(invariants = [...])` so it does not shadow a user function named
--# `monotonic`. `NaN` values are reported as violations (once each).
--#
--# @name monotonic
--# @param col :: String Column name to check.
--# @param direction :: String = "asc" Ordering direction: `"asc"` or `"desc"`.
--# @return :: ContractInvariant Declarative invariant entry inside `contract(...)`.
--# @example
--#   contract(invariants = [monotonic(col = "date", direction = "asc")])
--# @family pipeline
--# @seealso contract, row_count_preserved
--# @export
*)

let scalar_to_string = function
  | VString s -> Some s
  | VSymbol s -> Some s
  | VInt i -> Some (string_of_int i)
  | VFloat f -> Some (Printf.sprintf "%.15g" f)
  | VBool b -> Some (string_of_bool b)
  | _ -> None

let numeric_value = function
  | VInt i -> Some (float_of_int i)
  | VFloat f -> Some f
  | _ -> None

let allowed_named = ["type"; "na_allowed"; "min"; "max"; "in_set"; "unique"]

let find_named name named =
  List.find_map (fun (k, v) -> if k = Some name then Some v else None) named

let positionals named = List.filter_map (fun (k, v) -> if k = None then Some v else None) named

let make_col_contract_result named_args =
  let unknown =
    List.find_map (fun (k, _) ->
      match k with
      | Some n when not (List.mem n allowed_named) -> Some n
      | _ -> None) named_args
  in
  match unknown with
  | Some name ->
      Error (Error.type_error
        (Printf.sprintf "Function `col` received unknown named argument `%s`. Supported arguments: %s."
           name (String.concat ", " allowed_named)))
  | None ->
      let pos = positionals named_args in
      let named_type = find_named "type" named_args in
      let type_res =
        match named_type, pos with
        | Some v, [] -> Ok v
        | Some _, extra ->
            Error (Error.arity_error_named "col" 1 (1 + List.length extra))
        | None, [v] -> Ok v
        | None, [] -> Error (Error.arity_error_named "col" 1 0)
        | None, extra -> Error (Error.arity_error_named "col" 1 (List.length extra))
      in
      match type_res with
      | Error e -> Error e
      | Ok v ->
          let raw_type =
            match v with
            | VString s -> Some s
            | VSymbol s -> Some s
            | _ -> None
          in
          (match raw_type with
           | None ->
               Error (Error.type_error
                 (Printf.sprintf "Function `col` expects `type` to be a String or Symbol, got %s."
                    (Ast.Utils.type_name v)))
           | Some raw ->
               (match Contract.normalize_type raw with
                | Error msg -> Error (Error.value_error msg)
                | Ok cc_type ->
                    let na_allowed =
                      match find_named "na_allowed" named_args with
                      | None -> Ok true
                      | Some (VBool b) -> Ok b
                      | Some other ->
                          Error (Error.type_error
                            (Printf.sprintf "Function `col` expects `na_allowed` to be a Bool, got %s."
                               (Ast.Utils.type_name other)))
                    in
                    let opt_bound key =
                      match find_named key named_args with
                      | None | Some (VNA _) -> Ok None
                      | Some v ->
                          (match numeric_value v with
                           | Some f when Float.is_finite f -> Ok (Some f)
                           | Some _ ->
                               Error (Error.value_error
                                 (Printf.sprintf "Function `col` expects `%s` to be a finite number." key))
                           | None ->
                               Error (Error.type_error
                                 (Printf.sprintf "Function `col` expects `%s` to be numeric, got %s."
                                    key (Ast.Utils.type_name v))))
                    in
                    let opt_set =
                      match find_named "in_set" named_args with
                      | None | Some (VNA _) -> Ok None
                      | Some (VList items) ->
                          let vals = List.filter_map (fun (_, v) -> scalar_to_string v) items in
                          if List.length vals = List.length items then Ok (Some vals)
                          else Error (Error.type_error "Function `col` expects `in_set` items to be scalar values.")
                      | Some (VVector arr) ->
                          let items = Array.to_list arr in
                          let vals = List.filter_map scalar_to_string items in
                          if List.length vals = List.length items then Ok (Some vals)
                          else Error (Error.type_error "Function `col` expects `in_set` items to be scalar values.")
                      | Some other ->
                          Error (Error.type_error
                            (Printf.sprintf "Function `col` expects `in_set` to be a List, got %s."
                               (Ast.Utils.type_name other)))
                    in
                    let unique =
                      match find_named "unique" named_args with
                      | None -> Ok false
                      | Some (VBool b) -> Ok b
                      | Some other ->
                          Error (Error.type_error
                            (Printf.sprintf "Function `col` expects `unique` to be a Bool, got %s."
                               (Ast.Utils.type_name other)))
                    in
                    (match na_allowed, opt_bound "min", opt_bound "max", opt_set, unique with
                     | Error e, _, _, _, _ | _, Error e, _, _, _
                     | _, _, Error e, _, _ | _, _, _, Error e, _
                     | _, _, _, _, Error e -> Error e
                     | Ok na_allowed, Ok cc_min, Ok cc_max, Ok cc_in_set, Ok cc_unique ->
                         let is_numeric = (cc_type = "int" || cc_type = "double") in
                         if (Option.is_some cc_min || Option.is_some cc_max) && not is_numeric then
                           Error (Error.value_error
                             (Printf.sprintf "Function `col` only supports `min`/`max` bounds on numeric types (int, double), got `%s`." cc_type))
                         else
                         (match cc_min, cc_max with
                          | Some lo, Some hi when lo > hi ->
                              Error (Error.value_error
                                (Printf.sprintf "Function `col` requires min <= max, got min = %g and max = %g." lo hi))
                          | _ ->
                              if is_numeric then
                                (match cc_in_set with
                                 | Some vals ->
                                     let bad = List.find_opt (fun s ->
                                       try ignore (float_of_string s); false
                                       with Failure _ -> true) vals in
                                     (match bad with
                                      | Some s ->
                                          Error (Error.value_error
                                            (Printf.sprintf "Function `col`: in_set value `%s` is not numeric for type `%s`." s cc_type))
                                      | None ->
                                          Ok (VColSpec { cc_name = ""; cc_type; cc_na_allowed = na_allowed;
                                                         cc_min; cc_max; cc_in_set; cc_unique }))
                                 | None ->
                                     Ok (VColSpec { cc_name = ""; cc_type; cc_na_allowed = na_allowed;
                                                    cc_min; cc_max; cc_in_set; cc_unique }))
                              else
                                Ok (VColSpec { cc_name = ""; cc_type; cc_na_allowed = na_allowed;
                                               cc_min; cc_max; cc_in_set; cc_unique })))))

let make_col_contract named_args =
  match make_col_contract_result named_args with
  | Ok v -> v
  | Error e -> e

(*
--# Serialize a node contract to canonical JSON
--#
--# @name contract_to_json
--# @param contract :: Contract The contract value.
--# @return :: String Canonical deterministic JSON representation.
--# @example
--#   contract_to_json(contract(policy = "warn"))
--# @family pipeline
--# @seealso contract, contract_check
--# @export
*)
let contract_to_json_fn args _env =
  match args with
  | [VContract c] -> VString (Contract.to_string c)
  | [other] ->
      Error.type_error
        (Printf.sprintf "Function `contract_to_json` expects a Contract, got %s."
           (Ast.Utils.type_name other))
  | _ -> Error.arity_error_named "contract_to_json" 1 (List.length args)

(*
--# Verify a DataFrame against a node contract
--#
--# Runs the same T-owned verification engine used inside Nix derivations.
--#
--# @name contract_check
--# @param df :: DataFrame The data to verify.
--# @param contract :: Contract The contract to check.
--# @return :: Dict Result with `status` and `checks` entries.
--# @example
--#   contract_check(df, contract(columns = [x: col("int", na_allowed = false)]))
--# @family pipeline
--# @seealso contract, contract_to_json
--# @export
*)
let contract_check_fn args _env =
  match args with
  | [VDataFrame df; VContract c] ->
      let mat_res =
        try Ok (Arrow_table.materialize df.arrow_table)
        with Arrow_table.MaterializeError msg -> Error msg
      in
      (match mat_res with
       | Error msg ->
           Error.value_error
             (Printf.sprintf "Function `contract_check` could not materialize DataFrame: %s" msg)
       | Ok tbl ->
           let v = Contract.verify_table_full ~authority:"t_verified" c tbl in
           let checks_val =
             VList (List.map (fun e -> (None, Serialization.yojson_to_value (Contract.check_entry_json e))) v.ver_checks)
           in
           VDict [
             ("status", VString v.ver_status);
             ("authority", VString v.ver_authority);
             ("checks", checks_val);
           ])
  | [VDataFrame _; other] ->
      Error.type_error
        (Printf.sprintf "Function `contract_check` expects a Contract as second argument, got %s."
           (Ast.Utils.type_name other))
  | [other; _] ->
      Error.type_error
        (Printf.sprintf "Function `contract_check` expects a DataFrame as first argument, got %s."
           (Ast.Utils.type_name other))
  | _ -> Error.arity_error_named "contract_check" 2 (List.length args)

let register env =
  let env =
    Env.add "contract_to_json" (make_builtin ~name:"contract_to_json" 1 contract_to_json_fn) env
  in
  let env =
    Env.add "contract_check" (make_builtin ~name:"contract_check" 2 contract_check_fn) env
  in
  env
