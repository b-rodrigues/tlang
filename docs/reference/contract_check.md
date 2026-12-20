# contract_check

Verify a DataFrame against a node contract

Runs the same T-owned verification engine used inside Nix derivations.

## Parameters

- **df** (`DataFrame`): The data to verify.

- **contract** (`Contract`): The contract to check.


## Returns

Result with `status` and `checks` entries.

## Examples

```t
contract_check(df, contract(columns = [x: col("int", na_allowed = false)]))
```

## See Also

[contract_to_json](contract_to_json.html), [contract](contract.html)

