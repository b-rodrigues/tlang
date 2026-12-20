# tlang R package

This companion R package provides an R `read_node()` helper for reading
artifacts from built T pipelines.

## Installation

Do not install this helper with `install.packages()`. In a T project, declare
your R dependencies in `tproject.toml`, run `t update`, and re-enter
`nix develop`; the `tlang` helper is then available from that project shell.

## Usage

By default, `read_node()` picks the reader from the build-log `serializer`
field, so JSON, CSV, IPC, and Parquet nodes load without extra arguments:

```r
library(tlang)

model <- read_node("model")      # default serializer -> readRDS()
table <- read_node("features")   # ^json -> jsonlite::read_json(), ^csv -> read.csv()
```

When a node uses `^ipc` or `^parquet` but `arrow` is not installed, the
error tells you to declare it in `tproject.toml` (`arrow` is in `Suggests`).
`jsonlite` ships in `Imports`, so `^json` always loads. `^pmml`, `^onnx`, and
`^bin` have no built-in reader: use `return_path = TRUE` plus a custom
deserializer.

Cross-language notes: `^json` simplifies vectors (`simplifyVector = TRUE`), so
arrays of records can come back as data frames, while Python and Julia return
plain dicts and lists. `^text` returns exact file bytes, matching Python and
Julia.

Pass a custom deserializer to override the automatic choice:

```r
table <- read_node(
  "features",
  deserializer = arrow::read_ipc_file
)
```

You can also target a specific historical build log:

```r
older_model <- read_node("model", which_log = "20260221")
```

## Read a node with its children

Use `read_node_tree()` to load a node plus its transitive children (nodes
that depend on it), parents, or both. Each node keeps its own automatic
serializer unless you override it:

```r
library(tlang)

tree <- read_node_tree("clean_data")                    # clean_data + children
tree <- read_node_tree("clean_data", include = "both")  # parents + children
tree <- read_node_tree("clean_data", on_unreadable = "path")  # unreadable nodes come back as path/serializer records
```

## Inspect the pipeline

Use `inspect_pipeline()` to list every node with its runtime, serializer,
dependencies, build status, class, and artifact path. It reads the latest
build log, or falls back to `dag.json` with `status = "unbuilt"` when
nothing is built yet:

```r
tbl <- inspect_pipeline()
print(tbl)
```

Frame helpers that mirror T's pipeline tools:

```r
logs <- list_logs()                    # build logs, newest first
tbl <- build_log_to_frame()            # one row per node: name, status, duration, path
errs <- collect_exceptions()           # error and warning rows
cfg <- pipeline_to_frame()             # one row per node: name, runtime, serializer, deps, depth, command_type
full <- pipeline_config_to_frame()     # all T config columns; unknown provenance is NA
```

`pipeline_to_frame()` mirrors T's static config table. `deserializer` and
`noop` are always `NA` because build logs do not store them.
`command_type` is `"script"` for `script =` nodes, `"command"` for inline
nodes, else `NA`. `pipeline_config_to_frame()` returns all T column names,
but only `name`, `runtime`, `depth`, `command_type`, `serializer`, and
`n_deps` come from files. Every `prov_*`, `shell`, `flake`, and other count
column is `NA` (unknown, not zero).

Explore one node and read failures (same names as T):

```r
info <- inspect_node("model")          # runtime, deps, children, status, error, warnings
lin <- lineage("model")                # transitive parents and children
msg <- error_msg("model")              # error text, like T
msg <- warning_msg("model")            # warnings, like T
code <- error_code("model")            # error code; error_context("model") gives the context dict
cat(show_code("model"))                # node source for copy-paste tweaking
cat(show_code("model", verify = TRUE)) # also check the script hash
```

A single unreadable node aborts the tree by default. Use
`on_unreadable = "path"` or `"skip"` for pipelines with model artifacts
downstream. With `"path"`, an unreadable node maps to a
`list(path, serializer)` record holding the artifact path and the build-log
serializer, so you can recover manually. Both fallbacks warn naming the node,
the serializer, the artifact path, and the error.


## Diff R artifacts

Use the bundled diffobj-based helpers to compare R-native artifacts such as
models, lists, or custom S3 objects:

```r
library(tlang)

diff <- diff_nodes("model", "model", which_log_a = "20260501", which_log_b = "latest")
print(diff$kind)
print(diff$summary)
```


## Inspect pipeline DAG

Get the nodes and their dependencies as a data frame:

```r
nodes <- pipeline_nodes()
print(nodes)
```

## Runtime contract verification

Verify opaque R objects (fitted models, matrices, S3/S4 objects) that `t verify`
cannot inspect on disk, and emit canonical `evidence.json` (`schema_version =
"1.0"`, `authority = "runtime_verified"`) with a `trust` block recording R and
package versions:

```r
library(tlang)

ev <- verify_object(
  fit,
  list(
    is_lm = function(m) inherits(m, "lm"),
    two_coefs = function(m) list(
      passed = length(coef(m)) == 2L,
      message = "expected 2 coefficients",
      expected = 2,
      actual = length(coef(m))
    )
  ),
  node = "fit_r",
  policy = "strict",
  packages = c("stats")
)
write_evidence(ev, "evidence.json")
loaded <- read_evidence("evidence.json")
```

Set `policy = "assume"` to skip running checks (`status = "unverified"`,
`authority = "assumed"`). Errors raised inside check functions are captured as
failed check entries. Missing packages record version `"unknown"`.
