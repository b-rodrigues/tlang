# Node-Level Contracts & Verification (Design)

> **Status:** Stages 1–5 implemented. Stage 6 remains future work. See the [user guide](node-contracts.md).
> This document records the design, implementation status, and remaining roadmap for node-level contracts, verification evidence, and trust-aware provenance in T pipelines.

---

## Core Thesis

**The unit of verification in T should be the pipeline node, not the individual function or expression-level type system.**

Because T orchestrates polyglot computations across T, R, Python, Julia, Shell, and Quarto inside reproducible Nix derivations, T cannot — and should not try to — understand the full semantics of every embedded language. Instead, T should reason about:

1. **Contract:** what a node expects on its inputs and promises on its outputs.
2. **Evidence:** what was actually checked, by whom, and what the result was.
3. **Provenance:** which code, inputs, contract, and Nix environment produced that evidence.

A node claiming its output has no missing values is not the same as verifiable evidence that it was checked. Distinguishing contract, evidence, and provenance makes T a **contract-aware, reproducible polyglot pipeline engine**:

- **Nix** provides reproducible, content-addressed environments and execution.
- **Apache Arrow** provides the portable data interchange boundary.
- **T** provides the DAG, orchestration, and static analysis.
- **Contracts + Evidence** provide explicit, auditable guarantees about what moves across node boundaries.

---

## Codebase Cross-Check: Status After Stages 1–4

| Capability | Existing implementation in T | Status |
|---|---|---|
| **Multi-phase verification** | `src/diagnostics.mli` defines `diagnostic_phase = Parse \| Wire \| Schema \| Env \| Build \| Exec`. `t check` runs Tier 1 (`src/pipeline/pipeline_validation.ml`), Tier 2 (`--schema`, `src/schema_check.ml`), and Tier 3 (`--env`, `src/env_check.ml`). | **Implemented** — `t check --schema` checks producer/consumer contract entailment (`contract_mismatch`), validates `in_contract` references and direct-dependency `from` invariants, rejects invariants inside `in_contract`, and compares native T `out_contract` against inferred schemas. |
| **Per-node artifact sidecars** | Nix node derivations write `$out/artifact`, `$out/class`, `$out/viz`, `$out/meta`, `$out/contract.json`, and `$out/evidence.json` (`src/pipeline/nix_emit_node.ml`). Offline readers share `src/artifact_meta.ml` with mtime caching. | **Implemented** — `r_save_meta`, `py_save_meta`, and `jl_save_meta` emit `columns`, `dtypes`, and gated `na_counts` (`T_COLLECT_NA_COUNTS=1` on contracted nodes only, avoiding O(n) scans for uncontracted nodes and avoiding `to_pandas()` copies for polars). Soft-fail contract errors replace stale `$out/meta`. `py_write_warnings`, `r_write_warnings`, and `jl_write_warnings` append instead of overwriting pre-step warnings. |
| **Companion packages (R, Python, Julia)** | T ships lightweight `tlang` companion packages in `r-package/`, `py-package/`, and `jl-package/`, wired into Nix builds (`r-env`, `PYTHONPATH`, `JULIA_LOAD_PATH`). | **Implemented (Stage 5)** — all three export `verify_object`, `write_evidence`, and `read_evidence` for opaque non-tabular objects, emitting `evidence.json` with `authority = "runtime_verified"` and a `trust` block recording runtime and package versions (zero new dependencies). |
| **Native Arrow checker inside every sandbox** | `src/arrow/arrow_io.mli` provides native OCaml Arrow IPC (file format `ARROW1` and IPC stream format), Parquet, and CSV readers; `src/contract.ml` (behind `src/contract.mli`) adds JSON table verification and an explicit default size cap (`default_max_artifact_bytes = 64 MiB`, overridable via `T_VERIFY_MAX_BYTES` on nodes or `t verify --max-bytes`, reporting `unverified` with `artifact_too_large` when exceeded); **`tBin` is in `buildInputs` of every node derivation**. | **Implemented** — `nix_emit_node.ml` splits contracted nodes into `<node>__contract_pre` (when `in_contract` is present), `<node>__unverified` (constant `T_COLLECT_NA_COUNTS = "1"`, no contract JSON), and public `<node>` (`t verify` post-step with `--pre-evidence` merge). Uncontracted nodes stay a single derivation with no contract lines. Strict failures dump `$out/evidence.json` (with total offending counts and up to 5 samples) to stderr while keeping `<node>__unverified` cached. |
| **Provenance & audit bundles** | `src/package_manager/provenance.ml` (`t provenance`) emits deterministic RO-Crate 1.1 JSON-LD, CycloneDX 1.5 SBOM, and T-native JSON from `tproject.toml`, `flake.lock`, `_pipeline/build_log_*.json`, `foreign_meta`, and `intent { ... }` blocks. | **Implemented** — embeds `evidence.json` as `contract_evidence` (JSON), `contractEvidence` (RO-Crate), and `tlang:contract_evidence` (SBOM). |
| **Tests & CLI verification** | `tests/test_contract.ml` covers `verify_table` / `verify_table_full` (including nullable columns, int64 precision, `NaN`, bounds, skipped relational invariants), `contract_check`, static entailment (including `monotonic` column checks), R -> Python -> Julia chain static checks and Nix emission, a real Arrow IPC stream round-trip, and 16+ `t verify` CLI tests (`strict`, `soft`, `warn`, `assume`, `--pre-evidence` merge, `--max-bytes`, oversized dep error surfacing). | **Implemented** — full Nix sandbox end-to-end execution of contracted T -> R -> Python -> Julia pipelines is exercised by `../t_demos/node_contracts_t`. |
| **Data invariant vocabulary** | `src/packages/testcraft/` defines `expect_nrow`, `expect_ncol`, `expect_colnames`, `expect_has_colnames`, `expect_unique`, `expect_no_na`, `expect_between`, `expect_in`, `expect_type`. | **Implemented** — declarative contracts cover column existence, type, `na_allowed`, `unique`, `min`/`max`, `in_set`, `row_count_preserved`, `keys_subset_of`, `nrow_between`, `ncol_between`, `monotonic`, and `col_compare`. |
| **Schema-driven data generation** | `src/packages/propcraft/` builds structured DataFrame generators (`prop_gen_df`, `prop_gen_int_range`, etc.) from plain Dict specs. | **Implemented (Stage 6a)** — `contract_to_gen_spec(c, nrows, na_prob)` converts contracts into `propcraft` `prop_gen_df` specs, and `contract_gen_df(c, nrows, na_prob, seed)` synthesizes contract-satisfying DataFrames with explicit errors for unsatisfiable constraints. |

---

## Architectural Decisions & Refinements for T

### 1. Do not create 3 separate `tcontract` / `TContract.jl` packages — use `tBin` first

Creating separate contract-checking libraries in R, Python, and Julia (`tcontract`, `TContract.jl`) as the primary enforcement mechanism duplicates checking logic three times, introduces extra dependencies, and immediately creates a trust problem (*"how do you know the Python package actually checked correctly?"*).

Because `src/pipeline/nix_emit_node.ml` **already puts `tBin` in `buildInputs` of every node derivation**:

- For portable tabular interchange formats (**Arrow IPC/Feather file format, Parquet, CSV, JSON**), **T itself** runs inside dedicated Nix verification derivations via `t verify`:
  1. **`<node>__contract_pre` (when `in_contract` is present):** verify incoming `$DEP/artifact` files against the node's `in_contract` and write `$out/evidence.json` and `$out/contract.json`.
  2. **`<node>__unverified`:** forward any soft-fail `VError` or pre-step `warnings`, or execute the R/Python/Julia/T/Shell node with `T_COLLECT_NA_COUNTS = "1"` and no contract JSON in its derivation hash.
  3. **`<node>` (public verification derivation):** copy `<node>__unverified`, run `t verify` against `out_contract` (merging `--pre-evidence` and checking relational invariants against `$DEP/artifact`), and write `$out/contract.json` and `$out/evidence.json`.
- **Decoupled rebuilds:** editing `out_contract` (even just `policy`) only re-runs `<node>` verification, never `<node>__unverified`. On a strict failure, `<node>` prints `$out/evidence.json` (with total offending counts and up to 5 sample values) to stderr before exiting `1`, while `<node>__unverified` stays cached.
- Uncontracted nodes stay a single derivation with no contract lines and do not run `na_counts` collection.
- This gives **one** canonical OCaml verifier (`src/contract.ml` / `src/contract.mli`), **zero** extra R/Python/Julia dependencies in `tproject.toml`, and **T-owned verification** by default for almost all cross-language data boundaries.
- Language-side checking hooks should live inside the **existing** `tlang` companion packages (`r-package/`, `py-package/`, `jl-package/`), and are only needed for **runtime-opaque artifacts** that `tBin` cannot inspect on disk (e.g., an R `lm`/`mgcv`/Seurat object saved via RDS, or a Python `sklearn`/`torch` pickle).

### 2. Contracts should be first-class T values, not external `contract.yaml` files

External `contract.yaml` files split the source of truth, require a YAML parser, and do not compose with T's pipeline algebra (`pipeline_of`, `mutate_node`, `set_pipeline_global_options`, `node_fork`, parameterized pipelines `\(x) pipeline { ... }`), `t check`, `t fix`, or `t-lsp`.

Instead, contracts should be **first-class, declarative T values** (similar to `propcraft`'s Dict specs) attached directly to nodes:

```t
clean_contract = contract(
  columns = [
    age:    col("int",   na_allowed = false, min = 0),
    income: col("float", na_allowed = false, min = 0.0),
    income_group: col("string", na_allowed = false, in_set = ["low", "mid", "high"])
  ],
  invariants = [
    row_count_preserved(from = raw)
  ]
)

p = pipeline {
  raw   = node(command = read_csv("data.csv"), serializer = ^ipc)
  clean = rn(script = "clean.R", deps = [raw], serializer = ^ipc, deserializer = ^ipc, out_contract = clean_contract)
  model = pyn(script = "fit.py", deps = [clean], serializer = ^json, deserializer = ^ipc, in_contract = [clean: clean_contract])
}
```

When emitting Nix derivations, T serializes each contract to deterministic JSON (`$out/contract.json`) and emits `$out/evidence.json` alongside `$out/artifact` and `$out/meta`. Thus a contract is **composable T code at authoring time** and a **language-independent JSON artefact in the Nix store and provenance bundle**.

> **Relationship to `intent { ... }`:** `intent` blocks remain the home for human/LLM prose (goals, domain assumptions, descriptions); `contract` captures the machine-checkable, enforceable subset of those assumptions.

> **Terminology note ("Death to Null"):** Consistent with T's principles (`NA`, `na_rm`, `expect_no_na`), T contracts should use `na_allowed = false` (or `no_na = true`) rather than `nullable: false`, mapping to Arrow's `null_count == 0` internally.

### 3. Align verification phases with T's actual Nix execution model

In T (`stdenv.mkDerivation` in `src/pipeline/nix_emit_node.ml`), **building a node derivation *is* executing that node on real data** — build-time and execution-time for a node are the same Nix step. The three phases in T therefore map cleanly onto existing tooling:

1. **Phase 1 — Static / pre-Nix (`t check --schema`)**
   - Validate contract syntax and vocabulary.
   - Check edge compatibility across the DAG: does producer `out_contract` entail consumer `in_contract`? (e.g., flag if `clean` allows NAs in `income` while `model` requires `na_allowed = false`, before Nix does any work).
   - Feed `out_contract` column names and types into `src/schema_check.ml` so downstream T nodes get static column checking without waiting for `--hydrate-foreign`.
2. **Phase 2 — Environment / Nix-eval (`t check --env`)**
   - Existing dependency, lockfile, and `nix eval` checks (`src/env_check.ml`).
   - Verify any required serializer/verifier dependencies are declared in `tproject.toml` (pure Nix path only — never host-side installs).
3. **Phase 3 — Derivation build / execution (`build_pipeline`)**
   - Inside the hermetic Nix sandbox: `<node>__contract_pre` verifies inputs -> `<node>__unverified` runs the node -> `<node>` verifies outputs and writes `$out/contract.json` and `$out/evidence.json`.
   - **Content-addressed provenance for free:** because the serialized contract is part of the verification derivation inputs, modifying a contract automatically changes the public `<node>` `.drv` hash and invalidates stale cached verification without forcing `<node>__unverified` to recompute when only `out_contract` changed. The Nix store path (`/nix/store/<hash>-<node>`) cryptographically links source code, inputs, environment, contract, and evidence — stale evidence from a different version cannot be silently reused.

### 4. Separate enforcement policy from verification authority (trust hierarchy)

A single enum mixing `required`, `checked`, `proven`, and `assumed` conflates two orthogonal concepts (a contract can be *both* required and runtime-checked, or required and formally proven). Splitting them keeps policy and trust explicit:

#### Axis 1 — Enforcement policy (user-declared on a contract or rule)

| Policy | Behaviour on failure |
|---|---|
| `strict` | Fails the check and blocks downstream nodes from running. |
| `soft` | Integrates with T's first-class soft-fail model: produces a structured `VError` JSON artifact (`code = "AssertionError"`, `context.kind = "ContractError"`, `context.policy = "soft"`) + `$out/evidence.json` so `collect_errors(p)` and `?\|>` can inspect or recover. |
| `warn` | Emits a `node_warning` (visible via `explain(p.node)` and `expect_warning()`) and allows downstream execution. |
| `assume` | Declared for static compatibility and documentation, not checked at runtime; explicitly marked unverified in evidence and provenance. |

#### Axis 2 — Verification authority (machine-recorded in `$out/evidence.json`)

| Authority | Meaning |
|---|---|
| `static` | Planned / conceptual: checks discharged statically by `t check` (not emitted inside `$out/evidence.json` today). |
| `t_verified` | Independently verified on the serialized tabular artifact (Arrow IPC/Feather, Parquet, CSV, JSON) by `tBin` (`t verify`) inside the Nix sandbox. |
| `runtime_verified` | Verified inside R, Python, or Julia by the `tlang` companion package (records runtime + package versions as trust dependencies). |
| `assumed` | Accepted without runtime verification; never presented as verified. |
| `proven` | Reserved for future formal/symbolic proofs over a pure subset of T `colcraft` transformations. |

### 5. Relational (input-to-output) invariants

Invariants like `row_count_preserved` are **binary relations** between an upstream input and the node's output, not unary properties of the output alone.

- In multi-dependency nodes, relational invariants must name the upstream node explicitly (e.g. `row_count_preserved(from = raw)`, `keys_subset_of(from = raw, col = "id")`).
- Inside the Nix derivation, upstream `$DEP/artifact` and `$DEP/meta` are already mounted read-only, so `tBin` can check relational invariants directly in the post-step without duplicating input data.

---

## Synergies Unique to T

1. **Closing `t check --schema` blind spots:** `out_contract` gives `src/schema_check.ml` (and `t-lsp`) exact schemas across foreign nodes and custom verbs *before* any build occurs, upgrading `--hydrate-foreign` from a post-build workaround to a first-class static guarantee.
2. **Contract-driven fuzzing with `propcraft`:** Because `propcraft` already constructs Arrow DataFrames from declarative Dict specs (`prop_gen_df`), a node's `in_contract` can synthesize valid and boundary-case DataFrames to test nodes before real data arrives.
3. **Audit-grade `t provenance` bundles:** Reading `$out/evidence.json` alongside `$out/meta` in `src/package_manager/provenance.ml` automatically enriches RO-Crate 1.1 and CycloneDX 1.5 exports with per-node verification results and trust declarations (`t_verified` vs `runtime_verified` vs `assumed`).

---

## Implementation Roadmap

| Stage | Scope | Status | Value delivered |
|---|---|---|---|
| **1. Contract model & JSON wire format** | Declarative T `contract(...)` values (columns, normalized types shared with `semantic_type.ml` / `schema_check.ml`, `na_allowed`, bounds, sets, uniqueness, relational invariants, enforcement policy) + canonical JSON serialization behind `src/contract.mli`. | **Done** | Shared language-independent contract representation. |
| **2. Pre-build static compatibility (`t check --schema`)** | Check producer `out_contract` -> consumer `in_contract` entailment (`contract_mismatch`), validate direct-dependency `from` invariants, reject invariants in `in_contract`, feed `out_contract` into downstream T column checks, and compare native T `out_contract` against inferred schemas. | **Done** | Catches schema/NA/type mismatches across R, Python, Julia, and T before any Nix build. |
| **3. T-owned artifact verifier in Nix derivations** | Split contracted nodes into `<node>__contract_pre`, `<node>__unverified`, and `<node>` derivations invoking `t verify` on Arrow IPC file format, Parquet, CSV, and JSON artifacts; emit `$out/contract.json` and `$out/evidence.json` with failure counts and samples; dump evidence JSON to stderr on strict failure; keep uncontracted nodes unchanged. | **Done** | Covers R, Python, Julia, T, and Shell tabular nodes in one OCaml implementation with highest trust and decoupled rebuilds. |
| **4. Introspection, provenance & hardening** | Done: `explain(p.node)` `contract_evidence`, `contract_check(df, contract)` (including unary invariants), `pipeline_overview()` / `pipeline_overview_markdown()` `contract` column, `t-lsp` artifact evidence hover and `in_contract`/`out_contract` hover docs, `t provenance` (JSON / RO-Crate / SBOM), `t verify` in `t --help` and `docs/cli-json-schemas.md`, `docs/reference/` pages via `t doc`, explicit `64 MiB` size cap (`--max-bytes`), Arrow IPC stream reader (`garrow_record_batch_stream_reader_new`), `nrow_between`/`ncol_between`/`monotonic` invariants, gated `na_counts`, `t verify` CLI tests, and R -> Python -> Julia chain tests. | **Done** | End-to-end observability, format coverage, and auditable provenance. |
| **5. Runtime hooks in existing `tlang` packages** | Opt-in `verify_object`, `write_evidence`, and `read_evidence` helpers in `r-package/`, `py-package/`, and `jl-package/` for opaque runtime objects (models, matrices, non-Arrow artifacts), emitting `runtime_verified` evidence with `trust` metadata (runtime and package versions). `t-lsp` hover displays `via <runtime> <version>`. | **Done** | Extends contracts beyond tabular/Arrow boundaries with zero new dependencies. |
| **6. Advanced verification (future)** | **Done:** `propcraft` test-data synthesis via `contract_to_gen_spec` and `contract_gen_df`; static proofs for pure `colcraft` subsets via `contract_proofs(p)` (`row_count_preserved`, `na_allowed = false` via `drop_na`/`replace_na`, `unique`, `monotonic` via `arrange`); cross-column predicates via `col_compare(left, op, right)`; Nix `--proofs` plumbing recording `proven_claims` and upgrading `authority` to `"proven"` while still cross-checking at runtime; live LSP `contract_mismatch` diagnostics in `Lsp_support`. **Planned:** streaming verification for artifacts above the size cap. | **Partial** | Upgrades selected guarantees from `t_verified` to `static` / `proven` and catches mismatches as you type. |

### Completed Stage 4 Follow-Ups

- `pipeline_overview()` and `pipeline_overview_markdown()` now include a `contract` column (`pass`, `fail`, `unverified`, `declared`, or `NA`).
- `t-lsp` hover displays `Contract` status, authority, policy, check counts, and first failure detail from `evidence.json`, plus hover docs for `in_contract` and `out_contract`.
- `t verify` is listed in top-level `t --help` (`src/repl.ml`), and `evidence.json` is documented in `docs/cli-json-schemas.md`.
- Standalone `docs/reference/` pages were generated via `t doc` for `contract`, `col`, `contract_check`, `contract_to_json`, `row_count_preserved`, `keys_subset_of`, `nrow_between`, `ncol_between`, and `monotonic`.
- `Contract.load_artifact_checked` enforces an explicit default `64 MiB` on-disk size cap across all formats including JSON (overridable via `T_VERIFY_MAX_BYTES` on nodes or `t verify --max-bytes N`). Oversized artifacts are reported as `status = "unverified"` with check `artifact_too_large` instead of a contract violation.
- Arrow IPC stream format is supported natively via `caml_arrow_read_ipc_stream` / `caml_arrow_write_ipc_stream` (tested end-to-end with a real round-trip).
- Unary invariants `nrow_between(min, max)`, `ncol_between(min, max)`, and `monotonic(col, direction)` work in `t verify`, `contract(...)`, and shared `Contract.verify_table_full` (used by `contract_check(...)`, which explicitly marks skipped relational invariants as `unverified`). `monotonic` compares `int64` directly without float64 precision loss, counts each `NaN` as one violation, and validates column names statically against declared `out_contract` columns.

---

## Resolved Design Decisions

1. **Hard-fail vs. soft-fail default for `strict` contracts:** `strict` (the default) exits the Nix derivation with code `1` so Nix never caches a bad artifact. Opt into `policy = "soft"` when you want a `VError` artifact for `collect_errors(p)` or `?|>`.
2. **Attachment ergonomics:** Contracts attach via `in_contract` and `out_contract` named arguments on `node`, `rn`, `pyn`, `jln`, `qn`, and `shn`, using first-class `contract(...)` and `col(...)` values.
3. **v1 scope:** Purely declarative vocabulary (`columns`, `na_allowed`, `unique`, numeric `min`/`max`, `in_set`, `row_count_preserved`, `keys_subset_of`) so static entailment in `t check --schema` stays decidable.
