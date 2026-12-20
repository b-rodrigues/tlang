# contract

Build a node-level data contract

Declares column guarantees and relational invariants for pipeline nodes, attached via `out_contract` or `in_contract`. Shadowable: if a user binding named `contract` is in scope, that binding takes priority.

## Parameters

- **columns** (`List`): = [] Named `col(...)` specifications.

- **invariants** (`List`): = [] Declarative invariants (`row_count_preserved`, `keys_subset_of`, `nrow_between`, `ncol_between`, `monotonic`, `col_compare`).

- **policy** (`String`): = "strict" Enforcement policy: "strict", "soft", "warn", or "assume".

- **name** (`String`): = NA Optional contract name recorded in evidence.


## Returns

The contract value.

## Examples

```t
contract(columns = [age: col("int", na_allowed = false, min = 0)], policy = "strict")
```

## See Also

[contract_check](contract_check.html), [contract_to_json](contract_to_json.html), [col](col.html)

