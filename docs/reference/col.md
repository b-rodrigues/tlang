# col

Declarative column contract

Builds a column contract used inside `contract(columns = [...])`. Shadowable: if a user variable or function named `col` is in scope, that binding takes priority.

## Parameters

- **type** (`String`): Normalized column type: "int", "double", "string", "bool", "date", or "datetime".

- **na_allowed** (`Bool`): = true Whether NA values are allowed in this column.

- **min** (`Float`): = NA Optional inclusive lower bound (numeric columns).

- **max** (`Float`): = NA Optional inclusive upper bound (numeric columns).

- **in_set** (`List`): = NA Optional allowed value set.

- **unique** (`Bool`): = false Whether values must be unique.


## Returns

The column contract spec.

## Examples

```t
col("int", na_allowed = false, min = 0)
```

## See Also

[contract](contract.html)

