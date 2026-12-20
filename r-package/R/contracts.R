.tlang_valid_policies <- c("strict", "soft", "warn", "assume")

.tlang_package_versions <- function(packages = NULL) {
  out <- list()
  if (is.null(packages) || length(packages) == 0L) {
    return(out)
  }
  for (pkg in as.character(packages)) {
    ver <- tryCatch(
      as.character(utils::packageVersion(pkg)),
      error = function(e) "unknown"
    )
    out[[pkg]] <- ver
  }
  out
}

.tlang_normalize_check_result <- function(name, res) {
  if (is.logical(res) && length(res) == 1L && !is.na(res)) {
    return(list(
      name = name,
      passed = isTRUE(res),
      message = if (isTRUE(res)) {
        paste0("Check `", name, "` passed.")
      } else {
        paste0("Check `", name, "` failed.")
      },
      expected = NULL,
      actual = NULL
    ))
  }
  if (is.list(res) && !is.null(res$passed)) {
    passed <- isTRUE(res$passed)
    default_msg <- if (passed) {
      paste0("Check `", name, "` passed.")
    } else {
      paste0("Check `", name, "` failed.")
    }
    msg <- if (is.null(res$message)) default_msg else as.character(res$message)
    exp <- if (is.null(res$expected)) NULL else as.character(res$expected)
    act <- if (is.null(res$actual)) NULL else as.character(res$actual)
    return(list(
      name = name,
      passed = passed,
      message = msg,
      expected = exp,
      actual = act
    ))
  }
  list(
    name = name,
    passed = FALSE,
    message = paste0(
      "Check `", name, "` returned unsupported type `", class(res)[1],
      "`; expected scalar logical or list with `passed`."
    ),
    expected = "logical or list",
    actual = class(res)[1]
  )
}

#' Verify an opaque R object against runtime contract checks.
#'
#' Produces an evidence list matching T's canonical `evidence.json` schema
#' (`schema_version = "1.0"`) with `authority = "runtime_verified"` and a
#' `trust` block recording R and package versions.
#'
#' @param obj Any R object (for example a fitted `lm` model or matrix).
#' @param checks Named list of check functions taking `obj` and returning a
#'   scalar logical or a list with `passed`, `message`, `expected`, `actual`.
#' @param node Node name recorded in the evidence.
#' @param policy One of `"strict"`, `"soft"`, `"warn"`, or `"assume"`.
#' @param packages Optional character vector of package names whose installed
#'   versions are recorded in `trust$packages`.
#' @param contract Optional contract metadata list embedded under `output`.
#' @return A list matching T's `evidence.json` schema.
#' @export
verify_object <- function(obj,
                          checks,
                          node = "node",
                          policy = "strict",
                          packages = NULL,
                          contract = NULL) {
  if (!is.character(policy) || length(policy) != 1L || !(policy %in% .tlang_valid_policies)) {
    stop(sprintf(
      "Invalid policy `%s`. Valid policies: %s.",
      as.character(policy)[1],
      paste(.tlang_valid_policies, collapse = ", ")
    ), call. = FALSE)
  }
  if (!is.list(checks) || (length(checks) > 0L && (is.null(names(checks)) || any(!nzchar(names(checks)))))) {
    stop("`checks` must be a named list of functions.", call. = FALSE)
  }

  r_ver <- paste(R.version$major, R.version$minor, sep = ".")
  trust <- list(
    runtime = "R",
    runtime_version = r_ver,
    packages = .tlang_package_versions(packages)
  )

  if (identical(policy, "assume")) {
    ver <- list(status = "unverified", authority = "assumed", checks = list())
    return(list(
      schema_version = "1.0",
      node = as.character(node),
      policy = policy,
      status = "unverified",
      authority = "assumed",
      trust = trust,
      inputs = list(),
      output = list(contract = contract, verification = ver),
      invariants = list()
    ))
  }

  entries <- vector("list", length(checks))
  check_names <- names(checks)
  for (i in seq_along(checks)) {
    nm <- check_names[[i]]
    fn <- checks[[i]]
    if (!is.function(fn)) {
      entries[[i]] <- list(
        name = nm,
        passed = FALSE,
        message = paste0("Check `", nm, "` is not a function."),
        expected = "function",
        actual = class(fn)[1]
      )
    } else {
      entries[[i]] <- tryCatch(
        .tlang_normalize_check_result(nm, fn(obj)),
        error = function(e) {
          list(
            name = nm,
            passed = FALSE,
            message = paste0("Check `", nm, "` raised error: ", conditionMessage(e)),
            expected = NULL,
            actual = "error"
          )
        }
      )
    }
  }

  if (length(entries) == 0L) {
    status <- "unverified"
    authority <- "assumed"
  } else {
    passed_all <- all(vapply(entries, function(e) isTRUE(e$passed), logical(1)))
    status <- if (passed_all) "pass" else "fail"
    authority <- "runtime_verified"
  }

  ver <- list(status = status, authority = authority, checks = entries)
  list(
    schema_version = "1.0",
    node = as.character(node),
    policy = policy,
    status = status,
    authority = authority,
    trust = trust,
    inputs = list(),
    output = list(contract = contract, verification = ver),
    invariants = list()
  )
}

#' Write a runtime contract evidence list to deterministic JSON.
#'
#' @param evidence Evidence list returned by [verify_object()].
#' @param path Output file path.
#' @return The written file path (invisibly).
#' @export
write_evidence <- function(evidence, path) {
  json <- jsonlite::toJSON(evidence, auto_unbox = TRUE, null = "null", pretty = TRUE)
  writeLines(paste0(json, "\n"), con = path, sep = "", useBytes = TRUE)
  invisible(path)
}

#' Read an `evidence.json` file into an R list.
#'
#' @param path Path to the evidence JSON file.
#' @return Parsed evidence list.
#' @export
read_evidence <- function(path) {
  data <- jsonlite::fromJSON(path, simplifyVector = FALSE)
  if (!is.list(data) || (length(data) > 0L && is.null(names(data)))) {
    stop(sprintf("Evidence file `%s` must contain a JSON object.", path), call. = FALSE)
  }
  data
}
