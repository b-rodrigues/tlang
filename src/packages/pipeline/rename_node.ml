open Ast

(*
--# Rename a Pipeline Node
--#
--# Renames a single node and rewires all dependency edges that referenced the
--# old name to the new name. This is the canonical way to resolve name
--# collisions before set operations.
--#
--# @name rename_node
--# @param p :: Pipeline The pipeline.
--# @param old_name :: String The current name of the node.
--# @param new_name :: String The desired new name.
--# @return :: Pipeline A new pipeline with the node renamed.
--# @example
--#   p |> rename_node("model_r", "model_r_v2")
--# @family pipeline
--# @seealso mutate_node, filter_node
--# @export
*)
let register env =
  Env.add "rename_node"
    (make_builtin ~name:"rename_node" 3 (fun args _env ->
      match args with
      | [VPipeline p; VString old_name; VString new_name] ->
          if not (List.mem_assoc old_name p.p_exprs) then
            Error.make_error KeyError
              (Printf.sprintf "Node `%s` not found in Pipeline." old_name)
          else if Reserved_names.is_reserved_node_name new_name then
            Error.make_error ValueError (Reserved_names.reserved_error_message new_name)
          else if List.mem_assoc new_name p.p_exprs then
            Error.make_error ValueError
              (Printf.sprintf "A node named `%s` already exists in the Pipeline." new_name)
          else
            (* Compute renamed p_exprs first (needed by cache migration + cn_p_exprs update) *)
            let new_p_exprs = List.map (fun (k, v) -> if k = old_name then (new_name, v) else (k, v)) p.p_exprs in
            (* Helper: rename a key in an association list *)
            let rename_key lst =
              List.map (fun (k, v) -> if k = old_name then (new_name, v) else (k, v)) lst
            in
            (* Helper: rename a key and update cn_name / cn_p_exprs inside VComputedNode values *)
            let rename_node_key lst =
              List.map (fun (k, v) ->
                if k = old_name then
                  (new_name, match v with
                    | VComputedNode cn -> VComputedNode { cn with cn_name = new_name; cn_p_exprs = Some new_p_exprs }
                    | other -> other)
                else (k, v)
              ) lst
            in
            (* Helper: replace old_name with new_name inside dependency lists *)
            let rewire_deps lst =
              List.map (fun (k, deps) ->
                (k, List.map (fun d -> if d = old_name then new_name else d) deps)
              ) lst
            in
            (* Helper: replace old_name with new_name inside optional dependency lists *)
            let rewire_deps_opt lst =
              List.map (fun (k, deps_opt) ->
                (k, Option.map (List.map (fun d -> if d = old_name then new_name else d)) deps_opt)
              ) lst
             in
            let rec rewire_pattern_expr = function
              | PatternMap deps -> PatternMap (List.map (fun d -> if d = old_name then new_name else d) deps)
              | PatternCross subs -> PatternCross (List.map rewire_pattern_expr subs)
              | PatternSlice (dep, idxs) -> PatternSlice ((if dep = old_name then new_name else dep), idxs)
              | PatternHead (dep, n) -> PatternHead ((if dep = old_name then new_name else dep), n)
              | PatternTail (dep, n) -> PatternTail ((if dep = old_name then new_name else dep), n)
              | PatternSample (dep, n) -> PatternSample ((if dep = old_name then new_name else dep), n)
            in
            let rewire_patterns lst =
              List.map (fun (k, pat) ->
                let k' = if k = old_name then new_name else k in
                (k', rewire_pattern_expr pat)
              ) lst
            in
            let rewire_warning warning =
              let source =
                match warning.nw_source with
                | WarningOwn -> WarningOwn
                | WarningUpstream node when node = old_name -> WarningUpstream new_name
                | WarningUpstream node -> WarningUpstream node
              in
              { warning with nw_source = source }
            in
            let rename_diagnostics lst =
              lst
              |> rename_key
              |> List.map (fun (k, diagnostics) ->
                   (k, { diagnostics with nd_warnings = List.map rewire_warning diagnostics.nd_warnings }))
            in
            let rewire_dep_name d = if d = old_name then new_name else d in
            let rewire_contract c =
              { c with
                c_invariants = List.map (function
                  | InvRowCountPreserved { from_node } ->
                      InvRowCountPreserved { from_node = Option.map rewire_dep_name from_node }
                  | InvKeysSubsetOf { from_node; col } ->
                      InvKeysSubsetOf { from_node = Option.map rewire_dep_name from_node; col }
                  | (InvNrowBetween _ | InvNcolBetween _ | InvMonotonic _ | InvColCompare _) as inv -> inv) c.c_invariants }
            in
            let rewire_in_contracts lst =
              lst
              |> rename_key
              |> List.map (fun (k, cs) ->
                   (k, List.map (fun (dep_opt, c) ->
                     (Option.map rewire_dep_name dep_opt, rewire_contract c)) cs))
            in
            let rewire_out_contracts lst =
              lst
              |> rename_key
              |> List.map (fun (k, c_opt) ->
                   (k, Option.map rewire_contract c_opt))
            in
            let new_pipeline = VPipeline {
              p_nodes        = rename_node_key p.p_nodes;
              p_exprs        = new_p_exprs;
              p_deps         = rewire_deps (rename_key p.p_deps);
              p_imports      = p.p_imports;
              p_runtimes     = rename_key p.p_runtimes;
              p_serializers  = rename_key p.p_serializers;
              p_deserializers = rename_key p.p_deserializers;
              p_env_vars     = rename_key p.p_env_vars;
              p_args         = rename_key p.p_args;
              p_shells       = rename_key p.p_shells;
              p_shell_args   = rename_key p.p_shell_args;
              p_functions    = rename_key p.p_functions;
              p_includes     = rename_key p.p_includes;
              p_noops        = rename_key p.p_noops;
              p_scripts      = rename_key p.p_scripts;
              p_explicit_deps = rewire_deps_opt (rename_key p.p_explicit_deps);
              p_node_diagnostics = rename_diagnostics p.p_node_diagnostics;
              p_has_patterns = p.p_has_patterns;
              p_patterns     = rewire_patterns p.p_patterns;
              p_iterations   = rename_key p.p_iterations;
              p_flakes       = rename_key p.p_flakes;
              p_in_contracts = rewire_in_contracts p.p_in_contracts;
              p_out_contracts = rewire_out_contracts p.p_out_contracts;
              p_provenance   = rename_key p.p_provenance;
            } in
            begin match Ast.get_in_memory_node_value ~p_exprs:p.p_exprs ~node_name:old_name with
            | Some v ->
                Hashtbl.remove Ast.in_memory_node_values (p.p_exprs, old_name);
                Ast.set_in_memory_node_value ~p_exprs:new_p_exprs ~node_name:new_name v
            | None -> ()
            end;
            new_pipeline
      | [VPipeline _; VString _; _] ->
          Error.type_error "Function `rename_node` expects String arguments for old and new names."
      | [VPipeline _; _; _] ->
          Error.type_error "Function `rename_node` expects String arguments for old and new names."
      | [_; _; _] ->
          Error.type_error "Function `rename_node` expects a Pipeline as first argument."
      | _ -> Error.arity_error_named "rename_node" 3 (List.length args)
    ))
    env
