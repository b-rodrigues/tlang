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
--# @param invariants :: List = [] Declarative invariants (`row_count_preserved`, `keys_subset_of`, `nrow_between`, `ncol_between`, `monotonic`, `col_compare`).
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

(*
--# Cross-column comparison invariant
--#
--# Row-level invariant for `contract(invariants = [...])` comparing two columns
--# row by row where neither value is NA. Parsed inside `contract(invariants = [...])`
--# so it does not shadow user functions.
--#
--# @name col_compare
--# @param left :: String Left column name.
--# @param op :: String Comparison operator: `"=="`, `"!="`, `"<"`, `"<="`, `">"`, or `">="`.
--# @param right :: String Right column name.
--# @return :: ContractInvariant Declarative invariant entry inside `contract(...)`.
--# @example
--#   contract(invariants = [col_compare(left = "start_date", op = "<=", right = "end_date")])
--# @family pipeline
--# @seealso contract, monotonic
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

(*
--# Convert a contract into a propcraft generator spec
--#
--# Builds a `prop_gen_df`-compatible generator specification Dict from a
--# `Contract`, mapping column types, numeric bounds, and `in_set` domains to
--# `propcraft` column generators. Pass the result to `prop_for_all(...)` or
--# `prop_show_spec(...)`.
--#
--# @name contract_to_gen_spec
--# @param contract :: Contract The contract to convert.
--# @param nrows :: Int = 30 Number of rows in generated frames.
--# @param na_prob :: Float = 0.1 Probability of NA injection for nullable columns.
--# @return :: Dict A `prop_gen_df` generator spec.
--# @example
--#   contract_to_gen_spec(c, nrows = 10, na_prob = 0.0)
--# @family pipeline
--# @seealso contract, contract_gen_df, prop_gen_df
--# @export
*)

(*
--# Generate a DataFrame satisfying a contract
--#
--# Synthesizes a typed Arrow DataFrame matching a `Contract`'s column names,
--# normalized types, `na_allowed`, `min`/`max` bounds, `in_set`, `unique`, and
--# unary invariants (`nrow_between`, `ncol_between`, `monotonic`). Fails
--# explicitly if the contract is unsatisfiable for the requested `nrows`.
--#
--# @name contract_gen_df
--# @param contract :: Contract The contract to satisfy.
--# @param nrows :: Int = 30 Number of rows to generate.
--# @param na_prob :: Float = 0.1 Probability of NA injection for columns with `na_allowed = true`.
--# @param seed :: Int = NA Optional integer seed for reproducible generation.
--# @return :: DataFrame A DataFrame satisfying the contract.
--# @example
--#   df = contract_gen_df(c, nrows = 20, seed = 42)
--#   contract_check(df, c)
--# @family pipeline
--# @seealso contract, contract_check, contract_to_gen_spec
--# @export
*)

let gen_check_unknown fn_name allowed named =
  List.find_map (fun (k, _) ->
    match k with
    | Some n when not (List.mem n allowed) -> Some n
    | _ -> None) named
  |> function
  | None -> Ok ()
  | Some bad ->
      Error (Error.value_error
        (Printf.sprintf "Function `%s` got unexpected named argument `%s`." fn_name bad))

let gen_int_arg fn_name name default named =
  match find_named name named with
  | None -> Ok default
  | Some (VInt i) -> Ok i
  | Some (VFloat f) when Float.is_finite f && Float.is_integer f -> Ok (int_of_float f)
  | Some other ->
      Error (Error.type_error
        (Printf.sprintf "Function `%s` expects `%s` to be an Int, got %s." fn_name name (Ast.Utils.type_name other)))

let gen_float_arg fn_name name default named =
  match find_named name named with
  | None -> Ok default
  | Some (VFloat f) -> Ok f
  | Some (VInt i) -> Ok (float_of_int i)
  | Some other ->
      Error (Error.type_error
        (Printf.sprintf "Function `%s` expects `%s` to be numeric, got %s." fn_name name (Ast.Utils.type_name other)))

let gen_opt_seed fn_name named =
  match find_named "seed" named with
  | None | Some (VNA _) -> Ok None
  | Some (VInt i) -> Ok (Some i)
  | Some other ->
      Error (Error.type_error
        (Printf.sprintf "Function `%s` expects `seed` to be an Int or NA, got %s." fn_name (Ast.Utils.type_name other)))

let parse_in_set_value cc_type s =
  match cc_type with
  | "int" ->
      (match int_of_string_opt s with
       | Some i -> Ok (VInt i)
       | None -> Error (Printf.sprintf "Cannot parse `in_set` value `%s` as int." s))
  | "double" ->
      (match float_of_string_opt s with
       | Some f when not (Float.is_nan f) -> Ok (VFloat f)
       | _ -> Error (Printf.sprintf "Cannot parse `in_set` value `%s` as double." s))
  | "bool" ->
      (match String.lowercase_ascii s with
       | "true" -> Ok (VBool true)
       | "false" -> Ok (VBool false)
       | _ -> Error (Printf.sprintf "Cannot parse `in_set` value `%s` as bool." s))
  | _ -> Ok (VString s)

let col_to_gen_spec (col : column_contract) : (value, value) result =
  let make_gen kind fields = VDict (("gen", VString kind) :: fields) in
  match col.cc_in_set with
  | Some [] ->
      Error (Error.value_error (Printf.sprintf "Column `%s` has an empty `in_set`." col.cc_name))
  | Some xs ->
      let rec parse_all acc = function
        | [] -> Ok (List.rev acc)
        | s :: rest ->
            (match parse_in_set_value col.cc_type s with
             | Ok v -> parse_all ((None, v) :: acc) rest
             | Error msg -> Error (Error.value_error msg))
      in
      (match parse_all [] xs with
       | Error _ as err -> err
       | Ok vs -> Ok (make_gen "one_of" [("values", VList vs)]))
  | None ->
      (match col.cc_type with
       | "int" ->
           let lo = match col.cc_min with Some f -> int_of_float (ceil f) | None -> -1000 in
           let hi = match col.cc_max with Some f -> int_of_float (floor f) | None -> max lo 1000 in
           if lo > hi then
             Error (Error.value_error (Printf.sprintf "Column `%s` has no integer in [%g, %g]." col.cc_name (Option.value ~default:0.0 col.cc_min) (Option.value ~default:0.0 col.cc_max)))
           else
             Ok (make_gen "int_range" [("min", VInt lo); ("max", VInt hi)])
       | "double" ->
           let lo = match col.cc_min with Some f -> f | None -> -1000.0 in
           let hi = match col.cc_max with Some f -> f | None -> max lo 1000.0 in
           if Float.is_nan lo || Float.is_nan hi || lo > hi then
             Error (Error.value_error (Printf.sprintf "Column `%s` has invalid numeric bounds [%g, %g]." col.cc_name lo hi))
           else if lo = hi then
             Ok (make_gen "one_of" [("values", VList [(None, VFloat lo)])])
           else
             Ok (make_gen "float_range" [("min", VFloat lo); ("max", VFloat hi)])
       | "bool" -> Ok (make_gen "bool" [])
       | "string" ->
           let chars = List.init 26 (fun i -> (None, VString (String.make 1 (Char.chr (97 + i))))) in
           Ok (make_gen "string" [("chars", VList chars); ("min_len", VInt 1); ("max_len", VInt 8)])
       | "date" ->
           Ok (make_gen "date_range" [("mode", VString "date"); ("start_day", VInt 18262); ("end_day", VInt 21914)])
       | "datetime" ->
           let start_us = 1577836800_000_000 in (* 2020-01-01T00:00:00Z *)
           let end_us = 1893456000_000_000 in   (* 2030-01-01T00:00:00Z *)
           Ok (make_gen "date_range" [("mode", VString "datetime"); ("start_micros", VInt start_us); ("end_micros", VInt end_us); ("tz", VString "UTC")])
       | other ->
           Error (Error.value_error (Printf.sprintf "Unsupported contract column type `%s` for generator spec." other)))

let contract_to_gen_spec_fn named_args _env =
  match gen_check_unknown "contract_to_gen_spec" ["nrows"; "na_prob"] named_args with
  | Error e -> e
  | Ok () ->
      let pos = positionals named_args in
      (match pos with
       | [VContract c] ->
           if c.c_columns = [] then
             Error.value_error "Function `contract_to_gen_spec` requires a contract with at least one column."
           else
             (match gen_int_arg "contract_to_gen_spec" "nrows" 30 named_args,
                    gen_float_arg "contract_to_gen_spec" "na_prob" 0.1 named_args with
              | Error e, _ | _, Error e -> e
              | Ok nrows, Ok _ when nrows < 0 ->
                  Error.value_error "Function `contract_to_gen_spec` requires `nrows` >= 0."
              | Ok _, Ok na_prob when Float.is_nan na_prob || na_prob < 0.0 || na_prob > 1.0 ->
                  Error.value_error "Function `contract_to_gen_spec` requires `na_prob` in [0.0, 1.0]."
              | Ok nrows, Ok na_prob ->
                  let rec build acc = function
                    | [] -> Ok (List.rev acc)
                    | (col : column_contract) :: rest ->
                        (match col_to_gen_spec col with
                         | Error _ as err -> err
                         | Ok spec -> build ((col.cc_name, spec) :: acc) rest)
                  in
                  (match build [] c.c_columns with
                   | Error e -> e
                   | Ok cols ->
                       VDict [
                         ("gen", VString "df");
                         ("columns", VDict cols);
                         ("nrows", VInt nrows);
                         ("na_prob", VFloat na_prob);
                       ]))
       | [other] ->
           Error.type_error
             (Printf.sprintf "Function `contract_to_gen_spec` expects a Contract as first argument, got %s."
                (Ast.Utils.type_name other))
       | _ -> Error.arity_error_named "contract_to_gen_spec" 1 (List.length pos))

let sort_column_monotonic direction col_data =
  let asc = direction = "asc" in
  let sort_opt cmp arr =
    let vals = Array.to_list arr |> List.filter_map (fun x -> x) |> List.sort cmp in
    let vals = if asc then vals else List.rev vals in
    let r = ref vals in
    Array.map (function
      | None -> None
      | Some _ ->
          (match !r with
           | v :: rest -> r := rest; Some v
           | [] -> None)) arr
  in
  match col_data with
  | Arrow_table.IntColumn a -> Arrow_table.IntColumn (sort_opt Int.compare a)
  | Arrow_table.FloatColumn a -> Arrow_table.FloatColumn (sort_opt Float.compare a)
  | Arrow_table.BoolColumn a -> Arrow_table.BoolColumn (sort_opt Bool.compare a)
  | Arrow_table.StringColumn a -> Arrow_table.StringColumn (sort_opt String.compare a)
  | Arrow_table.DateColumn a -> Arrow_table.DateColumn (sort_opt Int.compare a)
  | Arrow_table.DatetimeColumn (a, tz) -> Arrow_table.DatetimeColumn (sort_opt Int64.compare a, tz)
  | other -> other

let generate_column rng nrows na_prob (col : column_contract) : (Arrow_table.column_data, value) result =
  let na_mask =
    Array.init nrows (fun _ -> col.cc_na_allowed && na_prob > 0.0 && Random.State.float rng 1.0 < na_prob)
  in
  let non_na = Array.fold_left (fun acc b -> if b then acc else acc + 1) 0 na_mask in
  let shuffle arr =
    let n = Array.length arr in
    for i = n - 1 downto 1 do
      let j = Random.State.int rng (i + 1) in
      let tmp = arr.(i) in
      arr.(i) <- arr.(j);
      arr.(j) <- tmp
    done
  in
  let fill_from_values values =
    let r = ref 0 in
    Array.map (fun is_na ->
      if is_na then None
      else
        let v = values.(!r) in
        incr r;
        Some v) na_mask
  in
  let check_bounds () =
    match col.cc_min, col.cc_max with
    | Some lo, _ when Float.is_nan lo -> Error (Error.value_error (Printf.sprintf "Column `%s` has NaN `min`." col.cc_name))
    | _, Some hi when Float.is_nan hi -> Error (Error.value_error (Printf.sprintf "Column `%s` has NaN `max`." col.cc_name))
    | Some lo, Some hi when lo > hi -> Error (Error.value_error (Printf.sprintf "Column `%s` has `min` (%g) > `max` (%g)." col.cc_name lo hi))
    | _ -> Ok ()
  in
  match col.cc_in_set with
  | Some [] ->
      Error (Error.value_error (Printf.sprintf "Column `%s` has an empty `in_set`." col.cc_name))
  | Some raw_set ->
      let uniq_set = List.sort_uniq String.compare raw_set in
      if col.cc_unique && List.length uniq_set < non_na then
        Error (Error.value_error
          (Printf.sprintf "Column `%s` requires %d unique value(s), but `in_set` only has %d distinct value(s)."
             col.cc_name non_na (List.length uniq_set)))
      else
        let pool = Array.of_list uniq_set in
        if col.cc_unique then shuffle pool;
        let pick idx =
          if col.cc_unique then pool.(idx)
          else pool.(Random.State.int rng (Array.length pool))
        in
        let strs = Array.init non_na pick in
        (match col.cc_type with
         | "int" ->
             let parsed = Array.make non_na 0 in
             let rec go i =
               if i >= non_na then Ok (Arrow_table.IntColumn (fill_from_values parsed))
               else match int_of_string_opt strs.(i) with
                 | Some v -> parsed.(i) <- v; go (i + 1)
                 | None -> Error (Error.value_error (Printf.sprintf "Cannot parse `in_set` value `%s` as int." strs.(i)))
             in
             go 0
         | "double" ->
             let parsed = Array.make non_na 0.0 in
             let rec go i =
               if i >= non_na then Ok (Arrow_table.FloatColumn (fill_from_values parsed))
               else match float_of_string_opt strs.(i) with
                 | Some v when not (Float.is_nan v) -> parsed.(i) <- v; go (i + 1)
                 | _ -> Error (Error.value_error (Printf.sprintf "Cannot parse `in_set` value `%s` as double." strs.(i)))
             in
             go 0
         | "bool" ->
             let parsed = Array.make non_na false in
             let rec go i =
               if i >= non_na then Ok (Arrow_table.BoolColumn (fill_from_values parsed))
               else match String.lowercase_ascii strs.(i) with
                 | "true" -> parsed.(i) <- true; go (i + 1)
                 | "false" -> parsed.(i) <- false; go (i + 1)
                 | _ -> Error (Error.value_error (Printf.sprintf "Cannot parse `in_set` value `%s` as bool." strs.(i)))
             in
             go 0
         | _ ->
             Ok (Arrow_table.StringColumn (fill_from_values strs)))
  | None ->
      (match check_bounds () with
       | Error _ as err -> err
       | Ok () ->
           match col.cc_type with
           | "int" ->
               let lo = match col.cc_min with Some f -> int_of_float (ceil f) | None -> 0 in
               let hi = match col.cc_max with Some f -> int_of_float (floor f) | None -> max lo (lo + max 1000 non_na) in
               if lo > hi then
                 Error (Error.value_error (Printf.sprintf "Column `%s` has no integer within declared bounds." col.cc_name))
               else
                 let span_ok =
                   if not col.cc_unique then true
                   else (Int64.sub (Int64.of_int hi) (Int64.of_int lo) |> Int64.add 1L) >= Int64.of_int non_na
                 in
                 if not span_ok then
                   Error (Error.value_error
                     (Printf.sprintf "Column `%s` requires %d unique integer(s), but [%d, %d] is too narrow."
                        col.cc_name non_na lo hi))
                 else if col.cc_unique then
                   let chosen = Hashtbl.create (max 16 non_na) in
                   let vals = Array.make non_na lo in
                   let range_len = hi - lo + 1 in
                   if range_len > 0 && range_len <= max 10000 (non_na * 4) then begin
                     let pool = Array.init range_len (fun i -> lo + i) in
                     shuffle pool;
                     Array.blit pool 0 vals 0 non_na
                   end else begin
                     for i = 0 to non_na - 1 do
                       let rec draw () =
                         let v = lo + Random.State.int rng range_len in
                         if Hashtbl.mem chosen v then draw ()
                         else (Hashtbl.add chosen v (); v)
                       in
                       vals.(i) <- draw ()
                     done
                   end;
                   Ok (Arrow_table.IntColumn (fill_from_values vals))
                 else
                   let span = hi - lo + 1 in
                   let vals = Array.init non_na (fun _ -> if span <= 0 then lo else lo + Random.State.int rng span) in
                   Ok (Arrow_table.IntColumn (fill_from_values vals))
           | "double" ->
               let lo = match col.cc_min with Some f -> f | None -> 0.0 in
               let hi = match col.cc_max with Some f -> f | None -> max lo (lo +. 1000.0) in
               if col.cc_unique && lo = hi && non_na > 1 then
                 Error (Error.value_error
                   (Printf.sprintf "Column `%s` requires %d unique float(s), but min == max == %g."
                      col.cc_name non_na lo))
               else if col.cc_unique then
                 let step = if non_na <= 1 then 0.0 else (hi -. lo) /. float_of_int (non_na - 1) in
                 let vals = Array.init non_na (fun i -> lo +. (step *. float_of_int i)) in
                 shuffle vals;
                 Ok (Arrow_table.FloatColumn (fill_from_values vals))
               else
                 let vals = Array.init non_na (fun _ -> lo +. Random.State.float rng (hi -. lo)) in
                 Ok (Arrow_table.FloatColumn (fill_from_values vals))
           | "bool" ->
               if col.cc_unique && non_na > 2 then
                 Error (Error.value_error
                   (Printf.sprintf "Column `%s` requires %d unique bool(s), but Bool only has 2 values."
                      col.cc_name non_na))
               else if col.cc_unique then
                 let pool = [| false; true |] in
                 shuffle pool;
                 let vals = Array.sub pool 0 non_na in
                 Ok (Arrow_table.BoolColumn (fill_from_values vals))
               else
                 let vals = Array.init non_na (fun _ -> Random.State.bool rng) in
                 Ok (Arrow_table.BoolColumn (fill_from_values vals))
           | "string" ->
               let vals =
                 if col.cc_unique then
                   Array.init non_na (fun i -> Printf.sprintf "%s_%d" col.cc_name (i + 1))
                 else
                   Array.init non_na (fun _ ->
                     let len = 3 + Random.State.int rng 5 in
                     String.init len (fun _ -> Char.chr (97 + Random.State.int rng 26)))
               in
               if col.cc_unique then shuffle vals;
               Ok (Arrow_table.StringColumn (fill_from_values vals))
           | "date" ->
               let base = 18262 in (* 2020-01-01 *)
               let vals =
                 if col.cc_unique then Array.init non_na (fun i -> base + i)
                 else Array.init non_na (fun _ -> base + Random.State.int rng 3650)
               in
               if col.cc_unique then shuffle vals;
               Ok (Arrow_table.DateColumn (fill_from_values vals))
           | "datetime" ->
               let base = 1577836800_000_000L in (* 2020-01-01T00:00:00Z *)
               let vals =
                 if col.cc_unique then
                   Array.init non_na (fun i -> Int64.add base (Int64.mul (Int64.of_int i) 86_400_000_000L))
                 else
                   Array.init non_na (fun _ ->
                     Int64.add base (Int64.mul (Int64.of_int (Random.State.int rng 3650)) 86_400_000_000L))
               in
               if col.cc_unique then shuffle vals;
               Ok (Arrow_table.DatetimeColumn (fill_from_values vals, Some "UTC"))
           | other ->
               Error (Error.value_error
                 (Printf.sprintf "Unsupported contract column type `%s` for DataFrame generation." other)))

let contract_gen_df_fn named_args _env =
  match gen_check_unknown "contract_gen_df" ["nrows"; "na_prob"; "seed"] named_args with
  | Error e -> e
  | Ok () ->
      let pos = positionals named_args in
      (match pos with
       | [VContract c] ->
           if c.c_columns = [] then
             Error.value_error "Function `contract_gen_df` requires a contract with at least one column."
           else
             (match gen_int_arg "contract_gen_df" "nrows" 30 named_args,
                    gen_float_arg "contract_gen_df" "na_prob" 0.1 named_args,
                    gen_opt_seed "contract_gen_df" named_args with
              | Error e, _, _ | _, Error e, _ | _, _, Error e -> e
              | Ok nrows, _, _ when nrows < 0 ->
                  Error.value_error "Function `contract_gen_df` requires `nrows` >= 0."
              | _, Ok na_prob, _ when Float.is_nan na_prob || na_prob < 0.0 || na_prob > 1.0 ->
                  Error.value_error "Function `contract_gen_df` requires `na_prob` in [0.0, 1.0]."
              | Ok nrows, Ok na_prob, Ok seed_opt ->
                  let ncols = List.length c.c_columns in
                  let inv_err =
                    List.find_map (function
                      | InvNrowBetween { min_rows; max_rows } ->
                          (match min_rows with
                           | Some lo when nrows < lo -> Some (Printf.sprintf "Requested nrows=%d violates invariant nrow_between(min=%d)." nrows lo)
                           | _ ->
                               (match max_rows with
                                | Some hi when nrows > hi -> Some (Printf.sprintf "Requested nrows=%d violates invariant nrow_between(max=%d)." nrows hi)
                                | _ -> None))
                      | InvNcolBetween { min_cols; max_cols } ->
                          (match min_cols with
                           | Some lo when ncols < lo -> Some (Printf.sprintf "Contract has %d column(s), violating invariant ncol_between(min=%d)." ncols lo)
                           | _ ->
                               (match max_cols with
                                | Some hi when ncols > hi -> Some (Printf.sprintf "Contract has %d column(s), violating invariant ncol_between(max=%d)." ncols hi)
                                | _ -> None))
                      | InvRowCountPreserved _ | InvKeysSubsetOf _ | InvMonotonic _ -> None
                      | InvColCompare { left; op; right } ->
                          Some (Printf.sprintf "Function `contract_gen_df` cannot yet synthesize cross-column predicate `col_compare(%s %s %s)`." left op right)) c.c_invariants
                  in
                  (match inv_err with
                   | Some msg -> Error.value_error msg
                   | None ->
                       let rng =
                         match seed_opt with
                         | Some s -> Random.State.make [| s |]
                         | None -> Random.State.make_self_init ()
                       in
                       let rec build acc = function
                         | [] -> Ok (List.rev acc)
                         | (col : column_contract) :: rest ->
                             (match generate_column rng nrows na_prob col with
                              | Error _ as err -> err
                              | Ok data ->
                                  let data =
                                    match List.find_map (function
                                      | InvMonotonic { col = mc; direction } when mc = col.cc_name -> Some direction
                                      | _ -> None) c.c_invariants with
                                    | Some dir -> sort_column_monotonic dir data
                                    | None -> data
                                  in
                                  build ((col.cc_name, data) :: acc) rest)
                       in
                       (match build [] c.c_columns with
                        | Error e -> e
                        | Ok cols ->
                            let arrow_table = Arrow_table.create cols nrows in
                            VDataFrame { arrow_table; group_keys = [] })))
       | [other] ->
           Error.type_error
             (Printf.sprintf "Function `contract_gen_df` expects a Contract as first argument, got %s."
                (Ast.Utils.type_name other))
       | _ -> Error.arity_error_named "contract_gen_df" 1 (List.length pos))

(*
--# Attempt static contract proofs on pure colcraft T nodes
--#
--# Analyzes each node with an `out_contract` and reports which claims
--# (`row_count_preserved`, `na_allowed = false`, `unique`, `monotonic`) can be
--# statically proven (`status = "proven"`, `authority = "proven"`) over pure
--# `colcraft` pipe chains versus those requiring runtime verification.
--#
--# @name contract_proofs
--# @param pipeline :: Pipeline The pipeline to analyze.
--# @return :: Dict Mapping node name to a List of `{claim, status, authority, reason}` Dicts.
--# @example
--#   contract_proofs(p)
--# @family pipeline
--# @seealso contract, contract_check
--# @export
*)
let contract_proofs_fn args _env =
  match args with
  | [VPipeline p] ->
      let entries =
        Schema_check.prove_pipeline_contracts p
        |> List.map (fun (node_name, items) ->
             let item_vals =
               List.map (fun (it : Schema_check.proof_item) ->
                 (None, VDict [
                   ("claim", VString it.pi_claim);
                   ("status", VString it.pi_status);
                   ("authority", VString it.pi_authority);
                   ("reason", VString it.pi_reason);
                 ])) items
             in
             (node_name, VList item_vals))
      in
      VDict entries
  | [other] ->
      Error.type_error
        (Printf.sprintf "Function `contract_proofs` expects a Pipeline, got %s."
           (Ast.Utils.type_name other))
  | _ -> Error.arity_error_named "contract_proofs" 1 (List.length args)

let register env =
  let env =
    Env.add "contract_to_json" (make_builtin ~name:"contract_to_json" 1 contract_to_json_fn) env
  in
  let env =
    Env.add "contract_check" (make_builtin ~name:"contract_check" 2 contract_check_fn) env
  in
  let env =
    Env.add "contract_to_gen_spec" (make_builtin_named ~name:"contract_to_gen_spec" ~variadic:true 1 contract_to_gen_spec_fn) env
  in
  let env =
    Env.add "contract_gen_df" (make_builtin_named ~name:"contract_gen_df" ~variadic:true 1 contract_gen_df_fn) env
  in
  let env =
    Env.add "contract_proofs" (make_builtin ~name:"contract_proofs" 1 contract_proofs_fn) env
  in
  env
