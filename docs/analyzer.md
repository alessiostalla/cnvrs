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
- `priority`: a numeric review priority; larger values sort first. `confidence`
  (`:high`, `:medium`, or `:low`) describes the strength of the static evidence,
  independently of severity and without claiming a measured speedup.
- `path`: zero-based child indexes within that rule's precedence-normalized
  expression. These are structural locations, not ANTLR alternative indexes.
- `expression`: the CNVRS expression at that location.
- `source`: original ANTLR rule metadata when available.
- `message`, a list of textual `suggestions`, and an `evidence` plist.

Evidence for alternative conflicts includes zero-based `:alternatives` indexes
in the normalized choice, `:overlap`, `:shared-prefix`, and
`:predicate-present`. `:original-alternatives` preserves both annotated source
forms. `:annotations` contains each alternative's element and alternative labels
as `(:path ... :kind ... :name ...)` entries; paths here are relative to the
original alternative. `:semantic-sensitive-p` follows rule calls to detect
callbacks or precedence guards.

`:coverage`, when present, records `:kind` (`:full` or `:partial`),
`:covered-alternative` and `:covering-alternative` (choice indexes), and a
`:fragment` witness. The witness uses structural keys such as `(:call rule
precedence)`, `(:sequence ...)`, `(:choice ...)`, `(:optional ...)`, `(:star ...)`,
`(:plus ...)`, and `(:expression source-form)`. Calls remain opaque in coverage
proofs. `:covered` and `:covering` are indexes into the two compared alternatives,
whereas `*-alternative` fields are indexes into the enclosing choice.
`:coverage-complete-p` says whether that pair's coverage budget was sufficient.

`:lookahead` records the token `:depth` and one of these `:status` values:

- `:separated`, with the first `:separating-depth`: exhaustive local profiles
  have no compatible prefix at that depth.
- `:overlap-through-bound`: compatible prefixes remain at the horizon. This
  does not establish ambiguity or unbounded lookahead.
- `:short-alternative`: an alternative can finish before the horizon, leaving
  the distinction dependent on its caller. No separation is claimed.
- `:limited`: prefix exploration exhausted a resource budget. No separation
  is claimed, even if the explored samples happen to be disjoint.

An optional `:example` contains a symbolic prefix from the first alternative;
like `:overlap`, it is not necessarily an exact intersection or an ambiguous
complete input. Token sets use `(:token value)`, `(:eof)`, `(:any)`, and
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
| `:redundant-alternative` | One alternative's recognition structure is contained in another, ignoring labels. | Remove the duplicate path after checking tree and semantic behavior. |
| `:overlapping-coverage` | A branch inside a nested choice is contained in another alternative, including optional suffix exits. | Remove the covered nested branch, keeping its suffixes in the covering alternative. |
| `:first-overlap` | Two alternative prediction sets intersect, including FOLLOW for nullable alternatives. | Distinct initial tokens, narrower alternatives, or an existing semantic distinction. |
| `:shared-prefix` | Overlapping alternatives have structurally identical initial sequence elements after ignoring labels. | Factor `P X \| P Y` into `P (X \| Y)`. |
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

Recognition comparison strips element and alternative labels recursively. It
retains callbacks and precedence operations as structural barriers and includes
call precedence in reference identity. Coverage checks distribute nested
choices under a work budget, match opaque rule calls, and follow optional or
star exits symbolically. This recognizes, for example:

```antlr
expression : (function_call | function_name) over_clause #func
           | function_call (DOT expression)* within_group_clause? over_clause? #func;
```

The first alternative's `function_call over_clause` branch is already accepted
by the second alternative. `:overlapping-coverage` suggests removing that nested
branch, leaving `function_name over_clause`. Its evidence retains the original
labels. This is the pattern fixed by sql-parser commit `7bf8094`; it is covered
by an offline regression test. Coverage is a conservative structural subset
check, not a general grammar-language containment decision. It never uses
bounded token samples to prove redundancy, and it does not expand references
for coverage. Callback-bearing referenced rules lower confidence and require
semantic review even when the structural match succeeds.

The bounded lookahead pass expands references, sequences, nested alternatives,
optionals and repetitions into symbolic token prefixes, stopping at a token
horizon. It memoizes explored configurations and caches profiles per alternative.
Predicates/actions are potentially successful epsilon edges and are never
executed. Non-consuming recursion and branching are bounded by state and word
limits. A completed short alternative remains caller-dependent: FOLLOW sets
are not expanded into multi-token caller strings. For instance, `ID X | ID Y`
separates at two tokens, whereas `ID | ID LPAREN ...` stays inconclusive.

Reports are stably sorted by descending priority, preserving discovery order
for ties. Base priorities are 100 for nullable repetitions, 95 for whole
alternative coverage, 90 for partial coverage, 85 for unbounded shared fragments,
75 for nullable alternatives, and 65 for late predicates. Remaining overlaps
rank 60 if they persist through the horizon, 40 for structural shared prefixes
with short alternatives, 30 for continuation conflicts, 25 for limited
exploration, 20 for other caller-dependent overlaps, and 10 for bounded
separation. Callback/precedence-sensitive alternative findings lose 15 points
(with a floor of zero) and have low confidence. Structural coverage, unbounded
shared fragments and nullable repetitions otherwise have high confidence;
limited lookahead findings have low confidence; remaining findings have medium
confidence. These scores prioritize review and do not estimate runtime cost.
`write-report` prints priority, confidence, and local lookahead status.

FIRST overlap alone does **not** prove ambiguity, long lookahead, full-context
fallback, or poor performance. Existing predicates may make alternatives
disjoint. FOLLOW sets merge callers, so context-specific false positives remain
possible. Indirect recursive nullable cycles are not a separate validation
diagnostic. The analyzer complements compiler validation rather than replacing it.

### Resource limits

All bounds are keyword arguments to `analyze-grammar`:

| Option | Default | Scope |
| --- | --- | --- |
| `:max-comparisons` | 10000 | Alternative pairs across the grammar. |
| `:lookahead-depth` | 3 | Local token horizon, from 1 through 16. Reaching this horizon is normal completion. |
| `:max-prefixes` | 128 | Distinct symbolic prefix words per alternative. |
| `:max-prefix-states` | 2000 | Explored configurations per alternative. |
| `:max-total-prefix-states` | 250000 | Explored configurations across all cached alternative profiles. |
| `:max-coverage-states` | 512 | Structural coverage work units per alternative pair. |

Exhausting a resource budget marks `analysis-report-complete-p` NIL and
`write-report` warns that analysis is incomplete. Statistics expose `:rules`,
`:comparisons`, `:prefix-states`, `:prefix-limited` (number of capped profiles),
`:coverage-limited` (number of capped pairs), the token horizon, and configured
limits. A limited pass retains independently established structural findings.
Increasing limits can improve coverage; it cannot establish general ambiguity
or infer the semantics of a predicate. Pairwise choice checks remain quadratic
in choice width. FIRST/FOLLOW computation and grammar traversal are outside
these budgets; they are not global time or memory limits. No parser examples
are run.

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
