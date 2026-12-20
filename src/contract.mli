(* src/contract.mli *)
(* Public interface for node-level contracts, canonical JSON wire format,
   static entailment checking, and T-owned tabular artifact verification. *)

open Ast

val policy_to_string : enforcement_policy -> string
val policy_of_string : string -> (enforcement_policy, string) result

val normalize_type : string -> (string, string) result
val contract_type_matches : expected:string -> actual:string -> bool

val column_to_json : column_contract -> Yojson.Safe.t
val to_json : contract -> Yojson.Safe.t
val to_string : contract -> string

val of_json : Yojson.Safe.t -> (contract, string) result
val of_string : string -> (contract, string) result

val check_entailment : producer:contract -> consumer:contract -> string list

type check_entry = {
  chk_name : string;
  chk_passed : bool;
  chk_message : string;
  chk_expected : string option;
  chk_actual : string option;
}

type verification = {
  ver_status : string;       (* "pass" | "fail" | "unverified" *)
  ver_authority : string;    (* "t_verified" | "runtime_verified" | "assumed" *)
  ver_checks : check_entry list;
}

val check_entry_json : check_entry -> Yojson.Safe.t
val verification_has_failure : verification -> bool

val invariant_check_name : contract_invariant -> string

val verify_table : authority:string -> ?redact_samples:bool -> contract -> Arrow_table.t -> verification
val verify_table_full :
  authority:string ->
  ?redact_samples:bool ->
  ?dep_tables:(string * Arrow_table.t) list ->
  contract ->
  Arrow_table.t ->
  verification
val verify_invariants :
  ?redact_samples:bool ->
  out_table:Arrow_table.t ->
  dep_tables:(string * Arrow_table.t) list ->
  contract ->
  check_entry list

val default_max_artifact_bytes : int

val detect_format : string -> (string, string) result
val load_json_table : ?max_bytes:int -> string -> (Arrow_table.t, string) result
val load_artifact : ?format:string -> ?max_bytes:int -> string -> (Arrow_table.t, string) result
val load_artifact_checked :
  ?format:string ->
  ?max_bytes:int ->
  string ->
  (Arrow_table.t, [ `Too_large of string | `Load_error of string ]) result

val evidence_to_json :
  proven_claims:string list ->
  node:string ->
  inputs:(string * contract * verification) list ->
  out_contract:contract option ->
  out_verification:verification option ->
  invariant_checks:check_entry list ->
  policy:enforcement_policy ->
  Yojson.Safe.t

val verify_contract_against_artifact :
  authority:string ->
  ?redact_samples:bool ->
  ?max_bytes:int ->
  contract ->
  format:string ->
  artifact:string ->
  (verification * Arrow_table.t option, string) result
