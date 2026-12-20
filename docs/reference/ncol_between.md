# ncol_between

Output column-count bound invariant

Unary invariant for `contract(invariants = [...])` requiring the node output column count to fall within `[min, max]` (inclusive).

## Parameters

- **min** (`Int`): = NA Optional minimum column count (inclusive).

- **max** (`Int`): = NA Optional maximum column count (inclusive).


## Returns

Declarative invariant entry inside `contract(...)`.

## Examples

```t
contract(invariants = [ncol_between(min = 2, max = 20)])
```

## See Also

[nrow_between](nrow_between.html), [contract](contract.html)

