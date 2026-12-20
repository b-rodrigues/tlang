# LLM Context: The T Programming Language

T is a reproducibility-first, functional programming language for data analysis. Its center of gravity is not “scripts that happen to run”, but **Nix-managed, pipeline-structured, polyglot analyses** that remain reproducible over time.

This file is an **LLM-oriented operating manual** for the repository. It is intentionally opinionated: if you generate T code, package code, documentation, or examples, follow the rules and conventions here.

## Documentation Map

When directing users to documentation, use these primary guides in this order:

| Guide | Path | Purpose |
|-------|------|---------|
| Getting Started | `docs/getting-started.md` | Install Nix, scaffold a project, enter the dev shell |
| Your First Pipeline | `docs/first-pipeline.md` | Polyglot hello-world with R, Python, Julia dependencies |
| Data I/O & Formats | `docs/data-formats.md` | Reading/writing CSV, Parquet, Arrow IPC; NA handling; `fetchurl` |
| Pipeline Tutorial | `docs/pipeline_tutorial.md` | Core DAG concepts, node constructors, serializers, functions/include |
| Serializers | `docs/serializers.md` | Data interchange formats, runtime dependency table, custom serializers |
| Project Development | `docs/project_development.md` | `tproject.toml`, R/Python/Julia deps, UV workspaces, `t update` |
| Language Overview | `docs/language_overview.md` | Syntax, types, pipes, NSE, pipelines, `<{ }>` blocks |
| Error Handling | `docs/error-handling.md` | First-class errors, `?|>`, `collect_exceptions()`, failfast |
| Debugging | `docs/debugging.md` | Interactive node debugging, REPL diagnostics |
| API Reference | `docs/api-reference.md` | Complete function reference by package |

## Non-Negotiable Principles

- **Nix is mandatory.** Treat Nix as the only supported installation and environment-management story for T.
  - End users run T with `nix shell --accept-flake-config github:b-rodrigues/tlang`.
  - Contributors develop T itself with `nix develop` and then `dune build` / `dune runtest`.
  - T projects and packages are Nix flakes; `flake.nix` and `flake.lock` pin exact environments.
  - Nix is also the build automation and sandboxing layer for pipelines, cross-language nodes, and Quarto rendering.
- **Pipelines are mandatory for reproducible, non-interactive work.** The normal shape of a serious T program is `pipeline { ... }`, not an ad hoc imperative script.
- **Polyglot execution is first-class.** T can orchestrate native T nodes, R nodes, Python nodes, shell/Bash nodes, and Quarto report nodes.
- **Errors are values, not exceptions.** `|>` short-circuits on `Error`; `?|>` forwards errors so recovery code can inspect them.
- **Missing values are explicit.** `NA` does not silently propagate through aggregations; functions typically require `na_rm = true` when missing values should be dropped.
- **Immutability is the default.** T code should be expression-oriented and pipeline-oriented, with no loops and no mutable variables.
- **Data-first APIs matter.** Standard-library APIs are designed so the data argument comes first, making them pipe-friendly.
- **Standard packages are auto-loaded.** You usually `import` user packages or local `.t` files; the built-in packages are already available in every session.
- **Intent blocks are part of the language design.** T is explicitly designed to support auditable human/LLM collaboration via `intent { ... }` metadata.
- **Node contracts are first-class and verifiable.** `contract(...)`/`col(...)` declare column and invariant guarantees (`row_count_preserved`, `keys_subset_of`, `nrow_between`, `ncol_between`, `monotonic`, `col_compare`) on `node(..., out_contract = ..., in_contract = ...)`; `t check --schema` checks entailment statically, `contract_proofs(p)` reports claims proven over pure `colcraft` chains, `contract_to_gen_spec`/`contract_gen_df` synthesize test data via `propcraft`, Nix derivations verify artifacts (IPC file/stream, Parquet, CSV, JSON) with `t verify` (supporting `T_VERIFY_MAX_BYTES`, `T_VERIFY_REDACT_SAMPLES`), companion packages (`py-package`, `r-package`, `jl-package`) provide `verify_object`/`write_evidence`/`read_evidence` for opaque objects, and `pipeline_overview()`, `t-lsp` hover, `explain()`, and `t provenance` surface the evidence.
- **No Silent Magic.** Never implement "placeholders" that appear to work by secretly substituting requested behavior with a fallback (e.g., never silently use JSON if ONNX is requested but unsupported). If an operation cannot be performed natively and correctly as requested, always throw an explicit error with a helpful message. Transparency and predictability are prioritized over "magical" implicit success.
- **Absolute Explicitness.** No implicit behavior: all configuration, pipeline dependencies, and environment assumptions must be declared explicitly so that the codebase serves as its own complete documentation.
- **Death to Null.** Under no circumstances should `null` be implemented or used. Missingness is handled via `NA` and optionality via `Error` or explicit missing values.
- **Soft-Fail Semantics are first-class.** Pipelines are designed to be resilient. A node computation can "fail" by producing a structured `VError` artifact, which allows the rest of the pipeline to continue and enables programmatic inspection of the failure context.
- **Transparent Interoperation vs. Explicit Introspection.** The evaluator automatically unwraps `VNodeResult` artifacts for standard data operations (math, joins, filters) to ensure a seamless developer experience. However, introspection built-ins (like `explain` and `suppress_warnings`) can opt-out of this behavior to directly manipulate diagnostic metadata.

## Required Workflows

### Install and run T

```bash
nix shell --accept-flake-config github:b-rodrigues/tlang
```

That is the preferred way to get the `t` executable as a user. Do **not** suggest Homebrew, pip, conda, npm, curl installers, or hand-managed OCaml toolchains as alternatives.

### Start a new reproducible workspace

```bash
t init --project   # data-analysis project / pipeline workspace
t init --package   # reusable T package / library
```

Use **projects** for analyses and pipelines. Use **packages** for reusable exported functions.

When scaffolding a project, `t init` copies an AI agent skill file (`.claude/skills/t-project/SKILL.md`) that teaches LLMs how to work with T projects.

### Enter the project or package environment

```bash
nix develop
```

Inside that shell, the project-specific T binary, dependency set, editor tooling (`t-lsp`), and pipeline runtimes are on `PATH`.

### Sync dependencies

- Projects declare dependencies in `tproject.toml`. R dependencies can also use `resolver = "renv"` (strict, `renv.lock` is single source, no auto fix) or `resolver = "renv+toml"` (union of `renv.lock` and `tproject.toml`, suggests `t add R`), or declare git-hosted R packages directly (e.g. `pkg = { git = "https://...", rev = "..." }`). Git R package dependencies can also be auto-detected from `DESCRIPTION`/`NAMESPACE` files. R usage is also discovered generically from node code (roxygen `@import`/`@importFrom` tags, `library()`/`require()` calls, `pkg::` qualifiers), prompting for missing packages before builds.
- New projects ignore the R package fetch cache: scaffolded `.gitignore` lists `.t_r_pkg_cache/` so `git add .` never stages its embedded git checkouts.
- Python dependencies use either the nixpkgs resolver (`packages = ["pandas", "numpy"]`) or the UV workspace resolver (`resolver = "uv"`, `workspace = "python"`) for PyPI-only packages.
- Julia dependencies (`[jl-dependencies]`) set `version = "lts"` (default) or a specific release (`"1.10"`), and list packages from nixpkgs: `packages = ["DataFrames", "CSV", "GLM"]`.
- Packages declare dependencies and metadata in `DESCRIPTION.toml` or project/package metadata generated by the scaffolder.
- After edits, run:

```bash
t update
```

That regenerates or syncs the Nix flake inputs so the environment and pipeline sandboxes stay reproducible.

### Common commands

```bash
t repl
# or simply: t

t run path/to/script.t

t check path/to/script.t                  # structural validation (default: no Nix builds)
t check --schema path/to/script.t          # + column-level schema validation
t check --env path/to/script.t             # + environment/lockfile checks + Nix eval
t check --json path/to/script.t            # machine-readable diagnostics
t check --watch path/to/script.t           # run immediately, then re-run on file save

# REPL-callable versions (same options, returns String):
result = t_check("path/to/script.t")
result = t_check("path/to/script.t", schema = true, json = true)

t diff path/to/script.t                   # compare last two builds (per-node content hashes)
t diff path/to/script.t --json            # structured JSON output

# REPL-callable version (same options, returns String):
result = t_diff("path/to/script.t")
result = t_diff("path/to/script.t", json = true, log_a = 1, log_b = 2)

t fix path/to/script.t                    # apply suggested fixes from t check diagnostics
t fix --dry-run path/to/script.t          # preview fixes without applying

# REPL-callable version (same options, returns String):
result = t_fix("path/to/script.t")
result = t_fix("path/to/script.t", dry_run = true)

t test

# Run tests with structured JSON output (for agents and automation):
t test --json tests/

# JUnit XML output for CI/CD:
t test --format junit tests/

# Filter tests:
t test --only "stats"     # run only tests matching "stats"
t test --not "slow"       # skip tests matching "slow"

# Stop on first failure:
t test --failfast

# List discovered tests without running:
t test --list

# Mark tests exceeding 30s as failed:
t test --timeout 30

# Generate coverage summary (requires instrumented build):
t test --coverage

# Exclude tests with tests/.tignore (one pattern per line)

t doc --parse --generate

t doctor

t demo                                    # interactive demo: pipeline DAG, Nix build, Arrow IPC & caching
t demo --headless                         # non-interactive demo for CI/scripts
```

### CI coverage reporting

- `.github/workflows/test-coverage.yml` runs the OCaml unit suite and the golden test suite under Bisect_ppx coverage instrumentation.
- It uses the same Nix + flake + `rstats-on-nix` Cachix setup as the other GitHub Actions workflows.
- The workflow writes a GitHub step summary with overall source coverage, per-package coverage, and per-function coverage grouped by package.

### Developing the compiler/runtime itself

```bash
nix develop
dune build
dune runtest
```

For coverage-instrumented builds:

```bash
nix build .#t-coverage
# or run directly
nix run .#t-coverage -- run my_script.t
# then generate report
bisect-ppx-report html
```

## Syntax and Semantics That Matter for LLMs

### Core syntax

```t
x = 10
name = "Alice"
add = \(a, b) a + b
result = if (x > 5) "high" else "low"

[1, 2, 3] |> map(\(v) v * v) |> sum

import mypackage
import mypackage[fn1, fn2]
import mypackage[alias = original]
import "helpers.t"[clean_data, normalize]

seq(5)
seq(1, 10, by = 2)

-- Pattern matching
match([1, 2]) { [h, ..t] => h, [] => 0 }
```

String literals support escape sequences: `\n` (newline), `\r` (carriage return), `\t` (tab), `\\` (backslash), `\"` (double quote), `\xHH` (hex byte, e.g. `\x48` for `H`). `str_nchar`, `str_substring`, `slice`, `char_at`, `str_pad`, and `str_trunc` operate on Unicode code points, not raw bytes. `index_of`/`last_index_of` return character indices, and `str_split(s, "")` splits into code points.

Any function can be called as an R-style `%name%` infix operator: `d %within% interval(start, end)` is equivalent to `%within%(d, interval(start, end))`. The lexer only interprets `%name%` as an infix operator when a `%` is immediately followed by an identifier, so modulo (`a % b`) is unaffected.

### Type annotations and inference

T supports optional type annotations on variable assignments. The type checker runs during `t check` and compares annotations against inferred types.

```t
x: Int = 42
y: String = "hello"
z: Bool = x > 10
add = \(a, b) a + b
```

- `x: Int = expr` — annotation is checked against the inferred type of `expr`
- Function types use arrow syntax: `\(Int, Int) -> Int`
- `Int` is compatible with `Float` (relaxed numeric matching), but not vice versa
- `Any` annotation matches anything
- Lambda return types are inferred from the body expression
- Mismatches produce warnings: `Variable 'z' annotated as Int, but expression infers to string.`
- Type annotations are optional — unannotated variables are inferred freely
- Expression-level inference covers `BinOp`, `UnOp`, `IfElse`, `Match`, `ListLit`, `DotAccess`, and `Lambda` return types. Division always infers `Float`; comparison operators infer `Bool`. Builtin calls infer to their documented return types, so annotation and argument checks see through calls.
- `t check` warns on builtin arity mismatches: a non-variadic builtin called with the wrong count warns naming expected and received (pipe-fed values count as one argument). Variadic builtins, unknown names, and locally shadowed names stay silent. This catches calls the evaluator never reaches, such as calls inside lambda bodies. Arity stays warn-only by design: wrong counts have no safe automatic repair, so `t fix` does not touch them.
- `t check` warns on definite argument-type mismatches: inferred argument types are compared against documented parameter types (positionals in order, named by name). Any doubtful position stays silent: missing/`Any`/`Unknown` types, argument-shape vocabulary, `$col`-mentioning expressions, undocumented extras, unknown names. Sites already failing arity are skipped.

The analyzer also propagates types through pipeline operations:
- `mutate` infers column types from expressions
- `select` narrows DataFrame columns to only the selected ones
- `filter`, `arrange`, `group_by`, `ungroup` pass through the base DataFrame type

### Three different literal/block forms

- `[a, b, c]` = List
- `[key: value, ...]` = Dict
- `{ ... }` = Block syntax, **not** a Dict
- `<{ ... }>` = Foreign code block (verbatim R/Python/Julia/Shell code embedded in T). The lexer captures everything up to `}>` as a single `RawCode` token; T never parses or interprets its contents. Required for `rn()`, `pyn()`, `jln()`, `shn()`, and `qn()` node commands. The `?<{ }>` variant (shell escape) runs shell commands immediately and captures stdout.

### Pipe semantics

- `x |> f(...)` passes `x` as the **first** argument.
- `|>` stops immediately if the left-hand side is an `Error`.
- `?|>` forwards the left-hand side even if it is an `Error`, which is how recovery logic is written.

### Non-standard evaluation (NSE)

Inside `colcraft` verbs, use `$col` references:

```t
df
  |> filter($age >= 18)
  |> group_by($segment)
  |> summarize($avg = mean($value, na_rm = true))
```

For T code generation, assume `$col` syntax is the correct style for column references in data verbs.

### Datetime caveat

Treat `chrono::with_tz()` and `chrono::force_tz()` as **label-oriented in the current implementation**. Do not assume full timezone offset conversion unless the surrounding code or docs explicitly account for that limitation.

### Errors and NA

- Construct errors with `error("message")` or `error("Code", "message")`.
- Inspect them with `is_error(x)`, `error_code(x)`, `error_message(x)`, and `error_context(x)`.
- Missingness is explicit via `na()`, `na_int()`, `na_float()`, `na_bool()`, and `na_string()`.
- Use `identical(a, b)` for deep structural equality of complex objects (Dictionaries, DataFrames, Models).

### Imports and visibility

- `import pkg` imports all public names.
- `import pkg[name1, name2]` imports specific names.
- `import pkg[alias = original]` imports with aliases.
- Package functions are public by default; `@private` in T-Doc hides helper functions from importers.

### Intent blocks

```t
intent {
  description: "Analyze customer churn",
  goal: "Identify high-risk groups",
  assumptions: ["Churn = no purchase in 90 days"]
}
```

Use intent blocks to capture assumptions, constraints, required columns, outputs, and other LLM-relevant metadata.

## Pipelines, Runtimes, and Reproducibility

### Pipeline basics

```t
p = pipeline {
  raw = node(command = read_csv("data.csv"), runtime = T)
  clean = raw |> filter($age > 18)
}

build_pipeline(p)
```

Pipelines are DAGs. Nodes can be declared in any order; dependencies are resolved automatically.

**Block Evaluation**: Blocks (`{ ... }`) abort immediately on encountering a `VError`, returning the error rather than continuing evaluation of remaining statements. Nodes that soft-fail and return `VError` conditionally fall back to binary serialization rather than triggering custom serializers like Arrow, preventing crashes.

### Meta-Pipelines and Templates

T supports higher-order composition of pipelines:
- **Meta-Pipelines (`pipeline_of`)**: Composes multiple sub-pipelines into a higher-order DAG with automatic dependency inference — T analyzes cross-pipeline references to determine execution order, so no manual `depends` declarations are needed.
  ```t
  meta = pipeline_of {
    etl   = p_etl,
    stats = p_stats
  }
  ```
- **Automatic Namespacing & Flattening**: Sub-pipeline node names are automatically namespaced (e.g. `etl.raw_data`, `stats.summary`) and meta-pipelines are flattened transparently on access — `meta_flatten` is an internal implementation detail, not a user-facing function.
- **Pipeline Visualization**: `pipeline_to_dot(p, title = na())` and `pipeline_to_mermaid(p, title = na(), flatten = false)` generate Graphviz DOT and Mermaid flowchart representations of any pipeline or meta-pipeline topology. Meta-pipeline sub-pipelines render as grouped subgraph blocks by default (`flatten = true` for flat output). `show_plot(p)` renders the DAG as an interactive browser visualization using the Mermaid output.
- **Lambda Parameters**: Pipelines can be parameterized using standard lambda functions: `\(input) pipeline { ... }`. Outer variables referenced inside the pipeline nodes are automatically substituted with their concrete values during compilation.

### Nix-Native Orchestration & Build Configuration

T relies directly on Nix as its execution engine. Built-in execution functions (`build_pipeline` and `pipeline_run`) map configurations directly to Nix command-line flags:
- **Target Selection**: `targets = [p.node1]` targets only specific derivations (via `-A`).
- **Force Rebuilds**: `force = [p.node1]` forces rebuilding of specific paths (via `--check`).
- **Dry Runs**: `populate_pipeline(p, dry_run = true)` and `build_pipeline(p, dry_run = true)` perform a dry run via Nix, reporting which nodes would hit the local cache (`"cached"`), rebuild (`"build"`), or be downloaded (`"fetch"`), returning the results as a DataFrame.
- **Programmatic Garbage Collection**:
  - `pipeline_gc(p, dry_run = false)` deletes the store paths associated with the pipeline's nodes if safe (unreferenced by other profiles/roots).
  - `t_gc()` executes a global Nix garbage collection (`nix-store --gc`) to safely clean up old, detached derivations directly from the T-Lang REPL.
- **Concurrency Control**: `max_jobs = N` limits compilation parallelism (via `--max-jobs`).
- **Cachix Integration**: `cache = "cachix_cache"` registers extra-substituters dynamically.
- **Remote Builders**: `builders = "builder_config"` offloads computations to remote machines.
- **Environment Whitelisting**: `keep_env = ["VAR"]` forwards specific host environment variables.
- **Sandbox Control**: `sandbox = "strict" | "relaxed" | "none"` configures sandboxing isolation.
- **Derivation & Path Introspection**:
  - `pipeline_to_drv(p)` returns the raw `.drv` paths for each node.
  - `pipeline_to_store(p)` returns the statically resolved realized Nix store output paths without executing a build.
  - `pipeline_cache_status(p)` queries the Nix store to preview which nodes are valid/cached.
- **Session-Wide Defaults**: `set_nix_defaults(nix_options = [...])` sets persistent build options across all pipeline runs.

### Cache Archiving & Introspection

T enables sharing pipeline artifacts between builders:
- **Granular Export**: `export_artifacts(target, archive_path)` packages the Nix store paths of a pipeline `p`, a single computed node `p.node`, or a list/dict of nodes/pipelines into a `.nar` archive.
- **Variadic Import**: `import_artifacts` supports 1-argument unconditional import (`import_artifacts("/path/to.nar")`) or 2-argument verification import (`import_artifacts(p.node1, "/path/to.nar")`) to verify store path signatures.
- **Archive Introspection**: `inspect_artifacts(archive_path)` extracts and queries `.nar` cache metadata inside an isolated, temporary Nix store. It returns an Arrow DataFrame listing the `node` name, `store_path`, `hash`, `size_bytes`, and `references` of the archived artifacts without modifying the host store.

### Node constructors and runtimes

- `node(...)` = fully configurable node constructor
- `rn(...)` = R node wrapper
- `pyn(...)` = Python node wrapper
- `jln(...)` = Julia node wrapper
- `qn(...)` = Quarto node wrapper
- `shn(...)` = shell/Bash node wrapper
- `node(..., runtime = Julia)` = explicit alternative for Julia nodes
- `node(..., runtime = Quarto)` = explicit alternative when you need the fully configurable Quarto form

For Bash-specific syntax, prefer `shn(..., shell = "bash", shell_args = ["-lc"])`.

Useful patterns:

```t
p = pipeline {
  model_r = rn(script = "train.R", serializer = ^pmml)
  model_py = pyn(script = "train.py", serializer = ^pmml)
  model_jl = jln(script = "train.jl", serializer = ^csv)
  report = qn(script = "analysis.qmd")
  cleanup = shn(script = "postprocess.sh")
}
```

### Data interchange and sandboxes

- **Arrow IPC (`^ipc`) and Parquet (`^parquet`)** are the preferred interchange formats for DataFrames (`^ipc` for fastest uncompressed round trip, `^parquet` for compressed storage and external tool sharing).
- Arrow IPC round-trips now preserve nested `nest()`/`unnest()` list-columns with factor and timezone-aware datetime fields, including empty/all-null nested schemas.
- **PMML** is used for model interchange. Now supports native scoring in Julia nodes via `JavaCall` and JPMML.
- **ONNX** artifacts can now be consumed in Julia nodes through `ONNXRunTime.jl`; Julia ONNX export remains explicitly unsupported.
- **JSON** is available for simpler values.
- Plot-producing R, Python, and Julia nodes can expose structured `viz` metadata through `read_node()` / `pretty_print()`, and `show_plot()` can render `ggplot2`, Python plotting backends, `TidierPlots.jl`, `Plots.jl`, and `CairoMakie` artifacts.
- **Companion Packages (`tlang`)**: Light-weight helper packages (named `tlang` in R, Python, and Julia) are made available for all T project. They provide the `read_node()` function for seamless data consumption between languages.
- Nodes run in Nix-managed sandboxes, so R/Python/shell/Quarto/Julia dependencies must be declared in the project/package metadata and synced via `t update`.
- T auto-detects serializer runtime dependencies from your pipeline nodes. When you build, T checks `tproject.toml` and prompts you to add any missing packages before proceeding. Set `TLANG_AUTO_ADD_PIPELINE_DEPS=1` to skip the prompt in CI, or answer per command with `t run --yes <file.t>` / `t run --no <file.t>` (`--no` always wins). See the [Serializer Runtime Dependencies table](docs/serializers.md) for the full mapping of formats to per-runtime packages.

### Quarto specifics

- Add Quarto to `[additional-tools]` in the project/package config (for example `tproject.toml`) and run `t update`.
- T provisions the `tlang` Quarto extension into the project.
- In `.qmd` documents, use `read_node("name")` to consume pipeline artifacts.
- Use `pipeline_copy()` to bring rendered artifacts out of the Nix store and into the local workspace.

## Projects, Packages, Docs, and Editors

### Projects vs packages

- **Project** = analysis workspace, data, scripts, pipelines, pinned environment.
- **Package** = reusable library, exports functions, ships tests and docs.
- **`r-package/`** = companion R package (`tlang`) that mirrors built-pipeline `read_node()` with build-log serializer auto-pick (`readRDS` for `default`, `jsonlite` for `^json`, `arrow` for `^ipc`/`^parquet`) plus `read_node_tree()` for node plus transitive children/parents, `inspect_pipeline()` for per-node build status, frame helpers (`list_logs`, `build_log_to_frame`, `collect_exceptions`), T-named error helpers, and `show_code()` for node source.
- **`py-package/`** = companion Python package (`tlang`) that mirrors built-pipeline `read_node()` with build-log serializer auto-pick (pickle for `default`, stdlib for `^json`, `pandas`/`pyarrow` for `^csv`/`^ipc`/`^parquet`) plus `read_node_tree()` for node plus transitive children/parents, `inspect_pipeline()` for per-node build status, frame helpers (`list_logs`, `build_log_to_frame`, `collect_exceptions`), T-named error helpers, and `show_code()` for node source.
- **`jl-package/`** = companion Julia package (`tlang`) that mirrors built-pipeline `read_node()` with build-log serializer auto-pick (`Serialization` for `default`, `JSON`/`CSV`/`Arrow`/`Parquet2` per format) plus `read_node_tree()`, `inspect_pipeline()`, frame helpers (`list_logs`, `build_log_to_frame`, `collect_exceptions`), T-named error helpers, and `show_code()` for node source, and now exposes DeepDiffs-based Julia artifact diff helpers.

Typical project files:
- `tproject.toml`
- `flake.nix`
- `flake.lock`
- `src/` or `scripts/`
- `data/`
- `_pipeline/`

Typical package files:
- metadata file(s)
- `flake.nix`
- `src/`
- `tests/`
- `docs/`

### T-Doc and generated reference docs

Source-level documentation uses `--#` comments. The generated reference lives in `docs/reference/` and `docs/reference/index.md`. If you need per-function detail beyond the compact index below, consult that generated reference.

### Editor support

- The language server is `t-lsp`.
- It is expected to be launched from inside `nix develop` (or via `direnv use flake`).
- Supported editor integrations are documented for VS Code/Positron, Vim/Neovim, Emacs, and Quarto workflows. On Linux, project `flake.nix` exports R and Python wrappers/library paths compatible with Positron interpreter discovery and startup.
- A shared tree-sitter grammar now lives in `editors/tree-sitter-t` for Neovim, Emacs 29+, and other tree-sitter-based editors; only source files are committed and generated parser artifacts are built locally. *(Contributors: When adding builtins, remember to update highlights in `editors/tree-sitter-t/queries/highlights.scm` as detailed in AGENTS.md)*
- `t init` scaffolds editor integration: an `.envrc` (`use flake`) plus `.vscode/` extension recommendations (T, direnv), so GUI-launched editors inherit the flake environment after one `direnv allow`.

## Standard Packages and Signature Index

All standard packages are auto-loaded. Each package lives under `src/packages/<package>/`.

### `base`

Purpose: assertions, missing values, error values, serialization, JSON, reproducible randomness.

- Assertions and missingness: `assert(condition, message = NA)`, `assert_file_exists(path, message = NA)`, `assert_dir_exists(path, message = NA)`, `assert_size_of_file(path, size, message = NA)`, `assert_non_empty_file(path, message = NA)`, `is_na(x)`, `na()`, `na_int()`, `na_float()`, `na_bool()`, `na_string()`
- Error values: `error(message)`, `error(code, message)`, `error_code(err)`, `error_message(err)`, `error_context(err)`
- Serialization: `serialize(value, path)`, `deserialize(path)`, `t_write_json(value, path)`, `t_read_json(path)`
- Reproducible randomness: `set_seed(seed)`, `sample(x, n = 1, replace = false)`
- Fetching remote assets: `fetchurl(url, sha256?, output?, dest?)` downloads a file via curl (REPL) or Nix `builtins.fetchurl` (pipeline); `prefetch(url)` downloads and computes the SHA-256 hash

### `core`

Purpose: printing, introspection, collections, metaprogramming, filesystem/path helpers, REPL/tooling helpers.

- Printing and output: `print(...)`, `cat(..., sep = " ")`, `pretty_print(x)`, `write_text(text, path)`
- Type and function introspection: `type(x)`, `args(fn)`, `help(name)`, `apropos(query)`, `packages()`, `package_info(name)`, `body(fn)`, `source(fn)`, `is_error(x)`
- Collections and basic control: `length(x)`, `head(x, n = 6)`, `tail(x, n = 6)`, `get(target, [selector], [default])` (data-mask-aware variable lookup inside NSE verbs), `map(xs, fn)`, `sum(xs, na_rm = false)`, `seq(end)`, `seq(start, end, by = 1)`, `ifelse(cond, yes, no)`, `case_when(...)`, `casewhen(...)`
- Metaprogramming: `expr(code)`, `exprs(...)`, `quo(code)`, `quos(...)`, `eval(expr_or_quo)`, `enquo(param)`, `enquos(...)`, `to_symbol(name)`, `get(name)`, auto-quoted parameters like `\(df, $col)`
- Converters: `to_integer(x)`, `to_float(x)`, `to_numeric(x)`, `to_dict(r)` (record to plain Dict for crossing into foreign code)
- Execution and shell/file helpers: `run(command, ...)`, `exit(code = 0)`, `getwd()`, `file_exists(path)`, `dir_exists(path)`, `read_file(path)`, `list_files(path = ".")`, `env(name)`
- Path helpers: `path_join(...)`, `path_basename(path)`, `path_dirname(path)`, `path_ext(path)`, `path_stem(path)`, `path_abs(path)`
- Tooling wrappers discussed in the docs/reference: `t_run(path)`, `t_test()`, `t_doc(...)`

### `dataframe`

Purpose: DataFrame construction, I/O, shape/column introspection, Arrow interop.

- Constructors and I/O: `dataframe(...)`, `read_csv(path, separator = ",", skip_header = false, skip_lines = 0, clean_colnames = false)`, `read_parquet(path)`, `read_ipc(path)`, `write_csv(df, path)`, `write_ipc(df, path)`, `write_parquet(df, path)`
- Introspection and extraction: `colnames(df)`, `nrow(df)`, `ncol(df)`, `glimpse(df)`, `pull(df, col)`, `to_array(df, cols = na())`
- Column name cleaning: `clean_colnames(df)` and the documented normalization helper `clean_names(df)`

### `colcraft`

Purpose: dplyr/tidyr-style tabular verbs, joins, missing-value helpers, factors, and window functions. In these verbs, LLMs should prefer NSE column references such as `$col`.

- Core verbs: `select(df, ...)`, `filter(df, predicate_or_nse)`, `mutate(df, ...)`, `arrange(df, ..., direction = "asc")`, `group_by(df, ...)`, `ungroup(df)`, `summarize(df, ...)`, `rename(df, ...)`, `relocate(df, ..., .before = na(), .after = na())`, `distinct(df, ..., .keep_all = false)`, `count(df, ..., name = "n")`. `distinct` is NaN-aware (repeated NaN rows collapse to one), consistent with `n_distinct`.
- Aggregation helpers: `n()`, `n_distinct(x, na_rm = false)`
- Row helpers: `slice(df, indices)`, `slice_min(df, order_by, n = 1)`, `slice_max(df, order_by, n = 1)`, `slice_sample(df, n = 1, replace = false)`
- Window/ranking helpers: `row_number(x)`, `min_rank(x)`, `dense_rank(x)`, `percent_rank(x)`, `cume_dist(x)`, `ntile(x, n)`, `lag(x, n = 1)`, `lead(x, n = 1)`, `cumsum(x)`, `cummin(x)`, `cummax(x)`, `cummean(x, na_rm = false)`, `cumall(x)`, `cumany(x)`
- Reshaping and expansion: `pivot_longer(df, ..., names_to = "name", values_to = "value")`, `pivot_wider(df, names_from, values_from)`, `complete(df, ..., fill = [:], explicit = true)`, `expand(df, ...)`, `crossing(...)`, `nesting(...)`, `nest(df, ..., name = "data")`, `unnest(df, col)`, `separate(df, col, into, sep = pattern, remove = true)` (PCRE2 UTF-8 pattern), `unite(df, name, ..., sep = "_", remove = true)`, `separate_rows(df, col, sep = pattern)` (PCRE2 UTF-8 pattern), `uncount(df, weights, .remove = true)`
- Missing-value handling: `drop_na(df, ...)`, `replace_na(df, replace = [col: value, ...])`, `coalesce(...)`, `fill(df, ..., .direction = "down")`. `drop_na` works across all column types, including date, datetime, dictionary, and list columns.
- Joins and binding: `left_join(x, y, by)`, `right_join(x, y, by)`, `inner_join(x, y, by)`, `full_join(x, y, by)`, `semi_join(x, y, by)`, `anti_join(x, y, by)`, `cross_join(x, y)`, `bind_rows(...)`, `bind_cols(...)`. Join keys normalize so integer `1` matches float `1.0`.
- Selection helpers used inside `select()`: `starts_with(prefix)`, `ends_with(suffix)`, `contains(pattern)`, `everything()`, `where(predicate)`, `matches(regex)` (PCRE2 in UTF-8 mode — supports `\p{...}` classes), `all_of(names)`, `any_of(names)`, `is_numeric(x)`, `is_character(x)`, `is_logical(x)`, `is_factor(x)`
- Factor helpers: `factor(x, levels = [], ordered = false)`, `to_factor(x)`, `to_factor(x, levels = [], ordered = false)`, `ordered(x, levels)`, `levels(x)`, `fct_infreq(x)`, `fct_reorder(f, x, .desc = false)`, `fct_relevel(f, ..., after = 0)`, `fct_rev(x)`, `fct_recode(x, new = old, ...)`, `fct_collapse(x, new_level = [old1, old2], ...)`, `fct_lump_n(x, n = 10, other_level = "Other")`, `fct_lump_min(x, min, other_level = "Other")`, `fct_lump_prop(x, prop, other_level = "Other")`, `fct_other(x, keep = [], drop = [], other_level = "Other")`, `fct_drop(x)`, `fct_expand(x, ...)`, `fct_c(...)`

### `chrono`

Purpose: parsing, constructing, formatting, extracting, and reasoning about dates, datetimes, periods, durations, and intervals.

- Shorthand parsers: `ymd(x)`, `mdy(x)`, `dmy(x)`, `ydm(x)`, `ymd_h(x)`, `ymd_hm(x)`, `ymd_hms(x)`, `mdy_hms(x)`, `dmy_hms(x)`, `parse_date(x, ...)`, `parse_datetime(x, ...)`
- Current time and constructors: `today()`, `now()`, `make_date(year, month, day)`, `make_datetime(year, month, day, hour = 0, min = 0, sec = 0, tz = "UTC")`, `make_period(...)`
- Extractors: `year(x)`, `month(x, label = false)`, `day(x)`, `mday(x)`, `yday(x)`, `wday(x, label = false)`, `week(x)`, `isoweek(x)`, `isoyear(x)`, `quarter(x)`, `semester(x)`, `hour(x)`, `minute(x)`, `second(x)`, `tz(x)`, `am(x)`, `pm(x)`
- Period and duration constructors: `years(n)`, `months(n)`, `weeks(n)`, `days(n)`, `hours(n)`, `minutes(n)`, `seconds(n)`, `milliseconds(n)`, `microseconds(n)`, `nanoseconds(n)`
- Period accessors: `period_years(p)`, `period_months(p)`, `period_days(p)`, `period_hours(p)`, `period_minutes(p)`, `period_seconds(p)`
- Coercion and formatting: `to_date(x)`, `to_datetime(x)`, `format_date(x, format = na())`, `format_datetime(x, format = na())`
- Rounding and timezone labeling: `floor_date(x, unit)`, `ceiling_date(x, unit)`, `round_date(x, unit)`, `with_tz(x, tz)`, `force_tz(x, tz)`
- Intervals: `interval(start, end)`; `%within%(x, interval)` also works as an infix operator: `d %within% interval(start, end)` (part of the general `%name%` infix-operator syntax)

Current implementation note: timezone relabeling should be treated as a **current implementation limitation**; `with_tz()` and `force_tz()` are presently label-oriented rather than full offset-conversion logic.

### `math`

Purpose: scalar math, trigonometry, rounding, and ndarray/matrix operations.

- Scalar math and rounding: `abs(x)`, `sqrt(x)`, `log(x)`, `exp(x)`, `pow(base, exp)`, `floor(x)`, `ceiling(x)`, `ceil(x)`, `round(x, digits = 0)`, `trunc(x)`, `sign(x)`, `signif(x, digits)`
- Trigonometric functions: `sin(x)`, `cos(x)`, `tan(x)`, `asin(x)`, `acos(x)`, `atan(x)`, `atan2(y, x)`
- Hyperbolic functions: `sinh(x)`, `cosh(x)`, `tanh(x)`, `asinh(x)`, `acosh(x)`, `atanh(x)`
- Arrays and linear algebra: `ndarray(data, shape)`, `shape(x)`, `reshape(x, shape)`, `ndarray_data(x)`, `matmul(a, b)`, `diag(x)`, `inv(x)`, `kron(a, b)`, `transpose(x)`, `cbind(...)`, `iota(n_or_shape)`

### `stats`

Purpose: descriptive statistics, scaling/normalization, linear models, diagnostics, basis functions, PMML/ONNX model I/O, and distribution helpers.

- Aggregation helpers: `n()`, `n_distinct(x, na_rm = false)`
- Descriptive statistics: `mean(x, na_rm = false, weights = NA)`, `median(x, na_rm = false, weights = NA)`, `min(x, na_rm = false)`, `max(x, na_rm = false)`, `range(x, na_rm = false)`, `var(x, na_rm = false, weights = NA)`, `sd(x, na_rm = false, weights = NA)`, `iqr(x, na_rm = false, weights = NA)`, `mad(x, constant = 1.4826)`, `fivenum(x, na_rm = false, weights = NA)`, `quantile(x, probs, na_rm = false, weights = NA)`, `skewness(x, na_rm = false, weights = NA)`, `kurtosis(x, na_rm = false, weights = NA)`, `trimmed_mean(x, trim = 0.1, na_rm = false, weights = NA)`, `winsorize(x, limits = [0.05, 0.05], na_rm = false, weights = NA)`, `cv(x, na_rm = false, weights = NA)`, `mode(x)`, `normalize(x)`, `standardize(x)`, `scale(x)`, `huber_loss(actual, predicted, delta = 1.0)`
- Relationship helpers and distributions: `cor(x, y, na_rm = false, weights = NA, method = "pearson")`, `cov(x, y, na_rm = false, weights = NA)`, `pnorm(x, mean = 0, sd = 1)`, `pt(x, df)`, `pf(x, df1, df2)`, `pchisq(x, df)`, `qnorm(p, mean = 0, sd = 1)`, `qt(p, df)`, `qf(p, df1, df2)`, `qchisq(p, df)`
- Modeling: `lm(data, formula, weights = NA)`, `predict(data, model)`, `summary(model)`, `fit_stats(model)`, `add_diagnostics(data, model)`, `coef(model)`, `conf_int(model)`, `nobs(model)`, `df_residual(model)`, `sigma(model)`, `dispersion(model)`, `vcov(model)`, `compare(model1, model2)`, `residuals(model)`, `add_diagnostics(data, model)`, `score(data, model)`, `anova(model_or_models)`, `wald_test(model, hypothesis)`
- PMML & ONNX: Native evaluation for Decision Trees, Random Forests, XGBoost, and LightGBM via `t_read_pmml()`. Native ONNX inference via `t_read_onnx()` and `^onnx` serialization. Now supports PMML scoring in Julia nodes via `JavaCall` and JPMML, plus Julia ONNX loading through `ONNXRunTime.jl`.
- Basis functions: `cut(x, breaks, ...)`, `poly(x, degree, ...)`

### `pipeline`

Purpose: node construction, pipeline execution, graph inspection, graph rewriting, validation, artifact access, and composition.

- Global pipeline options: `set_pipeline_global_options(pipeline, functions = [:], include = [], env_vars = [:], serializer = NA, deserializer = NA, noop = false, args = [:], shell = NA, shell_args = [], flake = NA, dependencies = NA, runtimes = NA, nodes = NA)` returns a new pipeline with runtime-wide defaults merged into target nodes (all nodes by default; `runtimes`/`nodes` scope the merge to a subset, union when both given; omitting the scoping arguments targets all nodes while an explicit empty list targets none). Merge semantics: `functions`, `include`, `env_vars`, `args`, `shell_args`, `dependencies` prepend global values before per-node values (per-node dict keys win); `serializer`, `deserializer`, `shell`, `flake` override per-node values entirely; `noop = true` forces every node to no-op while `noop = false` has no effect. Original pipeline is unchanged.
- Pipeline node read-back: `pipeline_node_options(pipeline, node)` returns a Dict of a node's fully resolved configuration (runtime, serializer/deserializer, noop, deps, depth, functions, include, env_vars, args, shell, shell_args, flake) after any `set_pipeline_global_options` merges; unknown nodes are a `TypeError`. The Dict includes a `provenance` key reporting the source of every resolved value (global vs node) — the machine-readable companion to `explain(p.node)`.
- Node constructors: `node(command = ..., script = na(), runtime = T, serializer = default, deserializer = default, args = [:], functions = [], include = [], noop = false, flake = na())`, `rn(...)`, `pyn(...)`, `jln(command = ..., script = na(), serializer = ^csv, deserializer = ^csv, functions = [], include = [], noop = false, flake = na())`, `shn(command = ..., script = na(), serializer = text, deserializer = default, args = [], shell = "sh", shell_args = [], functions = [], include = [], noop = false, flake = na())`
- Per-node flake environments: nodes accept an optional `flake` parameter (e.g. `flake = "github:jbedo/rshells"`) to override the project-level Nix environment. Each runtime component (T binary, R packages, Julia path, nixpkgs) is resolved independently from the custom flake when available, falling back to the project-level binding otherwise. Supports `github:`, `gitlab:`, `sourcehut:`, `path:` (absolute and relative) references.
- Static conditionals: `node_when(condition, node_value)` excludes a node from the DAG if condition is falsy at pipeline construction time. `node_fork(cond1, val1, cond2, val2, ..., .default = ...)` selects the first matching branch.
- Execution and artifacts: `populate_pipeline(p, build = false, dry_run = false)`, `build_pipeline(p, targets = na(), force = na(), dry_run = false, max_jobs = na(), cache = na(), builders = na(), keep_env = na(), sandbox = na())`, `pipeline_run(p)`, `read_pipeline(p)`, `read_node(p.name)`, `pipeline_copy(...)`, `inspect_pipeline(p)`, `list_logs()`, `trace_nodes(p)`, `inspect_node(name)`, `rebuild_node(name)`, `warning_msg(node)`, `suppress_warnings(node)`, `build_log_history(p, n = na())`, `node_diff(node_a, node_b, log_a = "latest", log_b = "latest")`, `diff_summary(p)`, `debug_node(node)`, `build_log(p)`, `build_log_to_frame(log)`, `collect_errors(p)`, `error_summary(errors)`, `error_chain(err1, err2)`, `pipeline_to_drv(p)`, `pipeline_to_store(p)`, `set_nix_defaults(nix_options)`, `pipeline_cache_status(p)`, `pipeline_gc(p, dry_run = false)`, `t_gc()`, `export_artifacts(target, archive_path)`, `import_artifacts(target_or_archive, archive_path = na())`, `inspect_artifacts(archive_path)`
- Auto-expansion of dynamic branching patterns: pipelines with `map_pattern(...)`, `cross_pattern(...)`, `slice_pattern(...)`, `head_pattern(...)`, `tail_pattern(...)`, or `sample_pattern(...)` are automatically expanded on `populate_pipeline`, `build_pipeline`, `chain`, `parallel`, `union`, `difference`, `intersect`, and `patch`. `expand_pipeline(p)` still available for explicit use. Supports List, Vector, and DataFrame dependencies; non-T runtime branching requires explicit serializer/deserializer configuration. A foreign block that binds a dependency name conditionally and reads it later fails expansion with a rename request (later reads would see the whole artifact, not the slice); records at any nesting depth are rejected the same way.
- Pipeline structure: `pipeline_nodes(p)`, `pipeline_deps(p)`, `pipeline_node(p, name)`, `pipeline_to_frame(p)`, `pipeline_status(p)`, `pipeline_overview(p, only = "failed")`, `pipeline_overview_markdown(p)`, `pipeline_metrics(p, task = na(), sort_by = na(), descending = false)`, `pipeline_metrics_markdown(p)`, `is_failed(node)`, `node_status(node)`, `pipeline_config_to_frame(p)`, `pipeline_edges(p)`, `pipeline_roots(p)`, `pipeline_leaves(p)`, `pipeline_depth(p)`, `pipeline_cycles(p)`, `pipeline_validate(p)`, `pipeline_assert(p)`, `pipeline_print(p)`, `pipeline_to_dot(p, title = na())`, `pipeline_to_mermaid(p, title = na(), flatten = false)`
- Pipeline structural validation: `pipeline_validate(p)` returns all structural errors without throwing (missing files, unknown runtimes, missing deps, cycles, cross-runtime deserializer gaps, serializer/deserializer coherence, multi-dep deserializer strategies, unknown `^formats` with an `^arrow → ^ipc` hint, closed strategy-dict shape with per-runtime snippet checks, strategies on `Quarto` nodes, `^bin`-only-for-fetchurl) and `pipeline_assert(p)` throws the first error. The same shared validator backs `populate_pipeline`/`build_pipeline` missing-file and serializer checks, the eval-time cross-runtime guard, and `t check` tier 1 — so `t check <file.t>` (no Nix) now surfaces these as structured `file_error`/`type_error`/`structural_error` diagnostics with exit code 1. The `text` format is treated as format-agnostic raw bytes in the serializer coherence and multi-dep checks: shell nodes (and `capture = "stdout"` nodes) may consume any producer format via `$T_INPUT_<dep>`, and typed nodes may read a shell node's raw text output (e.g. with a `^csv` deserializer) without a coherence error.
- Node-level transforms: `filter_node(p, predicate)`, `which_nodes(p, predicate)`, `errored_nodes(p)`,
  `mutate_node(p, ..., where = na())` (mutable fields: `noop`, `serializer`, `deserializer`, `runtime`, `deps`, `functions`, `include`, `env_vars`, `args`, `shell`, `shell_args`, `flake`), `rename_node(p, old_name, new_name)`, `select_node(p, ...)`,
  `arrange_node(p, field, direction = "asc")`
- Set and DAG operations: `union(p1, p2)`, `difference(p1, p2)`, `intersect(p1, p2)`, `patch(p1, p2)`, `swap(p, name, new_node)`, `rewire(p, name, replace = [])`, `prune(p)`, `upstream_of(p, name)`, `downstream_of(p, name)`, `subgraph(p, name)`, `chain(p1, p2)`, `parallel(p1, p2)`, `pipeline_of { ... }`, `meta_flatten(meta)`

### Interactive Debugging (`debug_node`) & Introspection Diffs (`node_diff`)

- **Interactive Node Debugging (`debug_node(node)`)**: Drops developers directly from the T REPL into a sandboxed guest REPL (Python, R, or Julia) of a specific computed node. Within this guest REPL, upstream dependencies are automatically loaded to allow interactive testing and debugging of the node's local logic. To maintain strict reproducibility, imperative package installation commands (such as `pip install`, `install.packages()`, `Pkg.add()`, etc.) are actively intercepted and blocked in both the guest REPL subshells and the main `nix develop` developer shell.
- **Node Output Diffing (`node_diff(node_a, node_b, log_a = "latest", log_b = "latest")`)**: Compares outputs of a specific node across two historical builds (retrieved from build log history). Implements type-sensitive comparison strategies:
  - *DataFrames*: Summarizes schema changes, reports row/column count shifts, lists column-level mean drift, and ignores unchanged NA/NaN cells.
  - *PMML Models*: Compares model regression coefficients and intercepts for linear models, falling back to structural tree comparisons for tree-based models.
  - *Text & Strings*: Computes a colorized, unified diff showing exact line additions and removals.
  - *Scalars/Generic*: Direct value structural equivalence and numeric difference calculations.

### Content-Addressed Build Diffing (`t diff` / `diff_summary`)

- **CLI (`t diff <file.t>`)**: Compares the two most recent builds of a pipeline by reading per-node Nix content hashes from build logs. Reports unchanged, changed, added, and removed nodes; changed nodes carry `reasons` (`runtime`, `serializer`, `dependencies`, or `code-or-data`) and `affected` (newer-build reverse dependency closure). Supports `--json` for structured output and `--log-a`/`--log-b` flags to compare specific build ranks.
- **T function (`t_diff(file, json = false, log_a = 2, log_b = 1)`)**: REPL-callable version of `t diff`. Returns the formatted diff as a string. Same options as CLI.
- **T function (`diff_summary(p)`)**: Returns a DataFrame summarizing per-node differences between the two most recent builds, with columns `name`, `status`, `hash_a`, `hash_b`, `class_a`, `class_b`, `reasons`, `affected`.
- **Per-node hashes**: Extracted from `node_store_paths` after `nix-instantiate --eval` and stored in build log JSON alongside the top-level `pipeline_output` hash.

### Mechanical Fix Application (`t fix`)

- **CLI (`t fix <file.t>`)**: Runs `t check --schema` internally, collects diagnostics with `suggested_fix` values, and applies them to the source file bottom-up (so line numbers don't drift). Use `--dry-run` to preview without modifying; the preview probes the file so it agrees with the real apply — a `rename_node` whose target is still referenced elsewhere is reported as skipped, with a note naming the blocking lines, and an `add_node_arg` whose node is no longer defined in the file is reported as skipped. Text and `--json` share exit codes: `0` when nothing was skipped, `1` when any fix was skipped. Every skipped fix prints an actionable note; `suggest_identifier` notes stay generic because the message already shows the suggestion (`Did you mean …?` or `Valid nodes: …`).
- **T function (`t_fix(file, dry_run = false)`)**: REPL-callable version of `t fix`. Returns the fix summary as a string. Same options as CLI. `apply_fixes` itself is side-effect free — per-fix dry-run previews are returned in `fix_result.dry_run_entries` and rendered by the caller — so the returned string never leaks raw `Would apply:` lines to stdout.
- **Supported fix types**: `rename_column` (replaces column references), `rename_node` (renames a node definition colliding with a reserved name — refused, not auto-applied, when the node is still referenced elsewhere in the file), `add_node_arg` (adds a missing node argument such as `deserializer`), `replace_text` (line/column/boundary-scoped deterministic replacements). `suggest_identifier` and `run_command` are reported but never auto-applied (manual steps). `pin_package_version` is planned.
- **LSP quick-fixes & live artifact hover (`t-lsp`)**: `textDocument/codeAction` exposes `Replace_text` quick-fixes in-editor; `textDocument/hover` on `p.node_name` (verified against pipeline bindings in the document) displays live build status, runtime, serializer, and `foreign_meta` facts from `_pipeline/` with mtime caching.
- **Foreign-node schema hydration (`t check --schema --hydrate-foreign`)**: opt-in flag that hydrates column names and normalized types for non-T (`R`, `Python`, `Julia`) nodes from cached `_pipeline/` build logs and `meta` sidecars so downstream T nodes get column-reference validation while keeping default `t check --schema` strictly static.
- **Canonical formatter (`t fmt` / `t_fmt`)**: `t fmt [--check] [--write|-w] <file.t>` and `t_fmt(path, write = false, check = false)` format `.t` files while preserving comments, multi-line strings, CRLF line endings, and `<{ ... }>` raw code blocks verbatim, with a syntax-validity guard.
- **Reproducibility & audit bundle (`t provenance` / `t_provenance`)**: `t provenance [--format ro-crate|sbom|json] [--output|-o <path>] [--dir <dir>] [--file <file.t>] [--no-meta]` and `t_provenance(format = "ro-crate", output = na(), dir = ".", file = na(), include_meta = true)` emit offline, deterministic RO-Crate 1.1 JSON-LD, CycloneDX 1.5 SBOM, or T-native JSON from `tproject.toml`, `flake.lock`, latest `_pipeline/` build logs + `foreign_meta`, and `intent { ... }` blocks.

Important LLM rule: when the goal is reproducible execution, prefer generating or editing pipeline nodes rather than a monolithic script.

### `explain`

Purpose: value introspection and intent-block inspection.

- Introspection: `explain(x)`, `explain_json(x)`
- Node introspection: `explain(read_node(...))` separates node metadata (`node_name`, `diagnostics`) from explained payload via `contents`
- Pipeline lineage: `explain(p)` lists per-node `dependencies` (direct inputs) and `children` (direct dependents), plus transitive `ancestors` and `descendants` closures (nearest-first, de-duplicated)
- CLI lineage: `t explain --node p.name` prints direct parents and children (and `--json` adds `parents`/`children` arrays) from the static dependency map, plus a `Transitive lineage` line (`ancestors`/`descendants` arrays in JSON) when indirect nodes exist
- Foreign-node metadata: `explain(p.node)` for R/Python/Julia nodes exposes `foreign_meta` from the build-time `meta` sidecar — `kind`, one `dimensions` int list for all array-likes (frames, matrices, vectors), `task`, `n_obs`, `n_features`, `target`, full `formula` (R) and `features` plus free `metrics` for models, `artifact_size`; tree display shows short `features_preview`/`formula_preview` while dot access returns full values; `NA` when unbuilt
- Foreign time-series and ML families: R `ets`/`bats`/`tbats`/`nnetar`/prophet/`garch`/`uGARCHfit`/`varest`/`vec2var` report `time_series` facts (`seasonal_period`, `horizon`, `changepoints`, `order`, `n_equations`); forecast result objects report the `forecast` kind; `zoo`/`xts` read as `series` with `NROW` and start/end (no longer matrices); `glmnet`/`cv.glmnet`, `ranger`, and `catboost.Model` report task, counts, and fit metrics; Python torch/keras models report total `n_params`/`n_layers` (keras adds the optimizer), pmdarima/catboost/sktime/statsforecast report task with `order`/`seasonal_order`/`horizon`/`best_iteration` (darts reports chunk lengths in metrics); Julia `Distributions` values report `distribution` kind with moments, MCMCChains `Chains` report the `chain` kind with `n_draws`/`n_params`/`n_chains`, and Flux models report `n_layers`/`n_params`
- Foreign smooth, mixed, and ML models (R): `mgcv::gam` reports smooth facts (`s(wt)` coefficient names stay visible), nlme `lme`/`gls`, `rq`, `survreg`, `betareg`, `zeroinfl`/`hurdle`, `plm`, `clm`/`clmm`, `vglm`, caret `train` (with `r_squared`), parsnip `model_fit`/`workflow`, e1071 `svm`/kernlab `ksvm`, `gbm`, `C5.0`, `earth`, pls `mvr`, `party::BinaryTree`, `partykit::ctree`, `Mclust`, `dbscan`, `clara`/`fanny`, `mixEM`, FactoMineR `PCA`/`MCA`/`FAMD`/`CA` (0–1 `var_first`), psych `fa`/`principal`, urca `ur.df`/`ur.kpss`/`ca.jo` (`test` kind), coda `mcmc`/`mcmc.list` (`chain` kind), lavaan SEM fits, `dist` objects (`dist` kind), sparse Matrix objects (nnz metric), igraph networks (`graph` kind with `n_nodes`/`n_edges`), fable forecast tables (`forecast` kind with unique-index horizon), mables (`mdl_df`/`model_df`), `smooth`, `dlmFiltered`, R6 keras/torch models, Seurat (`dataset` kind), and `neuralnet`
- Foreign Python ecosystems: imblearn estimators report like sklearn, polars `LazyFrame` and dask frames report schema columns, xarray `Dataset` reports `dataset` kind, HuggingFace transformers models report `n_params` while tokenizers/pipelines report `transformer`, tbats/skforecast/pyspark.ml/networkx report family facts, statsmodels VECM and Markov-regime results report `time_series`, gensim `LdaModel`/`Word2Vec` report topics/vocab, PIL images report `image` kind, NeuralProphet reports `n_params`, and tslearn clusterers report `n_clusters`
- Foreign Julia ecosystems: `CategoricalArray` reports `factor` kind with levels, MLJ machines report model name and task, XGBoost.jl boosters and ARCHModels fits report their facts, Clustering.jl `CmeansResult`/`DbscanResult` report cluster facts (with `DbscanResult` `n_obs` via `assignments`), MultivariateStats `ICA`/`FactorAnalysis`/`PPCA`/`KernelPCA`/`MulticlassLDA` report `dim_reduction`, Graphs.jl networks report `graph` kind with `n_nodes`/`n_edges`, JuMP models report `optimization` kind, SciML ODE problems/solutions report `ode` kind, and GaussianMixtures `GMM` fits report `density`
- CLI: `t explain --node p.name` prints a `Foreign metadata` section (and a `foreign_meta` object with `--json`) from the same sidecar when present
- CLI presentation: `explain(...)` returns regular `Dict` values, and `pretty_print()` (including default REPL/CLI display) renders large or nested `Dict`, `List`, and `Pipeline` outputs as trees for readability.
- Intent helpers: `intent_fields(intent)`, `intent_get(intent, field)`

### `strcraft`

Purpose: string inspection, transformation, formatting, regex operations, and text layout helpers.

- Basic inspection and slicing: `str_nchar(s)`, `is_empty(s)`, `str_substring(s, start, end)`, `slice(s, start, end)`, `char_at(s, i)`, `index_of(s, sub)`, `last_index_of(s, sub)`, `contains(s, sub)`, `starts_with(s, prefix)`, `ends_with(s, suffix)`
- Replacement and normalization: `str_replace(s, pattern, repl)`, `replace_first(s, pattern, repl)`, `to_lower(s)`, `to_upper(s)` (Unicode-aware case mapping via `uucp`), `str_trim(s)`, `trim_start(s)`, `trim_end(s)`, `str_squish(s)`, `str_to_title(s)`
- Formatting and joining: `str_repeat(s, n)`, `str_format(template, values)`, `str_sprintf(fmt, ...)`, `str_join(xs, sep = "")`, `str_string(x)`, `str_split(s, sep)`, `str_flatten(xs, collapse = "")`
- Regex/text-layout helpers: `str_lines(s)`, `str_words(s)`, `str_extract(s, pattern)`, `str_extract_all(s, pattern)`, `str_detect(s, pattern)`, `str_pad(s, width, side = "left", pad = " ")`, `str_trunc(s, width, side = "right", ellipsis = "...")`, `str_count(s, pattern)` — regexes compile as PCRE2 in UTF-8 mode, so `.`, `[...]`, and anchors match Unicode code points and `\p{...}` classes are supported.

Note the overloaded names:
- `contains`, `starts_with`, and `ends_with` also exist as `colcraft` selection helpers.
- `slice` is both a `colcraft` row helper and a `strcraft` substring helper.
- `length` works on strings and collections in `core`, while `str_nchar` is the dedicated string-character-count helper.

### `testcraft`

Purpose: unit-testing primitives, inspired by R's `testthat`. `expect_*` comparisons don't raise directly — they return a `VExpect` value (`Expect_pass`, `Expect_stop msg`, or `Expect_hold msg` on NA) that is truthy/falsy and understood directly by `assert()`.

- Comparison: `expect_equal(actual, expected, tolerance = 1e-9)` — compares scalars, Dates/Datetimes, Factors, DataFrames, Vectors, Lists, and Dicts, reporting the location of the first difference for collections (e.g. which DataFrame column/row, Vector index, or Dict key).
- Inspecting an Expect value: `expect_pass(x)`, `expect_fail(x)`, `expect_msg(x)`
- Numeric relations: `expect_lt(a, b)`, `expect_lte(a, b)`, `expect_gt(a, b)`, `expect_gte(a, b)` — numeric-only comparisons.
- Type/truth: `expect_true(x)`, `expect_false(x)` (strict VBool), `expect_truthy(x)`, `expect_falsy(x)` (loose `is_truthy`), `expect_type(x, t)` (type name match).
- Error checking: `expect_error(expr, class = "", message = "")` — passes if `expr` is an error, optionally filtered by class string or message regex.
- Length: `expect_length(x, n)` — checks length of Vector, List, String, DataFrame, Dict.
- Data frames & Collections: `expect_nrow(df, n)`, `expect_ncol(df, n)`, `expect_colnames(df, names)` (exact order), `expect_has_colnames(data, names)` (subset check), `expect_unique(x)` (uniqueness of Vector/List/DataFrame), `expect_no_na(x, [col])` (absence of NAs), `expect_empty(x)` (empty container/DataFrame check).
- Ranges & Sets: `expect_between(x, min, max)` (closed range numerical bounds), `expect_set_equal(l1, l2)` (order-independent set equality), `expect_fields(x, names)` (Dict keys or List labels), `expect_in(x, values)` (set membership).
- Pattern & String Assertions: `expect_match(s, pattern)` (regex matching), `expect_str_contains(s, sub)` (substring search).
- Test Reporting: `expect_summary(checks)` (summarizes List/Dict of Expect results into a DataFrame report with `check`, `status`, and `message` columns).
- Pipeline node diagnostics: `expect_warning(node, kind = "", message = "")` — passes if node produced a warning, optionally filtering by warning kind string or message regex.
- Pipeline & DAG structure: `expect_pipeline(x)` — checks if `x` is a Pipeline; `expect_nodes(p, expected_names)` — checks all node names (including dynamic branch names); `expect_dependency(p, from, to)` — checks if `to` directly/transitively depends on `from` in the DAG; `expect_has_pattern(p, name)` — checks if node has a dynamic branching pattern (e.g. mapping/crossing).
- Node & runtime configs: `expect_runtime(p, name, rt)` — checks node runtime; `expect_serializer(p, name, ser)` — checks node serializer format; `expect_deserializer(p, name, deser)` — checks node deserializer format; `expect_noop(p, name, bool)` — checks node noop flag.
- Build state: `expect_computed(node)` — checks if node has been successfully built and evaluated.
- Standard usage: `assert(expect_equal(a, b))` — passes silently on `Expect_pass`, raises `AssertionError` with the comparison's own diagnostic message otherwise.

### `propcraft`

Purpose: property-based testing primitives for hardening T's standard library and user packages. Instead of hand-writing fixed cases, you state an invariant and `prop_for_all` checks it over many generated inputs, reporting a deterministic shrunk counterexample on failure. All draws use the shared seeded RNG, so `set_seed(n)` makes every run fully reproducible.

- Runner: `prop_for_all(gen, property, n = 100, max_counterexamples = 1, shrink = true)` — draws `n` values and evaluates the property on each; the property may return a Bool, an `Expect` value, or an Error (failure). Returns an `Expect` value, so `assert(prop_for_all(...))` works inside `t test` files. `max_counterexamples > 1` collects up to that many render-distinct failing inputs (each shrunk) and reports them as numbered blocks.
- Generators are structured `Dict` specs (not closures): `prop_gen_int(min = -10, max = 10)`, `prop_gen_int_range(min, max)`, `prop_gen_float_range(min, max)`, `prop_gen_bool()`, `prop_gen_string_from(chars, min_len, max_len)`, `prop_gen_choice([g1, g2, ...])`, `prop_gen_frequency([[w, g], ...])`, `prop_gen_vector(elem, n)`, `prop_gen_list(elem, n)`, `prop_gen_factor(levels)`, `prop_gen_one_of(values)`, `prop_gen_date_range(start, end)` (Date/Datetime), `prop_gen_ymd(min_year, max_year)` (Date across all days in the year range), `prop_gen_df(columns, nrows = 30, na_prob = 0.1)`.
- `prop_gen_df_from(df, nrows = 30, na_prob = 0.1)` derives a DataFrame generator from a real sample: Int/Float bounds from observed min/max, Strings from observed distinct values, Factors keep their levels, Dates/Datetimes keep their observed range and timezone; empty frames, NA-only columns, and unsupported column types raise explicit errors.
- `prop_gen_fn(fn)` wraps an arbitrary callable as a generator: each draw calls `fn(size)` with the current generation size.
- `prop_stats(gen, n = 100)` probes a generator (size ramp 1..n) and returns a Dict with `n_runs`, `n_errors`, `value_types`, `nested_sizes`, and `elapsed_ms` — useful for sanity-checking derived/custom generators.
- `prop_gen_df` injects typed `NA` values into generated columns according to `na_prob` — the primary tool for catching verbs that mishandle missingness. Leaf scalar columns use a batched fast path so large frames draw quickly.
- `prop_gen_dict(columns, na_prob = 0.1)`: Dict generator — one value per column, same column-spec format as `prop_gen_df`. Between-column cells shrink toward their column's lower bound.
- Combinators: `prop_map_gen(source, fn)`, `prop_such_that(source, pred, max_tries = 100)`, `prop_resize(source, n)`.
- Shrinking is deterministic and only affects the reported message (never pass/fail): ints/strings/lists/vectors shrink toward minimal failing inputs; DataFrames shrink by halving rows down to the empty frame and then minimizing cells to canonical values per column type (`Int` → 0, `Float` → 0.0, `Bool` → false, `String` → "", `Factor` → first level, `Date` → 1970-01-01, `Datetime` → epoch micros 0 + tz), leaving NA cells untouched.
- `prop_gen_ymd(min_year, max_year)`: calendar-day date generator — draws a `Date` uniformly across every day in the inclusive year range. Shrinks toward `Date(min_year-01-01)` (in-domain, not the epoch). `date_range` draws shrink toward the start bound (micros 0 + preserved tz for datetimes).
- Dogfooding: propcraft property tests exercise the colcraft/stats verbs (`mutate`, `arrange`, `filter`, `group_by`+`summarize`, `distinct`, `head`, `slice_sample`, `left_join`, `fill`, `mean`, `sd`, `drop_na`) over generated DataFrames with injected NAs, guarding row-count algebra and `na_rm` invariants; the `math`, `strcraft`, `core`, `chrono`, and `stats` packages are covered with arithmetic identities, string round-trips/idempotence (including multibyte UTF-8 generators), functional primitives, date bounds, date round-trips, and statistical invariants (mode membership, `sd`/`var` consistency, quantile bounds, `cor`/`cov` symmetry); the `dataframe` package is covered with `clean_colnames` laws (length preservation, uniqueness, idempotence, charset) and `write_csv`/`read_csv`, `write_ipc`/`read_ipc`, and `write_parquet`/`read_parquet` round-trips over frames mixing int/float/bool/string/factor/date/datetime columns with injected NAs, ordered factors, and empty frames (Parquet factor/dictionary columns are expected to flatten to plain strings, so the Parquet factor property guards value-level and NA-position fidelity against the originating string column); the `lens` package is covered with dict/list/filter/dataframe lens laws. UTF-8 colcraft properties guard `matches`/`contains` selectors, `separate` (column algebra), and `separate_rows` (row algebra) over multibyte alphabets. The `explain` package is covered with structure-agreement laws: scalar `explain` kinds/types round-trip through `value`, vector `length`/`na_count` agree with `length`/`is_na` on every column, DataFrame `nrow`/`ncol`/`example_rows`/`schema`/`na_stats`/backend fields agree with the frame and its columns, `intent_get`/`intent_fields` agree with the source dict and `explain(i).fields`, and `explain_json` always yields a non-empty string. The `base` package is covered with `serialize`/`deserialize` round-trips over Int/Float/Bool/String scalars and all NA variants, `t_write_json`/`t_read_json` round-trips, `is_na` identity laws over generated non-NA scalars, error-code/message/context/chain round-trips across all 13 error codes, `sample`+`set_seed` determinism, and NA/`assert` interaction invariants. Additional propcraft self-tests harden `prop_map_gen` chains, `prop_resize` overrides, `prop_gen_df` zero-row and single-cell boundaries, `prop_gen_one_of` with NA values, nested `prop_gen_choice` (3 levels), `prop_gen_df` all-NA column type correctness, `prop_for_all` n=1 edge case, block-evaluated error propagation, `prop_gen_df_from` factor-only and single-row frames, and multi-seed `prop_gen_dict` invariants. The `testcraft` package is covered with `expect_equal` identity laws over generated Int/Float/Bool/String scalars, DataFrames, Lists, and Vectors (including `tolerance` comparisons), `expect_nrow`/`expect_ncol`/`expect_length` dimension identity over generated DataFrames and Vectors, `expect_true`/`expect_false` correctness and NA-hold semantics, `expect_between` range invariants, `expect_set_equal` order-independence, `expect_unique` over generated vectors, `expect_no_na` over clean DataFrames, `expect_str_contains` with generated strings, `expect_fields` over generated Dicts, `expect_in` over generated ranges, `expect_match` regex checks, and `expect_summary` DataFrame production. The dogfooding suite has surfaced and driven fixes for byte-based UTF-8 bugs, Unicode case mapping, NSE handling of nested verb calls, byte-based regex in the colcraft selection helpers, `separate`, and `separate_rows`, and dictionary-level resolution for factor-grouped `count`/`summarize` in the native Arrow group-by path.
- Standard usage: `set_seed(42)` then `assert(prop_for_all(prop_gen_int_range(0, 100), \(x) x >= 0))`. For a scoped, single-expression run that leaves the surrounding RNG untouched, use `with_seed(seed, \(u) ...)`.
- `prop_gen_between(min, max)`: bounded int generator with in-domain shrinking — counterexamples shrink toward the lower bound (the "floor") instead of 0. Inside `prop_gen_df`, between-column cells minimize to `VInt min`.
- `prop_show_spec(spec)`: render a generator spec back to T source text; the rendered output rebuilds a behaviorally equivalent generator (identical draws under the same seed).
- `prop_named(name, property)` + `prop_test(named, gen, n = 100, max_counterexamples = 1, shrink = true, shrink_verify = false)`: named properties as plain Dicts — define once, test against many generators; failure reports include the property name.
- `shrink_verify = true` (opt-in on `prop_for_all` and `prop_test`): exhaustive shrink re-verification uncaps the per-level candidate limit (default 32), guaranteeing the reported counterexample is truly minimal.

Disambiguation rule of thumb for LLMs:
- inside `select(...)`/selection-helper contexts, prefer the `colcraft` helper meaning;
- with a `DataFrame` first argument, `slice(df, ...)` means row slicing;
- with `String` arguments, `contains(...)`, `starts_with(...)`, `ends_with(...)`, and `slice(...)` mean the `strcraft` string operations.

## Other Important Builtins Referenced in the Docs

These are part of the broader user-facing tooling story and are worth knowing even when they do not map 1:1 to `src/packages/<pkg>/` files:

- Scaffolding and dependency management: `scaffold_project(...)`, `scaffold_package(...)`, `update_flake_lock(...)`
- Quality tooling: `run_doctor(...)`
- Test/doc wrappers: `t_test(only = [], not = [], failfast = false, timeout = NA, verbose = false)`, `t_doc(...)`, `t_run(...)`

## Practical LLM Guidance

When generating T code, default to this shape:

1. Put reproducible work in `pipeline { ... }`.
2. Use `node`, `rn`, `pyn`, `shn`, and `runtime = Quarto` deliberately.
3. Keep the data argument first so `|>` reads naturally.
4. Use `$col` in `colcraft` verbs.
5. Handle `Error` and `NA` explicitly.
6. Assume Nix is responsible for installation, dependency resolution, build automation, and runtime isolation.
7. For projects, start with `t init --project`; for reusable libraries, start with `t init --package`.
8. For function-level details, consult `docs/reference/index.md` and the generated per-function reference pages.

## Release and Upgrade Workflows

### Upgrading a T project (Users)

To keep a T project updated with the latest language version and a fresh `nixpkgs` date:

```bash
t upgrade
```

This command automatically:
1.  Fetches the latest T version from GitHub.
2.  Retrieves today's date for the `rstats-on-nix` nixpkgs fork.
3.  Updates `tproject.toml` with the new values.
4.  Regenerates `flake.nix` and runs `nix flake update`.

- **Optional UV/uv2nix Python environments**: Projects can set `[py-dependencies].resolver = "uv"` and point `workspace` at a locked UV project, letting T generate a uv2nix-backed Nix Python environment while preserving nixpkgs as the default resolver.
