# contract_to_gen_spec

Convert a contract into a propcraft generator spec

Builds a `prop_gen_df`-compatible generator specification Dict from a `Contract`, mapping column types, numeric bounds, and `in_set` domains to `propcraft` column generators. Pass the result to `prop_for_all(...)` or `prop_show_spec(...)`.

## Parameters

- **contract** (`Contract`): The contract to convert.

- **nrows** (`Int`): = 30 Number of rows in generated frames.

- **na_prob** (`Float`): = 0.1 Probability of NA injection for nullable columns.


## Returns

A `prop_gen_df` generator spec.

## Examples

```t
contract_to_gen_spec(c, nrows = 10, na_prob = 0.0)
```

## See Also

[prop_gen_df](prop_gen_df.html), [contract_gen_df](contract_gen_df.html), [contract](contract.html)

