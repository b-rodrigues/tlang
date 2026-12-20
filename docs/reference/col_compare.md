# col_compare

Cross-column comparison invariant

Row-level invariant for `contract(invariants = [...])` comparing two columns row by row where neither value is NA. Parsed inside `contract(invariants = [...])` so it does not shadow user functions.

## Parameters

- **left** (`String`): Left column name.

- **op** (`String`): Comparison operator: `"=="`, `"!="`, `"<"`, `"<="`, `">"`, or `">="`.

- **right** (`String`): Right column name.


## Returns

Declarative invariant entry inside `contract(...)`.

## Examples

```t
contract(invariants = [col_compare(left = "start_date", op = "<=", right = "end_date")])
```

## See Also

[monotonic](monotonic.html), [contract](contract.html)

