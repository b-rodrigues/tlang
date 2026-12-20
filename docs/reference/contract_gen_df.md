# contract_gen_df

Generate a DataFrame satisfying a contract

Synthesizes a typed Arrow DataFrame matching a `Contract`'s column names, normalized types, `na_allowed`, `min`/`max` bounds, `in_set`, `unique`, and unary invariants (`nrow_between`, `ncol_between`, `monotonic`). Fails explicitly if the contract is unsatisfiable for the requested `nrows`.

## Parameters

- **contract** (`Contract`): The contract to satisfy.

- **nrows** (`Int`): = 30 Number of rows to generate.

- **na_prob** (`Float`): = 0.1 Probability of NA injection for columns with `na_allowed = true`.

- **seed** (`Int`): = NA Optional integer seed for reproducible generation.


## Returns

A DataFrame satisfying the contract.

## Examples

```t
df = contract_gen_df(c, nrows = 20, seed = 42)
contract_check(df, c)
```

## See Also

[contract_to_gen_spec](contract_to_gen_spec.html), [contract_check](contract_check.html), [contract](contract.html)

