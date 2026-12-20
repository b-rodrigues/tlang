# keys_subset_of

Key subset invariant

Relational invariant for `contract(invariants = [...])` requiring all non-NA values of a column in the node output to appear in the matching column of an upstream dependency.

## Parameters

- **from** (`Symbol`): = NA Direct upstream dependency node name (defaults to first dependency).

- **col** (`String`): Column name to check.


## Returns

Declarative invariant entry inside `contract(...)`.

## Examples

```t
contract(invariants = [keys_subset_of(from = raw, col = "id")])
```

## See Also

[row_count_preserved](row_count_preserved.html), [contract](contract.html)

