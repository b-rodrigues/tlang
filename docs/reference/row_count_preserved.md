# row_count_preserved

Row-count preservation invariant

Relational invariant for `contract(invariants = [...])` requiring the node output to have the same number of rows as an upstream dependency artifact.

## Parameters

- **from** (`Symbol`): = NA Direct upstream dependency node name (defaults to first dependency).


## Returns

Declarative invariant entry inside `contract(...)`.

## Examples

```t
contract(invariants = [row_count_preserved(from = raw)])
```

## See Also

[keys_subset_of](keys_subset_of.html), [contract](contract.html)

