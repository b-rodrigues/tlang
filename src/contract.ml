(* src/contract.ml *)
(* Node-level contracts: canonical wire format, static entailment, and
   T-owned artifact verification (Arrow IPC / Parquet / CSV / JSON). *)

open Ast

let policy_to_string = function
  | PolicyStrict -> "strict"
  | PolicySoft -> "soft"
  | PolicyWarn -> "warn"
  | PolicyAssume -> "assume"

let policy_of_string = function
  | "strict" -> Ok PolicyStrict
  | "soft" -> Ok PolicySoft
  | "warn" -> Ok PolicyWarn
  | "assume" -> Ok PolicyAssume
  | s ->
      Error
        (Printf.sprintf
           "Unknown contract policy `%s`. Valid policies: strict, soft, warn, assume."
           s)

let trim_lower s = String.lowercase_ascii (String.trim s)

let normalize_type s =
  match trim_lower s with
  | "int" | "integer" | "int64" | "int32" | "int16" | "int8" | "long" -> Ok "int"
  | "double" | "float" | "float64" | "float32" | "numeric" | "number" | "real" ->
      Ok "double"
  | "string" | "character" | "str" | "utf8" | "factor" | "object" -> Ok "string"
  | "bool" | "boolean" | "logical" -> Ok "bool"
  | "date" -> Ok "date"
  | "datetime" | "timestamp" -> Ok "datetime"
  | other ->
      Error
        (Printf.sprintf
           "Unknown contract column type `%s`. Valid types: int, double, string, bool, date, datetime."
           other)

let arrow_type_to_contract_type = function
  | Arrow_table.ArrowInt64 -> Some "int"
  | Arrow_table.ArrowFloat64 -> Some "double"
  | Arrow_table.ArrowBoolean -> Some "bool"
  | Arrow_table.ArrowString | Arrow_table.ArrowDictionary -> Some "string"
  | Arrow_table.ArrowDate -> Some "date"
  | Arrow_table.ArrowTimestamp _ -> Some "datetime"
  | Arrow_table.ArrowNA | Arrow_table.ArrowList _ | Arrow_table.ArrowStruct _ -> None

let contract_type_matches ~expected ~actual =
  expected = actual
  || (expected = "double" && actual = "int")

(* ---------- Canonical JSON ---------- *)

let json_to_float_opt = function
  | `Float f -> Some f
  | `Int i -> Some (float_of_int i)
  | `Intlit s -> (try Some (float_of_string s) with Failure _ -> None)
  | _ -> None

let opt_float_json = function Some f -> `Float f | None -> `Null
let opt_string_json = function Some s -> `String s | None -> `Null

let column_to_json (c : column_contract) : Yojson.Safe.t =
  `Assoc [
    ("name", `String c.cc_name);
    ("type", `String c.cc_type);
    ("na_allowed", `Bool c.cc_na_allowed);
    ("min", opt_float_json c.cc_min);
    ("max", opt_float_json c.cc_max);
    ("in_set", match c.cc_in_set with Some xs -> `List (List.map (fun s -> `String s) xs) | None -> `Null);
    ("unique", `Bool c.cc_unique);
  ]

let invariant_to_json = function
  | InvRowCountPreserved { from_node } ->
      `Assoc [
        ("kind", `String "row_count_preserved");
        ("from", opt_string_json from_node);
      ]
  | InvKeysSubsetOf { from_node; col } ->
      `Assoc [
        ("kind", `String "keys_subset_of");
        ("from", opt_string_json from_node);
        ("col", `String col);
      ]
  | InvNrowBetween { min_rows; max_rows } ->
      `Assoc [
        ("kind", `String "nrow_between");
        ("min", match min_rows with Some n -> `Int n | None -> `Null);
        ("max", match max_rows with Some n -> `Int n | None -> `Null);
      ]
  | InvNcolBetween { min_cols; max_cols } ->
      `Assoc [
        ("kind", `String "ncol_between");
        ("min", match min_cols with Some n -> `Int n | None -> `Null);
        ("max", match max_cols with Some n -> `Int n | None -> `Null);
      ]
  | InvMonotonic { col; direction } ->
      `Assoc [
        ("kind", `String "monotonic");
        ("col", `String col);
        ("direction", `String direction);
      ]
  | InvColCompare { left; op; right } ->
      `Assoc [
        ("kind", `String "col_compare");
        ("left", `String left);
        ("op", `String op);
        ("right", `String right);
      ]

let to_json (c : contract) : Yojson.Safe.t =
  `Assoc [
    ("schema_version", `String "1.0");
    ("name", opt_string_json c.c_name);
    ("policy", `String (policy_to_string c.c_policy));
    ("columns", `List (List.map column_to_json c.c_columns));
    ("invariants", `List (List.map invariant_to_json c.c_invariants));
  ]

let to_string (c : contract) : string = Yojson.Safe.to_string (to_json c)

let column_of_json (j : Yojson.Safe.t) : (column_contract, string) result =
  match j with
  | `Assoc pairs ->
      let str key =
        match List.assoc_opt key pairs with
        | Some (`String s) -> Ok s
        | _ -> Error (Printf.sprintf "Contract column is missing string field `%s`." key)
      in
      let bool_or key default =
        match List.assoc_opt key pairs with
        | None | Some `Null -> Ok default
        | Some (`Bool b) -> Ok b
        | Some _ -> Error (Printf.sprintf "Contract column field `%s` must be a boolean." key)
      in
      let opt_num key =
        match List.assoc_opt key pairs with
        | None | Some `Null -> Ok None
        | Some v ->
            (match json_to_float_opt v with
             | Some f when not (Float.is_nan f) && Float.is_finite f -> Ok (Some f)
             | _ -> Error (Printf.sprintf "Contract column field `%s` must be a finite number or null." key))
      in
      let in_set_res =
        match List.assoc_opt "in_set" pairs with
        | None | Some `Null -> Ok None
        | Some (`List xs) ->
            let rec go acc = function
              | [] -> Ok (Some (List.rev acc))
              | `String s :: rest -> go (s :: acc) rest
              | `Int i :: rest -> go (string_of_int i :: acc) rest
              | `Float f :: rest -> go (Printf.sprintf "%.17g" f :: acc) rest
              | `Bool b :: rest -> go (string_of_bool b :: acc) rest
              | _ :: _ -> Error "Contract column field `in_set` must contain only scalar values (string, number, bool)."
            in
            go [] xs
        | Some _ -> Error "Contract column field `in_set` must be an array or null."
      in
      (match str "name", str "type", bool_or "na_allowed" true, bool_or "unique" false, opt_num "min", opt_num "max", in_set_res with
       | Error e, _, _, _, _, _, _ | _, Error e, _, _, _, _, _
       | _, _, Error e, _, _, _, _ | _, _, _, Error e, _, _, _
       | _, _, _, _, Error e, _, _ | _, _, _, _, _, Error e, _
       | _, _, _, _, _, _, Error e -> Error e
       | Ok name, Ok raw_type, Ok cc_na_allowed, Ok cc_unique, Ok cc_min, Ok cc_max, Ok cc_in_set ->
           (match normalize_type raw_type with
            | Error e -> Error e
            | Ok cc_type ->
                Ok {
                  cc_name = name;
                  cc_type;
                  cc_na_allowed;
                  cc_min;
                  cc_max;
                  cc_in_set;
                  cc_unique;
                }))
  | _ -> Error "Contract column entry must be a JSON object."

let invariant_of_json (j : Yojson.Safe.t) : (contract_invariant, string) result =
  match j with
  | `Assoc pairs ->
      let kind =
        match List.assoc_opt "kind" pairs with
        | Some (`String s) -> s
        | _ -> ""
      in
      let from_node =
        match List.assoc_opt "from" pairs with
        | Some (`String s) -> Some s
        | _ -> None
      in
      let opt_int key =
        match List.assoc_opt key pairs with
        | Some (`Int i) -> Ok (Some i)
        | Some `Null | None -> Ok None
        | Some _ -> Error (Printf.sprintf "Invariant field `%s` must be an integer or null." key)
      in
      (match kind with
       | "row_count_preserved" -> Ok (InvRowCountPreserved { from_node })
       | "keys_subset_of" ->
           (match List.assoc_opt "col" pairs with
            | Some (`String col) -> Ok (InvKeysSubsetOf { from_node; col })
            | _ -> Error "Invariant `keys_subset_of` is missing string field `col`.")
       | "nrow_between" ->
           (match opt_int "min", opt_int "max" with
            | Error e, _ | _, Error e -> Error e
            | Ok None, Ok None ->
                Error "Invariant `nrow_between` requires at least one of `min` or `max`."
            | Ok (Some lo), _ when lo < 0 ->
                Error "Invariant `nrow_between` requires `min` >= 0."
            | _, Ok (Some hi) when hi < 0 ->
                Error "Invariant `nrow_between` requires `max` >= 0."
            | Ok (Some lo), Ok (Some hi) when lo > hi ->
                Error (Printf.sprintf "Invariant `nrow_between` has `min` (%d) > `max` (%d)." lo hi)
            | Ok min_rows, Ok max_rows -> Ok (InvNrowBetween { min_rows; max_rows }))
       | "ncol_between" ->
           (match opt_int "min", opt_int "max" with
            | Error e, _ | _, Error e -> Error e
            | Ok None, Ok None ->
                Error "Invariant `ncol_between` requires at least one of `min` or `max`."
            | Ok (Some lo), _ when lo < 0 ->
                Error "Invariant `ncol_between` requires `min` >= 0."
            | _, Ok (Some hi) when hi < 0 ->
                Error "Invariant `ncol_between` requires `max` >= 0."
            | Ok (Some lo), Ok (Some hi) when lo > hi ->
                Error (Printf.sprintf "Invariant `ncol_between` has `min` (%d) > `max` (%d)." lo hi)
            | Ok min_cols, Ok max_cols -> Ok (InvNcolBetween { min_cols; max_cols }))
       | "monotonic" ->
           let dir =
             match List.assoc_opt "direction" pairs with
             | Some (`String s) -> Ok (String.lowercase_ascii s)
             | None | Some `Null -> Ok "asc"
             | Some _ -> Error "Invariant `monotonic` field `direction` must be \"asc\" or \"desc\"."
           in
           (match List.assoc_opt "col" pairs, dir with
            | Some (`String col), Ok (("asc" | "desc") as direction) ->
                Ok (InvMonotonic { col; direction })
            | Some (`String _), Ok other ->
                Error (Printf.sprintf "Invariant `monotonic` invalid direction `%s` (expected \"asc\" or \"desc\")." other)
            | _, Error e -> Error e
            | _ -> Error "Invariant `monotonic` is missing string field `col`.")
       | "col_compare" ->
           let str_field k =
             match List.assoc_opt k pairs with
             | Some (`String s) when String.trim s <> "" -> Ok s
             | _ -> Error (Printf.sprintf "Invariant `col_compare` is missing non-empty string field `%s`." k)
           in
           (match str_field "left", str_field "op", str_field "right" with
            | Error e, _, _ | _, Error e, _ | _, _, Error e -> Error e
            | Ok left, Ok (("==" | "!=" | "<" | "<=" | ">" | ">=") as op), Ok right ->
                Ok (InvColCompare { left; op; right })
            | Ok _, Ok bad_op, Ok _ ->
                Error (Printf.sprintf "Invariant `col_compare` invalid op `%s` (expected one of ==, !=, <, <=, >, >=)." bad_op))
       | other ->
           Error (Printf.sprintf "Unknown contract invariant kind `%s`." other))
  | _ -> Error "Contract invariant entry must be a JSON object."

let of_json (j : Yojson.Safe.t) : (contract, string) result =
  match j with
  | `Assoc pairs ->
      let version_res =
        match List.assoc_opt "schema_version" pairs with
        | None | Some (`String "1.0") -> Ok ()
        | Some (`String other) ->
            Error (Printf.sprintf "Unsupported contract schema_version `%s`. Supported version: 1.0." other)
        | Some _ -> Error "Contract field `schema_version` must be a string."
      in
      let name =
        match List.assoc_opt "name" pairs with
        | Some (`String s) when s <> "" -> Some s
        | _ -> None
      in
      let policy_res =
        match List.assoc_opt "policy" pairs with
        | Some (`String s) -> policy_of_string s
        | None -> Ok PolicyStrict
        | Some _ -> Error "Contract field `policy` must be a string."
      in
      let columns_res =
        match List.assoc_opt "columns" pairs with
        | Some (`List xs) ->
            let rec go acc = function
              | [] -> Ok (List.rev acc)
              | x :: rest ->
                  (match column_of_json x with
                   | Ok c -> go (c :: acc) rest
                   | Error e -> Error e)
            in
            go [] xs
        | None -> Ok []
        | Some _ -> Error "Contract field `columns` must be a list."
      in
      let invariants_res =
        match List.assoc_opt "invariants" pairs with
        | Some (`List xs) ->
            let rec go acc = function
              | [] -> Ok (List.rev acc)
              | x :: rest ->
                  (match invariant_of_json x with
                   | Ok i -> go (i :: acc) rest
                   | Error e -> Error e)
            in
            go [] xs
        | None -> Ok []
        | Some _ -> Error "Contract field `invariants` must be a list."
      in
      (match version_res, policy_res, columns_res, invariants_res with
       | Error e, _, _, _ | _, Error e, _, _ | _, _, Error e, _ | _, _, _, Error e -> Error e
       | Ok (), Ok c_policy, Ok c_columns, Ok c_invariants ->
           Ok { c_name = name; c_columns; c_invariants; c_policy })
  | _ -> Error "Contract must be a JSON object."

let of_string (s : string) : (contract, string) result =
  try of_json (Yojson.Safe.from_string s)
  with Yojson.Json_error msg -> Error (Printf.sprintf "Invalid contract JSON: %s" msg)

(* ---------- Static entailment (producer out_contract -> consumer in_contract) ---------- *)

let check_entailment ~producer ~consumer : string list =
  let errors = ref [] in
  let add fmt = Printf.ksprintf (fun s -> errors := s :: !errors) fmt in
  List.iter (fun (req : column_contract) ->
    match List.find_opt (fun (p : column_contract) -> p.cc_name = req.cc_name) producer.c_columns with
    | None ->
        add "Contract column `%s` is required by the consumer contract but is not guaranteed by the producer contract (available: %s)."
          req.cc_name
          (String.concat ", " (List.map (fun c -> c.cc_name) producer.c_columns))
    | Some (prod : column_contract) ->
        if not (contract_type_matches ~expected:req.cc_type ~actual:prod.cc_type) then
          add "Column `%s` type mismatch: producer promises `%s`, consumer requires `%s`."
            req.cc_name prod.cc_type req.cc_type;
        if (not req.cc_na_allowed) && prod.cc_na_allowed then
          add "Column `%s` may contain NA values in the producer contract, but the consumer contract requires na_allowed = false."
            req.cc_name;
        (match req.cc_unique, prod.cc_unique with
         | true, false ->
             add "Column `%s` is declared unique by the consumer contract, but the producer contract does not guarantee uniqueness."
               req.cc_name
         | _ -> ());
        (match req.cc_min with
         | Some req_min ->
             (match prod.cc_min with
              | Some prod_min when prod_min >= req_min -> ()
              | _ ->
                  add "Column `%s` lower bound mismatch: consumer requires min >= %g, producer only guarantees %s."
                    req.cc_name req_min
                    (match prod.cc_min with Some v -> Printf.sprintf "min >= %g" v | None -> "no lower bound"))
         | None -> ());
        (match req.cc_max with
         | Some req_max ->
             (match prod.cc_max with
              | Some prod_max when prod_max <= req_max -> ()
              | _ ->
                  add "Column `%s` upper bound mismatch: consumer requires max <= %g, producer only guarantees %s."
                    req.cc_name req_max
                    (match prod.cc_max with Some v -> Printf.sprintf "max <= %g" v | None -> "no upper bound"))
         | None -> ());
        (match req.cc_in_set with
         | Some req_set ->
             (match prod.cc_in_set with
              | Some prod_set ->
                  let extra = List.filter (fun v -> not (List.mem v req_set)) prod_set in
                  if extra <> [] then
                    add "Column `%s` allowed set mismatch: producer permits [%s] which is outside consumer's allowed set [%s]."
                      req.cc_name (String.concat ", " extra) (String.concat ", " req_set)
              | None ->
                  add "Column `%s` value set is constrained by the consumer contract, but the producer contract declares no `in_set`."
                    req.cc_name)
         | None -> ())
  ) consumer.c_columns;
  List.rev !errors

(* ---------- Verification checks ---------- *)

type check_entry = {
  chk_name : string;
  chk_passed : bool;
  chk_message : string;
  chk_expected : string option;
  chk_actual : string option;
}

type verification = {
  ver_status : string;       (* "pass" | "fail" | "unverified" *)
  ver_authority : string;    (* "t_verified" | "assumed" *)
  ver_checks : check_entry list;
}

let check_entry_json (e : check_entry) : Yojson.Safe.t =
  `Assoc [
    ("name", `String e.chk_name);
    ("passed", `Bool e.chk_passed);
    ("message", `String e.chk_message);
    ("expected", opt_string_json e.chk_expected);
    ("actual", opt_string_json e.chk_actual);
  ]

let verification_has_failure (v : verification) =
  List.exists (fun e -> not e.chk_passed) v.ver_checks

(* Value extraction from column_data *)
type scalar =
  | SInt of int
  | SFloat of float
  | SString of string
  | SBool of bool
  | SNone

let column_scalars = function
  | Arrow_table.IntColumn a -> Array.map (function Some i -> SInt i | None -> SNone) a
  | Arrow_table.FloatColumn a -> Array.map (function Some f -> SFloat f | None -> SNone) a
  | Arrow_table.BoolColumn a -> Array.map (function Some b -> SBool b | None -> SNone) a
  | Arrow_table.StringColumn a -> Array.map (function Some s -> SString s | None -> SNone) a
  | Arrow_table.DateColumn a -> Array.map (function Some i -> SInt i | None -> SNone) a
  | Arrow_table.DatetimeColumn (a, _) -> Array.map (function Some i -> SInt (Int64.to_int i) | None -> SNone) a
  | Arrow_table.NAColumn n -> Array.make n SNone
  | Arrow_table.DictionaryColumn (ids, levels, _) ->
      let level_arr = Array.of_list levels in
      let n_levels = Array.length level_arr in
      Array.map (function
        | Some i when i >= 0 && i < n_levels -> SString level_arr.(i)
        | Some i -> SString (string_of_int i)
        | None -> SNone) ids
  | Arrow_table.ListColumn a -> Array.map (fun _ -> SNone) a

let scalar_to_float = function
  | SInt i -> Some (float_of_int i)
  | SFloat f -> Some f
  | _ -> None

let scalar_to_string = function
  | SString s -> s
  | SInt i -> string_of_int i
  | SFloat f -> Printf.sprintf "%.17g" f
  | SBool true -> "true"
  | SBool false -> "false"
  | SNone -> "NA"

let is_none = function SNone -> true | _ -> false

let find_column_data (tbl : Arrow_table.t) (name : string) =
  Arrow_table.get_column tbl name

let find_arrow_type (tbl : Arrow_table.t) (name : string) =
  List.assoc_opt name tbl.Arrow_table.schema

let range_suffix lo_opt hi_opt =
  match lo_opt, hi_opt with
  | Some lo, Some hi -> Printf.sprintf "[%d,%d]" lo hi
  | Some lo, None -> Printf.sprintf ">=%d" lo
  | None, Some hi -> Printf.sprintf "<=%d" hi
  | None, None -> "any"

let invariant_check_name = function
  | InvRowCountPreserved { from_node = Some d } -> "invariant:row_count_preserved:" ^ d
  | InvRowCountPreserved { from_node = None } -> "invariant:row_count_preserved"
  | InvKeysSubsetOf { col; _ } -> "invariant:keys_subset_of:" ^ col
  | InvNrowBetween { min_rows; max_rows } -> "invariant:nrow_between:" ^ range_suffix min_rows max_rows
  | InvNcolBetween { min_cols; max_cols } -> "invariant:ncol_between:" ^ range_suffix min_cols max_cols
  | InvMonotonic { col; _ } -> "invariant:monotonic:" ^ col
  | InvColCompare { left; op; right } -> "invariant:col_compare:" ^ left ^ op ^ right

(* Verify a table against a contract. Returns checks; assumed policy yields
   no checks (status unverified). When [redact_samples] is true, failure messages
   and actual strings record counts only without leaking sample data values. *)
let verify_table ~(authority : string) ?(redact_samples = false) (c : contract) (tbl : Arrow_table.t) : verification =
  if c.c_policy = PolicyAssume then
    { ver_status = "unverified"; ver_authority = "assumed"; ver_checks = [] }
  else begin
    let checks = ref [] in
    let add name passed message expected actual =
      checks := { chk_name = name; chk_passed = passed; chk_message = message;
                  chk_expected = expected; chk_actual = actual } :: !checks
    in
    add "schema_columns" true
      (Printf.sprintf "Table has %d column(s)" (List.length tbl.Arrow_table.schema))
      (Some (String.concat ", " (List.map (fun col -> col.cc_name) c.c_columns)))
      (Some (String.concat ", " (List.map fst tbl.Arrow_table.schema)));
    let verify_column (col : column_contract) =
      let col_label = col.cc_name in
      match find_column_data tbl col_label with
      | None ->
          add ("column:" ^ col_label ^ ":exists") false
            (Printf.sprintf "Column `%s` is missing from the artifact." col_label)
            (Some col_label) None
      | Some data ->
          let scalars = column_scalars data in
          let type_check =
            match find_arrow_type tbl col_label with
            | None ->
                (false, Printf.sprintf "Column `%s` has no recorded schema type." col_label, None)
            | Some arrow_ty ->
                (match arrow_ty with
                 | Arrow_table.ArrowNA ->
                     (false, Printf.sprintf "Column `%s` is all-NA (cannot confirm type `%s`)." col_label col.cc_type, Some "na")
                 | _ ->
                     (match arrow_type_to_contract_type arrow_ty with
                      | None ->
                          (false, Printf.sprintf "Column `%s` has a non-tabular Arrow type." col_label, None)
                      | Some actual_type ->
                          (contract_type_matches ~expected:col.cc_type ~actual:actual_type,
                           Printf.sprintf "Column `%s` type is %s (expected %s)." col_label actual_type col.cc_type,
                           Some actual_type)))
          in
          let (type_ok, type_msg, actual_type) = type_check in
          add ("column:" ^ col_label ^ ":type") type_ok type_msg
            (Some col.cc_type) actual_type;
          let na_count =
            Array.fold_left (fun acc s ->
              if is_none s then acc + 1
              else match s with
                | SFloat f when Float.is_nan f -> acc + 1
                | _ -> acc) 0 scalars
          in
          if not col.cc_na_allowed then begin
            let na_msg =
              if na_count = 0 then
                Printf.sprintf "Column `%s` has no NA values." col_label
              else
                Printf.sprintf "Column `%s` contains %d NA/NaN value(s) but na_allowed = false." col_label na_count
            in
            add ("column:" ^ col_label ^ ":na_allowed") (na_count = 0)
              na_msg (Some "0 NA") (Some (string_of_int na_count))
          end;
          if col.cc_unique then begin
            let seen = Hashtbl.create 16 in
            let dup_count = ref 0 in
            let dup_samples = ref [] in
            let dup_seen = Hashtbl.create 8 in
            Array.iter (fun s ->
              if not (is_none s) then begin
                let key = scalar_to_string s in
                if Hashtbl.mem seen key then begin
                  incr dup_count;
                  if not (Hashtbl.mem dup_seen key) && List.length !dup_samples < 5 then begin
                    Hashtbl.add dup_seen key ();
                    dup_samples := key :: !dup_samples
                  end
                end else
                  Hashtbl.add seen key ()
              end) scalars;
            if !dup_count = 0 then
              add ("column:" ^ col_label ^ ":unique") true
                (Printf.sprintf "Column `%s` values are unique." col_label)
                (Some "unique") (Some "unique")
            else if redact_samples then
              add ("column:" ^ col_label ^ ":unique") false
                (Printf.sprintf "Column `%s` contains %d duplicate value(s) (samples redacted)."
                   col_label !dup_count)
                (Some "unique") (Some (Printf.sprintf "%d duplicate(s) (redacted)" !dup_count))
            else
              let samples = String.concat ", " (List.rev !dup_samples) in
              add ("column:" ^ col_label ^ ":unique") false
                (Printf.sprintf "Column `%s` contains %d duplicate value(s) (samples: %s)."
                   col_label !dup_count samples)
                (Some "unique") (Some (Printf.sprintf "%d duplicate(s): %s" !dup_count samples))
          end;
          begin match col.cc_min, col.cc_max with
          | None, None -> ()
          | Some lo, Some hi when Float.is_nan lo || Float.is_nan hi ->
              add ("column:" ^ col_label ^ ":bounds") false
                (Printf.sprintf "Contract bounds for `%s` contain NaN." col_label)
                (Some (Printf.sprintf "min=%g,max=%g" lo hi)) None
          | Some lo, None when Float.is_nan lo ->
              add ("column:" ^ col_label ^ ":bounds") false
                (Printf.sprintf "Contract lower bound for `%s` is NaN." col_label)
                (Some (Printf.sprintf "min=%g" lo)) None
          | None, Some hi when Float.is_nan hi ->
              add ("column:" ^ col_label ^ ":bounds") false
                (Printf.sprintf "Contract upper bound for `%s` is NaN." col_label)
                (Some (Printf.sprintf "max=%g" hi)) None
          | Some lo, Some hi when lo > hi ->
              add ("column:" ^ col_label ^ ":bounds") false
                (Printf.sprintf "Contract bounds for `%s` are impossible: min (%g) > max (%g)." col_label lo hi)
                (Some (Printf.sprintf "min=%g,max=%g" lo hi)) None
          | _ ->
              let is_numeric = (col.cc_type = "int" || col.cc_type = "double") in
              if not is_numeric then
                add ("column:" ^ col_label ^ ":bounds") false
                  (Printf.sprintf "Contract bounds for `%s` are only supported on numeric columns (int, double), got `%s`." col_label col.cc_type)
                  (Some "numeric column") (Some col.cc_type)
              else begin
                let bad_count = ref 0 in
                let bad_samples = ref [] in
                let record reason =
                  incr bad_count;
                  if List.length !bad_samples < 5 then
                    bad_samples := reason :: !bad_samples
                in
                Array.iter (fun s ->
                  match scalar_to_float s with
                  | None -> ()
                  | Some v when Float.is_nan v ->
                      record "value is NaN"
                  | Some v ->
                      (match col.cc_min with
                       | Some lo when not (v >= lo) -> record (Printf.sprintf "value %g < min %g" v lo)
                       | _ ->
                           (match col.cc_max with
                            | Some hi when not (v <= hi) -> record (Printf.sprintf "value %g > max %g" v hi)
                            | _ -> ()))) scalars;
                if !bad_count = 0 then
                  add ("column:" ^ col_label ^ ":bounds") true
                    (Printf.sprintf "Column `%s` respects declared bounds." col_label)
                    (Some "within bounds") (Some "within bounds")
                else if redact_samples then
                  add ("column:" ^ col_label ^ ":bounds") false
                    (Printf.sprintf "Column `%s` has %d value(s) violating declared bounds (samples redacted)."
                       col_label !bad_count)
                    (Some "within bounds") (Some (Printf.sprintf "%d violation(s) (redacted)" !bad_count))
                else
                  let samples = String.concat ", " (List.rev !bad_samples) in
                  add ("column:" ^ col_label ^ ":bounds") false
                    (Printf.sprintf "Column `%s` has %d value(s) violating declared bounds (samples: %s)."
                       col_label !bad_count samples)
                    (Some "within bounds") (Some (Printf.sprintf "%d violation(s): %s" !bad_count samples))
              end
          end;
          begin match col.cc_in_set with
          | None -> ()
          | Some allowed ->
              let invalid_count = ref 0 in
              let invalid_samples = ref [] in
              let invalid_seen = Hashtbl.create 8 in
              Array.iter (fun s ->
                if not (is_none s) then begin
                  let v = scalar_to_string s in
                  if not (List.mem v allowed) then begin
                    incr invalid_count;
                    if not (Hashtbl.mem invalid_seen v) && List.length !invalid_samples < 5 then begin
                      Hashtbl.add invalid_seen v ();
                      invalid_samples := v :: !invalid_samples
                    end
                  end
                end) scalars;
              if !invalid_count = 0 then
                add ("column:" ^ col_label ^ ":in_set") true
                  (Printf.sprintf "Column `%s` values are within the declared set." col_label)
                  (Some (String.concat "," allowed)) (Some "within set")
              else if redact_samples then
                add ("column:" ^ col_label ^ ":in_set") false
                  (Printf.sprintf "Column `%s` has %d value(s) not in the declared set [%s] (samples redacted)."
                     col_label !invalid_count (String.concat ", " allowed))
                  (Some (String.concat "," allowed)) (Some (Printf.sprintf "%d invalid (redacted)" !invalid_count))
              else
                let samples = String.concat ", " (List.rev !invalid_samples) in
                add ("column:" ^ col_label ^ ":in_set") false
                  (Printf.sprintf "Column `%s` has %d value(s) not in the declared set [%s] (samples: %s)."
                     col_label !invalid_count (String.concat ", " allowed) samples)
                  (Some (String.concat "," allowed)) (Some (Printf.sprintf "%d invalid: %s" !invalid_count samples))
          end
    in
    List.iter verify_column c.c_columns;
    let ver_checks = List.rev !checks in
    let pass = List.for_all (fun e -> e.chk_passed) ver_checks in
    { ver_status = (if pass then "pass" else "fail"); ver_authority = authority; ver_checks }
  end
let verify_invariants ?(redact_samples = false) ~(out_table : Arrow_table.t) ~(dep_tables : (string * Arrow_table.t) list)
    (c : contract) : check_entry list =
  if c.c_policy = PolicyAssume then []
  else
    List.map (fun inv ->
      let chk_name = invariant_check_name inv in
      match inv with
      | InvRowCountPreserved { from_node } ->
          let dep_name = from_node in
          let find_dep () =
            match dep_name with
            | Some n -> List.assoc_opt n dep_tables
            | None -> (match dep_tables with (_, t) :: _ -> Some t | [] -> None)
          in
          (match find_dep () with
           | None ->
               { chk_name; chk_passed = false;
                 chk_message = "Cannot verify row_count_preserved: no upstream dep artifact is available.";
                 chk_expected = None; chk_actual = None }
           | Some dep_tbl ->
               let ok = out_table.Arrow_table.nrows = dep_tbl.Arrow_table.nrows in
               { chk_name; chk_passed = ok;
                 chk_message =
                   Printf.sprintf "Output has %d row(s); upstream has %d row(s)."
                     out_table.Arrow_table.nrows dep_tbl.Arrow_table.nrows;
                 chk_expected = Some (string_of_int dep_tbl.Arrow_table.nrows);
                 chk_actual = Some (string_of_int out_table.Arrow_table.nrows) })
      | InvKeysSubsetOf { from_node; col } ->
          let find_dep () =
            match from_node with
            | Some n -> List.assoc_opt n dep_tables
            | None -> (match dep_tables with (_, t) :: _ -> Some t | [] -> None)
          in
          (match find_dep (), find_column_data out_table col with
           | None, _ ->
               { chk_name; chk_passed = false;
                 chk_message = "Cannot verify keys_subset_of: no upstream dep artifact is available.";
                 chk_expected = None; chk_actual = None }
           | _, None ->
               { chk_name; chk_passed = false;
                 chk_message = Printf.sprintf "Output column `%s` for keys_subset_of is missing." col;
                 chk_expected = None; chk_actual = None }
           | Some dep_tbl, Some out_data ->
               (match find_column_data dep_tbl col with
                | None ->
                    { chk_name; chk_passed = false;
                      chk_message = Printf.sprintf "Upstream column `%s` for keys_subset_of is missing." col;
                      chk_expected = None; chk_actual = None }
                | Some dep_data ->
                    let dep_keys = Hashtbl.create 32 in
                    Array.iter (fun s -> if not (is_none s) then Hashtbl.replace dep_keys (scalar_to_string s) ()) (column_scalars dep_data);
                    let outlier_count = ref 0 in
                    let outlier = ref None in
                    Array.iter (fun s ->
                      if not (is_none s) then
                        let k = scalar_to_string s in
                        if not (Hashtbl.mem dep_keys k) then begin
                          incr outlier_count;
                          if !outlier = None then outlier := Some k
                        end) (column_scalars out_data);
                    (match !outlier with
                     | None ->
                         { chk_name; chk_passed = true;
                           chk_message = Printf.sprintf "Column `%s` keys are a subset of the upstream keys." col;
                           chk_expected = None; chk_actual = None }
                     | Some _ when redact_samples ->
                         { chk_name; chk_passed = false;
                           chk_message = Printf.sprintf "Column `%s` contains %d key(s) not present upstream (samples redacted)." col !outlier_count;
                           chk_expected = None; chk_actual = Some (Printf.sprintf "%d missing (redacted)" !outlier_count) }
                     | Some k ->
                         { chk_name; chk_passed = false;
                           chk_message = Printf.sprintf "Column `%s` contains key `%s` not present upstream." col k;
                           chk_expected = None; chk_actual = Some k })))
      | InvNrowBetween { min_rows; max_rows } ->
          let n = out_table.Arrow_table.nrows in
          let ok_min = match min_rows with Some lo -> n >= lo | None -> true in
          let ok_max = match max_rows with Some hi -> n <= hi | None -> true in
          let ok = ok_min && ok_max in
          let expected_str =
            match min_rows, max_rows with
            | Some lo, Some hi -> Some (Printf.sprintf "[%d, %d]" lo hi)
            | Some lo, None -> Some (Printf.sprintf ">= %d" lo)
            | None, Some hi -> Some (Printf.sprintf "<= %d" hi)
            | None, None -> None
          in
          let msg =
            match min_rows, max_rows with
            | Some lo, Some hi -> Printf.sprintf "Output has %d row(s); expected between %d and %d." n lo hi
            | Some lo, None -> Printf.sprintf "Output has %d row(s); expected >= %d." n lo
            | None, Some hi -> Printf.sprintf "Output has %d row(s); expected <= %d." n hi
            | None, None -> Printf.sprintf "Output has %d row(s)." n
          in
          { chk_name; chk_passed = ok; chk_message = msg;
            chk_expected = expected_str; chk_actual = Some (string_of_int n) }
      | InvNcolBetween { min_cols; max_cols } ->
          let n = List.length out_table.Arrow_table.schema in
          let ok_min = match min_cols with Some lo -> n >= lo | None -> true in
          let ok_max = match max_cols with Some hi -> n <= hi | None -> true in
          let ok = ok_min && ok_max in
          let expected_str =
            match min_cols, max_cols with
            | Some lo, Some hi -> Some (Printf.sprintf "[%d, %d]" lo hi)
            | Some lo, None -> Some (Printf.sprintf ">= %d" lo)
            | None, Some hi -> Some (Printf.sprintf "<= %d" hi)
            | None, None -> None
          in
          let msg =
            match min_cols, max_cols with
            | Some lo, Some hi -> Printf.sprintf "Output has %d column(s); expected between %d and %d." n lo hi
            | Some lo, None -> Printf.sprintf "Output has %d column(s); expected >= %d." n lo
            | None, Some hi -> Printf.sprintf "Output has %d column(s); expected <= %d." n hi
            | None, None -> Printf.sprintf "Output has %d column(s)." n
          in
          { chk_name; chk_passed = ok; chk_message = msg;
            chk_expected = expected_str; chk_actual = Some (string_of_int n) }
      | InvMonotonic { col; direction } ->
          let asc = direction = "asc" in
          (match find_column_data out_table col with
           | None ->
               { chk_name = "invariant:monotonic:" ^ col; chk_passed = false;
                 chk_message = Printf.sprintf "Output column `%s` for monotonic check is missing." col;
                 chk_expected = Some direction; chk_actual = None }
           | Some data ->
               let scalars = column_scalars data in
               let prev = ref None in
               let bad_count = ref 0 in
               let bad_samples = ref [] in
               let record_bad a b =
                 incr bad_count;
                 if List.length !bad_samples < 5 then
                   bad_samples := (scalar_to_string a ^ " -> " ^ scalar_to_string b) :: !bad_samples
               in
               let in_order a b =
                 match a, b with
                 | SInt ia, SInt ib ->
                     if asc then ia <= ib else ia >= ib
                 | _ ->
                     (match scalar_to_float a, scalar_to_float b with
                      | Some fa, Some fb ->
                          if Float.is_nan fa || Float.is_nan fb then false
                          else if asc then fa <= fb else fa >= fb
                      | _ ->
                          (match a, b with
                           | SString sa, SString sb ->
                               let c = String.compare sa sb in
                               if asc then c <= 0 else c >= 0
                           | SBool ba, SBool bb ->
                               let c = Bool.compare ba bb in
                               if asc then c <= 0 else c >= 0
                           | _ -> false))
               in
               (* NaN values are reported as violations and do not overwrite [prev]
                  so a single NaN counts as one violation rather than two. *)
               Array.iter (fun s ->
                 if not (is_none s) then begin
                   match s with
                   | SFloat f when Float.is_nan f ->
                       incr bad_count;
                       if List.length !bad_samples < 5 then
                         bad_samples := "NaN" :: !bad_samples
                   | _ ->
                       (match !prev with
                        | None -> ()
                        | Some p -> if not (in_order p s) then record_bad p s);
                       prev := Some s
                 end
               ) scalars;
               if !bad_count = 0 then
                 { chk_name; chk_passed = true;
                   chk_message = Printf.sprintf "Column `%s` is monotonic (%s)." col direction;
                   chk_expected = Some direction; chk_actual = Some direction }
               else if redact_samples then
                 { chk_name; chk_passed = false;
                   chk_message = Printf.sprintf "Column `%s` violates monotonic (%s) at %d transition(s) (samples redacted)." col direction !bad_count;
                   chk_expected = Some direction; chk_actual = Some (Printf.sprintf "%d violations (redacted)" !bad_count) }
               else
                 let samples = String.concat ", " (List.rev !bad_samples) in
                 { chk_name; chk_passed = false;
                   chk_message = Printf.sprintf "Column `%s` violates monotonic (%s) at %d transition(s) (samples: %s)." col direction !bad_count samples;
                   chk_expected = Some direction; chk_actual = Some (Printf.sprintf "%d violations: %s" !bad_count samples) })
      | InvColCompare { left; op; right } ->
          let rule = Printf.sprintf "%s %s %s" left op right in
          let is_date_col = function Arrow_table.DateColumn _ -> true | _ -> false in
          let is_dt_col = function Arrow_table.DatetimeColumn _ -> true | _ -> false in
          (match find_column_data out_table left, find_column_data out_table right with
           | None, _ ->
               { chk_name; chk_passed = false;
                 chk_message = Printf.sprintf "Output column `%s` for col_compare (%s) is missing." left rule;
                 chk_expected = Some rule; chk_actual = None }
           | _, None ->
               { chk_name; chk_passed = false;
                 chk_message = Printf.sprintf "Output column `%s` for col_compare (%s) is missing." right rule;
                 chk_expected = Some rule; chk_actual = None }
           | Some ldata, Some rdata when (is_date_col ldata && is_dt_col rdata) || (is_dt_col ldata && is_date_col rdata) ->
               { chk_name; chk_passed = false;
                 chk_message = Printf.sprintf "Cannot compare incompatible temporal columns in `%s` (date vs datetime have different units)." rule;
                 chk_expected = Some "matching temporal types"; chk_actual = Some "date vs datetime" }
           | Some ldata, Some rdata ->
               let ls = column_scalars ldata in
               let rs = column_scalars rdata in
               let n = min (Array.length ls) (Array.length rs) in
               let cmp_ok a b =
                 let cmp_int c =
                   match op with
                   | "==" -> c = 0 | "!=" -> c <> 0
                   | "<" -> c < 0 | "<=" -> c <= 0
                   | ">" -> c > 0 | ">=" -> c >= 0
                   | _ -> false
                 in
                 match a, b with
                 | SInt ia, SInt ib -> cmp_int (Int.compare ia ib)
                 | _ ->
                     (match scalar_to_float a, scalar_to_float b with
                      | Some fa, Some fb ->
                          if Float.is_nan fa || Float.is_nan fb then false
                          else
                            (match op with
                             | "==" -> fa = fb | "!=" -> fa <> fb
                             | "<" -> fa < fb | "<=" -> fa <= fb
                             | ">" -> fa > fb | ">=" -> fa >= fb
                             | _ -> false)
                      | _ ->
                          (match a, b with
                           | SString sa, SString sb -> cmp_int (String.compare sa sb)
                           | SBool ba, SBool bb -> cmp_int (Bool.compare ba bb)
                           | _ -> false))
               in
               let bad_count = ref 0 in
               let bad_samples = ref [] in
               for i = 0 to n - 1 do
                 let a = ls.(i) and b = rs.(i) in
                 if not (is_none a) && not (is_none b) && not (cmp_ok a b) then begin
                   incr bad_count;
                   if List.length !bad_samples < 5 then
                     bad_samples := (Printf.sprintf "row %d: %s vs %s" (i + 1) (scalar_to_string a) (scalar_to_string b)) :: !bad_samples
                 end
               done;
               if !bad_count = 0 then
                 { chk_name; chk_passed = true;
                   chk_message = Printf.sprintf "Columns satisfy %s." rule;
                   chk_expected = Some rule; chk_actual = Some rule }
               else if redact_samples then
                 { chk_name; chk_passed = false;
                   chk_message = Printf.sprintf "Predicate %s failed on %d row(s) (samples redacted)." rule !bad_count;
                   chk_expected = Some rule; chk_actual = Some (Printf.sprintf "%d violation(s) (redacted)" !bad_count) }
               else
                 let samples = String.concat ", " (List.rev !bad_samples) in
                 { chk_name; chk_passed = false;
                   chk_message = Printf.sprintf "Predicate %s failed on %d row(s) (samples: %s)." rule !bad_count samples;
                   chk_expected = Some rule; chk_actual = Some (Printf.sprintf "%d violation(s): %s" !bad_count samples) })
    ) c.c_invariants

let verify_table_full ~(authority : string) ?(redact_samples = false) ?(dep_tables = []) (c : contract) (tbl : Arrow_table.t) : verification =
  if c.c_policy = PolicyAssume then
    { ver_status = "unverified"; ver_authority = "assumed"; ver_checks = [] }
  else
    let base = verify_table ~authority ~redact_samples c tbl in
    let unary_invs, rel_invs =
      List.partition (function
        | InvNrowBetween _ | InvNcolBetween _ | InvMonotonic _ | InvColCompare _ -> true
        | InvRowCountPreserved _ | InvKeysSubsetOf _ -> false) c.c_invariants
    in
    let unary_checks =
      if unary_invs = [] then []
      else verify_invariants ~redact_samples ~out_table:tbl ~dep_tables { c with c_invariants = unary_invs }
    in
    let rel_checks, has_skipped_rel =
      if rel_invs = [] then ([], false)
      else if dep_tables <> [] then
        (verify_invariants ~redact_samples ~out_table:tbl ~dep_tables { c with c_invariants = rel_invs }, false)
      else
        let skipped =
          List.map (fun inv ->
            let chk_name = invariant_check_name inv in
            match inv with
            | InvRowCountPreserved { from_node } ->
                { chk_name; chk_passed = false;
                  chk_message = "Skipped in local check: relational invariant requires upstream dependency artifact.";
                  chk_expected = from_node; chk_actual = Some "skipped" }
            | InvKeysSubsetOf { from_node; col } ->
                { chk_name; chk_passed = false;
                  chk_message = Printf.sprintf "Skipped in local check: relational invariant on `%s` requires upstream dependency artifact." col;
                  chk_expected = from_node; chk_actual = Some "skipped" }
            | InvNrowBetween _ | InvNcolBetween _ | InvMonotonic _ | InvColCompare _ ->
                { chk_name; chk_passed = true;
                  chk_message = ""; chk_expected = None; chk_actual = None }) rel_invs
        in
        (skipped, true)
    in
    let non_skipped_failed =
      List.exists (fun e -> not e.chk_passed) (base.ver_checks @ unary_checks)
      || (not has_skipped_rel && List.exists (fun e -> not e.chk_passed) rel_checks)
    in
    let ver_status =
      if non_skipped_failed then "fail"
      else if has_skipped_rel then "unverified"
      else "pass"
    in
    let ver_authority = if ver_status = "unverified" && base.ver_checks = [] && unary_checks = [] then "assumed" else authority in
    { ver_status; ver_authority; ver_checks = base.ver_checks @ unary_checks @ rel_checks }

(* ---------- Artifact loading ---------- *)

let read_prefix path n =
  try
    let ic = open_in_bin path in
    Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
      let len = in_channel_length ic in
      let m = min n len in
      if m <= 0 then Some ""
      else Some (really_input_string ic m))
  with Sys_error _ | End_of_file -> None

let is_likely_text s =
  let len = String.length s in
  let rec loop i =
    if i >= len then true
    else
      let code = Char.code s.[i] in
      if code = 0 || (code < 0x20 && code <> 0x09 && code <> 0x0a && code <> 0x0d) then false
      else loop (i + 1)
  in
  len > 0 && loop 0

let default_max_artifact_bytes = 64 * 1024 * 1024

let check_artifact_size ~max_bytes path =
  try
    let st = Unix.stat path in
    if st.Unix.st_size > max_bytes then
      Error (`Too_large (Printf.sprintf
        "Artifact `%s` is %d byte(s), exceeding the contract verification size cap of %d byte(s). Set T_VERIFY_MAX_BYTES on the node or pass --max-bytes to raise the limit."
        path st.Unix.st_size max_bytes))
    else Ok ()
  with Unix.Unix_error (err, _, _) ->
    Error (`Load_error (Printf.sprintf "Cannot stat artifact `%s`: %s" path (Unix.error_message err)))

let detect_format path : (string, string) result =
  match read_prefix path 512 with
  | None -> Error (Printf.sprintf "Cannot read artifact `%s`." path)
  | Some p when String.starts_with ~prefix:"ARROW1" p -> Ok "ipc"
  | Some p when String.starts_with ~prefix:"PAR1" p -> Ok "parquet"
  | Some p when String.length p >= 4
                && p.[0] = '\xff' && p.[1] = '\xff' && p.[2] = '\xff' && p.[3] = '\xff' ->
      Ok "ipc_stream"
  | Some p when String.length p >= 2 && p.[0] = '\x1f' && p.[1] = '\x8b' ->
      Error "Artifact is gzip-compressed (for example an R RDS file), which is not supported for tabular contract verification. Use ^ipc, ^parquet, ^csv, or ^json."
  | Some p when String.starts_with ~prefix:"TLANG_SERIALIZED:" p ->
      Error "Artifact uses T's default binary serializer, which is not supported for tabular contract verification. Use ^ipc, ^parquet, ^csv, or ^json."
  | Some p when String.length p >= 1 && p.[0] = '\x80' ->
      Error "Artifact appears to be a Python pickle, which is not supported for tabular contract verification. Use ^ipc, ^parquet, ^csv, or ^json."
  | Some p when
      let t = String.trim p in
      String.starts_with ~prefix:"{" t || String.starts_with ~prefix:"[" t -> Ok "json"
  | Some p ->
      let ext = String.lowercase_ascii (Filename.extension path) in
      (match ext with
       | ".ipc" | ".arrow" | ".feather" -> Ok "ipc"
       | ".parquet" -> Ok "parquet"
       | ".json" -> Ok "json"
       | ".csv" -> Ok "csv"
       | _ ->
           if is_likely_text p then Ok "csv"
           else Error "Cannot determine tabular format of artifact (use ^ipc, ^parquet, ^csv, or ^json).")

let load_json_table ?(max_bytes = 16 * 1024 * 1024) path : (Arrow_table.t, string) result =
  match check_artifact_size ~max_bytes path with
  | Error (`Too_large msg) | Error (`Load_error msg) -> Error msg
  | Ok () ->
  match Artifact_meta.read_small_file ~max_bytes path with
  | None -> Error (Printf.sprintf "Cannot read JSON artifact `%s`." path)
  | Some raw ->
      (try
         let rows_json =
           match Yojson.Safe.from_string raw with
           | `List rows -> rows
           | `Assoc pairs ->
               (* Treat as a column map only when there are at least 2 keys and
                  every value is an equal-length list of scalars (so a single-row
                  record like {"tags": ["a", "b"]} stays a 1-row table). *)
               let is_scalar = function `List _ | `Assoc _ -> false | _ -> true in
               let col_map_len =
                 match pairs with
                 | _ :: _ :: _ ->
                     let lengths =
                       List.filter_map (fun (_, v) ->
                         match v with
                         | `List xs when List.for_all is_scalar xs -> Some (List.length xs)
                         | _ -> None) pairs
                     in
                     if List.length lengths = List.length pairs then
                       match lengths with
                       | first :: rest when List.for_all (( = ) first) rest -> Some first
                       | _ -> None
                     else None
                 | _ -> None
               in
               (match col_map_len with
                | Some n ->
                    let col_arrays =
                      List.map (fun (k, v) ->
                        let arr = match v with `List xs -> Array.of_list xs | _ -> [||] in
                        (k, arr)) pairs
                    in
                    List.init n (fun i ->
                      `Assoc (List.map (fun (k, arr) ->
                        let cell = if i < Array.length arr then arr.(i) else `Null in
                        (k, cell)) col_arrays))
                | None -> [ `Assoc pairs ])
           | `Null -> []
           | other -> [ other ]
         in
         let keys = ref [] in
         List.iter (function
           | `Assoc pairs -> List.iter (fun (k, _) -> if not (List.mem k !keys) then keys := !keys @ [k]) pairs
           | _ -> ()) rows_json;
         let columns =
           List.map (fun key ->
             let cells = List.map (function
               | `Assoc pairs -> (match List.assoc_opt key pairs with Some v -> v | None -> `Null)
               | _ -> `Null) rows_json in
             let has_float = List.exists (function `Float _ -> true | _ -> false) cells in
             let has_int = List.exists (function `Int _ | `Intlit _ -> true | _ -> false) cells in
             let has_bool = List.exists (function `Bool _ -> true | _ -> false) cells in
             let has_string = List.exists (function `String _ -> true | _ -> false) cells in
             let has_complex = List.exists (function `List _ | `Assoc _ -> true | _ -> false) cells in
             let all_ints_fit =
               has_int && not has_float &&
               List.for_all (function
                 | `Null | `Int _ -> true
                 | `Intlit s -> (match int_of_string_opt s with Some _ -> true | None -> false)
                 | _ -> false) cells
             in
             let data =
               if has_string || has_complex || (has_bool && (has_int || has_float)) then
                 Arrow_table.StringColumn (Array.of_list (List.map (function
                   | `Null -> None
                   | `String s -> Some s
                   | `Int i -> Some (string_of_int i)
                   | `Float f -> Some (Printf.sprintf "%.17g" f)
                   | `Bool b -> Some (string_of_bool b)
                   | j -> Some (Yojson.Safe.to_string j)) cells))
               else if all_ints_fit then
                 Arrow_table.IntColumn (Array.of_list (List.map (function
                   | `Null -> None
                   | `Int i -> Some i
                   | `Intlit s -> int_of_string_opt s
                   | _ -> None) cells))
               else if has_float || has_int then
                 Arrow_table.FloatColumn (Array.of_list (List.map (function
                   | `Null -> None
                   | `Int i -> Some (float_of_int i)
                   | `Float f -> Some f
                   | `Intlit s -> (try Some (float_of_string s) with Failure _ -> None)
                   | _ -> None) cells))
               else if has_bool then
                 Arrow_table.BoolColumn (Array.of_list (List.map (function `Bool b -> Some b | _ -> None) cells))
               else Arrow_table.NAColumn (List.length rows_json)
             in
             (key, data)) !keys
         in
         let schema = List.map (fun (k, data) -> (k, Arrow_table.column_type_of data)) columns in
         Ok { Arrow_table.schema; columns; nrows = List.length rows_json; native_handle = None }
       with Yojson.Json_error msg ->
         Error (Printf.sprintf "Invalid JSON artifact `%s`: %s" path msg))

let load_artifact_checked ?(format = "auto") ?(max_bytes = default_max_artifact_bytes) path :
    (Arrow_table.t, [ `Too_large of string | `Load_error of string ]) result =
  match check_artifact_size ~max_bytes path with
  | Error _ as err -> err
  | Ok () ->
  let fmt_res =
    if format = "auto" || format = "" then detect_format path
    else Ok (String.lowercase_ascii format)
  in
  match fmt_res with
  | Error e -> Error (`Load_error e)
  | Ok fmt ->
      let res =
        match fmt with
        | "ipc" | "arrow" -> Arrow_io.read_ipc path
        | "ipc_stream" | "arrow_stream" -> Arrow_io.read_ipc_stream path
        | "parquet" -> Arrow_io.read_parquet path
        | "csv" -> Arrow_io.read_csv path
        | "json" -> load_json_table ~max_bytes path
        | other -> Error (Printf.sprintf "Unsupported contract verification format `%s`." other)
      in
      match res with
      | Error e -> Error (`Load_error e)
      | Ok tbl ->
          (try Ok (Arrow_table.materialize tbl)
           with Arrow_table.MaterializeError msg ->
             Error (`Load_error (Printf.sprintf "Cannot materialize artifact `%s` for verification: %s" path msg)))

let load_artifact ?(format = "auto") ?(max_bytes = default_max_artifact_bytes) path : (Arrow_table.t, string) result =
  match load_artifact_checked ~format ~max_bytes path with
  | Ok tbl -> Ok tbl
  | Error (`Too_large msg) | Error (`Load_error msg) -> Error msg

(* ---------- Evidence JSON ---------- *)

let verification_json (v : verification) : Yojson.Safe.t =
  `Assoc [
    ("status", `String v.ver_status);
    ("authority", `String v.ver_authority);
    ("checks", `List (List.map check_entry_json v.ver_checks));
  ]

let evidence_to_json ~proven_claims ~node ~(inputs : (string * contract * verification) list)
    ~out_contract ~(out_verification : verification option) ~(invariant_checks : check_entry list)
    ~policy : Yojson.Safe.t =
  let ver_failed v = v.ver_status = "fail" in
  let ver_unverified v = v.ver_status = "unverified" in
  let output_failed =
    (match out_verification with Some v -> ver_failed v | None -> false)
    || List.exists (fun e -> not e.chk_passed) invariant_checks
  in
  let input_failed =
    List.exists (fun (_, _, v) -> ver_failed v) inputs
  in
  let any_unverified =
    (match out_verification with Some v -> ver_unverified v | None -> false)
    || List.exists (fun (_, _, v) -> ver_unverified v) inputs
  in
  let failed = output_failed || input_failed in
  let has_any_checks =
    (match out_verification with Some v -> not (ver_unverified v) && v.ver_checks <> [] | None -> false)
    || List.exists (fun (_, _, v) -> not (ver_unverified v) && v.ver_checks <> []) inputs
    || invariant_checks <> []
  in
  let status =
    if failed then "fail"
    else if any_unverified then "unverified"
    else if has_any_checks then "pass"
    else "unverified"
  in
  let all_out_checks_proven =
    let out_cs =
      (match out_verification with Some v -> v.ver_checks | None -> [])
      @ invariant_checks
      |> List.filter (fun (e : check_entry) -> e.chk_name <> "schema_columns")
    in
    proven_claims <> []
    && inputs = []
    && out_cs <> []
    && List.for_all (fun (e : check_entry) -> e.chk_passed && List.mem e.chk_name proven_claims) out_cs
  in
  let authority =
    if not has_any_checks then "assumed"
    else if not failed && not any_unverified && all_out_checks_proven then "proven"
    else "t_verified"
  in
  let base_fields = [
    ("schema_version", `String "1.0");
    ("node", `String node);
    ("policy", `String (policy_to_string policy));
    ("status", `String status);
    ("authority", `String authority);
    ("inputs", `List (List.map (fun (dep, c, v) ->
      `Assoc [("node", `String dep); ("contract", to_json c); ("verification", verification_json v)]) inputs));
    ("output", `Assoc [
      ("contract", match out_contract with Some c -> to_json c | None -> `Null);
      ("verification", match out_verification with Some v -> verification_json v | None -> `Null);
    ]);
    ("invariants", `List (List.map check_entry_json invariant_checks));
  ] in
  let fields =
    if proven_claims = [] then base_fields
    else base_fields @ [("proven_claims", `List (List.map (fun s -> `String s) proven_claims))]
  in
  `Assoc fields

(* ---------- Verification orchestration (shared by CLI and tests) ---------- *)

let verify_contract_against_artifact ~(authority : string) ?(redact_samples = false) ?(max_bytes = default_max_artifact_bytes) (c : contract) ~format ~artifact :
    (verification * Arrow_table.t option, string) result =
  if c.c_policy = PolicyAssume then
    Ok ({ ver_status = "unverified"; ver_authority = "assumed"; ver_checks = [] }, None)
  else
    match load_artifact_checked ~format ~max_bytes artifact with
    | Error (`Too_large msg) ->
        Ok ({ ver_status = "unverified"; ver_authority = "assumed";
              ver_checks = [{
                chk_name = "artifact_too_large"; chk_passed = false;
                chk_message = msg;
                chk_expected = Some (Printf.sprintf "<= %d bytes" max_bytes);
                chk_actual = Some "exceeded size cap";
              }] }, None)
    | Error (`Load_error msg) ->
        Ok ({ ver_status = "fail"; ver_authority = authority;
              ver_checks = [{
                chk_name = "artifact_load"; chk_passed = false;
                chk_message = Printf.sprintf "Cannot verify contract on `%s`: %s" artifact msg;
                chk_expected = Some "readable tabular artifact"; chk_actual = Some msg;
              }] }, None)
    | Ok tbl ->
        Ok (verify_table ~authority ~redact_samples c tbl, Some tbl)
