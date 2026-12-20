# Changelog

## [Unreleased]

### New features

- **Node-level contracts and verification (`contract`, `col`, `contract_to_json`, `contract_check`, `t verify`)**:
  - **First-class contracts**: Declare column guarantees (`type`, `na_allowed`, `unique`, numeric `min`/`max`, `in_set`) and invariants (`row_count_preserved`, `keys_subset_of`, `nrow_between`, `ncol_between`, `monotonic`, `col_compare`) with `contract(...)` and `col(...)`, and attach them to `node`, `rn`, `pyn`, `jln`, `qn`, and `shn` via `out_contract` and `in_contract`. Types normalize to `"int"`, `"double"`, `"string"`, `"bool"`, `"date"`, and `"datetime"`. `nrow_between` and `ncol_between` validate non-negative ordered bounds (accepting integral floats such as `1e6`). `monotonic` and `col_compare` compare 64-bit integers directly without float64 precision loss, skip `NA`, and report `NaN` violations.
  - **Static compatibility checks and proofs (`t check --schema`, `contract_proofs`)**: Checks producer/consumer contract entailment across the DAG (`contract_mismatch` diagnostics in the `schema` phase) before any Nix build, validates that `in_contract` and invariant `from` entries name direct dependencies, rejects relational invariants inside `in_contract`, validates `monotonic`/`col_compare` column names against declared `out_contract` columns, checks native T `out_contract` declarations against statically inferred schemas, propagates `out_contract` schemas to downstream nodes, and checks `in_contract` requirements against inferred producer schemas when no `out_contract` is set. `contract_proofs(p)` reports claims statically proven over pure `colcraft` pipe chains (`authority = "proven"`) versus those requiring runtime verification.
  - **T-owned artifact verification (`t verify`)**: Verifies Arrow IPC file and stream formats, Parquet, CSV, and JSON artifacts directly inside Nix node derivations using `tBin` (no extra R, Python, or Julia dependencies required), writing `$out/contract.json` and `$out/evidence.json` sidecars with split `<node>__contract_pre`, `<node>__unverified`, and `<node>` derivations so editing `out_contract` never re-runs node compute. Supports `--phase pre|post|all` (validated), `--pre-evidence` merging with recomputed top-level `status`/`authority`, `--max-bytes` / `T_VERIFY_MAX_BYTES` (default `64 MiB`, reporting oversized artifacts as `status = "unverified"` with `artifact_too_large`), `--redact-samples` / `T_VERIFY_REDACT_SAMPLES` (omitting offending sample values from evidence and provenance bundles), and explicit rejection of unsupported binary formats (gzip/RDS, Python pickle, T default binary serialization, unknown binaries). Listed in top-level `t --help` and documented in `docs/cli-json-schemas.md`.
  - **Enforcement policies**: Supports `"strict"` (default; fails the Nix derivation), `"soft"` (writes a `VError` JSON artifact with `code = "AssertionError"` and `context.kind = "ContractError"`, replacing stale `meta` and skipping the node body on pre-step failure), `"warn"` (logs warnings, appends `ContractWarning` entries to `$out/warnings`, records `"status": "fail"` with `"policy": "warn"` in evidence, and continues), and `"assume"` (skips runtime checks and invariants, recording `"status": "unverified"` and `"authority": "assumed"`).
  - **Introspection, LSP, and provenance**: `explain(p.node)` exposes `contract_evidence` as structured T data (`NA` when absent). `pipeline_overview()` and `pipeline_overview_markdown()` add a `contract` status column (`pass`, `fail`, `unverified`, `declared`, or `NA`). `t-lsp` hover renders contract evidence (including `runtime_verified` `trust` runtime/version and `unverified` notes) plus hover docs for `in_contract` and `out_contract`. `contract_check(df, contract)` runs shared `Contract.verify_table_full` in the REPL (materializing lazy frames and explicitly marking skipped relational invariants as `unverified`). `t provenance` / `t_provenance()` embeds per-node contract evidence in JSON (`contract_evidence`), RO-Crate (`contractEvidence`), and CycloneDX SBOM (`tlang:contract_evidence`) manifests when `include_meta = true`.
  - **Runtime hooks for opaque objects (Stage 5)**: `py-package`, `r-package`, and `jl-package` export `verify_object`, `write_evidence`, and `read_evidence` (zero new dependencies), emitting canonical `evidence.json` with `authority = "runtime_verified"` and a `trust` block recording runtime and installed package versions.
  - **`propcraft` contract data generation (`contract_to_gen_spec`, `contract_gen_df`)**: Converts contracts into `prop_gen_df` specs and synthesizes contract-satisfying Arrow DataFrames (with optional deterministic `seed` and explicit errors for unsatisfiable constraints).
  - **Reproducible `help/docs.json`**: `t doc` now writes sorted entries one per line with repo-relative `src/` paths instead of absolute local paths.
  - **Pipeline algebra support**: `rename_node`, `swap`, `rewire`, `pipeline_of`, `chain`, `parallel`, `union`, `difference`, `intersect`, `patch`, `filter_node`, `select_node`, `arrange_node`, and dynamic branching (`expand_pipeline`) preserve and rewrite contract references.
  - **Unified foreign DataFrame metadata**: `r_save_meta`, `py_save_meta`, and `jl_save_meta` now emit `columns`, `dtypes`, and `na_counts` alongside `features` for compatibility. `t check --schema --hydrate-foreign` reads `columns` or `features` and parses `dtypes` as either an R object map or a Python/Julia array.
  - **Documentation**: Added [Node-Level Contracts and Verification](node-contracts.md) and updated [node-contracts-design.md](node-contracts-design.md), [api-reference.md](api-reference.md), [index.md](index.md), `README.md`, and `summary.md`.

### Fixes

- **Contract checking correctness**: Fixed `verify_table` so `unique`, `min`/`max`, and `in_set` checks run even when `na_allowed = true`. Recomputed top-level `status` and `authority` after merging `--pre-evidence` inputs. Enforced `producer ⊆ consumer` for `in_set` entailment, preserved JSON integers as `int` rather than coercing to `double`, kept single-row JSON objects with list fields from turning into column maps, handled `ArrowNA` columns clearly, formatted float `in_set` values with `%.15g`, validated `schema_version`, rejected `NaN` values and non-finite/non-numeric `min`/`max` bounds, rejected extra positional arguments to `col(...)`, preserved existing node `VError` artifacts during post-step verification, and stopped user bindings named `col`/`contract` from being shadowed by the special forms.
- **Nix and foreign metadata hygiene**: Removed extra blank lines for nodes without contracts (so uncontracted derivation hashes stay unchanged), matched contract injection markers uniquely from the edges, escaped embedded contract JSON for Nix indented strings (`${...}` and `'`), kept custom-flake variable rewriting out of contract JSON, ran the pre-verification step after `chmod` and dependency exports, passed `--dep` for invariant-only `out_contract`s, removed the Python `to_pandas()` fallback copy in `_tlang_df_meta`, fixed Julia `jl_save_meta` dtype helper syntax and case-insensitive matching, and mapped PyArrow `date32`/`date64` to `"date"`.
- **Cache invalidation notice**: Updating `r_save_meta`, `py_save_meta`, and `jl_save_meta` changes the derivation hash of existing R, Python, and Julia pipeline nodes, so cached foreign node builds will rebuild once on upgrade.

## [0.57.0] - 2026-12-04

### New features

- **Julia 1.13 toolchain (`julia-bin`)**: the development shell and all generated project, package, and pipeline flakes now use `julia-bin` (Julia 1.13) instead of `julia-lts` (1.10, flagged insecure upstream and uninstallable without an explicit allowance). Dotted `version` values in `tproject.toml` resolve to the matching versioned attribute (`1.13` → `julia_113`). The `jl-package` manifest pins were re-synced to the new depot (JSON 0.21 → 1.13, Parsers 2.8 → 3.0, new StructUtils pin).
- **Nix snapshot 2026-11-30**: `rstats-on-nix/nixpkgs` moves from 2026-09-23 to 2026-11-30 with the `uv2nix` pin refreshed. The Python LightGBM packaging on the new snapshot is repaired in-house (sources relocated so the wheel ships complete).
- **Temporary Julia ONNX removal**: `ONNXRunTime`/`ONNX` are out of the dev-shell Julia set while `microsoft/onnxruntime` stays private during the upstream supply-chain investigation (its release archives return 404, so the Julia depot cannot fetch them). Native ONNX scoring and Python `onnxruntime` are unaffected; the packages return with a one-line revert once Microsoft restores the repository.
- **Cross-runtime model metrics leaderboard (`pipeline_metrics`, `pipeline_metrics_markdown`)**: `pipeline_metrics(p)` queries all model nodes across R, Python, and Julia from the latest `_pipeline/` build log and merges their `foreign_meta` sidecars into an aligned DataFrame. Base columns (`name`, `runtime`, `kind`, `task`, `method`, `n_obs`, `n_features`, `status`) are joined with one numeric column per metric key (such as `aic`, `bic`, `loglik`, `rmse`, `r_squared`, `mae`), sorted alphabetically with `NA` where a model does not report a metric. Metric keys colliding with base columns are safely prefixed (`metric_*`). Supports optional filtering by `task` (`"time_series"`, `"regression"`, `"classification"`) and sorting by `sort_by` (`"aic"`, `"n_obs"`, etc.) with `descending = true|false`. `pipeline_metrics_markdown(p)` renders the leaderboard as a GitHub-Flavored Markdown table for automated pipeline reports and documentation.
- **Companion frame & lineage helpers**: Added `pipeline_to_frame`, `pipeline_config_to_frame`, and graph lineage helpers (`parents`, `children`, `ancestors`, `descendants`) to the R, Python, and Julia companion packages (`r-package`, `py-package`, `jl-package`).
- **T Language Server Protocol enhancements (`t-lsp`)**:
  - **Quick-fixes (`textDocument/codeAction`)**: Real-time diagnostic suggestions (such as `Suggest_identifier`, `Rename_column`, `Rename_node`) now surface directly in LSP clients as one-click code actions (`Replace_text`). Supports `context.only = ["quickfix"]` filtering and marks high-confidence suggestions with `isPreferred = true`.
  - **Live pipeline artifact hover (`textDocument/hover`)**: Hovering over member access expressions `p.node_name` displays a rich Markdown tooltip containing: runtime, output store path, execution duration, dimensions (rows × columns), column schema types, and full model metadata from the `meta` sidecar (task, method, metrics, parameters). Uses UTF-16 character offsets and caches build logs and sidecars by file modification time (`mtime`) for zero typing latency.
- **Foreign schema hydration for `t check` (`--hydrate-foreign`)**: Static schema checking (`t check --schema`) now supports opt-in output schema hydration for foreign nodes (R, Python, Julia) via `--hydrate-foreign`. When passed, `t check` inspects cached `_pipeline/` build logs and metadata sidecars to infer downstream column types, detecting invalid column references before expensive builds while keeping default tier-2 checking completely hermetic and offline.
- **Canonical T source code formatter (`t fmt`, `t_fmt`)**:
  - CLI: `t fmt <file.t>` formats standard output, `t fmt --check <file.t>` validates formatting without modifications (exits 0 if clean, 1 if unformatted), and `t fmt --write <file.t>` (`-w`) formats files in place. Conflicting `--check` and `--write` flags or unknown options are rejected loudly.
  - T Builtin: `t_fmt(path, write = false, check = false)` formats files programmatically.
  - Formatter normalizes pipe chains (`|>`), binary arithmetic and equality operators, commas, and indentation to 2 spaces while preserving comments (`#`), raw multi-line code blocks (`<{ ... }>`), multi-line strings, and CRLF line endings. Includes a parse-preservation safety check ensuring the formatted code parses cleanly before modifying files.
- **Offline reproducibility and provenance bundles (`t provenance`, `t_provenance`)**:
  - CLI: `t provenance [--format ro-crate|sbom|json] [--output <path>] [--dir <dir>] [--file <file.t>] [--no-meta]`.
  - T Builtin: `t_provenance(format = "ro-crate", output = NA, dir = ".", file = NA, include_meta = true)`.
  - Exports deterministic provenance manifests from `tproject.toml`, locked Nix flake inputs (`flake.lock`), the latest build log (`_pipeline/build_log_*.json`), and `intent { ... }` blocks.
  - Formats:
    - **RO-Crate 1.1 JSON-LD** (`"ro-crate"`): Research Object Crate specification with dataset metadata (`datePublished`, `license`), node executions as `CreateAction` and `SoftwareApplication` entities, and stringified `foreignMeta`.
    - **CycloneDX 1.5 SBOM** (`"sbom"`): Software Bill of Materials for software supply chain auditing. Converts Nix SRI SHA256 hashes to hex strings, emits pipeline nodes as `data` components to prevent dangling references, and generates package purls (`pkg:generic/julia`, `pkg:generic/nix`, `pkg:pypi/`, `pkg:cran/`).
    - **T-Native JSON** (`"json"`): Structured JSON dump of the project provenance graph.
- **Richer `explain()` foreign metadata for time-series and ML models**: R nodes now report task `time_series` for `forecast`-package models (`ets` with ETS letters and seasonal period, `bats`/`tbats` with multiple periods, `nnetar` with hidden-unit and repeat counts) and for `prophet`, tseries `garch`, rugarch `uGARCHfit` (variance-model name, estimated parameter count, `loglik`/AIC/BIC), and vars `varest`/`vec2var` (lag order and equation count). Objects from `forecast(...)` report the new `forecast` kind with method, horizon, and interval level. `zoo`/`xts` series read as `series` kind with `NROW` observations and start/end — previously misreported as matrices. `glmnet`/`cv.glmnet` report the task from the fit class plus feature count, lambda count, deviance ratio, and `lambda_min`/`lambda_1se`; `ranger` forests report tree/feature/sample counts with OOB error; `catboost.Model` objects report the loss name, tree count, and feature count. Python torch and keras models report total parameter and layer counts (keras adds the optimizer class); pmdarima ARIMA reports order, seasonal order, and likelihood criteria; catboost estimators report task, trees, features, and best iteration; sktime/statsforecast forecasters report the fitted horizon (while darts models record `input_chunk_length`/`output_chunk_length` in metrics). Julia `Distributions` values report `distribution` kind with the distribution name and moments; MCMCChains `Chains` report the new `chain` kind with draws, variables, and chain counts; Flux models report layer and parameter counts. New sidecar keys: `n_params`, `n_layers`, `n_chains`, `n_draws`, `n_lambda`, `n_equations`, `seasonal_period`, `horizon`, `changepoints`.
- **`explain()` recognizes the wider R/Python/Julia modeling ecosystems**: R smooth models keep their identity — `mgcv::gam` reports smooth-term counts and keeps `s(wt)` coefficient names visible instead of folding into the plain `glm` branch. Mixed, panel, and count models report their facts: nlme `lme`/`gls` group counts and fit criteria, `rq` quantile, `survreg` distribution, `betareg` scalar precision, `zeroinfl`/`hurdle`, `plm`, ordinal `clm`/`clmm` links, VGAM `vglm` families. Tuned wrappers report resampling results: caret `train` (model name and best accuracy/RMSE/`r_squared`), parsnip `model_fit` and workflows (engine and mode), `svm`/`ksvm` kernels and support vectors, `gbm` distributions and shrinkage, `C5.0`, `earth`, pls `mvr`, `party::BinaryTree` and `partykit::ctree` node counts. Clustering and ordination report standard facts: `Mclust`, `dbscan` (noise excluded), `clara`/`fanny` silhouettes, `mixEM`, FactoMineR `PCA`/`MCA`/`FAMD`/`CA` (0–1 `var_first`), psych `fa`/`principal`. Statistical objects read as their own kinds: urca unit-root and cointegration tests as `test`, coda `mcmc` chains as `chain`, lavaan SEM fits with chi-square/CFI/RMSEA, `dist` objects as `dist`, sparse Matrix objects with nnz, igraph networks as `graph` with node and edge counts. Python: imbalanced-learn estimators report like sklearn, polars `LazyFrame` shows its schema, xarray `Dataset` reports the new `dataset` kind, HuggingFace transformers models report model type and parameter counts (while tokenizers and pipelines report `transformer`), tbats/skforecast/pyspark.ml/networkx report family facts, and statsmodels VECM/Markov-regime results report `time_series`. Julia: `CategoricalArray` values report `factor` kind with levels like R factors, MLJ machines name their model, and XGBoost.jl/ARCHModels fits report their facts.
- **`explain()` recognizes tidyverts, R6 deep learning, and specialized R families**: fable forecast tables report the `forecast` kind with unique-index horizon and model types, and mables (`mdl_df`/`model_df`) report model column names instead of reading as plain dataframes. The `smooth` package reports orders and AIC/BIC; `dlmFiltered` fits report observation counts. R6-based models report parameter and layer counts: keras models via `count_params()`, torch modules via parameter sums. Seurat objects report `dataset` kind with cell, gene, and active-assay counts. `neuralnet` fits report error and step counts.
- **`explain()` recognizes Python NLP, distributed frames, and media objects**: gensim `LdaModel` reports topic counts as components and `Word2Vec` reports vector size and vocabulary counts; dask frames report schema columns with partition counts; PIL images report the new `image` kind with dimensions and pixel mode; NeuralProphet reports parameter counts; tslearn clusterers report cluster counts.
- **`explain()` recognizes Julia scientific, optimization, and ODE families**: Clustering.jl `CmeansResult`/`DbscanResult` report cluster facts (with `DbscanResult` `n_obs` counting all observations via `assignments`); MultivariateStats `ICA`/`FactorAnalysis`/`PPCA`/`KernelPCA`/`MulticlassLDA` report `dim_reduction` with component and class counts; Graphs.jl networks report `graph` kind with node and edge counts; JuMP models report the new `optimization` kind with variable and constraint counts; SciML ODE problems and solutions report the new `ode` kind with time-span and return-code facts; GaussianMixtures `GMM` fits report `density` with component counts.

### Fixes

- **Foreign-meta probe accuracy and lazy imports**: Python `_tlang_dl_meta` now inspects `sys.modules.get("torch")` instead of importing `torch` on every unclassified object, and `n_params`/`n_layers` report total parameters and leaf module layers consistently across frameworks. Fixed R `workflows::workflow` spec lookup (`$fit$fit$spec` / `$fit$actions$model$spec`), `betareg` precision extraction (avoiding logical `object$phi` coercion), `rugarch::likelihood` qualification, `fable` multi-key/multi-model horizon calculation, `zoo`/`xts` `NROW`, `party::BinaryTree` `n_nodes`, `caret::train` `r_squared` key, `FactoMineR` 0–1 `var_first`, fractional `seasonal_period` preservation for `tbats`, and Julia module-qualified function lookups (`CategoricalArrays`, `Distributions`, `Flux.trainables`, `Graphs`, `JuMP`, `MultivariateStats`, `StateSpaceModels`, `StatsAPI`) plus `Clustering` module guards.
- **Pipeline and doc tooling hygiene**: Guarded `Sys.is_directory` in `builder_internal.ml`'s `source_recording_enabled` check, recorded manual `Test_pipeline` failures in `FAILURE SUMMARY`, and separated the `pipeline_overview_markdown` doc block from `pipeline_overview`.
- **Cache invalidation notice**: Expanding `r_save_meta`, `py_save_meta`, and `jl_save_meta` changes the derivation hash of existing R, Python, and Julia pipeline nodes, so cached foreign node builds will rebuild once on upgrade.

## [0.56.2] - 2026-12-04

### New features

- **`t check` and `t fix` close the loop**: new `Replace_text` fix kind covers `^arrow` to `^ipc`, `read_log("node")` to `read_log(p.node)`, bare `Missing` to `Missing()`, and dangling reads at edit distance 1 with unique match. `t fix` applies it only inside the diagnosed line and never inside comments, strings, or raw code blocks, so valid lookalike text is left untouched. Docs in `docs/cli-json-schemas.md` unify `diagnostics` shape, `schema_version`, and exit codes for `t check`, `t diff`, `t test`, `t run`, `t fix`.
- **`is_failed(node)` and `node_status(node)`**: stable replacement for `is_error(inspect_node(x))`, which is always false since 0.56.1. Both accept `read_node()` results and propagate NA. `is_failed()` answers `false` for any value that is not a node or an error, like a predicate; `node_status()` raises a `TypeError` for it, because it has no status to report. `t check` warns on the dead pattern.
- **`pipeline_overview(p, only = ...)` and `pipeline_overview_markdown(p)`**: filter rows by failed, built, unbuilt, or all; Markdown output for `pipeline_report` and workflow summaries. Companions add `pipeline_overview()` with failed-first sort.
- **Companion parity**: R, Python, Julia `inspect_node()` return `status` Built or Errored plus `error_code` and `error_message`, matching T ten keys. Healthy path keeps `children` and `error` for compat. R `pipeline_overview()` now returns the same `name` column and error fields as the Python and Julia companions.
- **String helpers**: `str_to_title(s)` title-cases words on Unicode code-point boundaries.
- **`t doctor` JVM check**: for projects that use PMML, warns when `T_JPMML_JAVA` is missing and `java` is not on `PATH`, and names the Nix declaration that provides a JVM.

### Fixes

- **Clearer generic message**: `Int is not widened to Float in generic T. Convert explicitly.`
- **PMML runtime check**: `t doctor` checks the runtime side and tells you to declare `jre` in `tproject.toml`. Jar resolution stays in the Nix shell.
- **Julia `pipeline_overview` status**: built nodes report `Built` and skipped nodes keep their own status again. The status helper returned a `SubString`, so the `isa String` test failed and every healthy node showed as `Unbuilt`.


## [0.56.1] - 2026-10-26

### New features

- **`t check` text output shows what to do next**: each diagnostic now prints `expected` vs `actual`, the `caused by` chain, and a one-line fix hint (JSON output is unchanged). Humans and agents see the same actionable facts without passing `--json`.
- **`t fix --json` for agents and scripts**: the new flag prints the fix plan as structured JSON — per-entry outcomes plus full diagnostics with fix-kind details — so automation needs no text parsing. `t diff --json` nodes now also carry `class_a`/`class_b`, so type changes across builds are visible to tools.
- **New `pipeline_overview(p)` table**: one call joins static node config (`runtime`, `serializer`, `deserializer`, `noop`, `deps`, `depth`, `command_type`) with live build state (`status`, `duration`, `path`, `error`). Column names match `pipeline_to_frame` and `pipeline_status`, so existing filters copy over unchanged. Failed nodes sort first.
- **Calmer node debugging**: `inspect_node` now returns the same ten keys for a built node and a failed one. A failed node carries `status = "Errored"` plus `error_code` and `error_message`, so inspection works exactly when debug data matters most. **This is a behaviour change**: a failed node used to raise a `TypeError`, and `is_error(inspect_node(x))` no longer detects failure — test `inspect_node(x).status` instead. `rebuild_node` failures show the last 15 lines plus a `read_log()` pointer instead of a full log dump.

### Fixes

- **PMML helper jars no longer build from Maven, and are committed to the repository**: `jpmml-statsmodels` 1.3.13 and `jpmml-evaluator` 1.7.7 are the released executable jars, stored under `vendor/pmml/` and read from there by `flake.nix`. Pipeline node builds and project shells read both jars from the `t-lang` output (`share/java/`), and `T_JPMML_STATSMODELS_JAR` / `T_JPMML_EVALUATOR_JAR` point there. `predict()` on a PMML model now resolves the JVM via `T_JPMML_JAVA`, then `java` on `PATH`, with an explicit error naming the fix when neither exists. The dev shell exports `T_JPMML_JAVA`; generated project and package shells export it when PMML jar tools are requested. The nixpkgs packages built these jars from source with Maven, so drift in a transitive dependency could break a project that did not change. Because the jars are committed, no build downloads them either, so a deleted or retagged upstream release cannot break a build. `[additional-tools]` entries with these names now resolve to the shipped jars. Point the `t-lang` input at a version that ships the jars; an older `t-lang` gives an explicit "JAR not found" error instead of a Maven build.
- **Internal cleanup with no behavior change**: `explain()` keeps the single top-level `runtime` from `0.56.0`, and the now-unused duplicate inside the node configuration record is removed from the codebase.
- **Julia test path works in `nix develop` again**: the shell kept only the repo env plus wrapper env on `JULIA_LOAD_PATH`, so stdlib imports (`Pkg`, `Serialization`) failed. `@stdlib` is back on the path. The `DeepDiffs` test dependency joins the Nix Julia set, and `jl-package/Manifest.toml` pins match the depot again (`JSON 0.21.4`, `Parsers 2.8.6`), so the full Julia suite (82 tests) runs offline.
- **`t fix` exit codes match in text and JSON**: both modes now exit `0` when no fix was skipped and `1` when any fix needs manual work. Scripts can rely on the exit code in either mode.
- **Cleaner spelling hints in `t check`**: the message shows the suggestion (`Did you mean …?` or `Valid nodes: …`), and the fix hint no longer repeats it. Dangling node reads now include the closest name in the message.
- **Julia companion environment stays aligned**: CI runs the Julia companion suite, so a stale `jl-package/Manifest.toml` pin fails fast instead of breaking loads later.

## [0.56.0] - 2026-10-08

### New features

- **Companion `read_node()` picks the reader from the build log**: the R, Python, and Julia `tlang` helpers now dispatch on the recorded `serializer` when no explicit deserializer is passed (`default` natively, `^json`/`^csv`/`^ipc`/`^parquet`/`^text` per runtime, explicit errors for `^pmml`/`^onnx`/`^bin`/unknown). New `read_node_tree()` loads a node plus its transitive children, parents, or both from the single selected build log, with `on_unreadable` (`error`/`path`/`skip`) for nodes that fail to deserialize. New `inspect_pipeline()` lists every node with its runtime, serializer, dependencies, build status, class, and artifact path, falling back to `dag.json` with `status = "unbuilt"` when nothing is built yet. New frame helpers mirror T's pipeline tools: `list_logs()`, `build_log_to_frame()`, and `collect_exceptions()` (soft failures read the VError artifact, so artifact-only messages are reported). New explore helpers: `inspect_node()` for one node's metadata plus error and warnings, `lineage()` for transitive parents and children, and T-named `error_msg()`, `error_code()`, `error_context()`, and `warning_msg()` (foreign-runtime failures are VError JSON, so an R error reads the same from Python or Julia; error reads skip large healthy artifacts, and native-deserialization failures name the building runtime). Build logs record per-node `source` (foreign code verbatim, T expressions as normalized T source) or `script` (exterior path only, plus a content hash), read back with `show_code()` for copy-paste tweaking (pass the `verify` flag to detect script drift). Note that embedded secrets land in the build log under `_pipeline/`, which is easier to share by accident than a store path; set `[pipeline].record_source = false` in `tproject.toml` to keep embedded code out of logs. Log-level helpers take `pipeline_dir` first. Note: R and Python previously used native deserialization for every format; unrecognized serializers now raise with a `return_path`/custom-deserializer hint.
- **More precise documented signatures for static types**: string helpers, joins, verbs, factor helpers, converters, and pipeline set operations now carry exact parameter and return types, and the checker knows the `Function`, `Column`, `Selection`, `KeywordArgs`, and `Expressions` vocabulary as named contracts. Typing coverage moved from 382 to 444 of 533 fully precise builtins. The new precision is visible in reference pages and hover text, and `t check` now uses signatures for warnings (arity, argument types, and return types below) instead of documenting only. The full suite in strict mode shows no new diagnostics on existing programs.
- **`t check` warns on builtin arity mismatches**: a non-variadic builtin called with the wrong argument count warns naming expected and received counts. Calls right of `|>`/`?|>` count the piped value as one argument. Variadic builtins, unknown names, and locally shadowed names stay silent. This catches calls the evaluator never reaches, such as calls inside lambda bodies. Two `Any`-collapsed signatures (`to_factor`/`ordered` inputs) now read bare `Any`, and the duplicate `ifelse` documentation block is removed (the canonical `t_boolean.ml` signature accepts scalar or vector conditions and returns either), so the unknown-signature watch list is empty.
- **`t check` warns on definite argument-type mismatches**: each argument's inferred type is compared against the documented parameter type. Positionals map in order (a piped value is first); named arguments map by name. A position stays silent on any doubt: missing/`Any`/`Unknown` types either side, argument-shape vocabulary (`Column`, `Selection`, `KeywordArgs`, `Expressions`, `Strategy`), `$col`-mentioning expressions (NSE verbs wrap them in row lambdas), undocumented extras, or unknown names. Sites already failing the arity rule are skipped.
- **`t check` resolves documented return types**: builtin calls infer to their documented return, so annotation checks and argument checks see through calls (`s: String = nrow(df)` warns that the expression infers to `Int`). Piped calls infer the same way (`s: String = df |> nrow` warns; `df ?|> nrow` matches), including bare `x |> f` targets. Annotated lambdas infer through their contracts (param types flow into the body, annotated return wins; unannotated and generic positions stay silent). Undocumented calls stay `Unknown` and silent. Explicit `import` statements preserve precise builtin types instead of resetting them to unknown.
- **Transitive pipeline lineage in `explain()`**: each node in `explain(p)` now also carries `ancestors` (all transitive inputs) and `descendants` (all transitive dependents), nearest-first and de-duplicated. `t explain --node` prints a `Transitive lineage` line when indirect nodes exist, and `--json` always carries `ancestors`/`descendants` arrays alongside `parents`/`children`.
- **`t check` warns on dangling node reads**: `p.field`, `pipeline_node(p, name)`, and two-argument `get(p, name)` warn when the pipeline declares no such node (`Node \`x\` not found in pipeline \`p\``). Reads resolve against evaluated pipeline values, so derived pipelines check accurately. Near-miss names carry a manual-rename hint (`t fix` never auto-applies it). A position stays silent on any doubt: unknown or shadowed pipelines, non-literal names, three-argument `get` (returns its default), `orig_branch_N` names with a declared origin, and dotted-prefix reads. If the file fails to evaluate, these warnings stay silent (the runtime error already reports the failure).

### Improvements

- **Mistyped node names suggest the closest match**: `p.r_survift` now fails with ``Node `r_survift` not found in Pipeline. Did you mean `r_survfit`?`` instead of a bare missing-node error. `pipeline_node(p, name)` suggests the same way, and `read_node(p.r_survift)` surfaces the hint as its underlying error, so the correct name is visible without listing nodes by hand.

### Fixes

- **`explain()` on builtins is deterministic**: argument names no longer depend on whether `help()` ran before. `explain` loads documentation itself, so `explain(explain)` always reports the documented names instead of sometimes falling back to `arg1`, `arg2`.
- **Richer `explain()` foreign metadata**: pipeline nodes from R, Python, and Julia now report shape and model facts for more object families — R factors (levels), `ts` series (start/end/period), contingency tables, `nnet`/`pam`/`agnes`/`diana` clustering, `stl` decompositions, `survfit` curves, `rpart` trees (de-duplicated split variables, task from fit method), `density` estimates, `acf`/`smooth.spline`/`ecdf` objects, `coxph`/`PHReg` survival models, multinomial logits (predictor names, not outcome labels), `Logit`/`Probit` classification, ranking objectives with training-round counts (`current_iteration` with per-iteration fallback), frozen scipy distributions and test results, `VAR` lag order, Poisson/Gamma tasks, pyarrow tables, `DMatrix`/`Dataset` inputs, outlier detectors, calibrated and multioutput wrappers (inner-estimator facts), and transformer vs model distinction (sklearn >= 1.6 tags). `HoltWinters`/`StructTS` report observation counts; `randomForest` `x`/`y` fits fall back to importance names; mixed-model group counts sum across factors. Forest models report tree counts and tasks — `randomForest` (`n_trees`, `r_squared`), sklearn forests (`n_trees`, `n_features`, class counts), `DecisionTree.jl` forests and single trees (`n_trees`, feature counts, task). Boosted trees report rounds — R and Python `xgboost` (`n_rounds`, features) and `LightGBM` (rounds, task). Also covered: PCA (`n_components`, first-component variance), ARIMA and SARIMA (`order`, `seasonal_order`, likelihood criteria), discriminant classifiers (`lda`, `qda`, `polr` class counts and features), Julia clustering, medoids, hypothesis tests, and time arrays, R `nls`, `loess`, and `fitdistr` model facts, and mixed-effects tasks with formulae and fit metrics. `t explain --node` prints direct parents and children lineage in text mode and as `parents`/`children` arrays with `--json`.

## [0.55.5] - 2026-10-03

### New features

- **Richer static types**: collection types (`List[X]`, `Vector[X]`, `Dict[K, V]`), nominal domain types (`Model`, `Pipeline`, `Date`, …), and top-level `A | B` unions now flow from docstrings into inference, with structural compatibility and nested widening. A coverage audit with a ratcheting floor tracks precision (382/533 fully precise, with per-package breakdown, plus a listed watch for signatures that parse to unknown); generic calls reject inconsistent instantiations instead of passing silently. Note: generic consistency is strict about `Int` vs `Float` (identity, not widening) by design.
- **`t check` warns on non-exhaustive `match` over known values**: matching a known `Error` value without an `Error` arm, or a known `NA` without an `NA` arm (and no `_` catch-all), now warns at check time instead of failing only at runtime. Matches over variables and other values stay silent, so no existing program gains a warning.
- **User-defined record types**: `type Point = { x: Float, y: Float }` declares a nominal, closed shape; `Point(x = 1.0)` and `Point(1.0)` construct it, `p.x` reads fields, and annotations (`\(p: Point -> Point)`) enforce it at runtime. Same-shape types still differ (`Point` is never `Pair` and never a `Dict`); unknown, missing, or mistyped fields fail naming the valid set. Records are T-side contracts and cannot cross into foreign node code or serializers — pass plain data across the boundary.
- **User-defined tagged unions**: `type Shape = Circle(Float) | Rect(Float, Float) | Missing()` declares named cases; every case uses call syntax in declarations, construction, and patterns alike, so a bare name always stays a binding and can never silently mean a case test. Bare-word declarations (including single-case aliases like `type Celsius = Float`) fail with a message teaching the call syntax. Payload counts and types check at construction; shared case names and direct union construction fail naming the owners and cases. `t check` warns on missing cases, unknown case names, and shadowing bare variables. Unions are T-side contracts like records.
- **Closed serializer strategies**: `serializer`/`deserializer` accept built-ins (`default`, `^csv`, …) or a strategy dict `[format: ^name, ...snippets]` with inline `<{ ... }>` reader/writer snippets (see `docs/serializers.md` and the `custom_polyglot_serializer_t` demo in `t_demos`). Strategy dicts have closed keys (`format` always present, snippets per runtime) and custom formats must carry a snippet for the node's runtime and role — a bare `default` sentinel, `t check`, and the emitter can no longer produce bare `name(...)` calls. Bare function names fail at construction naming the valid set and the dict form; the constructor docs now state the closed set. There is no quoting escape: the old `custom("name")` builtin is removed, use a strategy dict instead.
- **`--yes` / `--no` flags for unattended prompts**: `t run --yes <file.t>` answers yes to the missing-dependency prompt (updating `tproject.toml`, like typing `y`), and `t run --no <file.t>` declines (like typing `N`). The flags are the per-command form of `TLANG_NO_PROMPT=1` / `TLANG_ASSUME_YES=1`; `--no` always wins over `--yes` and the env vars, the two flags together are an error, and `--yes` still requires `tproject.toml` to exist (unlike `TLANG_AUTO_ADD_PIPELINE_DEPS=1` alone, which also skips the absent-file error).
- **Union declarations require call syntax**: every case in a `type` declaration now needs parentheses (`Missing()`, never bare `Missing`), matching construction and patterns. Bare-word declarations — including single-case aliases like `type Celsius = Float` — fail at parse time naming the call syntax.
- **`to_dict(record)`**: converts a user-defined record to a plain `Dict` (one entry per field, shallow) so record data can cross into foreign node code, where records themselves can never go.

### Fixes

- **Reassignment respects annotations in `t check`**: `x: Int = 1` followed by `x := "hello"` now warns once, on the offending line (previously the stale post-analysis type blamed the original binding, or nothing warned at all). Fresh bindings, `Any` annotations, and `rm()` behave as before.
- **Error values no longer trip type checks**: `VError` is now compatible with every annotation (bottom value, like `NA`), so errors propagate through typed positions instead of being masked — `f(error("boom"))` into `\(x: Int -> Int)` returns the original error, not a spurious `Expected Int` mismatch. Schema inference already treated error paths as unknown; no new type syntax was needed.
- **Unattended builds never wait on stdin**: the missing-dependency prompt no longer reads from non-terminal stdin (where a held-open pipe would block forever) and gains a `TLANG_NO_PROMPT=1` opt-out that declines before any prompt. A new `TLANG_ASSUME_YES=1` counterpart answers yes (updating `tproject.toml`, like an interactive `y`) for scripts that previously piped one in — note that piping `y` into a build no longer works, since stdin is never read. Scripts and CI fail fast with the actionable fix instead.
- **Foreign locals no longer wire phantom dependencies**: dependency inference now subtracts names bound by the foreign block itself (R `<-`/`=`/`->`/loop variables, Python assignments/`for`/`def` with suite tracking, Julia assignments/named definitions with scope tracking, shell `name=`/`for`). A shadowed sibling name no longer creates a false edge (or false cycle); genuinely used siblings, keyword arguments, and `read_node("name")` literals still register.
- **Slim shells for projects without runtime dependencies**: node builds use `pipeline.nix` environments, so a project that declares no R/Python/Julia packages now skips user package sets — a pure-T shell drops from 10 locally-built derivations to 2 (measured via `nix build --dry-run`). The `tlang` companion stays wrapped, so documented `library(tlang)` in ad-hoc shell R sessions keeps working, and the companion paths stay exported for all three runtimes (`import tlang` works bare since the Python package is stdlib-only; `using tlang` needs JSON, auto-added once any Julia dependency is declared). Declaring any dependency restores the full environment on the next `t update`.
- **`Quarto` nodes take no strategies**: an explicit `serializer` or `deserializer` on a `qn()` node is now a `TypeError` (`serializer/deserializer for quarto undefined`) instead of a silently ignored argument.
- **Strings rejected in every strategy position**: `mutate_node`, `set_pipeline_global_options`, and `fetchurl` now require `^`-prefixed symbols or strategy dicts — string literals are a `TypeError` naming the `^`-form.
- **Special nodes reject custom formats**: strategy dicts with non-builtin formats fail fast on `T` (builtins only), `sh`, and `fetchurl` nodes instead of emitting calls that fail downstream.
- **`t check` reads in source order**: diagnostics across all phases now sort by file location instead of grouping by check category, in both human and JSON output.
- **Union exhaustiveness follows variables**: `s = Circle(1.0)` followed by `match(s)` now warns on missing cases exactly like a direct `match(Circle(1.0))`. Reassigned variables and lambda parameters stay silent.
- **`^text` is T/sh-only and `^tlang` means default**: `^text` on R, Python, or Julia nodes is now an ordinary validation error instead of an emitter `Internal error`; `^tlang` emits exactly like the runtime default everywhere.
- **`expect_serializer` / `expect_deserializer` take Symbols only**: a String `expected` value now stops the check with a message naming the `^`-form instead of matching silently.
- **Records coerce Int payloads and reject error payloads**: constructing a record or union case with an Int for a Float field now stores a Float, so later generic calls see consistent kinds; an error payload fails construction instead of building a value that carries the error.
- **Generic consistency checks inside containers**: a type variable shared across arguments must now agree at every level, so `const([1], ["a"])` fails exactly like `const(1, "s")` already did (same for dict values and nested `List[T]` parameters, with `Int` vs `Float` kept distinct throughout). NA elements stay wildcards. Fixed-shape bodies of generic `List[T]`/`Dict[String, T]` functions warn at `t check` when they never use their parameters.
- **Type declarations guarded at declaration time**: names colliding with built-in nominal types (`Model`, `Pipeline`, `Date`, …) are rejected, and union case names shared across types fail immediately instead of at first use.
- **Pattern expansion rejects conditional shadows with later reads**: a foreign block that binds a dependency name conditionally and reads it later now fails with an explicit rename request — the later reads would otherwise see the whole artifact instead of the per-branch slice. Records nested at any depth are rejected the same way.
- **Smarter foreign-block scope inference**: shell env-prefix assignments (`FOO=1 cmd`) and `export` with a following command no longer count as bindings; chained assignments (`A=1 B=2`) bind as a group; `export`/`declare`/`readonly`/`local` with `=` bind normally; `${X:=...}` records conditionally; statement continuations after `&&`, `||`, `|`, and `\` guard same-line bindings; Julia `try`/`finally` bodies and `abstract`/`primitive` types scope correctly. Quoted `$var`, `${var}`, `$(...)`, backtick, and Python f-string reads in shell, Julia, and Python strings now create dependency edges.
- **Per-dependency maps read as maps**: a `serializer`/`deserializer` dict is a strategy dict only when it carries `format`; otherwise it is a per-dependency map, so nodes literally named `reader` or `writer` validate normally. Map keys must name real dependencies of the node (with a `deps = [...]` hint when they do not), instead of silently falling back to the default strategy.
- **Quoted shell values decide persistence correctly**: `FOO="a b" cmd` no longer records a binding, while `x=$(date +%s)`, `x="a b"`, arrays, and `&&`-continued statements bind as the shell does.
- **Union exhaustiveness ignores nested rebindings**: a variable rebound inside a branch or closure no longer resolves to its first union, so no false missing-case warning fires.
- **Doc signatures keep spaced unions whole**: `Dict | List` and `Dict[String, Dict]` now parse as written instead of truncating at the first space.
- **Union variable resolution counts match patterns**: a pattern variable shadowing a top-level union variable vetoes the variable resolution, so a nested `match` over the shadowing name stays silent instead of warning against the wrong union's cases.
- **Strategy errors name the `format` ambiguity**: when `format` is also a real dependency of the node, the unknown-key error says that any map with a `format` key reads as a strategy dict — a dependency literally named `format` cannot be keyed in map form and must be renamed.
- **Per-dependency strategy maps survive pattern expansion**: expanded branch entries key the renamed branch dependencies (`mid` → `mid_branch_1`), so the chosen strategies keep applying instead of silently falling back to `default`.
- **R nodes cannot run ONNX models, and the docs now say so**: `docs/models.md` listed R among the runtimes able to read and score ONNX artifacts through the `onnx` R package. That package is a `reticulate` wrapper and needs Python, which T's Nix R nodes do not ship, so such code fails there. The interchange sections now name the limit and point to Python (`onnxruntime`) or T-native scoring (`t_read_onnx` plus `predict`).
- **ONNX export pins opset 21**: the Python `^onnx` serializer now passes `target_opset=21` to `convert_sklearn` instead of emitting the installed default (now 22), so artifacts load in Julia `ONNXRunTime`, which supports till opset 21. No fallback or option: the pin is unconditional.
- **Julia transpose no longer blinds dependency inference**: a postfix `'` (adjoint) after an expression-ending character is an operator, not a string opener — reads after it now register as dependencies instead of being silently dropped, including after `)` as in `(A')'`. Char literals (including escapes) still blank. Julia has no triple-single-quoted strings, so `A'''` is three transposes. Non-ASCII identifiers transpose as well, and a quote after a reserved word that never ends an expression (`return 'x'`) opens a literal.

## [0.55.4] - 2026-09-29

### New features

- **Automatic editor setup in new projects**: `t init` now writes an `.envrc` (`use flake`) and a `.vscode/` folder recommending the T and direnv extensions, so Positron and VS Code pick up the flake environment — including `t-lsp` and the project R/Python interpreters — after one `direnv allow`. Direnv state (`.direnv/`) is git-ignored in new projects and packages.

### Fixes

- **Default serializers no longer hang node builds**: `default`/`^default` serializer/deserializer in T (and R/Python/Julia) nodes now resolve to the real reader/writer instead of emitting a call to a nonexistent `default` function. Calling a bare symbol is now an explicit `TypeError` instead of spinning at 100% CPU forever — this hung `model_capabilities_demo_t` on CI, where every `^default` model consumer sat until the job timed out.
- **Scaffolded `.gitignore` covers shell guard dirs**: `.t_python_guard/` and `.t_r_profile/`, created on every `nix develop` entry, are now ignored in new projects and packages, so `t update`'s clean-tree check passes on fresh scaffolds.
- **Plot render paths are Nix-escaped**: `show_plot` now quotes project, config, and artifact paths with `nix_double_quote` instead of OCaml `%S`, closing the same `${...}` interpolation gap already fixed for git strings. Verified no other Nix emitters still use `%S`.
- **Reassigning a captured outer data variable inside a node block is now an error**: `{ y = 1; x := y + 1; x }` where `x` comes from outside the pipeline used to build, then return the stale outer value (or fail in the sandbox, where the outer binding does not exist). Pipeline construction now rejects this with a `NameError` telling you to bind the name locally first. Quoted code (`to_expr`/`quo`) and function or builtin names follow runtime rules instead. Reassigning a sibling node name, a block-local name, or a lambda parameter still works, and later reads stay local.
- **Project shells stay pristine on the `nixpkgs` Python resolver**: the C/C++ runtime libraries (`pkgs.stdenv.cc.cc.lib`, `pkgs.zlib`) now come only from the `py-env` wrapper, as before. The shell-wide `LD_LIBRARY_PATH` export (which also exposed `t`, R, and Julia to the project's `libstdc++`) is gone for `nixpkgs` projects, avoiding `GLIBCXX_* not found` mismatches when the project's `nixpkgs` pin differs from the one `t` was built against.
- **UV project shells wrap the venv instead of exporting globally**: `mkVirtualEnv` output cannot carry `makeWrapperArgs` (it would be silently ignored), so `py-env` is now a `symlinkJoin` wrapper around a raw `py-venv` binding, prefixing `LD_LIBRARY_PATH` (C/C++ runtimes for editor tooling such as `pyzmq`, BLAS/Fortran for `numpy`) on every venv binary except sourced `activate` files. Verified end to end: `import numpy` works in the shell, the wrapper `LD_LIBRARY_PATH` is visible only to Python processes, and the shell itself carries no project libraries. Node builds are unchanged (raw venv, per-derivation libs).
- **`R_LIBS_SITE` re-export handles empty output**: when `R` prints nothing, the shell no longer prepends a stray leading `:` to the variable, `R` stderr is silenced, and project/site init files (`--no-init-file --no-site-file`) no longer run on every shell entry.
- **`t demo` no longer writes into the current project**: the demo builds inside a fresh temporary directory under the caller's directory (so the project flake resolves) instead of writing `_pipeline/` state into wherever it was launched, and the caching narration no longer claims a cache hit unconditionally. The temp dir is removed on exit, including via the REPL handoff.

- **`sync_version.sh` bumps the extension offline**: a single `npm version` call updates both `package.json` and `package-lock.json` with no network access, so the two files cannot drift after a release.

- **Positron Python interpreter startup**: Project Python environments (`py-env` in generated `flake.nix`) are now wrapped with `LD_LIBRARY_PATH` containing C/C++ runtime libraries (`pkgs.stdenv.cc.cc.lib` and `pkgs.zlib`). This allows Positron's bundled language server and IPyKernel dependencies (specifically `pyzmq`, which requires `libstdc++.so.6`) to start up successfully when selecting the project Python interpreter on Linux.
- **Positron finds R packages**: Project shells export `R_LIBS_SITE`, so Positron lists and loads all `[r-dependencies]` packages through direnv even when it starts base R directly instead of the project wrapper. The development shell R environment also includes the `tlang` companion package, so `library(tlang)` works from the terminal.
- **UV Python nodes import numpy/pandas**: UV workspaces (`resolver = "uv"`) now provide system BLAS and Fortran libraries at run time, so `import numpy` no longer fails with a missing `libblas.so.3`. The libraries apply to UV nodes and shells only; `nixpkgs` Python nodes (such as `scipy` and `seaborn`) keep their own tested libraries.
- **`pipeline_copy()` no longer forces full rebuilds**: The default `pipeline-output/` directory is excluded from pipeline sources, so copying artifacts at the end of a pipeline does not change the source hash and does not invalidate the node cache on the next run.
- **Pipeline blocks respect local shadowing**: A variable assigned inside a node command block now resolves to the local binding instead of an outer variable with the same name.
- **Piped quotations stay quoted**: `to_expr(...) |> f()` now forwards the expression like a normal call instead of evaluating the quoted code a second time.
- **R git sources are Nix-safe**: Package names, URLs, revisions, and subdirectory paths from `tproject.toml` are escaped, so special characters cannot break generated flake evaluation.

## [0.55.3] - 2026-09-26

### New features

- **`renv+toml` R resolver (union mode)**: Set `[r-dependencies] resolver = "renv+toml"` to use the union of `renv.lock` and `tproject.toml`. Packages from either source satisfy `t check --env` and builds. A package missing from both suggests `t add R <pkg> && t update`. T never writes `renv.lock`.

### Changes

- **Strict `renv` resolver keeps `renv.lock` as single source**: A pipeline package missing from `renv.lock` is now an error with no auto fix. Update `renv.lock` by hand, then run `t update`, or switch to `renv+toml`. Caution: `renv+toml` ends single-source truth. Impure install commands (such as `R -e 'renv::install(...)'`) are never suggested.

## [0.55.2] - 2026-09-26

### Fixes

- **Pipelines with R Git packages build again**: R code that loads a package from Git — via `renv.lock` or via `brotools = { git = ..., rev = ... }` in `tproject.toml` — no longer stops `nix` evaluation with `attribute missing`. Git packages resolve from their Git source, not from `nixpkgs`.
- **`library(tlang)` needs no declaration**: R nodes that load the `tlang` companion package no longer trigger a missing-dependency prompt for `[r-dependencies]`. The companion comes from `tlang-r` automatically.
- **R discovery reads more calls, skips noise**: dependency prompts now cover `requireNamespace()` and `loadNamespace()` in addition to `library()`, `require()`, and `pkg::`. Names inside string literals and `#` comments cause no prompt.

## [0.55.1] - 2026-09-23

### New features

- **`tlang` Quarto extension highlights T code**: `{t}` chunks now render with syntax highlighting identical to R — pandoc short-class spans for HTML/EPUB, `\Tok` commands for PDF — inside themed `sourceCode` blocks. Ships with the `tlang` filter (extension v0.52.0, provisioned by `t update`); no document changes needed.
- **`right_join(x, y, by)`**: Keeps every row from the right-hand side (mirror of `left_join`). Join keys normalize integer `1` and float `1.0`, like other joins.
- **`cross_join(x, y)`**: Cartesian product of two DataFrames. Overlapping right column names gain a `_y` suffix.
- **`coalesce(...)`**: First non-NA value per position across Vectors or Lists of equal length.
- **`n_distinct(x, na_rm = false)`**: New `na_rm` flag excludes NA values from the count. Default `false` preserves old results.
- **`cor(..., method = "pearson" | "spearman")`**: New `method` argument. `"spearman"` ranks values (average ranks for ties) then computes Pearson on ranks. Weights with `"spearman"` raise an explicit error.
- **`str_squish(s)`**: Trims ends and collapses each run of inner whitespace to a single space. Vectorized.
- **`t_test()` new args**: `t_test(only = [], not = [], failfast = false, timeout = NA, verbose = false)` matches CLI `t test` flags. `verbose = true` prints per-file error details.

### Fixes

- **Positron R interpreter discovery**: Project R environments (`r-env` in generated `flake.nix`) now expose a Positron-visible R wrapper on Linux, so Positron lists the project R (with all `[r-dependencies]` packages) as an interpreter. Run `t update` to regenerate `flake.nix`, re-enter `nix develop`, then launch Positron from that shell.
- **`t fix` dry-run checks column text**: `Rename_column` dry-run probes the file for `$col` before reporting `Would_apply`. Absent columns report `skipped` with a note. Matches existing `Rename_node` and `Add_node_arg` probes.
- **`t_fix()` shows node argument**: `Add_node_arg` summary now shows node name and argument text.
- **Lockfile check suggests a command**: Missing `renv.lock` packages now carry a `Run_command` fix (`R -e 'renv::install("<pkg>")'`) instead of no fix.
- **Issue 527 needs no change**: Dependency inference already uses exact token match, not substring match. `include` paths do not create dependencies. Verified on `0.55.0` (behavior unchanged in `0.55.1`).
- **Stricter argument validation**: `n_distinct` propagates the `na_rm` type error instead of silently defaulting to `false`; `t_test` returns explicit `TypeError` for mistyped `failfast`/`timeout`/`verbose` flags instead of silently keeping defaults; `coalesce` keeps the first input's NA type when all inputs are NA at a position.
- **`t test` evaluates `src/` setup once per suite**: `run_test_file` used to re-evaluate every `src/*.t` file for each test file, so top-level side effects such as `build_pipeline()` ran N times and each file was billed for a full Nix build. The shared setup now runs once per `run_suite` call (per-test isolation is preserved — `Ast.Env` is immutable). Per-file durations and `--timeout` cover the test body only.
- **`pipeline_status(p)` health table**: Joins pipeline structure with the latest build log into one DataFrame (`name`, `runtime`, `status`, `duration`, `path`, `error`), failed nodes first. Status fields are NA before the first matching build.
- **Build failures show log tail**: Human (non-JSON) builds now print the last 15 lines of the failing node's captured output plus the `read_log(p.<node>)` command, instead of only `✖ <node> failed`.
- **`read_log` takes `p.node_name` only**: String (and Symbol) node names are now a `TypeError` naming the `p.node` form (issue 523).
- **`t check` human output gains locations**: Each line is prefixed with `file:line:column` when known; JSON output is unchanged.
- **`%history [text]`**: Optional case-insensitive substring filter over the whole history; bare `%history` still shows the last 50 entries.
- **Cache docs match code**: `pipeline-materialization.md` no longer claims `pipeline_gc` defaults to `dry_run = true` (the default is `false`); the all-cached build message points to `pipeline_cache_status(p)` and `pipeline_gc(p, dry_run = true)`.
- **Fix R builds on the 2026-09-23 snapshot**: upstream rewrote R's `generic-builder.nix` in `finalAttrs` style and now reads `attrs.pname` unconditionally. All three `buildRPackage` call sites (`tlang-r` in `flake.nix`, git R packages in generated project flakes and pipeline expressions) now set `pname`, fixing demo CI evaluation failures (`attribute 'pname' missing`).
- **Unknown `^formats` fail at validation, not at build**: serializer/deserializer strategies outside the known built-in set (and not backed by the node's `functions`) are a `TypeError` naming valid formats, with a `^arrow → ^ipc` hint for the 0.55.0 rename. Surfaces via `pipeline_validate`, the build path, and `t check`.
- **`t diff` explains changes**: changed nodes now carry `reasons` (`runtime`, `serializer`, `dependencies`, or `code-or-data`) and `affected` (newer-build reverse dependency closure) in human, JSON, and `diff_summary` output.
- **No more phantom dependencies from comments or strings**: `extract_identifiers` (pipeline dependency inference for `<{ }>` blocks) now skips `'...'`/`"..."` string literals and trailing `#` comments instead of only whole-line comments. A node name in `x <- f() # see the foo node` or `s <- "the foo node"` no longer wires a bogus edge (issue 527 follow-up; regression demo: `phantom_deps_t` in t_demos). Deliberate exception: `read_node("name")` literals are still collected, since the Quarto emitter rewrites them to store paths.
- **New projects ignore the R package fetch cache**: scaffolded `tproject.toml` projects now list `.t_r_pkg_cache/` in `.gitignore`, so `git add .` no longer stages the embedded git checkouts used for DESCRIPTION auto-detection (issue 524).
- **Generic R package discovery**: `t check --env` and pipeline builds now detect any R package from roxygen `@import`/`@importFrom` tags, `library()`/`require()` calls, and `pkg::` qualifiers — not just hardcoded `ggplot2`. Base packages are excluded. Discovery installs packages; code must still attach them (issue 473).

## [0.55.0] - 2026-08-11

### Breaking Changes

- **Arrow IPC serializer renamed `^arrow` → `^ipc`**: The Arrow IPC (Feather v2) format is now the `^ipc` serializer. `read_arrow()` / `write_arrow()` are renamed to `read_ipc()` / `write_ipc()`, and the strategy symbol `^arrow` is now `^ipc`. No alias is kept. Existing pipelines must update their node serializers/deserializers (`serializer = ^ipc`, `deserializer = ^ipc`) and call sites. The R runtime package stays `arrow`, and `^parquet` is a separate, supported strategy (R `arrow::write_parquet`, Python `pyarrow.parquet`, Julia `Parquet2.jl`).
- **Julia `^parquet` now uses `Parquet2.jl`**: The Julia emitter for the `^parquet` serializer switched from the legacy `Parquet.jl` package to the actively maintained pure-Julia `Parquet2.jl` (`Parquet2.writefile` / `Parquet2.readfile`). Projects that rely on `^parquet` with Julia nodes must update any manually declared `[jl-dependencies].packages` entry from `Parquet` to `Parquet2` (and re-run `t update`); `DataFrames` remains required.

### Language & Bug Fixes

- **`%name%` infix operators**: Any function can now be called infix with `%name%` syntax, R-style. For example `d %within% interval(start, end)` is equivalent to `%within%(d, interval(start, end))`. The lexer only treats `%name%` as an infix operator when a `%` is immediately followed by an identifier, so plain modulo (`a % b`) is unaffected.
- **Datetime rendering**: UTC and timezone-less `Datetime` values now render with a plain `Z` suffix (`Datetime(2024-01-15T09:30:00Z)`) instead of `Z[UTC]`. Named timezones render as `Datetime(2024-01-15T09:30:00[Europe/Lisbon])`.
- **UTF-8 string operations**: `str_nchar`, `str_substring`, `slice`, and `char_at` now operate on Unicode code points instead of raw bytes. Multi-byte characters are never split, and `str_substring(s, 0, str_nchar(s))` round-trips any string.
- **`days_in_month` validation**: `days_in_month(year, month)` now raises an explicit `ValueError` when `month` is outside `[1, 12]` instead of silently misbehaving.
- **`index_of` / `last_index_of` are character-indexed**: `index_of(s, needle)` and `last_index_of(s, needle)` now return character (Unicode code point) indices instead of raw byte offsets, so multi-byte characters count as one position. `last_index_of(s, "")` returns the character count.
- **`str_split` with empty separator splits on code points**: `str_split(s, "")` splits into individual Unicode code points rather than raw bytes, so multi-byte characters are never torn apart.
- **`str_pad` / `str_trunc` count characters**: widths are measured in characters rather than bytes, and truncation never splits a multi-byte character in half.
- **`drop_na` handles every column type**: date, datetime, dictionary, list, and NA columns now correctly contribute to missingness detection, so `drop_na` no longer silently keeps or drops rows on non-scalar data.
- **Joins normalize integer and float keys**: `left_join`, `inner_join`, `right_join`, `full_join`, `anti_join`, and `semi_join` treat integer `1` and float `1.0` as the same key, matching R's coercion-to-character semantics.
- **`distinct` is NaN-aware**: repeated `NaN` rows collapse to a single row, consistent with `n_distinct`.
- **`mode` uses typed keys and deterministic tie-breaking**: values of different types no longer collide (`mode([1, 1, "1"])` is `1`), and ties break by first occurrence in input order.
- **`to_lower` / `to_upper` are Unicode-aware**: case mapping uses the Unicode character database (`uucp`) instead of ASCII-only byte folding, so `to_upper("éàüç")` yields `"ÉÀÜÇ"` and `to_upper("ß")` yields `"SS"`. Mapping is deterministic and reproducible (no locale dependence).
- **Regex functions are UTF-8 aware**: `str_detect`, `str_extract`, `str_extract_all`, `str_count`, `str_replace`, `str_replace_first`, `str_split`, `str_lines`, and `str_words` now use PCRE2 in UTF-8 mode instead of byte-oriented `Str` regex. `.`, `[...]`, and anchors match code points rather than bytes (`str_count("héllo", ".")` is `5`), and `\p{...}` Unicode property classes are supported.
- **Nested verb calls inside NSE verbs evaluate correctly**: `mutate(select(df, $x), $z = $x * 2)`, `arrange(arrange(df, $x), $x)`, and `mutate(df, $y = select(other, $col))` now evaluate the nested call to a DataFrame instead of being wrapped into a row-lambda and rejected with a spurious `TypeError`. Previously these valid expressions failed with "Function `mutate` expects a DataFrame as first argument."
- **colcraft regex is UTF-8 aware**: the `matches` and `contains` selection helpers, `separate`, and `separate_rows` now use PCRE2 in UTF-8 mode instead of byte-oriented `Str` regex. `matches` supports `\p{...}` Unicode property classes (e.g. `select(df, matches("^\\p{L}+$"))`), and multibyte values flow through `separate` / `separate_rows` without being torn. `contains` now uses a literal substring test. Existing `Str.split` semantics (trailing empty tokens dropped, empty subject yields no rows) are preserved.
- **`str_extract_all` / `str_count` handle trailing zero-width matches**: patterns that can match the empty string at end-of-input (`a*`, `a?`, lookaheads, `$`-anchored assertions) no longer hang with unbounded memory growth. The trailing empty match is reported once and the scan terminates, matching R's `stringr` behavior.
- **`get()` raises KeyError for missing dict keys**: `get(dict, "key")` now performs a real lookup — returning the value for an existing key, the `default` (if given) for a missing one, and raising `KeyError: "Key \`missing\` not found in Dict."` when no default is supplied. Previously it silently returned the whole dict unchanged, masking typos. Unsupported `get(a, b)` pairs now raise an explicit `TypeError` instead of echoing back the first argument.
- **`get()` raises KeyError for missing pipeline nodes**: `get(pipeline, "node")` now raises `KeyError: "Node \`missing\` not found in Pipeline."` when the node does not exist instead of silently returning `NA`, matching `pipeline_node`. The 2-argument form decides existence by the declared node names, so a node whose value happens to be `NA` is not mistaken for a missing node. The 3-argument form (`get(pipeline, "missing", default)`) keeps its documented safe-retrieval semantics and returns the default on a missing node.
- **`get(pipeline, $node)` strips the leading `$`**: dollar-symbol node lookup now retrieves the node, matching the dict form of `get`. Previously `get(p, $a)` failed with the misleading `Node \`$a\` not found in Pipeline.` and the 3-argument form `get(p, $a, default)` silently returned the default even when node `a` existed.
- **`pipeline_node(p, $node)` accepts bare-word selectors**: a leading `$` in the node name is now stripped, so `pipeline_node(p, $a)` and `pipeline_node(p, "$a")` both retrieve node `a`, matching `get(p, $a)`. Previously the `$`-prefixed forms failed with `Node \`$a\` not found in Pipeline.`.
- **Factor-grouped aggregation follows level order**: `count`, `group_by` + `summarize`, and related verbs on factor (dictionary) columns now group by level string with R-compatible ordering — unused levels are dropped and `NA` factor values form an `NA` group. Previously grouping fell back to raw dictionary indices, which produced wrong groups for non-default level orders.
- **Pipeline node names cannot collide with builtin functions or runtime symbols**: declaring a node named after a builtin (e.g. `count`, `summary`, `source`, `n`) or a runtime symbol (e.g. `R`, `sh`, `default`) now fails immediately — structurally in `t check`, at pipeline construction, and in `rename_node` — with a clear `Node \`count\` is reserved: ...` message. Previously a node named `n` silently shadowed the builtin and broke dependency inference for cross-pipeline references.
- **`t fix` suggests renaming colliding node names**: the reserved-name error now carries a `Rename_node` suggested fix that appends `_node` to the colliding name (`count` → `count_node`). `t fix` / `t_fix()` applies it mechanically to the node's definition line. Downstream references to the node (`deps` entries, sibling expressions, or other nodes' raw code) cannot be rewritten safely at the text level, so the fix is refused — reported as skipped, file left untouched — whenever the old name appears elsewhere in the file; references must then be renamed manually. `t fix --dry-run` probes the file and reports a refused rename as skipped too (not would-apply), and a skipped rename prints a note naming the blocking line(s) (e.g. `Node \`count\` is still referenced on line 3 of …`). Confidence is `"medium"` for this reason.
- **`t fix` dry-run is accurate for `add_node_arg` too**: `t fix --dry-run` / `t_fix(dry_run = true)` now probes the file for `Add_node_arg` fixes the same way it already did for `Rename_node`: an argument-insertion fix whose node is no longer defined in the file is reported as skipped (with a note naming the missing node) instead of would-apply, matching what the real apply would do. Internally, `apply_fixes` no longer prints per-fix preview lines to stdout — previews are returned in `fix_result.dry_run_entries` and rendered by the caller — so `t_fix()`'s returned summary string is clean (no stray `Would apply:` lines leaking from a side effect).
- **`rewire` no longer silently ignores a bad `replace`**: `rewire(p, "node", replace = ...)` now raises an explicit error when `replace` is missing, is not a Dict or named List of node-name strings, or evaluates to an error. Previously a `list(...)` value (which is not a function in T) was swallowed into an empty replace map, making the call a silent no-op. Use the dict literal form: `rewire(p, "node", replace = [old: "new"])`.
- **`col_lens` List values spread elementwise over DataFrame rows**: `set(df, col_lens("c"), [10, 20])` now spreads the list elementwise across the new column, matching the existing `VVector` behavior. A list whose length equals `nrow(df)` assigns position-for-position; a shorter list recycles modulo; a single-element list broadcasts to all rows; and an empty list yields an `NA` column. Previously the raw List was written as a scalar string per row (e.g. `Vector["[10,20]", "[10,20]"]`).
- **Pipeline dependency inference no longer masked by shadowing block-local bindings**: a block-local assignment inside a T node command that happens to share a name with a sibling node (e.g. `{ src = src + 1; [out: src] }` where `src` is also a preceding node) now correctly records the sibling node as a dependency. Previously the locally-bound name was pre-registered before scanning the right-hand side's free variables, silently dropping the reference.
- **Dogfooding expanded to cover the `base` package and deepens propcraft self-tests**: `serialize`/`deserialize` round-trips are property-tested over generated Int/Float/Bool/String scalars (30 draws each), all five NA variants survive the round-trip, `t_write_json`/`t_read_json` round-trips cover the same scalar types, `is_na` identity holds for every generated non-NA scalar, and error-code/message/context/chain round-trips verify all 13 error codes. Additional propcraft self-tests exercise `prop_map_gen` chains, `prop_resize` nesting, `prop_gen_df` zero-row and single-cell edges, `prop_gen_one_of` with NA-inclusive value sets, triple-nested `prop_gen_choice`, all-NA column type correctness across Int/Float/Bool/String, `prop_for_all` n=1, block-evaluated error propagation, `prop_gen_df_from` factor-only and single-row schemas, and multi-seed `prop_gen_dict` invariants.
- **Dogfooding now covers the `testcraft` package**: `expect_equal` identity is verified over generated Int/Float/Bool/String scalars, DataFrames with injected NAs, Lists, and Vectors; `tolerance`-based Float comparisons correctly pass and fail; `expect_nrow`/`expect_ncol`/`expect_length` dimension identity holds over generated DataFrames and Vectors; `expect_true`/`expect_false` are correct with NA-hold semantics; `expect_between` catches out-of-range values; `expect_set_equal` is order-independent; `expect_unique` passes on all-unique generated vectors; `expect_no_na` detects NA-bearing DataFrames; `expect_str_contains` holds identity; `expect_fields` correctly matches generated Dict keys; `expect_in`/`expect_match`/`expect_summary` are exercised.

### Propcraft — Property-Based Testing

- **New `propcraft` package**: Property-based testing primitives for hardening T's standard library and user packages. Instead of hand-writing fixed cases, state an invariant and `prop_for_all` checks it over many generated inputs, reporting a deterministic shrunk counterexample on failure.
- **`prop_for_all(gen, property, n = 100, max_counterexamples = 1, shrink = true)`**: Draws `n` values from a generator spec and evaluates the property on each. The property may return a `Bool`, an `Expect` value, or an `Error`. Returns an `Expect` value, so `assert(prop_for_all(...))` works directly inside `t test` files. `max_counterexamples = k` collects up to `k` distinct failing inputs (each shrunk) and reports them as numbered blocks.
- **Generator specs** are inspectable structured Dicts (not closures): `prop_gen_int`, `prop_gen_int_range`, `prop_gen_float_range`, `prop_gen_bool`, `prop_gen_string_from`, `prop_gen_choice`, `prop_gen_frequency`, `prop_gen_vector`, `prop_gen_list`, `prop_gen_factor`, `prop_gen_one_of`, `prop_gen_date_range`, `prop_gen_df`, `prop_gen_between`, `prop_gen_dict`, and `prop_gen_ymd`.
- **`prop_gen_df_from(df, nrows = 30, na_prob = 0.1)`**: Derives a DataFrame generator from a real sample — Int/Float bounds from observed min/max, Strings from observed distinct values, Factors keep their levels, Dates/Datetimes keep their observed range and timezone. Empty frames, NA-only columns, and unsupported column types raise explicit errors.
- **`prop_gen_fn(fn)`**: Wraps any callable as a generator; each draw calls `fn(size)` with the current generation size.
- **`prop_stats(gen, n = 100)`**: Probes a generator (size ramp 1..n) and returns `n_runs`, `n_errors`, `value_types`, `nested_sizes`, and `elapsed_ms` — handy for sanity-checking derived and custom generators.
- **`prop_gen_df` with typed NA injection**: `prop_gen_df(columns, nrows = 30, na_prob = 0.1)` generates DataFrames and injects typed `NA` values (`NAInt`/`NAFloat`/`NABool`/`NAString`) into columns according to `na_prob` — the fastest way to catch data verbs that silently corrupt or drop rows on missing input. Leaf scalar columns draw through a batched fast path, so 1000-row frames generate in milliseconds.
- **Combinators**: `prop_map_gen(source, fn)`, `prop_such_that(source, pred, max_tries = 100)`, and `prop_resize(source, n)`.
- **Reproducible by default**: All draws use the shared seeded RNG. `set_seed(n)` before a run reproduces the exact same values and counterexample on any machine, every run.
- **`with_seed(seed, thunk)`**: New base-package function that seeds the RNG for a single expression and restores the previous state afterwards — exception-safe and nestable. Scope determinism to one `prop_for_all` or one `sample` without perturbing surrounding random draws.
- **Deterministic shrinking**: On failure, ints/strings/lists/vectors shrink toward minimal failing inputs; DataFrames shrink by halving rows down to the empty frame and then minimizing cells to canonical values per column type. Shrinking only affects the reported message, never whether a run passes.
- **Date/datetime columns shrink within their declared domain**: `prop_gen_df` and `prop_gen_dict` cells from `ymd_range` / `date_range` columns canonicalize to the generator's `start_day` / `start_micros` floor instead of the Unix epoch, so counterexamples stay inside the range you declared. This matches the existing behavior for `prop_gen_between` integer columns.
- **`prop_gen_between(min, max)`**: Bounded integer generator with in-domain shrinking. For properties that have a natural lower bound, counterexamples shrink toward the lower bound rather than toward 0. Inside `prop_gen_df`, between-column cells canonicalize to `VInt min` so the shrinker minimizes within range.
- **`prop_show_spec(spec)`**: Render any generator spec back to valid T source. The rendered output rebuilds a behaviorally equivalent generator (identical draws under the same seed). Closure-based generators produce an explicit error.
- **`prop_named(name, property)` + `prop_test(named, gen, ...)`**: Named properties as plain immutable Dicts — no global registry. Define a property once (`m = prop_named("mutate_preserves_nrow", \(df) ...)`) and test it against multiple generators. Failure reports prefix the property name (`STOP(Property mutate_preserves_nrow failed...)`).
- **`shrink_verify = true` opt-in**: Exhaustive shrink re-verification. By default, per-level shrink candidates are capped at 32 for performance. When `shrink_verify = true`, every candidate at the fixpoint is re-checked uncapped, guaranteeing the reported counterexample is truly minimal.
- **`prop_gen_dict(columns, na_prob = 0.1)`**: Dict generator — produces a Dict with one value per column. Shares the column-spec format and leaf batched fast path as `prop_gen_df`. Between-column cells within dicts shrink toward their column's lower bound.
- **Shrinker propagation**: `between` shrink strategies now propagate through composite generators (`list`, `vector`, `choice`, `frequency`). Nested `prop_gen_between` values inside composites shrink toward their lower bound rather than toward 0.
- **Dogfooding expanded**: Property tests now cover the `math`, `strcraft`, and `core` packages with invariants for arithmetic identities, string round-trips, idempotence, and functional primitives. New cookbook guide (`docs/property-testing-cookbook.md`) documents reusable property-test patterns.
- **`prop_gen_ymd(min_year, max_year)`**: Calendar-day date generator — draws a `Date` uniformly across every day in the inclusive year range (February 29th at its real frequency). Counterexamples shrink toward `Date(min_year-01-01)`, keeping shrinks inside the date domain.
- **In-domain date shrinking**: `Date`/`Datetime` values now shrink within their domain — `ymd_range` toward the year-span floor, `date_range` toward the start bound (micros 0 + preserved timezone for datetimes), and bare date cells inside `prop_gen_df` toward the epoch (1970-01-01 / micros 0).
- **Chrono dogfooding**: Property tests now cover the `chrono` package — date-bound invariants (`day`, `month`, `quarter`, `semester`, `yday`, `isoweek`, `wday`, leap-year consistency), round-trips (`format_date`/`parse_date`, `ymd`, period arithmetic), `%within%` intervals, datetime components, and NA-hardening of `mutate`/`arrange` over date columns.
- **Dogfooding expanded further**: Property tests now also cover the `stats` package (mode membership over typed/mixed vectors, `sd`/`var` consistency, constant-vector degeneracy, mean/quantile/min-max bounds, `range`/`fivenum` endpoints, `cor`/`cov` symmetry and range, `iqr` non-negativity), multibyte UTF-8 invariants for `strcraft` (`split`/`pad`/`trunc`/`repeat` round-trips and case-mapping idempotence over accented generators), `colcraft`/`stats` DataFrame verbs (`arrange` idempotence, `mutate`-then-`select`, `drop_na` subsets on date/NaN columns, `distinct` bounds), plus integer-domain `math` and list-domain `core` invariants. These properties are tight enough to have surfaced the UTF-8 case-mapping, byte-based regex, and nested-NSE-call bugs fixed above.
- **Wide integer ranges no longer crash**: `prop_gen_int_range` / `prop_gen_between` now work for spans of 2^30 and wider (e.g. the full 32-bit integer range) instead of raising an internal RNG error.
- **Internal errors no longer crash a run**: an unexpected exception from a builtin now surfaces as a `RuntimeError` diagnostic instead of terminating the process.
- **Shrinking no longer crashes on function values**: counterexamples containing closures (e.g. `[v, \(x) x]`) shrink cleanly instead of aborting the shrinker.
- **`prop_gen_one_of` shrinks inside its declared values**: counterexamples stay within the generator's domain, shrinking toward earlier values with the first value treated as minimal.
- **Mapping errors are surfaced**: an `Error` returned by a `prop_map_gen` / `prop_gen_fn` mapping now fails the run instead of being silently treated as a drawn value.
- **Datetime shrinking no longer overflows**: wide or very negative `Datetime` counterexamples shrink correctly instead of overflowing a 32-bit intermediate.

## [0.54.3] - 2026-08-01

### Pipeline Validation Fixes

- **`text` is now treated as format-agnostic raw bytes in serializer checks**:
  shell nodes (runtime `sh`) and `capture = "stdout"` nodes may consume any
  producer format through `$T_INPUT_<dep>` without a "serializer coherence
  error", and typed nodes may read a shell node's raw text output with an
  explicit deserializer (e.g. `deserializer = [node: ^csv]`). Previously,
  valid pipelines combining a shell node with a `^json`/`^csv` producer (or a
  typed consumer reading a shell node's output) were wrongly rejected by
  `build_pipeline`, `populate_pipeline`, `pipeline_validate`, and `t check`.
  A shell node with multiple dependencies also no longer trips the
  "single deserializer strategy" check.

### Pipeline Global Options — Pure Function

- **`set_pipeline_global_options(pipeline, ...)`** replaces the
  old side-effecting `pipeline_options()`. Returns a new pipeline with defaults
  merged into every node; the original pipeline is never mutated and no global
  state is used. Composes naturally with pipeline transforms and the pipe operator.
  Duplicate runtime keys in the `functions` dict concatenate all values
  (e.g. `[rn: "a.R", rn: "b.R"]` includes both files).
- **Nine additional global options** beyond `functions`/`include`: `env_vars`, `args`,
  and `shell_args` prepend global values before per-node values (per-node dict keys win);
  `serializer`, `deserializer`, `shell`, and `flake` override every node's per-node value
  entirely (`serializer`/`deserializer` accept `^`-prefixed names such as `^json`);
  `dependencies` prepends explicit dependencies before per-node `deps`;
  and `noop = true` forces every node to no-op while `noop = false` leaves per-node
  noop settings untouched.
- **Scoped merging (`runtimes`, `nodes`)**: Restrict the merge to a subset of nodes.
  `runtimes = ["rn"]` targets R nodes; `nodes = ["n1"]` targets exact node names; when
  both are given the target is their union. Omitted scoping arguments target all nodes,
  while an explicitly empty list (`nodes = []`) targets none. An unmatched runtime or an
  unknown node name raises an explicit `TypeError` instead of silently changing nothing.
- **`pipeline_node_options(pipeline, node)` read-back**: Returns a Dict of a node's fully
  resolved configuration (runtime, serializer/deserializer, noop, deps, depth, functions,
  include, env_vars, args, shell, shell_args, flake) after any global-options merges.
  What you merge in with `set_pipeline_global_options`, you can read back out.
- **Global `dependencies` are now visible to the build DAG**: In addition to
  `p_explicit_deps`, `set_pipeline_global_options` now writes globally-injected
  dependencies into `p_deps` so they participate in build ordering, depth computation,
  `pipeline_validate`/`pipeline_cycles` cycle detection, and `pipeline_to_frame`
  read-back. Self-references (a node depending on itself via global deps) are filtered
  out to prevent false cycles.

### Node Config Provenance (`explain` + `pipeline_node_options`)

- **`pipeline_config_to_frame(p)`**: New tabular config read-back. Produces a DataFrame
  with one row per node covering resolved config values (serializer,
  deserializer, noop, shell, flake), per-field provenance (scalar source markers +
  global/node count columns for lists), and identity columns (name, runtime, depth,
  command_type). Complements `pipeline_node_options` (Dict detail) with queryable
  DataFrame-wide overview — e.g., "filter on `prov_serializer == \"global\"` to find
  every node whose serializer came from global options."
- **Expanded `mutate_node` field coverage**: Now supports `functions`, `include`,
  `env_vars`, `args`, `shell`, `shell_args`, and `flake` in addition to the existing
  `noop`/`serializer`/`deserializer`/`runtime`/`deps`. All new fields participate in
  provenance tracking so `pipeline_node_options` correctly shows them as `"node"`-sourced
  after mutation. Pass `NA` to clear an optional or list field.

- **`explain(p.node)` shows source provenance**: The `config` section of `explain()`
  output for a computed node now distinguishes which settings came from global
  pipeline options versus the node itself. `pipeline_node_options(p, node)` includes a
  machine-readable `provenance` key (`{ global: [...], node: [...] }` groups for
  mergeable lists; `"global"`/`"node"` markers for scalar overrides), so tooling can
  audit where every setting originated.
- **`pipeline_node_options` provenance key**: Mergeable options (`functions`, `include`,
  `shell_args`, `dependencies`) report both `global` and `node` contributions; scalar
  overrides (`serializer`, `deserializer`, `shell`, `flake`, `noop`) report which source
  won; unset scalars are `NA`.

### Pipeline Structural Validation — Shared Validator

- **`pipeline_validate(p)` reports all structural errors**: New shared validator
  (`pipeline_validation.ml`) backs `populate_pipeline`/`build_pipeline`, the eval-time
  cross-runtime guard, `pipeline_validate`/`pipeline_assert`, and `t check` tier 1.
  Checks now include missing function/include/script files, unknown runtimes (known set:
  `T`, `R`, `Python`, `Julia`, `Quarto`, `sh`, `fetchurl`), missing dependencies, cycles,
  cross-runtime deserializer gaps, serializer/deserializer format coherence across
  dependency edges, multiple dependencies with a single deserializer strategy, and
  `^bin` serializers on non-`fetchurl` nodes.
- **`t check` tier 1 surfaces structural errors**: `t check <file.t>` (no Nix needed)
  now reports these as structured `file_error`/`type_error`/`structural_error`
  diagnostics with a non-zero exit code, matching the build path's guarantees.
- **`pipeline_assert(p)` throws the first error** and returns the pipeline unchanged
  when valid, for guard-style use in pipeline chains.

## [0.54.2] - 2026-07-29

### `testcraft` — Testing Package

- **40 `expect_*` functions**: First-class assertion primitives for T tests. Returns `VExpect` values (`Expect_pass`, `Expect_stop`, `Expect_hold`) that integrate with `assert()`. Covers equality (`expect_equal`), comparison (`expect_lt`, `expect_gt`, `expect_lte`, `expect_gte`), type checks (`expect_type`, `expect_true`, `expect_false`, `expect_truthy`, `expect_falsy`), error handling (`expect_error`), collections (`expect_length`, `expect_nrow`, `expect_ncol`, `expect_colnames`, `expect_has_colnames`, `expect_unique`, `expect_fields`, `expect_in`, `expect_no_na`, `expect_empty`, `expect_summary`), pipelines (`expect_pipeline`, `expect_nodes`, `expect_dependency`, `expect_runtime`, `expect_serializer`, `expect_deserializer`, `expect_noop`, `expect_computed`, `expect_has_pattern`), diagnostics (`expect_warning`), datasets (`expect_column_types`, `expect_values`, `expect_range`, `expect_table_equal`), and string/comparison (`expect_between`, `expect_match`, `expect_str_contains`, `expect_set_equal`).
- **`check()` builtin**: Inline assertion wrapper that prints `true` on success and preserves `VError` on failure, suitable for pipeline node commands.
- **Recursive VDict comparison**: `expect_equal` performs order-insensitive, deep structural comparison of Dicts with nested crash safety.
- **Three-tier Expect system**: `Expect_pass` (comparison succeeded), `Expect_stop msg` (failed with diagnostic), `Expect_hold msg` (NA involved, cannot determine). `assert()` passes on `Expect_pass`, raises `AssertionError` with the diagnostic message on `Expect_stop`/`Expect_hold`.

### `t test` — Test Runner Enhancements

- **Agentic test output (`t test --json`)**: Structured JSON output (schema version 1) with per-file `status`, `duration_ms`, and `error` fields, designed for agent tooling and CI automation.
- **`t_test()` returns a DataFrame**: The REPL function now returns a DataFrame with columns `file`, `status`, `duration_ms`, and `error` instead of printing pass/fail text. Use `t_test() |> filter($status == "failed")` for programmatic inspection.
- **Test filtering (`--only`, `--not`)**: Run a subset of tests by substring matching. `--only "stats"` runs only tests whose path contains "stats". Multiple `--only` flags use OR semantics. `--not "slow"` excludes tests matching "slow".
- **JUnit XML output (`--format junit`)**: Machine-readable test output for CI/CD pipelines. Use `--format junit` or combine with `--json` for JSON output.
- **`.tignore` support**: Create `tests/.tignore` to automatically exclude test files. One pattern per line, `#` comments, blank lines ignored.
- **Backward-compatible `--json`**: `--json` continues to work as shorthand for `--format json`.
- **`--failfast`**: Stop running tests after the first failure.
- **`--list`**: List discovered test files without running them. Respects `--only` and `--not` filters.
- **`--timeout SECONDS`**: Mark any test exceeding SECONDS as failed. Does not interrupt execution — the test runs to completion but is reported as a timeout failure.
- **`--coverage`**: Clean old `.coverage` files, run tests, then generate a Bisect_ppx coverage summary. Requires a coverage-instrumented build (`nix build .#t-coverage`).
- **`t_test()` filtering**: `t_test(only = ["arithmetic"])` and `t_test(not = ["slow"])` for programmatic filtering from the REPL.
- **Test pipeline auto-evaluation**: `t test` now auto-evaluates pipeline definitions in test files and reports node failures inline.
- **Expanded test discovery**: Matches `test_*.t` pattern in addition to `test-*.t` and `*_test.t`.

### Bug Fixes

- **`t test --coverage` target directory fix**: Coverage cleaning and discovery now check both the project directory and the current working directory for `.coverage` files.

## [0.54.1] - 2026-07-20

### Type System: Annotations and Inference

- **Type annotation checking**: `t check` now compares type annotations (`x: Int = expr`) against inferred types and emits `Warning` diagnostics for mismatches. Works via the CLI `t check` and the REPL `t_check()` function.
- **TArrow type**: Function types can be expressed as `(Int, String) -> Bool`. Parsed, typechecked, and used for lambda signature validation.
- **Expression-level type inference**: `infer_type` now covers `BinOp`, `UnOp`, `IfElse`, `Match`, `ListLit`, `DotAccess`, and `Lambda` return types. Division always infers `Float`; comparison operators infer `Bool`.
- **Pipeline type propagation**: `mutate` infers new column types from expressions; `select` narrows DataFrame columns to the selected set; `filter`, `arrange`, `group_by`, `ungroup` pass through the base DataFrame type.
- **`types_compatible`**: Asymmetric numeric matching — `Int` is compatible with `Float` (relaxed widening), but not vice versa. `Any` matches everything. `TArrow` compares structurally.

### `t check` CLI & Structured Diagnostics Protocol

- **Tier 1 CLI (`t check <file>`)**: Structural pipeline validation without triggering Nix builds. Catches parse errors, DAG cycles, dangling node references, arity errors, and built-in name resolution. Exit codes: 0=clean, 1=wire error, 2=schema error, 3=env error.
- **Tier 2 Schema Validation (`t check --schema`)**: Static column-name and type propagation through the pipeline DAG. Validates column references against inferred upstream schemas and reports type mismatches with suggested fixes.
- **Structured JSON Diagnostics (`--json`)**: Machine-readable output for all tiers, with `schema_version`, `status`, `phase`, `tier`, and per-diagnostic `error_class` (stable enum), `severity`, `expected`, `actual`, `caused_by`, and `suggested_fix` fields. **Breaking change:** `file` and `span` (with `start` and `end`) are now nested inside the `node` sub-object. Designed for agent tooling.
- **Dynamic confidence levels**: Every `suggested_fix` now carries a `confidence` field (`"high"`, `"medium"`, `"low"`) computed from diagnostic context. `Rename_column` and `Suggest_identifier` scale with edit distance and uniqueness. `Add_node_arg` is always `"medium"`, `Run_command` always `"low"`.
- **`t_check(file, json, schema, env)` REPL function**: Invoke `t check` from within a T session.

### `t explain` — Node Introspection

- **`t explain --node <pipeline>.t:<node_id>`**: Prints a human-readable summary of a pipeline node's inputs, outputs, language, and dependencies. Supports `--json` for machine-readable output (YAML front matter style with `node_id`, `language`, `inputs`, `outputs`, `dependencies`, and `command`).

### `t add` — Package & Tool Management CLI

- **`t add <runtime> <package>`**: Adds a dependency to `tproject.toml` from the command line. Supports `R`, `Python`, `T`, `Julia`, and `Quarto` runtimes. Example: `t add R dplyr`, `t add Python quarto`.

### REPL Enhancements

- **`--json` flag for expression mode**: `t run --json --expr 'expr'` now correctly enables NDJSON streaming output, matching the behavior of file-mode execution.

### `t diff` — Content-Addressed Output Diffing

- **`t diff <file>`**: Compares two builds of a pipeline using per-node Nix content hashes without loading artifacts. Reports each node as `unchanged`, `changed`, `added`, `removed`, or `errored`.
- **`t_diff(file, json, log_a, log_b)` REPL function**: Invoke `t diff` from within a T session.
- **`diff_summary(p)`**: Returns a DataFrame of per-node diff status for the two most recent builds.

### `t fix` — Mechanical Suggested-Fix Application

- **`t fix <file>`**: Runs `t check --schema`, extracts diagnostics with `suggested_fix`, and applies them mechanically. Supports `Rename_column` (replaces `$old` with `$new` in column references), `Add_node_arg` (inserts missing arguments into node definitions), and `Rename_node` (renames a colliding node name; skipped when the node is referenced elsewhere in the file).
- **`t_fix(file, dry_run)` REPL function**: Invoke `t fix` from within a T session.
- **Word-boundary-safe rename**: Column renames only affect `$col` and `` $`col` `` forms, avoiding corruption of identifiers like `valid` when renaming `id`.
- **`target_node` on `suggested_fix`**: `Rename_column` and `Add_node_arg` fixes now include a `target_node` field indicating which pipeline node the fix applies to.
- **Cross-runtime deserializer suggestion**: When a node depends on a node from a different runtime but has no explicit `deserializer`, `t check` now suggests adding `deserializer = ^csv` via an `Add_node_arg` fix.
- **`fetchurl` serializer parameter**: `fetchurl()` now accepts a `serializer` argument for pipeline mode, allowing explicit control over the download format (e.g., `serializer = ^text`).

### `t check` Environment Validation

- **Nix Evaluability Check**: `t check --env` now also generates `pipeline.nix` and `dag.json` and validates them via `nix-instantiate --eval`. This catches Nix expression errors (bad references, type mismatches) before a full build.
- **Git-Sourced Lockfile Packages**: `check_lockfile_consistency` now includes packages resolved via GitHub/GitLab entries in `renv.lock`, preventing false-positive `missing_from_lockfile` diagnostics.
- **Watch Mode (`--watch`)**: `t check --watch` runs immediately, then polls the input file for changes and re-runs the check on every modification. Can be combined with `--schema` and `--env`.

### Nix Installation Documentation

- **Comprehensive Nix installation guide** (`docs/nix-installation.md`): Platform-specific instructions for Linux, macOS, NixOS, and WSL2. Includes Determinate Systems installer, manual configuration for existing Nix installs, and Docker container setup.
- **NixOS configuration**: Full `configuration.nix` snippets for trusted users, binary cache, and flakes.
- **Binary cache setup**: Instructions for configuring the `rstats-on-nix` Cachix cache on NixOS and non-NixOS systems.

### `t run --json` — Streaming NDJSON Build Diagnostics

- **Streaming NDJSON output**: `t run --json` emits newline-delimited JSON events to stdout as the pipeline builds, enabling agents to react to the first failing node without waiting for the entire DAG. Events: `run_started` (DAG manifest), `node_failed` (error + inline log tail), `node_skipped` (propagation), `run_finished` (terminal summary with `root_causes`).
- **Per-node build log capture**: Build logs are now captured to `_pipeline/logs/<node>.log` during execution, eliminating dependence on `nix log <drv>` after the fact. The `node_failed` event includes the last 200 lines of the log inline.
- **`run_started` DAG manifest**: The first NDJSON line carries the full pipeline DAG (node IDs, languages, dependencies) so consumers can reason about root causes while the stream is still open.
- **`root_causes` at `run_finished`**: Root cause computation is deferred to the terminal event, where the full picture is known. No provisional guesses on `node_failed` events.
- **Exit codes unchanged**: 0=clean, 1=wire error, 2=schema error, 3=env/build error — independent of `--json`.
- **Improved error classification and logs**: `node_failed` events classify error details in real-time using in-memory log buffers without blocking the execution stream. Captured log tails for stderr-detected errors are now complete and include the exact failure details.
- **De-duplication of events**: Multiple `node_failed` events for the same failing node are prevented during streaming.
- **Cached node completions**: Cached nodes receive `node_completed` events at the end of the build, ensuring that all successful nodes are represented.
- **Breaking schema change to `succeeded` count**: The `succeeded` field in `run_finished` now correctly represents the number of completed nodes built from scratch, and no longer double-counts `cached` nodes.

### REPL %magic Commands

- **`%history`**: Display REPL session history with line numbers.
- **`%save [filename]`**: Save session transcript to a file.
- **`%reset`**: Clear all variables from the session.
- **`%who [pattern]`**: List defined variables with optional fuzzy name matching.
- **`%objects [pattern]`**: List defined variables with type information and optional fuzzy matching.
- **`%magic`**: List all available magic commands.

### DataFrames

- **`write_parquet(data, path)`**: Write a DataFrame to a Parquet file via Arrow.

## [0.54.0] - 2026-07-08

### Pipeline & Diagnostics

- **SoftFailed Node Classification**: Fixed `diagnostics.summary` not counting soft-failed nodes that carry captured errors. Previously the `SoftFailed` error class was overwritten with the raw error code string during log parsing, making those nodes invisible to diagnostics. The original `VError` class is now preserved correctly.
- **No-op Cached Build Tracking**: Fixed build log tracking for fully cached builds. Building a pipeline when all nodes are cached now correctly writes the build log, preventing downstream failures when querying build diagnostics or artifacts.
- **Cold-Start Build Warning**: Added a plain-text warning during pipeline builds using per-node flakes or UV workspaces to alert the user of one-time compilation/download costs. The warning is shown at most once per REPL session to prevent noise.

### Code Safety & Runtime Robustness

- **Agent Skill Scaffolding**: `t init --project` now copies agent skill files (SKILL.md templates) into `.claude/skills/` and `.opencode/` directories, providing ready-to-use AI agent context for new projects.
- **Scientific Float Notation Support**: Parser and lexer now support standard scientific notation for floating-point literals (e.g. `1e-5`, `3.14e+2`, `2.7E-3`).
- **String Escape Sequence Validation**: The string parser now validates escape sequences at parse time, throwing a clear syntax error for invalid or unrecognized escape sequences.
- **Hex Byte Escape (`\xHH`)**: String literals now support `\x` followed by exactly two hexadecimal digits (e.g. `"\x48\x69"` → `"Hi"`), enabling embedding of arbitrary byte sequences.
- **Precision Floating-Point Calculations**: Replaced polymorphic comparisons with epsilon-based tolerance checks (`Float.abs v < 1e-15`) and `Float.compare` in statistical packages (e.g., `mean`, `sd`, `lm`), eliminating silent precision corruption.
- **Safe Vector & List Slicing**: Added strict bounds checking for all list and vector index operations, preventing silent errors or partial function failures.
- **Detailed Package Manager Error Diagnostics**: Upgraded remote repository check (`git ls-remote`) and dependency upgrade error handling to report specific system warnings and write failures rather than generic error messages.


### Per-Node Flake Replacement

- **`flake` named argument for pipeline nodes**: `node()`, `rn()`, `pyn()`, `jln()`, `qn()`, `shn()` and their shorthand variants now accept an optional `flake` parameter to specify a custom Nix flake for that node's build environment.
- **Selective replacement with fallback**: Each runtime component is resolved independently from the custom flake when available, otherwise falls back to the project-level binding. This allows flakes that provide only R infrastructure (e.g. `jbedo/rshells`) to coexist with T's project-level serialization infrastructure.
- **Supported flake references**: `github:owner/repo`, `gitlab:owner/repo`, `sourcehut:owner/repo`, `path:/abs/path`, and `path:../relative/path`.
- **Backward compatible**: Nodes without a `flake` argument are unchanged — project-level environment bindings are aliased so existing pipelines require no modifications.
- **Automatic Serializer Package Injection**: R and Python serializer packages (e.g., `jsonlite`, `arrow`, `deepdiff`, etc.) are now automatically injected into both project-level and per-node flake environments at build time, so users no longer need to explicitly list them in `tproject.toml`.
- **Isolated Environment for Per-Node Python Flakes**: Node environments with a custom flake now cleanly isolate Python dependencies. They use the flake's Nixpkgs (falling back from the project's Python version to `python3` if not found) and receive only the automatically-injected serializer packages, ignoring the project's own package list or UV workspace.
- **`debug_node()` Environment Isolation**: Fixed parent environment variables (like `PYTHONPATH` or Nix-develop variables) leaking into `debug_node()` subshells when debugging nodes with custom flakes. Subshells now run with clean, isolated environments containing only essential Nix, dynamic linker, locale, proxy, and terminal settings. Surfaced warnings to `stderr` if the flake environment fails to load.

### Optional UV/uv2nix Python Environments

- **UV resolver opt-in**: Projects can set `[py-dependencies].resolver = "uv"` and point `workspace` at a locked UV project directory (default `"python"`). When enabled, Python dependencies are declared in `pyproject.toml` and locked via `uv.lock` instead of `[py-dependencies].packages`.
- **uv2nix flake integration**: Running `t update` generates uv2nix/pyproject.nix flake inputs (`pyproject-nix`, `uv2nix`, `pyproject-build-systems`) and builds the Python environment as a Nix virtual environment via `pySet.mkVirtualEnv`, avoiding mixed dependency resolution between nixpkgs and PyPI.
- **Pipeline runtime support**: The pipeline Nix emitter reads `pyResolver` from `tproject.toml` at build time and emits the corresponding uv2nix environment (or falls back to the nixpkgs `withPackages` path). Python pipeline nodes work unchanged regardless of resolver choice.
- **Validation**: Setting `resolver = "uv"` and `packages` simultaneously is rejected with a clear error. Only `"nixpkgs"` and `"uv"` are valid resolver values.
- **Pinned `uv2nix` Commit**: Pinned the default `uv2nix` input URL to a specific, reproducible git commit hash (`102cb1ffb47c9f722633e947137f578874ea34cd`) via a compile-time constant rather than using a floating branch reference.

### R Dependency Management — renv.lock Resolver & Git Packages

- **renv.lock resolver**: Projects can set `[r-dependencies].resolver = "renv"` to auto-discover R dependencies from `renv.lock`. CRAN packages from `Repository`/`Bioconductor` entries are mapped to `pkgs.rPackages.*`, and GitHub/GitLab packages are fetched via `builtins.fetchGit` using `RemoteHost`, `RemoteUsername`, `RemoteRepo`, and `RemoteSha` fields.
- **Remote field resolution**: The `Remotes` field in renv.lock entries is parsed — `user/repo` strings are matched against packages in the lock file and injected as `buildInputs` of the declaring git package. Supported remote hosts: `api.github.com` and `gitlab.com`. Other sources produce a warning and are skipped. Base R packages (`R`, `methods`, `stats`, etc.) are automatically filtered out.
- **Git R packages in tproject.toml**: R packages from remote Git repositories can be declared directly in `[r-dependencies]` (e.g., `my_pkg = { git = "https://...", rev = "full-sha" }`) and are merged with renv-discovered git packages when using the renv resolver.
- **Pipeline runtime support**: The pipeline Nix emitter reads `r_renv_cran_pkgs` and `r_git_pkgs` at build time, generating the appropriate Nix expressions for renv-discovered CRAN packages alongside the traditional `rPackagesList` in every R environment (`mkNodeEnv` and `projectREnv`).
- **Dependency analysis integration**: When `resolver = "renv"` is set, the dependency checker merges renv.lock CRAN packages into the analysis so requirement checks pass without an explicit `packages` list in `tproject.toml`.

### Reproducible URL Downloading

- **`fetchurl(url, sha256, output, dest)`**: Downloads a file from a URL with reproducibility guarantees. In REPL mode, uses `curl` to download (optional `output`/`dest` for the save path). In pipeline mode, generates a `builtins.fetchurl` Nix derivation with the required `sha256` hash for content-addressable caching. The downloaded artifact is accessible at `p.node_name.path` after building.
- **`prefetch(url)`**: Downloads a URL and returns its SHA-256 hash, usable as the `sha256` argument to `fetchurl`. Enables a two-step workflow: compute the hash upfront, then pin it in a pipeline for reproducible builds.

## [0.53.3] - 2026-06-26

### Toolchain & CI Updates

- **Nixpkgs Snapshot & Package Updates**: Updated the `rstats-on-nix/nixpkgs` snapshot date in `RSTATS-NIX-DATE` to `2026-06-22` along with the corresponding hash updates in `flake.nix`. Added fixes to the `rstats-on-nix/nixpkgs` fork to permanently disable checks for `django`, `twisted`, `sh`, `fsspec`, `pyogrio`, and `httpcore` directly in their derivations (preventing build failures on `aarch64-darwin` and during source compilation), and integrated the upstream `air-formatter` package patch for `cargoBuildFlags` compatibility. This allowed the local python package overrides in `flake.nix` to be cleaned up.
- **Quarto Patch & Compatibility**: Integrated the Quarto patch (fixing pandoc compatibility and syntax-highlighting replacement issues) directly into the upstream `rstats-on-nix/nixpkgs` fork, allowing the local `postPatch` overrides in `flake.nix` to be simplified.
- **CI Enhancements**: Added `.github/workflows/test-build.yml` for manual matrix builds and adopted the `wimpysworld/nothing-but-nix` GitHub Action to optimize disk space usage during CI runs.

### Reproducible Random Sampling

- **`set_seed(seed)`**: Initialize the global RNG for reproducible random draws.
- **`sample(x, n = 1, replace = false)`**: Randomly sample elements from a Vector or List, with or without replacement.
- **`slice_sample(data, n = 1, replace = false)`**: Randomly sample rows from a DataFrame, with or without replacement.
- All three functions share a common global RNG state; `set_seed()` guarantees identical output across runs.

### Quantile Functions (Inverse CDFs)

- **`qnorm(p, mean = 0, sd = 1)`**: Normal distribution quantile (inverse CDF), using Acklam's algorithm.
- **`qt(p, df)`**: Student t distribution quantile, via binary search on `pt`.
- **`qf(p, df1, df2)`**: F distribution quantile, via binary search on `pf`.
- **`qchisq(p, df)`**: Chi-squared distribution quantile, via binary search on `pchisq`.
- Enables power analysis and exact p-value thresholds natively in T without calling R.

## [0.53.2] - 2026-06-24

### Hotfix

- **Nix Flake Update / Maven Dependency Parity**: Fixed local build failures caused by an upstream change in Maven dependencies for the `jpmml-evaluator` library (used for PMML model scoring). The nixpkgs fetch source hash has been updated to restore local build compatibility.

## [0.53.1] - 2026-06-24
 
### Hotfix

Fix for https://github.com/b-rodrigues/tlang/issues/434

jpmm-statsmodels PR is not yet merged into NixOS/nixpkgs master branch, so it's included
in the rstats-on-nix fork. It seems like the Maven dependencies got cahnged after release
so compilation was failing. This also means that previous releases of T are likely not
installable anymore.

### Timezone Support
- **IANA timezone offset conversion**: `with_tz()` and `force_tz()` now correctly
  apply timezone offsets via POSIX `localtime_r`, supporting full IANA timezone
  names (e.g. `"Europe/Paris"`, `"America/New_York"`).

### Arrow Native Path Improvements
- **Preserve factor type for all-NA columns**: `to_factor` on all-NA input now
  preserves factor metadata (levels, ordered) through the Arrow round-trip,
  keeping the native Arrow path active across data cleaning pipelines.
- **Preserve column type for all-NA columns**: typed `VNA` variants (`NAInt`,
  `NAFloat`, `NADate`, `NADatetime`, …) now set the corresponding type flag in
  `values_to_column`, so all-NA columns route to the correct typed Arrow column
  (e.g. `IntColumn`, `FloatColumn`) instead of always falling back to `NAColumn`.
  Added `NADatetime` variant to disambiguate datetime NAs from date NAs.
- **Typed NA for lag/lead padding**: `lag` and `lead` now inspect the input
  vector's element type and use the appropriate typed NA variant for fill
  positions (e.g. `NA(Int)` for integer vectors, `NA(Float)` for float vectors).
- **Typed NA for outer join unmatched rows**: Left/full joins now produce
  type-correct NA values for unmatched columns, inferred from the source
  Arrow column types. Also fixes empty-group key columns in `group_by` +
  `summarize` and typed NA for Date/Datetime null cells in `pivot_wider`
  and `expand`.

### Core Language Features & Fixes
- **`get()` data-mask awareness**: `get("name")` inside NSE data verbs
  (`mutate`, `filter`, `summarize`, …) now checks the data mask before the
  global environment, enabling dynamic column name resolution.

## [0.53.0] - 2026-06-22

This release:

- **Atelier TUI IDE Integration**: This release introduces full support for the Atelier tmux-based TUI IDE. `t init --project` and `t init --package` now accept `--include-atelier` (CLI flag) to configure the IDE in the project environment. When running inside an active Atelier session, the REPL automatically updates variables, writes diagrams/plots to the `_atelier/` directory, and runs a protected variables watcher via the new `tui_update` builtin. Atelier can also be declared as a project dependency via `[additional-tools]` in `tproject.toml`.
- Introduces static conditionals for pipelines: `node_when(condition, node_value)` and `node_fork(...)` allow conditional node inclusion evaluated at pipeline construction time, preserving Nix's static DAG requirement.
- **VDataFrame JSON serialization**: NAColumn entries are now omitted from JSON output (field absent) rather than serialized as null, so downstream readers see no key rather than an NA/null value.

### Dynamic Branching & Pattern Expansion
- **Pattern-based Branching**: Pipelines can now dynamically expand a single node into multiple branch nodes using pattern functions:
  - `map_pattern(dependency)`: Maps a node over each element of a List, Vector, or DataFrame dependency.
  - `cross_pattern(sub_pattern1, sub_pattern2, ...)`: Generates a Cartesian product of multiple `map_pattern` sub-patterns.
  - `slice_pattern(dependency, indices)`: Creates branches selecting specific element indices.
  - `head_pattern(dependency, n)` / `tail_pattern(dependency, n)`: Restricts branches to the first or last `n` elements.
  - `sample_pattern(dependency, n)`: Randomly samples `n` elements from a dependency (with deterministic seed behavior).
- **`expand_pipeline`**: Adds the built-in function `expand_pipeline(p)` to manually expand dynamic patterns into separate `<node>_branch_<N>` nodes.
- **Auto-Expansion & Guardrails**: Branch expansion is performed automatically before pipeline compilation in `build_pipeline()` and `populate_pipeline()`. Attempting to build/populate a pipeline containing unexpanded patterns raises a compile-time `StructuralError`.
- **Lazy Branch Expansion**: Implemented lazy branch expansion for chained or computed dependencies with patterns, resolving branch dependencies across complex DAGs.
- **Branch Naming & Verification**: Node names containing the suffix `_branch_N` are strictly forbidden in manual definitions to prevent namespace clashes. Duplicate node detection and branch-aware `read_node` errors assist in identifying naming conflicts.

### GitHub Actions Integration
- **`pipeline_to_ga`**: Adds `pipeline_to_ga(p, ...)` to generate a complete GitHub Actions CI workflow YAML. The generated workflow automates Nix-based pipeline runs on push/PR events.
- **Nix Caching in CI**: Integrates with Cachix (defaulting to the `rstats-on-nix` cache) and automatically manages the caching of built Nix artifacts using a repository's `t-runs` branch (archived as `.nar` files).
- **Optional File Output**: Accepts an optional `file` parameter to write the workflow YAML directly to `.github/workflows/<name>.yml` (defaulting to auto-detected project names).

### Pipeline Execution Reporting
- **`pipeline_report`**: Introduces `pipeline_report(p, ...)` to generate structured Markdown (`target = "ssh"`) or HTML (`target = "web"`) execution reports.
- **Detailed Run Metrics**: Reports include built/unbuilt/errored node statuses, depth indicators, runtimes, warning summaries, Mermaid dependency graph visualization, and truncated build error tracebacks.
- **Log Targeting**: Supports the `which_log` regex parameter to report on historical run records.

### Core Language Features & Fixes
- **`float_seq`**: Adds the `float_seq(start, end, n)` built-in function to generate a List of `n` evenly-spaced floats.
- **Assignment Error Propagation**: Blocks (`{ ... }`) no longer silently swallow errors occurring inside assignment/reassignment statements. The error is bound to the variable and propagated correctly, enabling robust recovery patterns via subsequent `match` blocks.

## [0.52.3] - 2026-06-12

This release:

- introduces a new meta-pipeline composition feature (`pipeline_of`), first-class artifact export/import capabilities, meta-pipeline graph visualization, interactive Mermaid browser rendering, and cache-aware dry runs with programmatic garbage collection.
- Introduces lazy pipeline evaluation, deferring T node evaluation to build time and eliminating redundant re-evaluation cycles.
- Includes comprehensive bug fixes across stats, core, CSV, and pipeline subsystems, and a systematic codebase-wide safety refactoring following OCaml best practices.

### Pipeline Soft-Fail & Error Recovery
- **Block Evaluation Error Recovery**: Blocks (`{ ... }`) now abort immediately on encountering a `VError` from a bare expression, preventing silent error accumulation. However, `VError` values from `Assignment` and `Reassignment` statements no longer abort the block — the error is bound to the variable and subsequent statements (typically a `match`) can handle it. This enables patterns like `{ x = 42 / 0; match(x) { Error { msg } => 0, default => x } }` where a risky computation is captured and recovered.
- **Conditional Serialization on soft-fail**: Nodes that soft-fail and return `VError` now conditionally fall back to binary `serialize`/`deserialize` rather than triggering configured custom serializers (like Arrow), preventing crashes.
- **Failed Node Diagnostics**: Host tools and logs now safely resolve and deserialize binary T error payloads.

### Lazy Pipeline Evaluation
- **Deferred T node evaluation**: T nodes are now evaluated lazily — the `get_pipeline_member` function no longer eagerly evaluates T expressions when a pipeline is accessed. Evaluation is deferred to `rerun_pipeline` at build time via `build_pipeline()`. This eliminates redundant re-evaluation cycles, improves performance for large pipelines, and avoids side-effect leakage from unbuilt nodes.
- **Cross-pipeline dependency resolution**: Dependency detection now uses `p.p_nodes` instead of `p.p_exprs` for identifying resolved nodes from other pipelines, improving accuracy of dependency inference.

### Warning Propagation & Diagnostics
- **Upstream warning inheritance**: After `build_pipeline(p)`, downstream nodes now automatically inherit warnings from ancestor nodes. `warning_msg(downstream)` shows warnings with source provenance (`"Ancestor node '<name>' reported following warning: <message>"`). Multiple warnings (own + upstream, or from multiple ancestors) are joined with `". Furthermore, "`.
- **`inspect_node` now shows warnings**: `inspect_node(node)` returns a `warnings` field with a structured list of dicts (`source` + `message`), showing both own and inherited upstream warnings.
- **Removed `.warnings` from `read_node()` return**: The `.warnings` field on `read_node()` results has been removed. Use `warning_msg(node)` for a formatted warning message or `inspect_node(node).warnings` for structured warning metadata.

### Historical Node Access & Build Log Identity
- **`read_past_node(p.node_name, which_log)`**: New NSE-captured function to read a pipeline node from a specific historical build log without the pipeline being in scope. The first argument is captured before evaluation, so `read_past_node(base_p.raw, which_log = "qcfs")` works even when `base_p` is not defined. `which_log` is mandatory — no default.
- **Simplified `read_node`**: The `which_log` parameter has been removed from `read_node`. Use `read_past_node(p.node_name, which_log = "...")` for historical reads, and `read_node(p.node_name)` for in-scope pipeline reads.
- **`pipeline_name` on `build_pipeline`**: `build_pipeline(p, pipeline_name = "my_name")` now records the pipeline name in the build log JSON (`"pipeline"` field). `list_logs()` shows a new `pipeline` column for disambiguation.
- **Removed `pipeline_summary` and `pipeline_dot`**: These convenience aliases have been removed. Use `pipeline_to_frame(p)` instead of `pipeline_summary(p)`, and `pipeline_to_dot(p)` instead of `pipeline_dot(p)`. `pipeline_to_dot` also handles `MetaPipeline`.

### Pipeline Visualization
- **`pipeline_to_dot(p, title = na())`**: Generates a Graphviz DOT representation of the given pipeline or meta-pipeline. New optional `title` parameter auto-detects the project name from `tproject.toml` (fallback: none). Renders as `label=` in the `digraph` header.
- **`pipeline_to_mermaid(p, title = na(), flatten = false)`**: Generates a Mermaid flowchart diagram string from the pipeline topology. New optional `title` parameter auto-detects from `tproject.toml`; new `flatten` parameter (default `false`) renders meta-pipelines as grouped subgraph blocks — set to `true` for flat output.
- **Subgraph rendering as default**: Meta-pipeline sub-pipelines now render as grouped subgraph blocks by default in both Mermaid and DOT output.
- **YAML frontmatter for Mermaid title**: Graph titles are emitted as Mermaid YAML frontmatter (`---\ntlang-title: ...\n---`), visible in the HTML `<h1>` via `show_plot()` but silently ignored by Mermaid.js to avoid in-diagram title duplication.
- **Default T runtime node colour**: Changed from `#ffced0` to `#859900` (green) for a cleaner visual appearance in generated graphs.
- **Browser Visualization via `show_plot`**: `show_plot(p)` now accepts a pipeline or meta-pipeline directly — it calls `pipeline_to_mermaid` internally, renders the DAG as an interactive HTML page, and opens it in the browser. `show_plot(mermaid_string)` also renders arbitrary Mermaid diagram strings.

### Diagnostics & Error Messages
- **`read_node` "Did you mean" hint**: When `read_node` receives a bare symbol (e.g. `read_node(ha)` instead of `read_node(p.ha)`), the error now suggests the correct form: *Did you mean `read_node(p.ha)`?*
- **Unified `read_node` error messages**: All non-`ComputedNode` argument errors now follow a consistent format guiding the user to build the pipeline first, use dot access, or use `read_past_node` for historical builds.

### Artifact Cache, Dry Runs, and Garbage Collection
- **Granular `export_artifacts`**: Support exporting cached Nix artifacts for individual nodes, sub-pipelines, meta-pipelines, or lists/dictionaries of nodes/pipelines.
- **Variadic `import_artifacts`**: Support both 1-argument `import_artifacts(archive_path)` (direct Nix store import) and 2-argument `import_artifacts(target_val, archive_path)` (import and verify paths) calling signatures.
- **`inspect_artifacts(archive_path)`**: Import archive into a temporary, isolated Nix store and return a DataFrame containing the included nodes, store paths, hashes, sizes in bytes, and reference basenames without affecting the local store.
- **Verification & REPL Stability**: Fixed path resolution and correctness checks, and updated package registrations in the interactive REPL for `import_artifacts`, `export_artifacts`, and `inspect_artifacts`.
- **Cache-Aware Dry Runs**: `populate_pipeline(p, dry_run = true)` and `build_pipeline(p, dry_run = true)` now perform a dry run via Nix (`--dry-run`), parsing the plan to report which nodes will hit the local cache (`"cached"`), rebuild (`"build"`), or fetch from remote substituters (`"fetch"`), returning the results as a DataFrame.
- **Programmatic Garbage Collection**:
  - `pipeline_gc(p, dry_run = true)`: Deletes the store paths of the given pipeline `p` if safe. By default (`dry_run = true`), it returns a DataFrame previewing the nodes, store paths, and deletion eligibility status. Set `dry_run = false` to execute the deletion.
  - `t_gc()`: Triggers a global Nix garbage collection (`nix-store --gc`) directly from the REPL to safely clean up old, detached derivations.


### Meta-Pipeline Composition
- **`pipeline_of` block**: A new combinator that composes multiple pipelines into a higher-order DAG. It allows you to define relationships between sub-pipelines in a declarative way, enabling complex, multi-stage workflows.
- **Automatic Dependency Inference**: T-Lang automatically analyzes cross-pipeline references (e.g., referencing `etl.clean` in the `stats` pipeline) to infer the execution order between sub-pipelines. No manual `depends` configuration is required for the flattening engine.
- **Automatic Flattening**: The `meta_flatten` combinator automatically flattens meta-pipelines at execution time. When a meta-pipeline is populated, queried, or inspected, T-Lang automatically flattens it internally. This flattening is done on-demand, so you don't need to manually flatten meta-pipelines.
- **Automatic Namespacing**: Node names are automatically namespaced (e.g., `etl.raw`, `etl.clean`, `stats.summary`) to prevent namespace collisions, and all internal variable references are rewritten accordingly.
- **Cross-Pipeline Reference Rewriting**: Internal references to sub-pipeline nodes (e.g., `p_etl.raw`) are automatically rewritten to their namespaced equivalents (e.g., `etl.raw`) during the flattening process.

### Pipeline Parameterization (Templates)
- **Parameterization via Lambdas**: Standard lambdas returning `pipeline` blocks (e.g., `\(multiplier) pipeline { ... }`) are now fully supported. Outer variables referenced inside the pipeline nodes are automatically substituted with their concrete values during compilation, producing fully independent and Nix-reproducible pipelines.

### Examples

#### Basic Usage
```t
# Define multiple pipelines
p_etl = pipeline { ... }
p_stats = pipeline { ... }

# Compose into a meta-pipeline
meta = pipeline_of {
  etl = p_etl
  stats = p_stats
}

# Built-in commands automatically handle meta-pipelines
populate_pipeline(meta, build = true)
read_node(meta.stats.summary)
inspect_pipeline(meta)
```

#### Graph-Structured Pipeline
```t
meta_graph = pipeline_of {
  raw = pipeline {
    src = read_csv("raw.csv")
  }

  cleaned_a = pipeline {
    a = clean(raw.src)
  }

  cleaned_b = pipeline {
    b = clean(raw.src)
  }

  summary = pipeline {
    val = summarize(cleaned_a.a, cleaned_b.b)
  }
}

# T-Lang automatically infers the execution order:
# raw -> {cleaned_a, cleaned_b} -> summary
populate_pipeline(meta_graph, build = true)
```

### Notes
- The `meta_flatten` combinator is not exposed as a first-class function in the CLI or T-Lang AST. It is an internal implementation detail of the pipeline engine that is automatically invoked when working with `pipeline_of`.

### Bug Fixes

- **Stats — fivenum alignment with R**: Replaced the defective gammp series computation with a correct implementation and adopted Tukey hinges for `fivenum`, ensuring parity with R's `fivenum()` output.
- **Stats — high-precision t-quantile**: Replaced the Cornish-Fisher approximation with exact OCaml root-finding on the pt CDF via `Float.erfc`, improving tail accuracy.
- **Stats — recursive t_quantile**: Made `t_quantile` recursive to handle edge cases in quantile computations correctly.
- **Stats — ss_res in leave-one-out sigma**: Corrected the `ss_res` formula used in `leave_one_out_sigma` calculation in `lm.ml`.
- **Stats — cut formatting**: Changed `cut` to output spaces-free labels formatted with `%g` format, matching R's `cut()` label style.
- **Stats/Core — float/int equality & pnorm accuracy**: Treated float and int values as identical when numerically equal (`3.0 == 3`) and improved `pnorm` accuracy using `Float.erfc`.
- **Core — VFactor/VString equality**: Extended the evaluator to support direct equality comparison between `VFactor` and `VString` values.
- **CSV — empty string NA parsing**: Fixed `read_csv` to parse empty strings as `NA` with `allow-null-strings`, and implemented proper dataframe comparison semantics.
- **Pipeline — JSON float precision**: Configured `jsonlite::write_json` to serialize floats at full precision, preventing rounding-induced mismatches.
- **Pipeline — R JSON NA handling**: Configured the R JSON serializer to write `NA` values as JSON `null` for correct round-tripping.
- **Pipeline — Nix dry-run dot-access quoting**: Correctly quote dot-access attributes (e.g., `node.sub.field`) in Nix dry-run evaluation expressions.
- **Pipeline — mermaid ID collision prevention**: Sanitized node IDs in `pipeline_to_mermaid` to prevent collisions from similar node names.
- **Pipeline — inspect_artifacts resource leaks**: Resolved file descriptor and directory handle leaks in `inspect_artifacts`, and restored scalar `TypeError` for invalid inputs.
- **Pipeline — NixError fallback**: Restored original `NixError` fallback behavior for empty trimmed `last_part` in `builder_internal.ml`.
- **Pipeline — dependency namespace fixes**: Standardized runtime emission helper naming (`__node_result` across all runtimes), fixed R variable naming compatibility (`dep_` prefix), and corrected dependency namespace generation.
- **Pipeline — rename_node cn_name sync**: Fixed a bug where `rename_node` updated the assoc-list key in `p_nodes` but left `VComputedNode.cn_name` unchanged, causing downstream lookups (`resolved_cn`, `computed_node_resolver`, `read_node`) to search using the stale name and fail with `<unbuilt>` path errors.

### Codebase Safety Refactoring

The entire OCaml codebase underwent a systematic safety review following best practices for ML-family languages:

- **Zero partial functions**: Eliminated all uses of `Option.get`, bare `List.hd` on unvalidated lists, and similar partial operations.
- **Exhaustive pattern matching**: Every `match` expression across ~100 files was audited and made total, removing partial wildcard patterns where feasible.
- **No raw exceptions in user paths**: Converted `failwith`, `raise`, and `assert false` in user-facing code to structured `VError` returns.
- **Float comparison hygiene**: Replaced exact float equality with epsilon-aware comparisons and `Float.compare`.
- **Abstract type safety**: Added `.mli` interface files with abstract types for `Arrow`, `GroupedTable`, and key FFI modules.
- **Resource cleanup**: Fixed file descriptor and directory handle leaks in pipeline introspection and inspection code.
- **Code review checklist**: Added an OCaml Code Review Checklist to `AGENTS.md` as a permanent reference for future contributions.


## [0.52.2] - 2026-05-31

This release introduces interactive pipeline node debugging via `debug_node`, native Nix orchestration features for granular rebuild control, job parallelisation, Cachix binary caching, and dry-runs, and the temporal introspection pair `build_log_history` and `node_diff` for tracking how pipeline outputs change across builds.

**Status**: Beta

### Interactive Node Debugging
- **Interactive Node Shells (`debug_node(p.node)`)**: Introduces a new built-in function to drop developers directly from the T REPL into a sandboxed guest REPL (Python, R, or Julia) to step through and debug code using actual upstream outputs.
- **Custom Guest REPL Prompts**: Automatically overrides subshell prompts (`py> `, `r> `, `jl> `) to cleanly signal that you are in a debugger subshell session, returning immediately to the T REPL upon exit.
- **Pristine Debugger Environments**: Keeps the subshell clean by displaying upstream Nix store paths and companion package loading tips on startup rather than polluting the environment with dependency paths.
- **Node Environment Variable Propagation**: Custom environment variables defined inside the node's configuration block (`p_env_vars`) are programmatically inherited by the subshell process.
- **R Quiet Launch Mode**: Suppresses default R welcome copyright and version info blocks on start, providing an instant, clean terminal.
- **Target Runtime Safety Guard**: Restricts interactive debugging sessions strictly to REPL-capable runtimes (Python, R, Julia), raising a descriptive `ValueError` for unsupported runtimes (like Quarto or Bash).
- **Workspace-Wide Package Manager Guards (Nix Shell & Debug REPLs)**: Imperative package manager guards are now enforced globally. In addition to subshells launched via `debug_node()`, running R, Julia, or Python directly inside the development shell started via `nix develop` will automatically intercept and block imperative package mutations (`install.packages()`, `Pkg.add()`, `pip install`, `poetry`, `uv`, `conda`, `python -m pip`, etc.). Running these commands displays a helpful instruction directing developers to declare dependencies in `tproject.toml`, run `t update`, and re-enter `nix develop`, protecting the workspace from drift and preserving reproducible Nix derivation footprints.

### Pipeline Temporal Introspection
- **Pipeline History (`build_log_history(p, n = NA)`)**: Exposes the historical record of builds matching the current pipeline signature as a sorted DataFrame, ordered from most recent to oldest. Uses the 1-indexed `build_rank` convention (where `1` represents the most recent build, `2` the second most recent, etc.).
- **Type-Sensitive Node Diffs (`node_diff(node_a, node_b, log_a = "latest", log_b = "latest")`)**: Compares outputs of a specific node across two historical builds (defaulting to the most recent vs. second most recent). Implements type-sensitive comparison strategies:
  - *DataFrames*: Summarizes schema changes, lists added/removed columns, reports row count shifts, and evaluates column-level mean drift for numeric fields. Note: This highlights high-level summary statistic shifts and does not perform full statistical distribution tests.
  - *PMML Models*: Parses regression coefficients and intercept changes for linear models. For non-linear model formats (e.g. Random Forests, Decision Trees), it falls back to a structural equality diff.
  - *Text Files*: Uses native `diff -u` to extract precise line additions, removals, and diff summaries. Includes a robust fallback if system tools are sandboxed or missing.
  - *Scalars/Generic Fallback*: Direct value structural comparison and numeric delta calculations.

### Serialization & Correctness Fixes
- **Correctness Fix for `"default"`/`"tobj"` Deserialization**: Fixed a major correctness bug in `read_standard_node_value` where scalar nodes serialized with `"default"` or `"tobj"` formats were not being deserialized when queried via standard readers, returning a fallback `VComputedNode` token instead. Standard readers now correctly deserialize value payloads (like `VInt`, `VFloat`) using OCaml's Marshal digestion, enabling precise cross-node value and delta comparisons.

### Nix-Native Orchestration & Rebuild Control
- **Nix Build Flags Integration**: Added full support for `targets`, `force`, `dry_run`, `max_jobs`, and `cache` parameters in `build_pipeline` and `pipeline_run`.
- **Derivation Targets (`targets`)**: Map `targets` to `-A <derivations>` in the underlying `nix build` command, allowing specific parts of the pipeline to be built selectively.
- **Granular Rebuild Control (`force`)**: Map `force` to native `--check` flags. Pass `true` to force-rebuild the entire pipeline, or a string/list of specific node names to force-rebuild only selected steps.
- **Parallel Compilation (`max_jobs`)**: Mapped the `max_jobs` parameter directly to `--max-jobs <N>`, enabling parallel compilation of sandbox environments and derivations.
- **Binary Cache Optimization (`cache`)**: Seamless Cachix binary cache integration by dynamically configuring `extra-substituters` and `extra-trusted-public-keys` (prioritizing `rstats-on-nix` as the preferred default cache).
- **Dry-Run Preview Mode (`dry_run`)**: Implemented a native dry-run mode that parses `nix-build --dry-run` output into a structured T-Lang `DataFrame` (containing columns `node`, `action`, `path`) to inspect build execution plans without mutating local store state.

### Pipeline Propagation & Path Reconciliation
- **Nix Store Path Alignment**: Added a robust post-build step (`update_pipeline_with_build_paths`) that reconciles internal `ComputedNode` paths with the real store paths generated by Nix.
- **Dynamic Argument List Conversion**: Used dynamically parsed array parameters to maintain 100% backward compatibility with previous T-Lang CLI and OCaml process invocations.

### `t doctor` Pipeline Dependency Analysis
- **Static Pipeline Dependency Scanning**: `t doctor` now parses `src/pipeline.t` and statically analyses each node's `command` block to detect runtime packages (`library(...)`, `import ...`, `using ...`) that are referenced but absent from `tproject.toml`. Missing packages are reported as warnings with an actionable suggestion to add them to the relevant `[r-dependencies]`, `[py-dependencies]`, or `[jl-dependencies]` section and run `t update`. All pipeline definitions in the file are scanned, not just the first one.
- **Scoped Warning**: The missing-pipeline-entrypoint warning (no `src/pipeline.t` found) is only emitted when the project has at least one runtime dependency declared, avoiding noise for pure R or Julia package projects.

### API Parity & Testing
- **Robust Builtin Validation**: Added comprehensive type-safety guards for all new orchestration parameters to raise highly readable compile-time warnings and TypeErrors instead of silent Nix failures.
- **High-Coverage Test Harness**: Expanded the unit testing suite in `test_pipeline.ml` to verify dry-run DataFrame output, validation guards, and advanced parameter passthroughs (2271/2271 tests passing).
- **Ecosystem Sync & Docs**: Updated `docs/pipeline_tutorial.md` and `docs/api-reference.md` to formally document the new parameters, along with comparative command mapping tables.

### Multi-Runtime Interchange & Early Safety
- **Populate Pipeline Arity Expansion**: Updated `populate_pipeline()` to support all the new Nix orchestration arguments (`targets`, `force`, `dry_run`, `max_jobs`, `cache`) in the exact same manner as `build_pipeline()`.
- **Early Target & Force Validation**: Integrated compile-time validation of `targets` and `force` node lists in the OCaml pipeline compiler. T-Lang now instantly detects misspelled or nonexistent node targets and raises highly readable `StructuralError` warnings before spawning the Nix interpreter.
- **Node Name Collision Prevention**: Sorted internal name matching patterns by character length in descending order, avoiding potential substring collisions where short node names (e.g. `model`) would erroneously match long node name store paths (e.g. `model_evaluation`).

### Pipeline Temporal Introspection — `node_diff` improvements

- **Line-by-line string diffs**: When comparing string-typed node outputs, `node_diff` now splits the values on newlines and produces a proper unified diff with context lines — the same colourised format already used for text-file nodes. Calling `detailed_summary` on the result shows added/removed lines highlighted in green and red.
- **Reliable `NaN` / `NA` handling in DataFrames**: Cells that contain `NaN` or `NA` on both sides are no longer incorrectly reported as changed.
- **Accurate model change detection**: A model whose coefficients are identical but whose fit statistics (R², AIC, BIC, …) differ is now correctly reported as changed, not identical.
- **Helpful error on missing key column**: If you pass a `key` that does not exist in one of the DataFrames, `node_diff` now raises a clear error immediately instead of silently producing wrong counts.
- **`node_diff` requires `ComputedNode` arguments**: `node_diff` now enforces that both arguments are pipeline node references (e.g. `node_diff(p.my_node, p.my_node)`). Passing a plain string or pipeline object raises a descriptive `TypeError`.

### REPL & `explain()` — Unicode display

- **Unicode characters now render correctly**: String values containing non-ASCII characters (accented letters, symbols like `→`, emoji, …) are displayed as-is in the REPL and inside `explain()` tree output, instead of being shown as raw byte sequences such as `\226\134\146`.

## [0.52.1] - 2026-05-22

This release finalizes end-to-end Julia ONNX serialization support, fixes pipeline compiler strategy dictionary parsing issues, strengthens runtime safety by protecting reserved keywords, and completes the migration of pipeline introspection to a strict, node-centric dot-access model.

**Status**: Beta

### Strict Node-Centric dot-access Migration
- **Strict Node-Centric read_node**: Refactored `read_node()` to strictly require `ComputedNode` arguments (e.g., `read_node(p.node_name)`), disallowing legacy string lookup paths.
- **In-Memory Registry Priority**: Refactored `read_node` OCaml resolution to prioritize the in-memory registry (`Ast.in_memory_node_values`) over disk-based build log artifacts, resolving transient `FileError` omissions when accessing unbuilt or dynamically computed nodes.
- **Dynamic Build Help Messages**: Added dynamic, descriptive walkthroughs upon successful `build_pipeline()` execution, instructing users how to read, inspect, and summarize their pipeline using their actual variables and first-class node objects.
- **Ecosystem-Wide Synchrony**: Migrated the entire `t_demos` workspace and workflows (79+ scripts and workflows) to adopt the new strict dot-access design. Standalone helper scripts are now automatically self-contained with explicit `import 'src/pipeline.t'` prepends.


### Structured Build Logs & Observability
- **Structured Build Logs (`build_log(p)`)**: Expose the underlying Nix build results as a `VBuildLog` record containing node-by-node details, total duration, and a list of failed nodes. `build_pipeline(p)` now returns a `BuildLog` value instead of a raw output-path string (use `build_pipeline(p).out_path` when you need the previous path value).
- **Build Tabulation (`build_log_to_frame`)**: Added `build_log_to_frame(log)` to tabulate build results (one row per node) for high-level analysis using `colcraft` verbs.
- **Accurate Build Log Status Reconciliation**: Refactored the OCaml Nix builder to automatically reconcile all unfinished nodes remaining in `"Pending"` or `"Building"` states to `"Skipped"` when the nix-build process crashes/fails, avoiding confusing out-of-date states.
- **Dynamic Build Log Summaries**: Upgraded `VBuildLog` stringification and REPL pretty-printing to dynamically count and print all status types (e.g. `2 succeeded, 9 failed, 3 skipped`) rather than assuming a simple binary success/failure count.
- **Exception Collection (`collect_exceptions(p)`)**: Gathers all `VError` values and warning diagnostics from computed nodes of a built pipeline into a structured DataFrame (`node`, `status`, `code`, `message`), replacing the legacy `collect_errors` and `error_summary` functions.
- **Traceback cleaning in `collect_exceptions(p)`**: Automatically cleans and extracts the last non-empty line of multi-line error traces (such as from Python or Arrow exceptions) and truncates the string to 100 characters max, maintaining a neat, legible table in the REPL.
- **Polymorphic error functions**: Made standard `error_code()`, `error_msg()`, and `error_context()` builtins polymorphic. They now accept either standard `Error` objects or first-class pipeline `ComputedNode` values (e.g. `p.X` or `p.combined_df`). They automatically resolve the node's underlying `VError` store artifact for soft-failures, or fall back to parsing log traceback details for hard Nix-build failures.
- **Warning Introspection**: Added a new built-in function `warning_msg()` and a matching `.warning_msg` property lookup on computed nodes to easily inspect non-fatal build warnings from successful derivations.
- **Upstream captured errors in `t_make()`**: Upon early termination/build crash, the Nix builder scans the store paths of completed upstream nodes to extract soft-failed diagnostic states, printing them directly in the final build failure summary (e.g. showing `(8 captured errors)` and listing their node names).
- **Polars-Style DataFrame print truncation**: Tabular pretty-printing of all DataFrames in the REPL now automatically truncates cell strings exceeding `35` characters to `32` characters followed by `...` to keep columns aligned and clean.
- **Error Chaining (`error_chain(err1, err2)`)**: Chains multiple errors to preserve failure provenance and causality across dependent nodes.

### Immutable Keyword & Built-in Overwrite Protection
- **Reserved Keyword & Built-in Immutability**: Core built-ins and standard package functions (such as `build_log`, `print`, `mean`, etc.) are now strictly protected against accidental user reassignment or overwriting.
- **Actionable Error Messaging**: Attempting to overwrite a core keyword or built-in function using `=` or the overwrite operator `:=` will raise a highly visible `NameError` (e.g. `Cannot overwrite build_log: it's a reserved keyword!`).
- **Resilient Package Scoping**: The package loader automatically isolates local definitions from standard library origins, allowing package developers to define functions (like `mean`) in their package scope without conflict.

### Julia ONNX Serialization & Parity
- **Dynamic Tape Workarounds**: Implemented dynamic handlers for `:Cast` (pass-through `identity`) and `:Reshape` (handling inferred `-1` shapes mapping to Julia `Colon()`) operators.
- **World Age Resilience**: Wrapped deserialized model loading in `Base.invokelatest` to resolve world age lexical method updates in isolated Nix builds.
- **Dynamic Package Support**: Integrated the `Umlaut` dependency into `[jl-dependencies]` and corrected column-major tracing dimension layouts.

### Compiler Strategy Dictionaries
- **Type-Safe Serialization Registry**: Fixed OCaml type-mismatch bugs in OCaml `nix_emit_node.ml` (`get_format`) and `builder_populate.ml` (`extract_format`) to correctly parse `VSerializer` values inside pipeline deserialization mapping dictionaries (e.g., `deserializer = [ julia_model: ^onnx ]`).

### End-to-End Stress Testing & CI
- **Polyglot Parity Scoring**: Added the `onnx_julia_stress_t` and `observability_hardening_t` end-to-end stress test suites to verify prediction parity, safety safeguards, and observability logs.
- **Automated Workflows**: Created premium automated GitHub Actions CI workflows to run these suites on PR and push events.

### Documentation Corrections
- **Removed `jn()` alias**: Eliminated the undocumented `jln()` alias `jn()` from the evaluator, tests, and all documentation. Use `jln()` exclusively for Julia pipeline nodes.
- **Corrected Node-Family `Returns` docs**: All node-defining functions (`node`, `rn`, `pyn`, `jln`, `qn`, `shn`) now correctly document their return type as a `NodeDef` pipeline node configuration object, not the evaluated result of the enclosed code. The code is executed by `build_pipeline()`, not immediately.
- **Corrected `jln` serializer default**: Documentation previously stated the default serializer was `^csv`; the actual default is the runtime-native binary serializer (`jl_serialize`), consistent with `rn` and `pyn`.

## [0.52.0] "Kaméhaméha" - 2026-05-18

The focus of this release is the introduction of first-class Julia support, enabling high-performance polyglot pipelines with seamless Julia integration.

**Status**: Beta

### First-Class Julia Support
- **Julia Node Shorthand (`jln`)**:
    - Introduced `jln()` for executing Julia code directly within T pipelines.
    - Julia nodes support full dependency management and automatic environment provisioning.
- **Integrated Dependency Management**:
    - Projects can now declare Julia requirements in `tproject.toml` via the `[jl-dependencies]` section.
    - Support for specific Julia versions and automatic Nix-based environment generation.
- **Native PMML Support**:
    - Full support for PMML model scoring and export within Julia nodes using the `^pmml` serializer.
    - High-performance in-memory scoring via `JavaCall.jl` integration.
- **Native ONNX Support**:
    - Full support for ONNX model inference and export within Julia nodes using the `^onnx` serializer.
    - Leverages `ONNXRunTime.jl` for industry-standard inference performance and `ONNX.jl` for model serialization.
- **Enhanced Polyglot Ergonomics**:
    - Simplified data interchange between T, R, Python, and Julia.
    - Improved automatic dependency discovery for Julia packages used within pipeline nodes.
    - Robust system-level library resolution for complex Julia dependencies (like JVM and ONNX runtimes) within the Nix sandbox.
- **World Age Resilience**:
    - Implemented a robust fix for Julia's "World Age" issues (e.g., `MethodError: method is too new`).
    - The Julia node emitter now wraps script execution in a high-level thunk and executes it via `Base.invokelatest`.
    - This ensures that code generated at runtime (common in libraries like `Flux.jl` or `Zygote.jl`) remains accessible within the same execution cycle, even in restricted environments like the Nix build sandbox.
- **Julia JSON Interchange**: Added support for the `JSON` package in Julia nodes, enabling seamless JSON-based data exchange for Julia-based pipeline steps.
- **Julia Plotting Enhancements**: 
    - `show_plot()` now supports Julia plots via `TidierPlots.jl`, `Plots.jl`, and `Makie.jl`.
    - **CairoMakie Requirement**: For `Makie.jl` objects, `CairoMakie` is the mandatory backend for reproducible headless rendering within the Nix sandbox. Ensuring `CairoMakie` is in `[jl-dependencies].packages` is required for successful visual inspection of Makie nodes.

### External Helper Packages (R, Python, Julia)
- **New `read_node` Helpers**: Introduced lightweight packages for R, Python, and Julia (all named `tlang`) to simplify consumption of T-Lang build artifacts from external runtimes.
- **Programmatic DAG Inspection**: Added `pipeline_nodes()` to all companion packages. It returns the pipeline DAG as an idiomatic data structure (e.g., `data.frame` in R, `dict` in Python/Julia), enabling easy programmatic traversal of node relationships.
- **Refactored Pipeline Diagnostic Output**:
    - Removed the redundant `path:` field from the default `ComputedNode` REPL printer.
    - The default REPL printer no longer displays `path: <unbuilt>` / `path:` status lines for `ComputedNode`s; users who need explicit artifact paths in the T runtime can obtain them via `inspect_node(node).path` or `inspect_log()`.
- **Support for `return_path` in Companion Packages**: Added `return_path` argument to `read_node()` in the R, Python, and Julia companion packages. When set to true, these helpers return the absolute path to the artifact in the Nix store/project directory instead of deserializing it, allowing for custom loading logic or direct file inspection.
- **Automated Log Resolution**: These helpers now automatically resolve the most recent `build_log_*.json` in the `_pipeline/` directory, providing a stable way to access node results during development and reporting (e.g., in Quarto).
### Strict Serialization & Pipeline Stability
- **Symbol-Mandated Serialization**: 
    - Mandated the use of `^` symbols for node serializers and deserializers (e.g., `serializer = ^arrow`). 
    - String literals are now strictly disallowed in these fields and will trigger a descriptive `TypeError` during evaluation, eliminating a common source of pipeline configuration drift.
- **Opaque Error Elimination**:
    - Enhanced `write_arrow` to surface detailed `VError` traces instead of failing silently.
    - Pipeline nodes now report the actual root cause (including tracebacks) from upstream failures, making debugging polyglot pipelines significantly faster.
- **Standard Package Registry**:
    - Registered `dataframe` as a core standard package, ensuring stable resolution during Nix builds and preventing "package not found" errors in isolated environments.
- **R Factor Stability**: Fixed a regression in R nodes where the standardized `to_factor` was being incorrectly emitted; now correctly uses the standard R `factor()` for native R-node interoperability.
### API Standardization & Ergonomics
- **Unified `to_` Naming Convention**:
    - Renamed all type conversion and coercion functions to follow a consistent `to_` prefix:
        - `as_date()` → `to_date()`
        - `as_datetime()` → `to_datetime()`
        - `as_factor()` / `factor()` → `to_factor()`
        - `sym()` → `to_symbol()`
        - `dataframe()` → `to_dataframe()`
        - `str_string()` → `to_string()`
    - Removed all legacy `as_*` and shorthand aliases (`fct()`, `fct_infreq()` → `to_factor(..., ordered=true)` etc.) to ensure a single, canonical API path.
- **Renamed Statistical Diagnostics**:
    - `augment()` renamed to `add_diagnostics()` for better clarity and consistency with the T-Lang philosophy of descriptive names.
- **Refined Data Converters**:
    - `to_string()` now provides a unified interface for string conversion across all T types, including proper level resolution for Factors and recursive formatting for Lists and Vectors.
- **Improved Factor Creation**:
    - Removed the `fct()` shorthand in favor of the standardized `to_factor()`.
    - Simplified factor logic: `to_factor()` now consistently uses alphabetical sorting for derived levels, removing the previous "first-appearance" behavior to align with industry standards and internal consistency.
- **Descriptive Statistical Utilities**:
    - Renamed `augment()` to `add_diagnostics()` to better reflect its purpose of appending model-level diagnostics (residuals, hat values, etc.) to data frames.
    - Updated the Golden test suite to maintain parity with R's `broom::augment` outputs.
- **Codebase & Demo Synchronization**:
    - Performed a repository-wide refactor of 65+ demo projects in `t_demos` to adopt the new standardized API.
    - Updated Tree-Sitter syntax highlighting queries to support the new names and remove deprecated aliases.

## [0.51.5] - 2026-05-08

The focus of this release was to improve language ergonomics for data guardrails, enhance package manager feedback, and increase test coverage across all packages.

**Status**: Beta  

### Performance & Arrow FFI
- **Native Table Nesting & Unnesting**:
    - Implemented a zero-copy native Arrow FFI pipeline for `nest()` and `unnest()` operations to eliminate OCaml-side materialization bottlenecks.
    - Optimized `GroupedTable` to use `gint64` row indices, enabling direct bulk transfer of group subsets to Arrow.
- **Native Vertical Concatenation**:
    - Introduced high-performance native vertical concatenation for Arrow-backed tables, significantly reducing memory overhead when stacking large data chunks.
- **Native Horizontal Merging**:
    - Added native support for merging columns between two tables directly in Arrow memory (`merge_horizontal`), enabling efficient expansion of key columns during unnesting.

### Package Management & User Feedback
- **Improved Dependency Sync Messages**:
    - Enhanced `t update` feedback to explicitly report counts for R, Python, Additional Tools, and LaTeX packages being synchronized to `flake.nix`.
    - Introduced context-aware "No T dependencies" messages that accurately reflect when a project still defines other runtime requirements (R/Python/Tools).
    - Verified message formatting logic with new unit tests for tools-only and polyglot project configurations.

### Language Ergonomics
- **Default Value Support in `get()`**: Enhanced the `get()` primitive to support default value fallbacks. It now handles:
    - `get(potential_error_or_na, default)`: Returns the default if the first argument is an error or NA.
    - `get(target, selector, default)`: Returns the default if the retrieval from the target fails.
    - This enables concise and safe data guardrails, such as `get(s.min_age, 0) >= 0`, which gracefully handles missing columns or empty summaries.

### Quality & Test Coverage
- **Expanded Stats Package Coverage**:
    - Enhanced ONNX test coverage by adding a Decision Tree Classifier test suite.
    - Fixed `generate_onnx.py` compatibility with scikit-learn 1.6+ and ensured numeric output parity for classification models.
    - Stabilized PMML prediction golden tests by tightening the random-forest regression tolerance to `1e-2` to preserve cross-runtime stability without masking meaningful regressions.
    - Added comprehensive golden tests for 15+ specialized statistical functions, probability distributions, and transformations.
    - **Specialized Metrics**: Verified `cv`, `fivenum`, `trimmed_mean`, `mad`, `iqr`, `range`, `var`, and `cov` against R baselines.
    - **Advanced Moments**: Added coverage for `skewness` and `kurtosis` (excess kurtosis) using population-moment calculations.
    - **Probabilistic Distributions**: Added golden tests for `pnorm` (standard normal approximation), `pt`, `pf`, and `pchisq` CDFs.
    - **Statistical Operations**: Verified `winsorize`, `huber_loss`, `normalize`, and Pearson `cor` against R reference values.
    - **Weighted Statistics Support**:
        - Implemented the `weights` argument for `lm()` to support Weighted Least Squares (WLS) regression.
        - Added support for weighted versions of `mean`, `sd`, `var`, `cov`, `cor`, `median`, `quantile`, `iqr`, `fivenum`, `trimmed_mean`, `skewness`, and `kurtosis`.
        - Verified accuracy and diagnostic consistency across the statistical package.
    - **Data Transformations**: Added a golden test for `standardize` and `scale` using `iris$Sepal.Length`.
    - **Model Accessors**: Added regression tests for `coef`, `conf_int`, `sigma`, `nobs`, and `df_residual` for linear models.
- **Cross-Platform Stability**:
    - **Darwin Portability**: Fixed non-portable shell behavior and path symlink inconsistencies in `builder_utils.ml` and `test_misc_coverage.ml`. Switched to `Unix.realpath` for canonical path resolution on macOS (handling `/var` vs `/private/var`) and ensured GNU utilities are explicitly used via Nix environment wrappers.
- **Critical Fixes & Statistics Parity**:
    - **ONNX Input Alignment**: Synchronized the native ONNX evaluator with regenerated model fixtures, updating expected input metadata from `X` to `float_input` to match `scikit-learn` 1.6+ exports.
    - **Metadata Parity**: Injected `model_type` and `mining_function` metadata into `lm` and PMML-loaded model objects. This ensures that `fit_stats()` returns complete, R-compatible diagnostic tables without `NA` placeholders for model categories.
    - **Enhanced `anova`**: Updated the `anova` builtin to support model labels (e.g., `anova(m1 = m1, m2 = m2)`). The labels are now preserved in the resulting DataFrame, matching R's behavior in model comparison tables.
    - **Quantile Accuracy**: Fixed a critical bug in the C-based quantile implementations (`normal_quantile`, `t_quantile`) where tail approximations were incorrect, leading to broken confidence intervals. Implemented high-precision Acklam's algorithm for normal quantiles and accurate Cornish-Fisher expansion for $t$ quantiles.
    - **Test Runner Stability**: Suppressed noisy `onnxruntime` CPU vendor warnings in the golden test suite and standardized the "✓" success indicator across all statistical test scripts.
    - **PMML Prediction Consistency**: Resolved floating-point discrepancies in PMML random forest regression predictions by implementing standard tolerances in the golden test suite, ensuring cross-environment test reliability.
- **Improved Base Package Coverage**:
    - Significantly increased test coverage for `base` package builtins, specifically targeting error handling, NA container logic, and serialization.
    - **NA Mapping**: Verified `is_na` vectorization across Vectors and named Lists.
    - **Serialization Robustness**: Added comprehensive error-path testing for `serialize`, `deserialize`, `t_write_json`, and `t_read_json`, including type-mismatch and file-system failure scenarios.
- **Improved Core Package Coverage**:
    - Expanded test coverage for `core` package builtins, including `args`, `help`, `apropos`, and `write_text`.
    - **Introspection**: Added tests for the `args()` builtin on both builtins and lambdas, ensuring correct parameter name and type extraction.
    - **Core Unit Tests**: Expanded coverage for `identical` (deep equality), `sum` (edge cases), `seq` (auto-descending ranges), and `head`/`tail` (slicing boundaries).
    - **Coverage Boost**: Significantly increased coverage for `ifelse`, `case_when`, and `identical` (t_boolean.ml), `get` with all lens types (t_get.ml), and all specialized rendering paths in `pretty_print.ml`.
    - **Coverage Integration**: Added the new colcraft coverage tests to the test runner so these scenarios are exercised in regular test execution.
    - **Colcraft Coverage**: Expanded testing for `fill`, `replace_na`, `complete`, `relocate`, `count`, `slice`, `unnest`, `separate`, and `uncount`. Verified `downup` direction logic and regex error handling.
    - **Pretty Printing**: Verified nested collection and visual metadata (Altair) rendering in `pretty_print`.
    - **Help System**: Added regression coverage for invalid input types and missing-documentation cases in `help()` and `apropos()`.
- **Improved Lens Package Coverage**:
    - Significantly increased test coverage for the `lens` package, focusing on custom lenses, pipeline orchestration, and recursive mapping.
    - **Custom Lenses**: Added coverage for Dictionary-based lenses with user-defined `get` and `set` functions.
    - **Pipeline Orchestration**: Verified `node_meta_lens` for `serializer` and `deserializer` fields, and `filter_lens` for batch updates to pipeline node values.
    - **Recursive Mapping**: Added tests for `col_lens` and `idx_lens` across nested Lists of Vectors and DataFrames.
    - **Resilience**: Verified error propagation and halt-on-failure behavior in the variadic `modify()` builtin.
- **Enhanced Arity Error Reporting**:
    - Updated the core evaluator to include function names in arity error messages for all builtins (e.g., `Function `length` expects...`).
    - Standardized arity error expectations across the entire test suite (1944/1944 tests passing).
- **Developer Experience & Coverage Tools**:
    - **Nix-based Coverage**: Introduced the `packages.t-coverage` Nix output for simplified code coverage collection.
    - **Instrumentation Isolation**: Fixed coverage baseline contamination by isolating documentation generation during the Nix build process.
    - **Integrated Reporting**: Bundled `bisect-ppx-report` within the coverage derivation to streamline local reporting workflows.

## [0.51.4] - 2026-04-30

**Status**: Beta  

### AI Agent Onboarding & Context Tiering
- **Tiered Language Reference**:
    - Introduced a tiered system for language reference files (`small`, `medium`, `full`, `huge`).
    - **`huge` reference generation**: Implemented a recursive build process in `docs/build.sh` that concatenates the entire documentation ecosystem into a single, comprehensive reference for high-context agents.
- **Interactive Scaffolding**:
    - Updated `t init` to be fully interactive. The CLI now prompts for the **AI Agent Context Level** during project or package initialization.
    - **`AGENTS.md`**: Automatically generates project-specific onboarding guides for LLMs based on the workspace type.
    - **Automated Deployment**: The chosen reference level is deployed as `T-LANGUAGE-REFERENCE.md` in the project root and automatically added to `.gitignore`.
- **LLM-First Documentation**:
    - Updated the `README`, `Getting Started`, and `LLM Collaboration` guides to emphasize T's unique support for agentic development.

### Language Ergonomics & Auto-Quoting
- **Auto-Quoted Parameters (`$param`)**: 
    - Introduced `$param` syntax in lambda and `function()` parameter lists.
    - Parameters prefixed with `$` automatically capture bare names (like column names) as **Symbols** rather than evaluating them.
    - Simplified the creation of data-wrangling wrappers, removing the need for `enquo()` in simple forwarding cases.
- **Unified `get()` and New `to_symbol()` Builtin**:
    - Added the `to_symbol()` core builtin for programmatic symbol creation.
    - Unified the `get()` dispatcher across `core` and `lens` packages, ensuring a single, stable interface for variable lookup, collection indexing, and lens-based retrieval.
    - **Regression Safety**: Added regression tests to ensure core primitives remain stable when the `lens` package is loaded.

### Structural Integrity & Terminal Error Handling
- **Introduced `StructuralError` Category**:
    - Added `StructuralError` as a new terminal diagnostic code for fundamental pipeline orchestration failures.
    - **DAG Validation**: Dependency cycles, self-referential nodes, and missing sibling node references are now classified as `StructuralError`.
    - **Orchestration Failure**: Materialization errors in `populate_pipeline` (e.g., missing dependencies in `tproject.toml`, missing Nix build tools, or stalled artifact directories) now emit `StructuralError`.
- **Terminal Evaluation Policy**:
    - The core evaluator now treats `StructuralError` as a **terminal event** that bypasses "Resilient-by-Default" (`resilient=true`) settings.
    - This ensures that fundamental infrastructure or topology breaks stop script execution immediately, preventing confusing downstream "cascading gibberish" errors while maintaining resilience for standard data-computation errors (like `1 / 0`).
- **Environment-Aware Failures**:
    - Pipeline dependency checks now respect the `TLANG_AUTO_ADD_PIPELINE_DEPS` environment variable.
    - If auto-injection is disabled or impossible (non-interactive sessions), the system raises a fatal `StructuralError` instead of implicitly continuing into a broken Nix state.

### Pipeline Infrastructure & Lens Orchestration
- **Resolution Stabilization**:
    - Implemented robust lazy resolution for cross-pipeline dependencies and out-of-order pipeline nodes.
    - Fixed a regression where pipeline nodes were returning `unbuilt` states instead of resolved values in complex dependency graphs.
- **Improved Failure Visibility**:
    - Introduced structured `MissingArtifactError` in the lens system to provide precise feedback on unbuilt dependencies during lazy evaluation.
    - Clarified the error contract for `get()` when targeting plotting nodes, ensuring metadata dictionaries are returned predictably.

### First-Class Visual Metadata & Plot Inspection
- **Automated Plot Metadata Capture**: 
    - Implemented infrastructure to automatically extract and persist metadata from visual objects in polyglot pipelines.
    - **R Support**: Capture titles, labels (x, y, color, etc.), mappings, and layers from `ggplot2` objects.
    - **Python Support**: Full metadata extraction and inspection support for `matplotlib` figures, `plotnine` (ggplot-style), `seaborn` grids, `plotly` figures, and `altair` charts.
- **Enhanced `show_plot()` Builtin**:
    - Introduced `show_plot()` to render and open pipeline plot artifacts locally.
    - Supports automatic rendering of R (`ggplot2`), Python (Matplotlib, Seaborn, Plotly, Altair, Plotnine), and Julia (`TidierPlots.jl`, `Plots.jl`, `Makie.jl` via `CairoMakie`) plots within the Nix sandbox.
    - Implemented headless rendering for interactive libraries: Plotly (via `kaleido`) and Altair (via `vl-convert`).
    - **Dependency Automation**: `tlang` now automatically suggests or injects `cloudpickle` when plotting libraries are detected in Python nodes to ensure reliable serialization of complex objects containing lambdas.
- **Transparent `read_node()` for Plots**:
    - `read_node()` now recognizes nodes of class `ggplot`, `matplotlib`, `plotnine`, `seaborn`, `plotly`, `altair`, `tidierplots`, `plotsjl`, or `makie`.
    - Instead of returning an opaque binary artifact, it returns a structured JSON-backed dictionary of the plot's metadata, enabling programmatic verification of visualizations in T scripts.

### Serializable Lens Architecture
- **Refactored Lens Implementation**:
    - Replaced functional closure-based lenses with a structured `VLens` sum type.
    - **Nix-Isolated Persistence**: Lenses can now be serialized to disk and passed between separate Nix-build pipeline nodes without losing their state or functionality.
    - **Unified `get()` Integration**: The `get()` builtin now natively supports `VLens` for data focus, providing a single, consistent interface for variable lookup, indexing, and lens-based retrieval.

### Core Evaluator, Emitter & Documentation Refinements
- **Improved Docstring Coverage**: Added full T-style documentation (descriptions, parameters, examples) for `get()`, `to_symbol()`, and related primitives.
- **Integrated Documentation Tooling**: Verified `t_doc("parse")` and `t_doc("generate")` workflows for extracting and publishing reference pages for new core functions.
- **Auto-Quoting Documentation**: Updated `docs/language_overview.md` and `docs/quotation.md` with comprehensive examples of the new `$param` auto-quoting feature.

### Editor Support & Tree-sitter
- **Official Tree-sitter Grammar**:
    - Introduced a formal Tree-sitter grammar for T in `editors/tree-sitter-t`.
    - Supports robust syntax highlighting, local scope resolution, and language injections.
    - **Polyglot Injections**: Automatically injects R, Python, and Bash syntax highlighting into `<{ }>` blocks when used inside `rn()`, `pyn()`, or `shn()` calls (supporting both named and positional arguments).
    - **Expanded Highlighting**: Highlighting coverage expanded to include ~140+ standard library functions across all core packages.
    - **Editor Integration**: Added documentation and configuration examples for Neovim, Emacs 29+, VS Code, and other Tree-sitter compatible editors.
### Core Evaluator & Emitter Refinements
- **Quarto Wrapper Ergonomics**: Added `qn()` as a first-class convenience wrapper around `node()` with `runtime = Quarto`, matching the existing `rn()` and `pyn()` helpers for R and Python nodes.
- **Improved Pretty Printing**: Updated the core pretty printer to handle complex nested dictionaries and diagnostics summaries more gracefully.
- **Nix Emitter Stability**: Significant updates to `nix_emit_node.ml` to support the new visualization injection logic and improve script-based node robustness.
- **Test Infrastructure**: Added the `get_sym_demo_t` comprehensive demo project with dedicated CI validation and automated assertions.

### Bug Fixes & Refinements
- **Visualization Stability**: Fixed a critical `Printf.sprintf` type error in the Python plot rendering logic that prevented pipeline builds for Python-based visualizations.
- **Improved REPL interaction**: Explicitly flush stdout/stderr around `show_plot` calls so the rendered path is reported cleanly before local viewer launch.
- **Helper Consistency**: Standardized lens helper names and improved internal consistency in `lens.ml`.
- **Pipeline Predicate Scoping**: Fixed a regression where `filter_node(is_na($diagnostics.error))` and `which_nodes(is_na($diagnostics.error))` could evaluate outside the node metadata scope and incorrectly exclude nodes without diagnostics errors.


### Resilient-by-Default Evaluation
- **Global Resilience**: Evaluation now defaults to resilient mode (`resilient=true`). This ensures that scripts and pipelines continue execution upon encountering `VError` values, aligning with the "Errors are Values" philosophy.
- **`--failfast` Flag**: Replaced the `--resilient` CLI flag with `--failfast`. Users can now explicitly opt-in to the usual, common behaviour of short-circuiting upon the first error.
- **`t_make()` & `t_run()` Integration**: Added `failfast` parameter to the main pipeline orchestrator and script runner for granular control.
- **Improved Serialization Restoration**: Fixed a critical bug where `VError` values were deserialized as Dictionaries. The system now correctly restores the native `Error` type across node boundaries, even when using modern JSON interchange.

## [0.51.3] - 2026-04-12

**Status**: Beta  

### Pipeline Infrastructure & Observability
- **First-Class Diagnostics Engine**: 
    - Implemented a comprehensive diagnostics system that captures and classifies "own" vs. "upstream" warnings.
    - Pipeline builds now persist non-terminal warnings and terminal errors as node artifacts.
    - **Soft-Fail Semantics**: Internal node failures no longer halt the entire Nix build; they produce `VError` objects, allowing independent branches to complete.
    - **Diagnostic Suppression**: Introduced `suppress_warnings` combinator to silence high-noise nodes while maintaining background auditability.
    - **Improved Summaries**: Updated build summaries to use plural-safe `node(s)` and `error(s)` formatting, with clear iconographic reporting (`✖`, `✓`, `○`, `?`).
- **Enhanced Interrogation Tools**:
    - **`read_node()` & `read_pipeline()`**: Promoted to first-class tools. They now accept in-memory objects and return structured results with values and diagnostics.
    - **`explain()` function**: Enhanced to surface context, tracebacks, and missingness statistics for pipeline results and errors.
    - **Verbose Logging**: Added `verbose=1` support to pipeline builders, mapping directly to Nix build logs for improved debugging.
- **Architectural Improvements**:
    - **Lazy Evaluation**: Implemented lazy cross-pipeline dependency resolution, allowing expressive and ergonomic pipeline composition.
    - **Resilient Path Resolution**: Fixed repository root discovery for nested builds and Nix sandboxes.
    - **Dependency Traceability**: Automatic injection of `node_name` into all diagnostic records for clear error attribution in complex DAGs.

### Standardized Missingness & "Death to Null"
- **Comprehensive NA Enforcement**:
    - Finalized the T-Lang NA specification for total "No Silent Magic" compliance.
    - **`NAPredicateError`**: Dedicated error code for NA values in boolean contexts, enabling robust logic in `filter()` and `if` expressions.
    - **Strict Guards**: Enhanced logical and comparison operators to raise errors on NA instead of silent propagation.
    - **Optimized Math**: Verified `na_ignore` semantics across all core math transforms (`abs`, `log`, `sqrt`, `exp`, `pow`) and aggregations (`min`, `max`, `sum`, `mean`).
- **Complete Removal of Null**:
    - The `null` keyword and `VNull` type have been completely removed from the language grammar and AST.
    - Unified all previous "nullable" return paths (e.g., missing env vars, empty nodes) to use typed `NA` values.
    - Replaced `is_null()` with `is_na()` as the universal missingness predicate.

### Model Interoperability & Native Scoring
- **Standardized PMML Interchange**:
    - Transitioned to JPMML as the canonical scoring authority via a robust, CSV-based bridge.
    - **Native Ensemble Scoring**: Added native OCaml support for Random Forests, XGBoost, and LightGBM models.
    - **Categorical Expansion**: Implemented automatic dummy-variable/one-hot expansion and interaction term (`:`) resolution in the native `lm()` and `predict()` engines.
    - **`fit_stats()` API**: Unified goodness-of-fit statistics (R², AIC, BIC) into a single, language-agnostic DataFrame output.
- **Native ONNX Inference**:
    - Full support for `^onnx` serialization and native OCaml scoring via `onnxruntime` FFI.
    - Automated feature mapping, metadata extraction, and multi-input/output tensor support.
    - High-performance, memory-safe session management with OCaml GC integration.

### Language Robustness & Interop
- **Strict Equality Semantics**:
    - Enforced scalarity for `==` and `!=`. These now require explicit broadcasting (`.==`) for collections to prevent silent logic errors.
    - **`identical(a, b)`**: New core builtin for deep structural equality of complex objects.
- **Enhanced Data Operations**:
    - **`to_dataframe()` Constructor**: Added support for Dictionary-based construction and automatic scalar recycling.
    - **NSE Safety**: Implemented guarded NSE transformation to prevent unexpected lambda-wrapping of non-NSE builtins.
- **String Column Extraction**: Enhanced `pull()` and column helpers to support `VString` arguments for extraction of special-character column names.

### Project, CI & Test Infrastructure
- **Strict Dependency Declaration**:
    - Finalized the removal of implicit Nix package injection. All requirements must be explicitly listed in `tproject.toml`.
    - Added interactive injection prompts and `TLANG_AUTO_ADD_PIPELINE_DEPS` for CI automation.
- **Environment Stability**:
    - Standardized Nixpkgs pinning via `RSTATS-NIX-DATE` for reproducible, cache-friendly builds.
    - **Serialization Integrity**: Introduced mandatory MD5 digests for all serialized artifacts.
- **CI/CD Stabilization**:
    - Refactored `t_demos` into 30+ dedicated per-demo workflows.
    - Optimized the core test suite to use static interrogation and modern mocks, achieving a stable baseline of **1837/1837** tests passed.
    - Enhanced the test runner with aggregated failure summaries.

### Bug Fixes & Refinements
- **REPL Stability**: Corrected a documentation comment collision in `repl.ml` that was causing compilation errors during scale-wide refactors.
- **Python Node Emitter**: Refined the auto-return logic to ignore trailing comments and whitespace, preventing silent `None` results.
- **Grouped Mutate**: Fixed a regression where assigning constant scalars to grouped DataFrames would fail.
- **Interaction Resolution**: Restored and verified interaction term (`:`) resolution in native linear model scoring.

## Version 0.51.2

**Status**: Beta  
**Release Date**: 2026-03-28

### Features & UX

- **Immutable Update Lenses**: F inalized the lens system with support for deep surgical updates to Dictionaries and DataFrames.
    - Introduced **`modify()`**: A variadic builtin for applying multiple lens transformations in a single pass.
    - Updated **`compose()`**: Now variadic, allowing any number of lenses to be chained into a single declarative path.
    - **Orchestration Lenses**: Added `node_lens()` and `env_var_lens()` for inspecting and modifying Pipeline node results and environment variables.
    - **Collections & Filtering**: Added **`idx_lens(i)`** for positional access in Lists/Vectors, **`row_lens(i)`** for specific DataFrame row targeting, and **`filter_lens(p)`** for predicate-based focus on elements and rows.
    - **Vectorization**: Lenses are fully vectorized, allowing transformations to penetrate nested DataFrames across all rows automatically.
- **`rm()` Function**: New core language feature for removing variables from the environment. Supports symbols, strings, and list-based removal (e.g., `rm(x, y)`, `rm("z")`, `rm(list = vars)`).
- **Asynchronous Build Progress**: Implemented a new streaming build progress reporter in the terminal. Pipeline builds now show real-time "building" and "built" alerts for each node, with high-noise Nix logs filtered by default.
- **First-Class Serializer System**: Introduced a robust, type-safe serialization layer for polyglot pipelines.
    - **Serializer Registry**: Added the `^` symbol prefix for resolving built-in serializers from a centralized registry (e.g., `^csv`, `^arrow`, `^pmml`, `^json`, `^text`).
    - **VSerializer Type**: Serializers are now first-class records containing metadata and language-specific snippets for R and Python.
    - **Foreign Code Enforcement**: Custom polyglot serializers now require foreign code blocks (`<{ ... }>`) for reader/writer snippets, ensuring syntactic separation between T and injected code.
    - **Static Coherence Checks**: The pipeline builder now performs build-time verification to ensure producer and consumer formats match, catching data interchange errors before execution.
- **Error Visibility**: When a pipeline fails, the summary now correctly reports the count of errored nodes (e.g., "[1 node errored]").
- **REPL Interface**: Added a new `t_make()` builtin to the REPL. It defaults to building `src/pipeline.t` and supports optional named arguments (e.g., `max_jobs`, `max_cores`) that pass through to the underlying Nix build.
- **Improved Name Errors**: Added fuzzy matching to `NameError` reporting with "Did you mean ...?" suggestions when an unbound variable is accessed.
- **Pattern Matching (match)**: Introduced the `match` expression for declarative list and error destructuring. Includes support for head/tail patterns, `Error { msg }` patterns, and automatic error propagation for unhandled error values.
- **REPL Responsiveness**: Added explicit `flush stderr` after variable reassignment (`:=`) warnings to ensure they appear promptly in the REPL.
- **Pipeline Sandboxing**: Enhanced `read_node()` to automatically fall back to environment variables (`T_NODE_<name>`) when build logs are unavailable. This enables `read_node` to work inside Nix build sandboxes (e.g., within Quarto nodes or nested pipeline steps) and provides automatic deserialization for Arrow, JSON, and PMML artifacts based on class hints.

### Improved

- **Build Log Inspection**: `read_log()` now returns the Nix build log as a `VString` instead of printing directly. This allows the log to be captured as a variable or formatted with `cat()`.
- **String Printing**: `print()` and `cat()` now correctly handle literal newlines and escape sequences in strings and shell results, ensuring `?<{ls -l}>` and logs display correctly.
- **Project Initialization**: Better `t init` interactive prompts and project scaffolding templates. The `t init` command now defaults to the version of the T binary being used.
- **CLI Interface**: Renamed `t init package` and `t init project` subcommands to `t init --package` and `t init --project` flags for better clarity.
- **Python Node FFI**: Improved dependency handling in `pyn()`. Pipeline nodes are now correctly provided as global variables in the Python runtime.
- **Nix Sandbox Robustness**: Added missing `import os` to Python serialization snippets, ensuring standard library access in the Nix sandbox.
- **CI Reliability**: `t update` now automatically handles untracked `flake.nix` in Git repositories when running in a CI environment (`CI=true`).
- **Nix Support**: Added help for experimental flags and trusted user configuration in `docs/installation.md`.

### Fixed

- **Design Consistency**: Standardized all documentation and examples to reinforce the "**Data Frame First**" principle for function arguments, ensuring compatibility with T's functional piping (`|>`) patterns.
- **Typos**: Fixed documentation typos (e.g., "sterilization" -> "serialization").
- **Example Revisions**: Synchronized all pipeline demos in `t_demos` and `examples/` with the latest first-class serializer system and `^`-prefix notation.
- **Error Message Clarity**: Improved error messages for immutable variable reassignment with actionable suggestions (`Use ':=' to overwrite or rm() to delete the variable`).
- **Global Guide Alignment**: Performed a repository-wide sweep to remove legacy version strings and hardcoded formatting in installation and project guides.

Version history and roadmap for the T programming language.

## [0.51.1] - 2026-03-21

**Status**: Beta
**Release Date**: 21st of March 2026

### Features & CLI

- **New Command**: Introduced `t upgrade` to automatically update projects to the latest T version and refresh the `rstats-on-nix` nixpkgs date.
- **Centralized Versioning**: Version is now managed in a single `VERSION` file and propagated across the project.

### Bug Fixes & Improvements

- **Package Management**: Fixed issues in `t update` and related flake generation logic.
- **Quarto Integration**: Fixed `read_node` substitution in Quarto reports to prevent syntax errors in R/Python chunks.
- **Testing**: Resolved failures in Quarto pipeline tests and improved CI reliability.

## Version 0.51.0 — First Public Release

**Status**: Alpha — Syntax and semantics frozen  
**Release Date**: February 2026

### Package Manager (`t update`)

- **Versioning sync**: `t update` now generates a `flake.nix` that points to this version by default.
- **Improved defaults**: Projects without an explicit `min_version` now use 0.51.0.

### Language Core

✅ **Implemented**:

- Lexer and parser (Menhir)
- Tree-walking interpreter
- Expression-oriented evaluation
- Immutable values
- Dynamic typing with runtime checks
- First-class functions and closures
- **Non-Standard Evaluation (NSE)**: Dollar-prefix column references (`$column_name`) for concise data manipulation

### NSE (Non-Standard Evaluation)

✅ **Implemented**:

- Dollar-prefix syntax: `$column_name` for column references
- Auto-transformation: `$age > 30` → `\(row) row.age > 30`
- Named-arg syntax: `summarize($total = sum($amount))`, `mutate($bonus = $salary * 0.1)`
- Works with all data verbs: `select`, `filter`, `mutate`, `arrange`, `group_by`, `summarize`

### Data Types

✅ **Implemented**:

- Scalars: Int, Float, Bool, String
- Collections: List, Dict
- DataFrames (Arrow-backed)
- Vectors (typed arrays)
- NA (typed missing values)
- Error (structured errors, not exceptions)
- Pipeline (DAG execution)
- Intent (LLM metadata)
- Formula (statistical modeling)
- NA

### Operators

✅ **Implemented**:

- Arithmetic: `+`, `-`, `*`, `/`, `%`
- Comparison: `==`, `!=`, `<`, `>`, `<=`, `>=`
- Logical: `and`, `or`, `not`
- Pipe: `|>` (conditional, short-circuits on error)
- Maybe-pipe: `?|>` (always forwards, including errors)
- Formula: `~` (for regression models)

### Standard Library

✅ **Core Package**:

- `print`, `pretty_print`, `type`, `length`, `head`, `tail`
- `map`, `filter`, `sum`, `seq`
- `is_error`

✅ **Base Package**:

- `error`, `error_code`, `error_message`, `error_context`
- `assert`
- `NA`, `na_int`, `na_float`, `na_bool`, `na_string`, `is_na`

✅ **Math Package**:

- `sqrt`, `abs`, `log`, `exp`, `pow`
- `min`, `max`

✅ **Stats Package**:

- `mean`, `sd`, `quantile`, `cor` (with `na_rm` parameter)
- `lm` (linear regression: `y ~ x`)

✅ **DataFrame Package**:

- `read_csv` (with `separator`, `skip_lines`, `skip_header`, `clean_colnames`)
- `write_csv`
- `nrow`, `ncol`, `colnames`
- `clean_colnames` (symbol expansion, diacritics, snake_case, collision resolution)

✅ **Colcraft Package** (Data Verbs):

- `select`, `filter`, `mutate`, `arrange`
- `group_by`, `summarize`, `ungroup`
- **Window functions**:
  - Ranking: `row_number`, `min_rank`, `dense_rank`, `cume_dist`, `percent_rank`, `ntile`
  - Offset: `lag`, `lead`
  - Cumulative: `cumsum`, `cummin`, `cummax`, `cummean`, `cumall`, `cumany`

✅ **Pipeline Package**:

- `pipeline_nodes`, `pipeline_deps`, `pipeline_node`, `pipeline_run`

✅ **Explain Package**:

- `explain`, `explain_json`
- `intent_fields`, `intent_get`

### Features

✅ **Error Handling**:

- Errors as values (not exceptions)
- Railway-oriented programming with `|>` and `?|>`
- Actionable error messages with suggestions

✅ **NA Handling**:

- Explicit NA (typed: `na_int()`, etc.)
- No automatic propagation
- `na_rm` parameter for aggregations
- Window functions handle NA gracefully

✅ **Pipelines**:

- DAG-based execution
- Automatic dependency resolution
- Deterministic order
- Cycle detection
- Introspection

✅ **Cross-Language Model Interchange (PMML)**:

- Native PMML parser and evaluator in OCaml
- Seamless import of models from R (`lm`) and Python (`scikit-learn`)
- `broom`-style tidy summaries (`summary()`, `fit_stats()`) for imported models
- Native high-performance prediction in T without runtime language dependencies

✅ **Intent Blocks**:

- Structured metadata for LLM collaboration
- Document assumptions, constraints, goals
- Machine-readable format

✅ **Arrow Integration & Data Formats**:

- Zero-copy columnar storage
- CSV reading via Arrow C GLib
- **Parquet & Feather Support**: Full native read/write for Arrow-backed files
- Dual-path operations (native + fallback)
- `explain(df)` surfaces whether a DataFrame is still on the native Arrow path (`storage_backend`, `native_path_active`)
- Supported structural rebuilds now try to stay Arrow-backed by rematerializing into a fresh native table
- **Current limitation**: unsupported builder paths (for example NA-only, to_factor, list, date, or datetime columns) still fall back to pure OCaml/T storage

✅ **Reproducibility**:

- Nix flakes for dependency management
- Deterministic execution
- Frozen syntax and semantics

### REPL

✅ **Implemented**:

- Interactive read-eval-print loop
- Multiline input support
- Persistent environment
- Auto-loading of standard library

### Testing

✅ **Implemented**:

- Unit tests (OCaml)
- Golden tests (T vs R comparison)
- Example-based tests

### Package Management & Flakes (Bug fixes)

✅ **Implemented**:

- `T_PACKAGE_PATH` flake configurations export the exact built derivations rather than raw source maps
- Packages dynamically bundle the local `src/` and `help/` directories instead of silently failing context
- `t-lang` compiler successfully stripped out of packages' default recursive `buildInputs` dependencies
- `help()` UX fallback bypasses closures gracefully by searching locally bound environment lambda variables

### Documentation

✅ **Implemented** (this release):

- README with quick start
- Getting Started guide
- Installation guide
- API Reference (all packages)
- Language Overview
- Data Manipulation Examples
- Pipeline Tutorial
- Architecture guide
- Contributing guide
- Development guide
- Comprehensive Examples
- Error Handling guide
- Reproducibility guide
- LLM Collaboration guide
- FAQ
- Troubleshooting guide
- Changelog (this file)
- **Model Interchange & PMML**: Documentation for cross-language model support and broom-style outputs for imported models.
- **Improved Data Inspection**: Enhanced `glimpse()` documentation for quick DataFrame summaries.
