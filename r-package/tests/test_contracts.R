source(file.path("R", "contracts.R"))

assert_eq <- function(actual, expected, label) {
  if (!identical(actual, expected)) {
    stop(sprintf("FAIL [%s]: expected %s, got %s", label, deparse(expected), deparse(actual)), call. = FALSE)
  }
}

assert_true <- function(cond, label) {
  if (!isTRUE(cond)) stop(sprintf("FAIL [%s]", label), call. = FALSE)
}

# 1. Passing checks and trust block
ev <- verify_object(
  list(coef = c(1.0, 2.0)),
  list(
    has_coef = function(o) "coef" %in% names(o),
    two_params = function(o) list(passed = length(o$coef) == 2L, message = "ok", expected = 2, actual = length(o$coef))
  ),
  node = "fit_r",
  packages = c("stats", "nonexistent_tlang_test_pkg")
)
assert_eq(ev$schema_version, "1.0", "schema_version")
assert_eq(ev$status, "pass", "pass status")
assert_eq(ev$authority, "runtime_verified", "authority")
assert_eq(ev$trust$runtime, "R", "runtime")
assert_eq(ev$trust$packages$nonexistent_tlang_test_pkg, "unknown", "missing pkg version")
assert_true(nzchar(ev$trust$packages$stats) && ev$trust$packages$stats != "unknown", "stats version")

# 2. Failure and exception handling
ev_fail <- verify_object(
  list(),
  list(ok = function(o) TRUE, boom = function(o) stop("broken")),
  node = "m",
  policy = "warn"
)
assert_eq(ev_fail$status, "fail", "fail status")
assert_eq(ev_fail$policy, "warn", "warn policy")
assert_true(grepl("broken", ev_fail$output$verification$checks[[2]]$message), "error captured")

# 3. Assume skips checks
called <- FALSE
ev_assume <- verify_object(
  list(),
  list(c = function(o) { called <<- TRUE; FALSE }),
  policy = "assume"
)
assert_true(!called, "assume skips check")
assert_eq(ev_assume$status, "unverified", "assume status")
assert_eq(ev_assume$authority, "assumed", "assume authority")

# 4. Round-trip write/read
tmp <- tempfile(fileext = ".json")
on.exit(unlink(tmp), add = TRUE)
write_evidence(ev, tmp)
loaded <- read_evidence(tmp)
assert_eq(loaded$status, "pass", "roundtrip status")
assert_eq(loaded$node, "fit_r", "roundtrip node")
assert_eq(loaded$authority, "runtime_verified", "roundtrip authority")

# 5. Invalid policy and unnamed checks
assert_errors <- function(expr, label) {
  errored <- tryCatch({ force(expr); FALSE }, error = function(e) TRUE)
  assert_true(errored, label)
}
assert_errors(verify_object(list(), list(), policy = "bogus"), "invalid policy errors")
assert_errors(verify_object(list(), "not_a_list"), "non-list checks errors")
assert_errors(verify_object(list(), list(function(o) TRUE)), "unnamed checks errors")

# 6. Empty checks -> unverified/assumed
ev_empty <- verify_object(list(), list(), node = "empty")
assert_eq(ev_empty$status, "unverified", "empty status")
assert_eq(ev_empty$authority, "assumed", "empty authority")

# 7. Non-function entry, unsupported return type, and contract embedding
contract_meta <- list(schema_version = "1.0", name = "model_c")
ev_edge <- verify_object(
  list(),
  list(not_fn = 123, bad_ret = function(o) 42),
  node = "edge",
  contract = contract_meta
)
assert_eq(ev_edge$status, "fail", "edge fail status")
assert_true(grepl("not a function", ev_edge$output$verification$checks[[1]]$message), "non-fn message")
assert_true(grepl("unsupported type", ev_edge$output$verification$checks[[2]]$message), "bad return message")
assert_eq(ev_edge$output$contract$name, "model_c", "contract embedded")

# 8. Non-object JSON rejected
bad_tmp <- tempfile(fileext = ".json")
on.exit(unlink(bad_tmp), add = TRUE)
writeLines("[1, 2, 3]", bad_tmp)
assert_errors(read_evidence(bad_tmp), "read_evidence rejects JSON array")

cat("R contracts tests passed!\n")
