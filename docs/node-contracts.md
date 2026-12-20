# Node-Level Contracts and Verification

Node contracts are declarative, checkable guarantees about the data that moves between pipeline nodes. Use them to:

- Catch schema, type, NA, and value mismatches before a Nix build starts.
- Verify real artifacts inside each Nix derivation.
- Record verification evidence next to each node artifact.
- Include contract evidence in `explain()` and provenance bundles.

Contracts are first-class T values. They compose with pipeline operations such as `rename_node`, `swap`, `rewire`, `pipeline_of`, `chain`, `parallel`, `union`, and `patch`. T keeps contract references aligned when it renames, expands, or rewires nodes.

> **Missing values use `NA`.** Contracts use `na_allowed = false` to forbid missing values. T does not use `null`.

---

## Quick Start

```t
clean_schema = contract(
  columns = [
    age: col("int", na_allowed = false, min = 0, max = 120),
    income: col("double", na_allowed = false, min = 0.0),
    group: col("string", na_allowed = false, in_set = ["low", "mid", "high"]),
    id: col("int", na_allowed = false, unique = true)
  ],
  policy = "strict",
  name = "clean_schema"
)

clean_contract = contract(
  columns = [
    age: col("int", na_allowed = false, min = 0, max = 120),
    income: col("double", na_allowed = false, min = 0.0),
    group: col("string", na_allowed = false, in_set = ["low", "mid", "high"]),
    id: col("int", na_allowed = false, unique = true)
  ],
  invariants = [
    row_count_preserved(from = raw)
  ],
  policy = "strict",
  name = "clean_output"
)

p = pipeline {
  raw = node(command = read_csv("data.csv"), serializer = ^csv)
  clean = rn(
    command = <{ read.csv("data.csv") }>,
    deps = [raw],
    serializer = ^csv,
    deserializer = ^csv,
    out_contract = clean_contract
  )
  model = pyn(
    command = <{ fit_model(df) }>,
    deps = [clean],
    serializer = ^json,
    deserializer = ^csv,
    in_contract = [clean: clean_schema]
  )
}
```

Use `t check --schema pipeline.t` to check contract compatibility before a build.

---

## Contract Values

### `contract(...)`

```t
contract(columns = [], invariants = [], policy = "strict", name = NA)
```

| Argument | Type | Default | Description |
|---|---|---|---|
| `columns` | List of named `col(...)` specs | `[]` | Column guarantees. Each entry must be named, for example `age: col("int")`. |
| `invariants` | List of invariant calls | `[]` | Input-to-output relational checks. |
| `policy` | String | `"strict"` | Runtime enforcement policy: `"strict"`, `"soft"`, `"warn"`, or `"assume"`. |
| `name` | String or symbol | `NA` | Optional contract name for documentation and evidence. |

`contract(...)` takes named arguments only. It returns a `Contract` value.

Contract invariants can use `row_count_preserved(from = node)`, `keys_subset_of(from = node, col = "id")`, `nrow_between(min = 1, max = 1000)`, `ncol_between(min = 2, max = 20)`, `monotonic(col = "date", direction = "asc")`, or `col_compare(left = "start_date", op = "<=", right = "end_date")`. For relational invariants (`row_count_preserved`, `keys_subset_of`), `from` names a direct dependency node in the same pipeline. `nrow_between` and `ncol_between` require at least one non-negative bound with `min <= max` (accepting integers or integral floats such as `1e6`). `monotonic` compares integers without float64 precision loss, skips `NA`, and reports each `NaN` as a single violation. `col_compare` compares two columns row by row (`==`, `!=`, `<`, `<=`, `>`, `>=`) where neither value is `NA`, skips `NA` pairs, and reports `NaN` or mixed-type pairs as violations.

### Generating Test Data (`propcraft`)

- `contract_to_gen_spec(c, nrows = 30, na_prob = 0.1)` converts a `Contract` into a `prop_gen_df` spec Dict for `prop_for_all(...)` or `prop_show_spec(...)`.
- `contract_gen_df(c, nrows = 30, na_prob = 0.1, seed = NA)` synthesizes a typed Arrow DataFrame satisfying column types, `na_allowed`, `min`/`max`, `in_set`, `unique`, `nrow_between`, `ncol_between`, and `monotonic`. Passing `seed` makes generation deterministic without mutating global RNG state. Unsatisfiable constraints and `col_compare` return explicit `ValueError` diagnostics.

### Static Proofs (`contract_proofs`)

- `contract_proofs(p)` inspects pure `colcraft` T nodes and reports which contract claims are statically `"proven"` (`authority = "proven"`) versus `"unproven"` (`authority = "t_verified"`):
  - `row_count_preserved` across `mutate`, `arrange`, `rename`, `select`, `relocate`, `group_by`, `ungroup`, `fill`, and `replace_na`.
  - `na_allowed = false` from upstream contracts, `drop_na(...)`, and literal non-NA `replace_na(...)`.
  - `unique = true` from upstream contracts and single-column `distinct($col)`.
  - `monotonic(col, direction)` from single-key `arrange($col)` or `arrange(desc($col))`.
- Foreign nodes, unknown verbs, overwritten columns, and runtime-only invariants (`keys_subset_of`, `nrow_between`, `ncol_between`, `col_compare`) are reported honestly as `"unproven"`.

### Runtime Hooks for Opaque Objects (R, Python, Julia)

The existing `tlang` companion packages (`py-package`, `r-package`, `jl-package`) export `verify_object`, `write_evidence`, and `read_evidence` for checking non-tabular objects (such as fitted models or tensors) inside their own runtimes. These helpers emit canonical `evidence.json` (`schema_version = "1.0"`, `authority = "runtime_verified"`) with a `trust` block recording the runtime name, runtime version, and installed versions of declared packages.

### Verification Limits, Formats, and Tooling

- **Size cap (`64 MiB` default):** `t verify` checks artifact size on disk before loading across IPC, IPC stream, Parquet, CSV, and JSON. Override it with `env = [T_VERIFY_MAX_BYTES: "268435456"]` on a node or `--max-bytes N` on the CLI. When an artifact exceeds the cap, verification records `status = "unverified"` with check `artifact_too_large` and prints a note to stderr instead of failing the contract.
- **Redacting sample values:** For sensitive microdata, set `env = [T_VERIFY_REDACT_SAMPLES: "1"]` on a node or pass `--redact-samples` to `t verify`. Evidence records violation counts only and omits offending values from `evidence.json` and provenance bundles.
- **Arrow IPC stream format:** Both Arrow IPC file format (`ARROW1`) and Arrow IPC stream format are supported natively when format detection is `"auto"`.
- **REPL checks (`contract_check`):** Uses `Contract.verify_table_full`, checking columns and unary invariants. If the contract also includes relational invariants (`row_count_preserved`, `keys_subset_of`), `contract_check` emits a skipped entry and returns `status = "unverified"` instead of silently passing.
- **Introspection:** `pipeline_overview()` and `pipeline_overview_markdown()` include a `contract` column (`pass`, `fail`, `unverified`, `declared`, or `NA`). `t-lsp` hover renders contract status, authority, policy, check counts, and failure or size-cap notes from `evidence.json`, plus hover docs for `in_contract` and `out_contract`.

### `col(...)`

```t
col(type, na_allowed = true, min = NA, max = NA, in_set = NA, unique = false)
```

Build a `ColSpec` value inside `contract(columns = [...])`.

| Argument | Type | Default | Description |
|---|---|---|---|
| `type` | String or symbol | required | Column type. T normalizes aliases to `"int"`, `"double"`, `"string"`, `"bool"`, `"date"`, or `"datetime"`. |
| `na_allowed` | Bool | `true` | When `false`, the column must contain zero NA values. |
| `min` | Number | `NA` | Inclusive lower bound. Numeric columns only. Must be finite. |
| `max` | Number | `NA` | Inclusive upper bound. Numeric columns only. Must be finite. |
| `in_set` | List or Vector | `NA` | Allowed values. T compares values in string form. |
| `unique` | Bool | `false` | When `true`, non-NA values must not repeat. |

Type aliases include:

| Normalized type | Accepted aliases |
|---|---|
| `"int"` | `int`, `integer`, `int8`, `int16`, `int32`, `int64`, `long` |
| `"double"` | `double`, `float`, `float32`, `float64`, `numeric`, `number`, `real` |
| `"string"` | `string`, `character`, `str`, `utf8`, `factor`, `object` |
| `"bool"` | `bool`, `boolean`, `logical` |
| `"date"` | `date` |
| `"datetime"` | `datetime`, `timestamp` |

`col(...)` rejects unknown types, unknown named arguments, `min > max`, non-finite bounds, bounds on non-numeric types, and numeric columns with non-numeric `in_set` values.

A user variable or function named `col` or `contract` takes priority over the special form in its scope.

### `contract_to_json(contract)`

Returns the contract as deterministic canonical JSON. T uses this format for `contract.json` sidecars and `t verify`.

```t
contract_to_json(contract(columns = [x: col("int", na_allowed = false)]))
```

The JSON includes `schema_version`, `name`, `policy`, `columns`, and `invariants`.

---

## Attaching Contracts to Nodes

Use these named arguments on `node`, `rn`, `pyn`, `jln`, `qn`, and `shn`:

| Argument | Accepted values | Description |
|---|---|---|
| `out_contract` | `Contract` or `NA` | Guarantees for this node's output artifact. |
| `in_contract` | `Contract`, named List, or Dict of `Contract` values | Guarantees for dependency artifacts. |

`in_contract` accepts these forms:

```t
in_contract = c                           -- first dependency
in_contract = [raw: c]                    -- named dependency
in_contract = [raw: c_raw, meta: c_meta]  -- multiple dependencies
```

If you attach `in_contract` without a dependency name, T uses the node's first dependency. If you name a dependency, it must be a real dependency of that node.

For relational invariants, name the upstream node explicitly when the node has more than one dependency:

```t
out_contract = contract(
  invariants = [
    row_count_preserved(from = raw),
    keys_subset_of(from = raw, col = "id")
  ]
)
```

If you omit `from`, T uses the first dependency.

---

## Static Checks with `t check --schema`

`t check --schema pipeline.t` runs contract checks in the Schema phase, before any Nix evaluation or build.

T reports contract problems as `contract_mismatch` diagnostics. In `t check --json`, the diagnostic has:

- `error_class`: `"contract_mismatch"`
- `phase`: `"schema"`
- `severity`: `"error"`
- `node.id`: the consumer node
- `message`: the mismatch details

T checks these conditions:

1. Each `in_contract` names a real node.
2. Each named input node is a direct dependency of the consumer.
3. Each required consumer column exists in the producer `out_contract`.
4. The producer column type matches the consumer type. A producer `int` satisfies a consumer `double`.
5. If the consumer requires `na_allowed = false`, the producer must also forbid NAs.
6. If the consumer requires `unique = true`, the producer must also guarantee uniqueness.
7. If the consumer sets `min`, the producer must guarantee a lower bound at least as high.
8. If the consumer sets `max`, the producer must guarantee an upper bound at least as low.
9. If the consumer sets `in_set`, the producer must declare a set that is a subset of the consumer set.
10. Each invariant `from` reference names a direct dependency of that node. Relational invariants belong on `out_contract` (not `in_contract`).
11. For native T nodes with both a statically inferred schema and an `out_contract`, each declared contract column must exist and have a compatible type.

When the producer has no `out_contract`, T uses the producer's static inferred schema (for example, a native T expression or a hydrated foreign metadata sidecar) to check required columns and types.

An `out_contract` also gives downstream nodes a static schema. This closes schema gaps across foreign runtimes and custom verbs before a build.

Example mismatch:

```t
wide = contract(columns = [
  group: col("string", in_set = ["low", "mid", "high"])
])
narrow = contract(columns = [
  group: col("string", in_set = ["low", "mid"])
])

p = pipeline {
  raw = rn(command = <{ read.csv("raw.csv") }>, serializer = ^csv, out_contract = wide)
  model = pyn(
    command = <{ fit(df) }>,
    deps = [raw],
    serializer = ^json,
    deserializer = ^csv,
    in_contract = [raw: narrow]
  )
}
```

`t check --schema` reports that `raw` permits `"high"`, but `model` requires a narrower set.

---

## Build-Time Verification

When a node has an input or output contract, T splits it into separate Nix derivations while keeping the node's public name unchanged:

- **`<node>__contract_pre`** (only when `in_contract` is present): checks dependency artifacts against `in_contract` before the node runs. On a strict failure, T prints the evidence JSON to stderr and exits `1`, so expensive node compute never starts.
- **`<node>__unverified`**: runs the actual R, Python, Julia, T, Quarto, or Shell computation with `T_COLLECT_NA_COUNTS=1`. Because it does not embed contract JSON, editing an `out_contract` (for example changing bounds or policy) does **not** re-run the computation.
- **`<node>`** (public derivation): copies the unverified output, runs `t verify` for `out_contract` and relational invariants, merges input evidence from `<node>__contract_pre` (`--pre-evidence`), writes `$out/contract.json` and `$out/evidence.json`, and fails on strict violations (printing the full evidence JSON to stderr while keeping `<node>__unverified` cached in the Nix store).

Nodes without contracts still emit a single derivation with no extra lines or `T_COLLECT_NA_COUNTS`.

### Pre-step (`<node>__contract_pre`)

For each `in_contract`, the pre-verification derivation:

1. Writes the contract JSON inside the build directory.
2. Runs `t verify` on the matching dependency artifact (`T_INPUT_<dep>`).
3. Prints evidence JSON to stderr and stops on a strict failure (blocking `<node>__unverified`).
4. Writes a `VError` JSON artifact (`class = VError`, `meta.kind = "error"`) on a soft failure; `<node>__unverified` copies it through without running the node body.
5. Writes `ContractWarning` entries to `$out/warnings` on a warn failure; runtime warning writers append to this file instead of overwriting it.

### Post-step (`<node>`)

For an `out_contract`, the public verification derivation:

1. Copies `<node>__unverified/*` into `$out/`.
2. Runs `t verify` on `$out/artifact` (preserving an existing node `VError` artifact instead of overwriting it).
3. Checks relational invariants against dependency artifacts.
4. Merges input verification results from `--pre-evidence` (so inputs are not checked twice) and writes `$out/evidence.json`.
5. Copies the combined contract bundle to `$out/contract.json`.
6. Prints `$out/evidence.json` to stderr and stops on a strict failure (leaving `<node>__unverified` cached for inspection).

Downstream R, Python, Julia, and T nodes already check the upstream `class` sidecar for `VError` before invoking CSV, Parquet, IPC, or JSON readers (and JSON helpers are always injected whenever a node has dependencies), so soft-fail contract artifacts read back cleanly as `VError` data instead of parse errors.

Because the contract JSON is part of the verification derivation inputs, modifying a contract changes `<node>`'s derivation hash and never reuses stale evidence from an older build.

### Sidecars

Each built node keeps its normal files and adds or updates these files:

| File | Content |
|---|---|
| `$out/artifact` | Node output, or a soft-fail `VError` JSON when a soft contract fails. |
| `$out/class` | Artifact class, such as `VError` for a soft contract failure. |
| `$out/meta` | Metadata sidecar. DataFrame entries now include `columns`, `dtypes`, and `na_counts`. |
| `$out/contract.json` | Contract bundle for inputs and output, with schema version `1.0`. |
| `$out/evidence.json` | Verification evidence for inputs, output, and invariants. |
| `$out/warnings` | Existing warnings plus `ContractWarning` entries from `warn` policy failures. |

The `meta` sidecar keeps compatibility with old `features` entries. `t check --schema --hydrate-foreign` reads `columns` or `features`, and reads `dtypes` as an R object map or a Python/Julia list.

### Enforcement policies

| Policy | On contract failure |
|---|---|
| `"strict"` | `t verify` exits with code 1. The Nix derivation fails. |
| `"warn"` | `t verify` prints a warning, adds a `ContractWarning` to `$out/warnings`, records `"status": "fail"` (with `"policy": "warn"`) in `evidence.json`, and lets the node continue. |
| `"soft"` | `t verify` writes a `VError` JSON artifact with `code = "AssertionError"`, `context.kind = "ContractError"`, and `context.policy = "soft"`, sets `$out/class` to `VError`, and lets the build continue. On a soft input failure in the pre-step, T skips running the node body. Downstream nodes can read the error artifact. |
| `"assume"` | T does not run runtime checks. Evidence records `status = "unverified"` and `authority = "assumed"`. The contract still declares static schema information. |

For `in_contract`, the policy of that input contract controls the failure behavior. For `out_contract`, the policy of the output contract controls the failure behavior.

---

## The `t verify` Command

T-owned verification uses one OCaml implementation for all runtimes. Nix derivations call it automatically. You can also call it directly:

```bash
t verify \
  --node clean \
  --out-contract clean.contract.json \
  --artifact result.csv \
  --output evidence.json
```

Usage:

```text
t verify [--node NAME] [--runtime RT] [--phase pre|post|all]
         [--pre-evidence FILE] [--out-contract FILE] [--artifact PATH]
         [--in-contract DEP=FILE]... [--dep DEP=PATH]...
         [--format FMT] [--output|-o PATH]
```

| Option | Description |
|---|---|
| `--node NAME` | Node name recorded in evidence. Default: `node`. |
| `--runtime RT` | Runtime name passed by the Nix emitter. |
| `--phase pre\|post\|all` | Verification phase. Default: `all`. |
| `--pre-evidence FILE` | Merge input evidence from the pre-step into output evidence. |
| `--out-contract FILE` | Contract JSON for the output artifact. |
| `--artifact PATH` | Output artifact to verify. |
| `--in-contract DEP=FILE` | Input contract for dependency `DEP`. Repeatable. |
| `--dep DEP=PATH` | Artifact path for dependency `DEP`. Repeatable. Used by input verification and relational invariants. |
| `--format FMT` | Artifact format. Default: `auto`. |
| `--output`, `-o PATH` | Write evidence JSON to `PATH`. Without this option, T prints evidence to standard output. |

Exit behavior:

- Strict verification failure: exit code 1.
- Other completed runs, including `warn`, `soft`, and `assume`: exit code 0.
- Invalid options or unreadable contract files: exit code 1 with an error message.

### Supported artifact formats

`t verify` detects the format from file content when `--format auto` is active:

- Arrow IPC and Feather (`ARROW1` header, or `.ipc`, `.arrow`, `.feather`)
- Parquet (`PAR1` header, or `.parquet`)
- CSV (`.csv`, or readable text)
- JSON (`.json`, top-level object, array of row objects, or column map)

T does not silently convert unsupported binary files. These formats return an explicit error:

- gzip files such as R RDS objects
- Python pickle files
- T's default binary serialized values
- unknown binary files that T cannot identify as a table

Use `^ipc`, `^parquet`, `^csv`, or `^json` at node boundaries when a node must have a verifiable table contract.

---

## Verification Checks

`contract_check(df, contract)` runs the same table checks as `t verify` without a Nix build.

```t
df = to_dataframe([id: [1, 2], group: ["low", "high"]])
c = contract(columns = [
  id: col("int", na_allowed = false, unique = true),
  group: col("string", in_set = ["low", "high"])
])
res = contract_check(df, c)
get(res, "status")     -- "pass"
get(res, "authority")  -- "t_verified"
get(res, "checks")     -- List of check Dicts
```

Each check Dict has:

- `name`: check identifier, such as `column:id:type`
- `passed`: Bool
- `message`: human-readable result
- `expected`: expected value or `NA`
- `actual`: observed value or `NA`

The table checks are:

| Check | Failure condition |
|---|---|
| Column exists | The contract names a column that is not in the table. |
| Type | The observed Arrow type does not match the contract type. `int` satisfies `double`. |
| `na_allowed = false` | The column has one or more NA values. |
| `unique = true` | A non-NA value repeats. |
| `min` / `max` | A numeric value is outside the inclusive bounds, or a value is NaN. |
| `in_set` | A non-NA value is not in the allowed set. |
| `row_count_preserved` | Output row count differs from the upstream row count. |
| `keys_subset_of` | Output column contains a non-NA value that is not in the upstream column with the same name. |

For `assume` contracts, T runs no checks. The status is `"unverified"` and the authority is `"assumed"`.

---

## Evidence JSON

`t verify` writes evidence with schema version `1.0`:

```json
{
  "schema_version": "1.0",
  "node": "clean",
  "policy": "strict",
  "status": "pass",
  "authority": "t_verified",
  "inputs": [
    {
      "node": "raw",
      "contract": { "...": "canonical contract JSON" },
      "verification": {
        "status": "pass",
        "authority": "t_verified",
        "checks": [
          {
            "name": "column:id:type",
            "passed": true,
            "message": "Column `id` type is int (expected int).",
            "expected": "int",
            "actual": "int"
          }
        ]
      }
    }
  ],
  "output": {
    "contract": { "...": "canonical contract JSON" },
    "verification": {
      "status": "pass",
      "authority": "t_verified",
      "checks": [
        {
          "name": "schema_columns",
          "passed": true,
          "message": "Table has 4 column(s)",
          "expected": "age, income, group, id",
          "actual": "age, income, group, id"
        }
      ]
    }
  },
  "invariants": [
    {
      "name": "invariant:row_count_preserved",
      "passed": true,
      "message": "Output has 100 row(s); upstream has 100 row(s).",
      "expected": "100",
      "actual": "100"
    }
  ]
}
```

- `status` is `"pass"`, `"fail"`, or `"unverified"`.
- `authority` is `"t_verified"` when T checked the artifact, or `"assumed"` when no checks ran.
- `inputs` lists each input contract and its verification result.
- `output.contract` is JSON `null` when the node has no `out_contract` (JSON wire format only; T surfaces missing fields as `NA`).
- `invariants` lists each relational check result.

---

## Introspection and Provenance

### `explain()`

For a computed node, `explain(p.node)` includes a `contract_evidence` field:

- A Dict with the parsed `evidence.json` content when evidence exists.
- `NA` when no evidence file exists.

```t
ev = get(explain(p.clean), "contract_evidence")
get(get(ev, "output"), "verification")
```

### `t provenance` and `t_provenance()`

By default, provenance bundles (`include_meta = true`) include contract evidence for each node:

| Format | Evidence location |
|---|---|
| `json` | `contract_evidence` field on each node record. |
| `ro-crate` | A `PropertyValue` named `contractEvidence` on the node action. |
| `sbom` | A component property named `tlang:contract_evidence`. |

Set `include_meta = false` to omit sidecar metadata and contract evidence from the bundle.

```bash
t provenance --format json -o provenance.json
t provenance --format sbom -o bom.cdx.json
```

---

## Limits and Current Scope

- Runtime verification supports tabular artifacts only: Arrow IPC/Feather, Parquet, CSV, and JSON.
- T rejects opaque binary artifacts with an explicit error. This includes R RDS objects, Python pickle files, and T's default serialized format.
- Contracts declare and check data shape. Static checks do not prove node algorithm behavior. Relational invariants are checked at runtime against real artifacts.
- `assume` contracts declare static information and skip runtime checks. Evidence marks them as unverified.
- Runtime hooks for opaque objects in the `tlang` companion packages and contract-driven `propcraft` data generation are future work. See [Node-Level Contracts & Verification (Design)](node-contracts-design.md) for the design roadmap.
