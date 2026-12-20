\name{verify_object}
\alias{verify_object}
\alias{write_evidence}
\alias{read_evidence}
\title{Runtime contract verification for opaque R objects}
\usage{
verify_object(
  obj,
  checks,
  node = "node",
  policy = "strict",
  packages = NULL,
  contract = NULL
)

write_evidence(evidence, path)

read_evidence(path)
}
\arguments{
  \item{obj}{Any R object (for example a fitted \code{lm} model or matrix).}

  \item{checks}{Named list of check functions taking \code{obj} and returning
  either a scalar logical or a list with \code{passed}, \code{message}, and
  optional \code{expected} and \code{actual} fields.}

  \item{node}{Node name recorded in the evidence.}

  \item{policy}{Enforcement policy: \code{"strict"}, \code{"soft"},
  \code{"warn"}, or \code{"assume"}.}

  \item{packages}{Optional character vector of package names whose installed
  versions are recorded in \code{trust$packages} (missing packages record
  \code{"unknown"}).}

  \item{contract}{Optional contract metadata list embedded under
  \code{output$contract}.}

  \item{evidence}{Evidence list returned by \code{verify_object()}.}

  \item{path}{File path to write or read \code{evidence.json}.}
}
\value{
\code{verify_object()} returns a list matching T's canonical
\code{evidence.json} schema (\code{schema_version = "1.0"},
\code{authority = "runtime_verified"} or \code{"assumed"}).
\code{write_evidence()} returns \code{path} invisibly.
\code{read_evidence()} returns the parsed evidence list and errors if the
JSON root is not an object.
}
\description{
Opt-in runtime verification helpers for non-tabular R objects that
\code{t verify} cannot inspect on disk. Records runtime and package versions
in a \code{trust} block so T tooling (\code{t-lsp} hover, \code{explain()},
and \code{t provenance}) can display the verification authority accurately.
}
\examples{
\dontrun{
ev <- verify_object(
  list(coef = c(1.0, 2.0)),
  list(has_coef = function(o) "coef" \%in\% names(o)),
  node = "fit_r",
  packages = c("stats")
)
write_evidence(ev, "evidence.json")
loaded <- read_evidence("evidence.json")
}
}
