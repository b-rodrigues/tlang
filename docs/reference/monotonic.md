# monotonic

Monotonic column invariant

Unary invariant for `contract(invariants = [...])` requiring non-NA values in `col` to be non-decreasing (`"asc"`) or non-increasing (`"desc"`). Parsed inside `contract(invariants = [...])` so it does not shadow a user function named `monotonic`. `NaN` values are reported as violations (once each).

## Parameters

- **col** (`String`): Column name to check.

- **direction** (`String`): = "asc" Ordering direction: `"asc"` or `"desc"`.


## Returns

Declarative invariant entry inside `contract(...)`.

## Examples

```t
contract(invariants = [monotonic(col = "date", direction = "asc")])
```

## See Also

[row_count_preserved](row_count_preserved.html), [contract](contract.html)

