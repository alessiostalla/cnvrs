(in-package #:cnvrs/analyzer)

(defun analyze-grammar (grammar &key (max-comparisons 10000) (lookahead-depth 3)
                                     (max-prefixes 128) (max-prefix-states 2000)
                                     (max-total-prefix-states 250000)
                                     (max-coverage-states 512))
  "Statically inspect native rule pairs, a definition, or a compiled parser.
No parsing, compilation, callbacks, or cache training occurs. MAX-COMPARISONS
bounds pairwise alternative checks globally; COMPLETE-P is NIL if exhausted.
LOOKAHEAD-DEPTH (1..16, default 3) sets the local token horizon. Prefix state,
word, and structural coverage budgets also mark incomplete analysis when hit.
Diagnostics are stably sorted by descending PRIORITY, with separate CONFIDENCE.
Paths are zero-based child indexes in CNVRS's precedence-normalized expressions.
Findings are conservative hypotheses, not proofs of ambiguity or runtime cost."
  (check-type max-comparisons (integer 0 *))
  (check-type lookahead-depth (integer 1 16))
  (check-type max-prefixes (integer 1 *))
  (check-type max-prefix-states (integer 1 *))
  (check-type max-total-prefix-states (integer 0 *))
  (check-type max-coverage-states (integer 1 *))
  (multiple-value-bind (forms source-grammar) (grammar-input grammar)
    (unless forms (cnvrs::grammar-fail "Expected nonempty parser rule definitions"))
    (let* ((rules (make-hash-table :test 'eq))
           (first (make-hash-table :test 'eq))
           (nullable (make-hash-table :test 'eq))
           (follow (make-hash-table :test 'eq))
           (extent (make-hash-table :test 'eq))
           (profiles (make-hash-table :test 'eq))
           (sensitivity (make-hash-table :test 'eq))
           (prefix-budget (make-prefix-budget :total-limit max-total-prefix-states
                                              :state-limit max-prefix-states
                                              :word-limit max-prefixes :depth lookahead-depth))
           (coverage-limited 0)
           (names (make-hash-table :test 'eq))
           (cnvrs::*parser-rule-packages* nil)
           (findings nil) (comparisons 0) (complete t) (ordered nil))
      (dolist (form forms)
        (unless (and (listp form) (= (length form) 2) (symbolp (first form))
                     (not (keywordp (first form)))
                     (not (cnvrs::grammar-operator-p (first form))))
          (cnvrs::grammar-fail "Expected (rule-name expression), got ~S" form))
        (when (gethash (first form) names) (cnvrs::grammar-fail "Duplicate rule ~S" (first form)))
        (setf (gethash (first form) names) t))
      (setf cnvrs::*parser-rule-packages*
            (cons nil (remove-duplicates (mapcar (lambda (r) (symbol-package (first r))) forms))))
      ;; Reuse precedence lowering so normal expression operator alternatives do
      ;; not look like expensive left-recursive ambiguous choices.
      (dolist (form (cnvrs::java-left-recursion forms))
        (let ((expr (cnvrs::parser-expression-from-form (second form))))
          (cnvrs::validate-expression expr names)
          (setf (gethash (first form) rules) expr
                (gethash (first form) follow) '((:eof)))
          (push (first form) ordered)))
      (setf ordered (nreverse ordered))
      (loop with changed = t while changed do
        (setf changed nil)
        (dolist (name ordered)
          (multiple-value-bind (tokens eps) (first-info (gethash name rules) first nullable)
            (unless (and (set-equal tokens (gethash name first))
                         (eql (not (null eps)) (not (null (gethash name nullable)))))
              (setf (gethash name first) tokens (gethash name nullable) eps changed t)))))
      (loop with changed = t while changed do
        (setf changed nil)
        (dolist (name ordered)
          (contexts (gethash name rules) (gethash name follow) first nullable
                    (lambda (expr after path)
                      (declare (ignore path))
                      (when (typep expr 'cnvrs::parser-reference-expr)
                        (let* ((target (cnvrs::parser-expr-name expr))
                               (merged (set-union after (gethash target follow))))
                          (unless (set-equal merged (gethash target follow))
                            (setf (gethash target follow) merged changed t))))))))
      (dolist (name ordered)
        (let* ((source (when source-grammar (rule-source source-grammar name)))
               (antlr-p (eq (getf source :language) :antlr4)))
          (labels
              ((sensitive (expr)
                 (multiple-value-bind (value found) (gethash expr sensitivity)
                   (if found value (setf (gethash expr sensitivity) (semantic-sensitive-p expr rules)))))
               (profile (expr)
                 (or (gethash expr profiles)
                     (setf (gethash expr profiles) (token-prefixes expr rules prefix-budget))))
               (emit (code severity expr path message suggestions &rest evidence)
                 (multiple-value-bind (priority confidence)
                     (finding-rank code (getf evidence :lookahead) (getf evidence :semantic-sensitive-p))
                   (push (make-diagnostic :code code :severity severity :rule name :path path
                                          :source source :expression (cnvrs::parser-expr-source expr)
                                          :priority priority :confidence confidence
                                          :message message :suggestions suggestions :evidence evidence) findings)))
               (choice (expr after path)
                 (loop for tail on (children expr) for i from 0 do
                   (loop for b in (rest tail) for j from (1+ i) do
                     (when (>= comparisons max-comparisons)
                       (setf complete nil) (return-from choice))
                     (incf comparisons)
                     (let* ((a (first tail))
                            (af (first-info a first nullable)) (bf (first-info b first nullable))
                            (ae (nth-value 1 (first-info a first nullable)))
                            (be (nth-value 1 (first-info b first nullable)))
                            (shared (common-prefix a b))
                            (conflict (overlap (if ae (set-union af after) af)
                                               (if be (set-union bf after) bf)))
                            (costly (some (lambda (x) (costly-prefix-p x rules extent)) shared)))
                       (when (or conflict (and ae be))
                         (multiple-value-bind (covered limited) (coverage a b max-coverage-states)
                           (when limited (incf coverage-limited) (setf complete nil))
                           (let* ((lookahead (compare-prefixes (profile a) (profile b) lookahead-depth))
                                  (semantic (or (sensitive a) (sensitive b)))
                                  (code (cond ((and ae be) :nullable-alternatives)
                                              (covered (if (eq (getf covered :kind) :full)
                                                           :redundant-alternative :overlapping-coverage))
                                              (costly :unbounded-shared-prefix)
                                              (shared :shared-prefix) (t :first-overlap)))
                                  (notes (list :alternatives (list i j) :overlap conflict
                                               :shared-prefix (mapcar #'cnvrs::parser-expr-source shared)
                                               :annotations (list (annotations a) (annotations b))
                                               :original-alternatives (list (cnvrs::parser-expr-source a)
                                                                            (cnvrs::parser-expr-source b))
                                               :predicate-present (or (has-type-p a 'cnvrs::parser-predicate-expr)
                                                                      (has-type-p b 'cnvrs::parser-predicate-expr))
                                               :semantic-sensitive-p semantic
                                               :lookahead lookahead :coverage covered
                                               :coverage-complete-p (not limited))))
                             (when covered
                               (setf (getf covered :covered-alternative) (nth (getf covered :covered) (list i j))
                                     (getf covered :covering-alternative) (nth (getf covered :covering) (list i j))
                                     (getf notes :coverage) covered))
                             (apply #'emit code (if (or covered costly) :warning :info) expr path
                                    (cond ((and ae be) "Both alternatives can match empty input.")
                                          (covered
                                           (if (eq (getf covered :kind) :full)
                                               "One alternative's recognition structure is covered by another alternative."
                                               "A branch of a nested choice is already covered by another alternative, including optional suffix exits."))
                                          (costly "Alternatives share a fragment that can repeat or recurse before diverging.")
                                          ((eq (getf lookahead :status) :separated)
                                           (format nil "Overlapping FIRST sets separate within ~D tokens of local lookahead."
                                                   (getf lookahead :separating-depth)))
                                          (t "Ignoring predicates, alternative prediction sets overlap; one-token dispatch cannot distinguish them."))
                                    (append
                                     (list
                                      (cond (covered
                                             (format nil "Consider removing the covered ~A from alternative ~D: ~A. Alternative ~D already accepts that fragment and its required suffixes."
                                                     (if (eq (getf covered :kind) :full) "alternative" "nested branch")
                                                     (getf covered :covered-alternative)
                                                     (format-fragment (getf covered :fragment) source-grammar antlr-p)
                                                     (getf covered :covering-alternative)))
                                            (shared
                                             (if antlr-p
                                                 "Consider factoring P X | P Y into P (X | Y)."
                                                 "Consider factoring (or (and P X) (and P Y)) into (and P (or X Y))."))
                                            ((and ae be) "Consolidate empty alternatives and inspect caller contexts.")
                                            (t "Consider giving alternatives distinct initial tokens or narrowing broad alternatives."))
                                      "Preserve element/alternative labels, tree shape, action timing, predicate visibility, and precedence; recognition coverage alone does not establish a safe rewrite.")
                                     (unless (eq (getf lookahead :status) :separated)
                                       (list (if antlr-p
                                                 "If an existing semantic distinction separates alternatives, consider a pure, cheap {condition}? at the left edge; verify ANTLR predicate visibility and semantics."
                                                 "If an existing semantic distinction separates alternatives, consider a pure, cheap (cnvrs:predicate callback) at the left edge; preserve accepted input.")))
                                     (list "Measure prediction costs on representative examples before changing the grammar."))
                                    notes)))
                         (dolist (alt (list a b))
                           (let ((consumed nil) (plain (unlabel alt)))
                             (when (and (typep plain 'cnvrs::parser-sequence-expr)
                                        (not (typep plain 'cnvrs::parser-choice-expr)))
                               (dolist (part (children plain))
                                 (when (and consumed (typep (unlabel part) 'cnvrs::parser-predicate-expr))
                                   (emit :late-predicate :info expr path
                                         "An overlapping alternative has a predicate after a consuming fragment."
                                         (list "Consider a left-edge guard only if it can be evaluated at entry with identical meaning; moving it may change semantics.")
                                         :alternatives (list i j) :semantic-sensitive-p t)
                                   (return))
                                 (unless (nth-value 1 (first-info part first nullable))
                                   (setf consumed t))))))))))))
            (contexts
             (gethash name rules) (gethash name follow) first nullable
             (lambda (expr after path)
               (when (typep expr 'cnvrs::parser-choice-expr) (choice expr after path))
               (when (or (repetition-p expr) (typep expr 'cnvrs::parser-optional-expr))
                 (let* ((body (cnvrs::parser-expr-body expr))
                        (tokens (first-info body first nullable))
                        (conflict (overlap tokens after)))
                   (when (and (repetition-p expr) (nth-value 1 (first-info body first nullable)))
                     (emit :nullable-repetition :warning expr path
                           "A repetition body can succeed without consuming input."
                           (list "Remove the empty path from the repeated body; the compiler rejects repetitions without progress.")))
                   ;; The compiler's synthetic operator loop has explicit
                   ;; precedence guards. Context-insensitive FOLLOW unions
                   ;; otherwise report every binary expression as a conflict.
                   (when (and conflict (not (has-type-p body 'cnvrs::parser-precedence-expr)))
                     (emit :continuation-overlap :info expr path
                           "An optional or repeated body's FIRST set overlaps its continuation."
                           (list (if antlr-p
                                     "Consider an explicit separator or terminator, or narrow the body of (...)? / (...)* / (...)+."
                                     "Consider an explicit separator or terminator, or narrow the body of cnvrs:? / * / +.")
                                 "Check caller contexts before changing greediness or moving the decision.")
                           :overlap conflict :continuation after)))))))))
      (when (plusp (prefix-budget-limited prefix-budget)) (setf complete nil))
      (make-analysis-report
       :diagnostics (stable-sort (nreverse findings) #'> :key #'diagnostic-priority) :complete-p complete
       :statistics (list :rules (length ordered) :comparisons comparisons :max-comparisons max-comparisons
                         :lookahead-depth lookahead-depth :prefix-states (prefix-budget-used prefix-budget)
                         :prefix-limited (prefix-budget-limited prefix-budget) :coverage-limited coverage-limited
                         :max-prefixes max-prefixes :max-prefix-states max-prefix-states
                         :max-total-prefix-states max-total-prefix-states :max-coverage-states max-coverage-states)))))

(defun write-report (report &optional (stream *standard-output*))
  "Write a human-readable report; return REPORT."
  (dolist (diagnostic (analysis-report-diagnostics report))
    (let ((source (diagnostic-source diagnostic)))
      (format stream "~&[~D/~A] ~A ~A in ~A~@[ at line ~D~]: ~A~%"
              (diagnostic-priority diagnostic) (diagnostic-confidence diagnostic)
              (diagnostic-severity diagnostic) (diagnostic-code diagnostic)
              (or (getf source :name) (diagnostic-rule diagnostic))
              (getf source :line) (diagnostic-message diagnostic))
      (let ((lookahead (getf (diagnostic-evidence diagnostic) :lookahead)))
        (when lookahead (format stream "  Local lookahead: ~A~@[; separates at ~D tokens~].~%"
                                (getf lookahead :status) (getf lookahead :separating-depth))))
      (when (getf source :text) (format stream "  ~A~%" (getf source :text)))
      (when (getf source :source-name) (format stream "  Source: ~A~%" (getf source :source-name)))
      (dolist (suggestion (diagnostic-suggestions diagnostic))
        (format stream "  ~A~%" suggestion))))
  (unless (analysis-report-complete-p report)
    (format stream "~&Analysis incomplete: a comparison, coverage, or prefix exploration budget was exhausted.~%"))
  report)
