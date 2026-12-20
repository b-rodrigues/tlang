# contract_proofs

Attempt static contract proofs on pure colcraft T nodes

Analyzes each node with an `out_contract` and reports which claims (`row_count_preserved`, `na_allowed = false`, `unique`, `monotonic`) can be statically proven (`status = "proven"`, `authority = "proven"`) over pure `colcraft` pipe chains versus those requiring runtime verification.

## Parameters

- **pipeline** (`Pipeline`): The pipeline to analyze.


## Returns

Mapping node name to a List of `{claim, status, authority, reason}` Dicts.

## Examples

```t
contract_proofs(p)
```

## See Also

[contract_check](contract_check.html), [contract](contract.html)

