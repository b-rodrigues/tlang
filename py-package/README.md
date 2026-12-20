# tlang Python package

This companion Python package provides a Python `read_node()` helper for reading
artifacts from built T pipelines.

## Installation

Do not install this helper with `pip`. In a T project, declare your Python
dependencies in `tproject.toml`, run `t update`, and re-enter `nix develop`;
the `tlang` helper is then available from that project shell.

## Usage

By default, `read_node()` picks the reader from the build-log `serializer`
field, so JSON, CSV, IPC, and Parquet nodes load without extra arguments:

```python
from tlang import read_node

model = read_node("model")    # default serializer -> pickle
table = read_node("features") # ^json -> json.load, ^csv -> pandas.read_csv
```

When a node uses `^json` but the reader fails, the error names the expected
reader. When `^csv`, `^ipc`, or `^parquet` need `pandas`/`pyarrow`, the error
tells you to declare them in `tproject.toml`. `^pmml`, `^onnx`, and `^bin` have
no built-in reader: use `return_path=True` plus a custom deserializer.

Cross-language notes: `^json` returns plain dicts and lists, while R
simplifies vectors. `^text` returns exact file bytes, matching Julia and R.

Pass a custom deserializer to override the automatic choice:

```python
import pyarrow.ipc as ipc
from tlang import read_node

table = read_node("features", deserializer=lambda path: ipc.open_file(path).read_all())
```

You can also target a specific historical build log:

```python
older_model = read_node("model", which_log="20260221")
```

## Read a node with its children

Use `read_node_tree()` to load a node plus its transitive children (nodes
that depend on it), parents, or both. Each node keeps its own automatic
serializer unless you override it:

```python
from tlang import read_node_tree

all_nodes = read_node_tree("clean_data")                    # clean_data + children
all_nodes = read_node_tree("clean_data", include="both")    # parents + children
all_nodes = read_node_tree("clean_data", on_unreadable="path")  # unreadable nodes come back as path/serializer records
```

## Inspect the pipeline

Use `inspect_pipeline()` to list every node with its runtime, serializer,
dependencies, build status, class, and artifact path. It reads the latest
build log, or falls back to `dag.json` with `status = "unbuilt"` when
nothing is built yet:

```python
rows = tlang.inspect_pipeline()
print(rows)
```

Frame helpers that mirror T's pipeline tools:

```python
logs = tlang.list_logs()  # build logs, newest first
rows = tlang.build_log_to_frame()  # one row per node: name, status, duration, path
errs = tlang.collect_exceptions()  # error and warning rows
cfg = tlang.pipeline_to_frame()  # one row per node: name, runtime, serializer, deps, depth, command_type
full = tlang.pipeline_config_to_frame()  # all T config columns; unknown provenance is None
```

`pipeline_to_frame()` mirrors T's static config table. `deserializer` and
`noop` are always `None` because build logs do not store them.
`command_type` is `"script"` for `script =` nodes, `"command"` for inline
nodes, else `None`. `pipeline_config_to_frame()` returns all T column
names, but only `name`, `runtime`, `depth`, `command_type`, `serializer`,
and `n_deps` come from files. Every `prov_*`, `shell`, `flake`, and other
count column is `None` (unknown, not zero).

Explore one node and read failures (same names as T):

```python
info = tlang.inspect_node("model")  # runtime, deps, children, status, error, warnings
lin = tlang.lineage("model")  # transitive parents and children
msg = tlang.error_msg("model")  # error text, like T (raises TypeError when healthy)
msg = tlang.warning_msg("model")  # warnings, like T
code = tlang.error_code("model")  # error code; error_context("model") gives the context dict
print(tlang.show_code("model"))  # node source for copy-paste tweaking
print(tlang.show_code("model", verify=True))  # also check the script hash
```

A single unreadable node aborts the tree by default. Use
`on_unreadable="path"` or `"skip"` for pipelines with model artifacts
downstream. With `"path"`, an unreadable node maps to a
`{"path", "serializer"}` record holding the artifact path and the build-log
serializer, so you can recover manually. Both fallbacks warn naming the node,
the serializer, the artifact path, and the error.

## Diff Python artifacts

Use the bundled unified-diff helpers to compare Python-native artifacts that do
not have a direct T equivalent, such as pickled model objects or custom classes:

```python
from tlang import diff_nodes

diff = diff_nodes("weights", "weights", which_log_a="20260501", which_log_b="latest")
print(diff["kind"])
print(diff["summary"])
```


## Inspect pipeline DAG

Get the nodes and their dependencies as a dictionary:

```python
import tlang

nodes = tlang.pipeline_nodes()
print(nodes)
```

## Runtime contract verification

Verify opaque Python objects (fitted models, tensors, dicts) that `t verify`
cannot inspect on disk, and emit canonical `evidence.json` (`schema_version =
"1.0"`, `authority = "runtime_verified"`) with a `trust` block recording Python
and package versions:

```python
from tlang import read_evidence, verify_object, write_evidence

ev = verify_object(
    model,
    {
        "has_coef": lambda m: hasattr(m, "coef_"),
        "expected_width": lambda m: {
            "passed": m.coef_.shape[1] == 2,
            "message": "expected 2 features",
            "expected": 2,
            "actual": m.coef_.shape[1],
        },
    },
    node="fit_py",
    policy="strict",
    packages=["scikit-learn"],
)
write_evidence(ev, "evidence.json")
loaded = read_evidence("evidence.json")
```

Set `policy="assume"` to skip running checks (`status="unverified"`,
`authority="assumed"`). Exceptions raised inside check functions are captured
as failed check entries. Missing packages record version `"unknown"`.
