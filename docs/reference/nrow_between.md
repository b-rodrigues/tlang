# nrow_between

Output row-count bound invariant

Unary invariant for `contract(invariants = [...])` requiring the node output row count to fall within `[min, max]` (inclusive).

## Parameters

- **min** (`Int`): = NA Optional minimum row count (inclusive).

- **max** (`Int`): = NA Optional maximum row count (inclusive).


## Returns

Declarative invariant entry inside `contract(...)`.

## Examples

```t
contract(invariants = [nrow_between(min = 1, max = 1000)])
```

## See Also

[ncol_between](ncol_between.html), [contract](contract.html)

