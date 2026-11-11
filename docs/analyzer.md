# Static parser performance analysis

Load the optional ASDF system `cnvrs/analyzer`; its API is in the package of
that name. The main `cnvrs` system does not load or run the analyzer.

```lisp
(asdf:load-system :cnvrs/analyzer)

(cnvrs/analyzer:write-report
 (cnvrs/analyzer:analyze-grammar
  '((statement (or (and names :equals value)
                  (and names :colon type)))
    (names (+ :identifier))
    (value :number)
    (type :identifier))))
```

This reports `:unbounded-shared-prefix` on `statement`: either alternative may
need to traverse all of `names` before reaching its distinguishing token.
Factoring the common call moves the decision after it:

```lisp
(statement (and names (or (and :equals value) (and :colon type))))
```

In ANTLR syntax the equivalent suggestion is:

```antlr
statement : names ('=' value | ':' type) ;
```

These are review suggestions. Factoring can change tree shape, labels, action
timing, predicate visibility, or precedence. The analyzer never edits a grammar.

## Inputs and reports

`analyze-grammar` accepts native `(rule-name expression)` pairs, a `defparser`
definition (including `:rules-only t`), a definition returned by
`cnvrs/antlr4:parse`, or a compiled parser. Combined definitions contribute only
their parser rules. Lexer-only inputs are rejected.

The result is an `analysis-report` with `mode` (`:static`), `diagnostics`,
`statistics`, and `complete-p`. Each diagnostic has:

- `code`, `severity` (`:info` or `:warning`), and the exact Lisp `rule` symbol.
- `path`: zero-based child indexes within that rule's precedence-normalized
  expression. These are structural locations, not ANTLR alternative indexes.
- `expression`: the CNVRS expression at that location.
- `source`: original ANTLR rule metadata when available.
- `message`, a list of textual `suggestions`, and an `evidence` plist.

Evidence for alternative conflicts includes zero-based `:alternatives` indexes
in the normalized choice, `:overlap`, `:shared-prefix`, and
`:predicate-present`. Token sets use `(:token value)`, `(:eof)`, `(:any)`, and
`(:except tokens)` descriptors; complements stay symbolic. The overlap evidence
contains intersecting descriptors from the first set, rather than an enumerated
intersection or a complete ambiguous input.

`write-report` prints findings, original rule text and suggestions, and returns
the report. Callers can instead consume the diagnostic structures directly.

## Rules and algorithms

The pass first uses CNVRS's direct-left-recursion lowering. It computes nullable
and FIRST sets to a least fixed point over rule calls. Predicates and actions
are treated as potentially successful, zero-width elements; callbacks are never
executed. It then propagates FIRST-of-continuation sets through sequences,
choices, loops and calls until rule FOLLOW sets stabilize. Every parser rule
can be an entry point, so each FOLLOW set initially includes EOF.

| Code | Detection | Suggested investigation |
| --- | --- | --- |
| `:first-overlap` | Two alternative prediction sets intersect, including FOLLOW for nullable alternatives. | Distinct initial tokens, narrower alternatives, or an existing semantic distinction. |
| `:shared-prefix` | Overlapping alternatives have structurally identical initial sequence elements. | Factor `P X \| P Y` into `P (X \| Y)`. |
| `:unbounded-shared-prefix` | A shared element contains repetition or reaches a recursive rule. | Move the decision after the common fragment; this can avoid scanning an arbitrarily long prefix for prediction. |
| `:nullable-alternatives` | Both alternatives can match empty input. | Consolidate empty paths and inspect caller contexts. |
| `:continuation-overlap` | An optional/repeated body's FIRST intersects the continuation. | Explicit separators/terminators or a narrower body. |
| `:nullable-repetition` | A repetition body may match without consuming input. | Remove the empty body path; CNVRS rejects repetitions without progress. |
| `:late-predicate` | An overlapping sequence alternative places a predicate after a necessarily consuming fragment. | Consider an equivalent entry guard, if one exists. |

Ordinary precedence operator loops have compiler-inserted guards; their
synthetic loop-exit overlaps are suppressed. This does not suppress decisions
inside user-written operator bodies.

A proposed semantic predicate must encode a real semantic distinction, be pure
and cheap, and be evaluable where placed. Moving a predicate that depends on
consumed input or intervening actions can change the language. The analyzer
cannot synthesize or prove such predicates. It uses `(cnvrs:predicate callback)`
in native advice and `{condition}?` in advice for imported rules.

FIRST overlap alone does **not** prove ambiguity, long lookahead, full-context
fallback, or poor performance. Even a repeated shared prefix can be cheap on a
particular workload. Existing predicates may make alternatives disjoint. FOLLOW
sets merge callers, so context-specific false positives are possible. Structural
prefix comparison does not prove equivalence between differently written
expressions; finite prefixes are reported without estimating a token depth.
Indirect recursive nullable cycles are not a separate validation diagnostic.
The analyzer complements the compiler's validation rather than replacing it.

Alternative comparisons are quadratic in choice width. `:max-comparisons`
(default 10000) caps these comparisons across the grammar. If exhausted,
`analysis-report-complete-p` is NIL, statistics record the used budget, and
`write-report` says the analysis is incomplete. FIRST/FOLLOW and traversal still
cover all rules; the budget is not a global time or memory limit. No token
strings, recursive derivations, or parser runs are enumerated.

## ANTLR provenance

```lisp
(defparameter *grammar*
  (cnvrs/antlr4:parse
   "parser grammar Example; statement : ID+ A | ID+ B ;"
   :parser-package :example/parser
   :lexer-package :example/lexer
   :source-name "Example.g4"))

(cnvrs/analyzer:rule-source *grammar* 'example/parser::statement)
(cnvrs/analyzer:write-report (cnvrs/analyzer:analyze-grammar *grammar*))
```

The package designators must refer to distinct existing packages, as with other
ANTLR imports. `:source-name` is an optional display label or pathname; import
does not open that file.

Imported parser definitions retain a `:rule-sources` alist in their metadata.
Each entry maps the exact rule symbol to a plist containing `:language :antlr4`,
original case-sensitive `:name`, optional `:source-name`, `:start`, `:end`,
`:line`, `:column`, and exact `:text`. Offsets are zero-based source character
offsets with an exclusive end; lines are one-based and columns zero-based.
Spans cover the whole rule, not individual lowered decisions. Comments and
whitespace *inside* that span are preserved. Leading comments are outside it.

Rule provenance follows parser-rule composition; local overrides discard the
imported rule's reference. Metadata reaches compiled parsers, clones and FASLs.
Compiled parsers also retain their original native forms through the read-only
`cnvrs:parser-source-rules` accessor. Treat these forms and metadata as immutable.
Recompile older parser FASLs to make their source forms available for analysis.

## Future runtime analysis

The report's mode and structured evidence leave room for a dynamic pass to
associate examples, decision timings, maximum lookahead, full-context retries,
and ambiguity observations with static findings. This version stores no such
measurements. It does not compile definitions, parse examples, execute semantic
callbacks, or train/clear prediction caches. A future dynamic pass will need
explicit decision-to-source mapping beyond the current rule-level spans.

## Tests

```sh
XDG_CACHE_HOME=/tmp/cnvrs-asdf-cache sbcl --non-interactive \
  --eval '(require :asdf)' \
  --eval '(asdf:load-asd (truename "cnvrs.asd"))' \
  --eval '(asdf:test-system :cnvrs/analyzer)'
```
