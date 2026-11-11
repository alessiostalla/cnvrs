(in-package #:cnvrs/analyzer)

;; Reports deliberately separate evidence from advice. A future runtime pass can
;; attach measured decision costs without changing static findings into timings.
(defstruct analysis-report (mode :static) diagnostics statistics (complete-p t))
(defstruct diagnostic code severity rule path source expression message suggestions evidence)

(defun rule-source (grammar rule)
  "Return the original rule's source plist, or NIL for native forms.
Offsets are zero-based character offsets, END exclusive; lines are one-based."
  (cdr (assoc rule (getf (etypecase grammar
                         (cnvrs::parser-definition (cnvrs:parser-definition-metadata grammar))
                         (cnvrs::parser (cnvrs:parser-metadata grammar)))
                        :rule-sources))))

(defun children (expression)
  (typecase expression
    (cnvrs::parser-sequence-expr (cnvrs::parser-expr-parts expression))
    (cnvrs::parser-unary-expr (list (cnvrs::parser-expr-body expression)))))

(defun set-union (a b) (union a b :test #'equal))
(defun set-equal (a b) (and (= (length a) (length b)) (subsetp a b :test #'equal)))

;; FIRST members are (:token value), (:eof), (:any), or (:except tokens).
;; Wildcards and complements remain symbolic, rather than using a guessed
;; finite token vocabulary. Predicates are opaque, potentially successful epsilons.
(defun first-info (expression first nullable)
  (typecase expression
    (cnvrs::parser-reference-expr
     (let ((name (cnvrs::parser-expr-name expression)))
       (values (gethash name first) (gethash name nullable))))
    (cnvrs::parser-token-expr
     (let ((value (cnvrs::parser-expr-value expression)))
       (values (list (if (eq value cnvrs:+end-of-input+) '(:eof) (list :token value))) nil)))
    (cnvrs::parser-wildcard-expr (values '((:any)) nil))
    (cnvrs::parser-not-token-expr
     (values (list (list :except (cnvrs::parser-expr-excluded expression))) nil))
    (cnvrs::parser-choice-expr
     (let ((result nil) (empty nil))
       (dolist (part (children expression))
         (multiple-value-bind (tokens eps) (first-info part first nullable)
           (setf result (set-union result tokens) empty (or empty eps))))
       (values result empty)))
    (cnvrs::parser-sequence-expr
     (let ((result nil) (empty t))
       (dolist (part (children expression))
         (unless empty (return))
         (multiple-value-bind (tokens eps) (first-info part first nullable)
           (setf result (set-union result tokens) empty eps)))
       (values result empty)))
    (cnvrs::parser-unary-expr
     (multiple-value-bind (tokens eps)
         (first-info (cnvrs::parser-expr-body expression) first nullable)
       (values tokens (or eps (typep expression 'cnvrs::parser-optional-expr)
                              (typep expression 'cnvrs::parser-star-expr)))))
    (t (values nil t))))

(defun token-overlap-p (a b)
  (cond ((or (eq (first a) :eof) (eq (first b) :eof)) (equal a b))
        ((or (eq (first a) :any) (eq (first b) :any)) t)
        ((eq (first a) :token)
         (if (eq (first b) :token) (equal (second a) (second b))
             (not (member (second a) (second b) :test #'equal))))
        ((eq (first b) :token) (token-overlap-p b a))
        (t t)))

(defun overlap (a b)
  (remove-if-not (lambda (x) (some (lambda (y) (token-overlap-p x y)) b)) a))

(defun repetition-p (expression)
  (or (typep expression 'cnvrs::parser-star-expr)
      (typep expression 'cnvrs::parser-plus-expr)))

(defun contexts (expression after first nullable function &optional path)
  "Visit each expression with its context-sensitive FIRST-of-continuation set."
  (funcall function expression after path)
  (cond
    ((typep expression 'cnvrs::parser-choice-expr)
     (loop for child in (children expression) for index from 0 do
       (contexts child after first nullable function (append path (list index)))))
    ((typep expression 'cnvrs::parser-sequence-expr)
     (let ((next after))
       (loop for child in (reverse (children expression))
             for index downfrom (1- (length (children expression))) do
         (contexts child next first nullable function (append path (list index)))
         (multiple-value-bind (tokens eps) (first-info child first nullable)
           (setf next (if eps (set-union tokens next) tokens))))))
    ((typep expression 'cnvrs::parser-unary-expr)
     (contexts (cnvrs::parser-expr-body expression)
               (if (repetition-p expression)
                   (set-union after (first-info expression first nullable)) after)
               first nullable function (append path '(0))))))

(defun has-type-p (expression type)
  (or (typep expression type) (some (lambda (x) (has-type-p x type)) (children expression))))

(defun costly-prefix-p (expression rules &optional (memo (make-hash-table :test 'eq)))
  "A shared fragment has variable/unbounded extent if it repeats or recurses."
  (or (repetition-p expression)
      (if (typep expression 'cnvrs::parser-reference-expr)
          (let* ((name (cnvrs::parser-expr-name expression))
                 (known (gethash name memo :unknown)))
            (case known
              (:visiting t)
              (:unknown
               (setf (gethash name memo) :visiting)
               (setf (gethash name memo) (costly-prefix-p (gethash name rules) rules memo)))
              (otherwise known)))
          (some (lambda (x) (costly-prefix-p x rules memo)) (children expression)))))

(defun parts (expression)
  ;; Labels stay intact: factoring across them may change the returned tree.
  (if (and (typep expression 'cnvrs::parser-sequence-expr)
           (not (typep expression 'cnvrs::parser-choice-expr)))
      (children expression) (list expression)))

(defun common-prefix (a b)
  (loop for x in (parts a) for y in (parts b)
        while (equal (cnvrs::parser-expr-source x) (cnvrs::parser-expr-source y))
        collect x))

(defun grammar-input (grammar)
  (etypecase grammar
    (list (values grammar nil))
    (cnvrs::parser-definition
     (when (eq (cnvrs::parser-definition-kind grammar) :lexer)
       (cnvrs::grammar-fail "The analyzer currently supports parser rules only"))
     (values (loop for rule in (cnvrs::parser-definition-rules grammar)
                   unless (third rule) collect (subseq rule 0 2)) grammar))
    (cnvrs::parser
     (unless (cnvrs:parser-source-rules grammar)
       (cnvrs::grammar-fail "Recompile this parser to retain analyzer source forms"))
     (values (cnvrs:parser-source-rules grammar) grammar))))

(defun analyze-grammar (grammar &key (max-comparisons 10000))
  "Statically inspect native rule pairs, a definition, or a compiled parser.
No parsing, compilation, callbacks, or cache training occurs. MAX-COMPARISONS
bounds pairwise alternative checks globally; COMPLETE-P is NIL if exhausted.
Paths are zero-based child indexes in CNVRS's precedence-normalized expressions.
Findings are conservative hypotheses, not proofs of ambiguity or runtime cost."
  (check-type max-comparisons (integer 0 *))
  (multiple-value-bind (forms source-grammar) (grammar-input grammar)
    (unless forms (cnvrs::grammar-fail "Expected nonempty parser rule definitions"))
    (let* ((rules (make-hash-table :test 'eq))
           (first (make-hash-table :test 'eq))
           (nullable (make-hash-table :test 'eq))
           (follow (make-hash-table :test 'eq))
           (extent (make-hash-table :test 'eq))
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
              ((emit (code severity expr path message suggestions &rest evidence)
                 (push (make-diagnostic :code code :severity severity :rule name :path path
                                        :source source :expression (cnvrs::parser-expr-source expr)
                                        :message message :suggestions suggestions :evidence evidence) findings))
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
                         (emit (cond ((and ae be) :nullable-alternatives)
                                     (costly :unbounded-shared-prefix)
                                     (shared :shared-prefix) (t :first-overlap))
                               (if costly :warning :info) expr path
                               (cond ((and ae be) "Both alternatives can match empty input.")
                                     (costly "Alternatives share a fragment that can repeat or recurse before diverging.")
                                     (t "Ignoring predicates, alternative prediction sets overlap; one-token dispatch cannot distinguish them."))
                               (list
                                (cond ((and ae be) "Consolidate empty alternatives and inspect caller contexts before removing an empty path.")
                                      (shared
                                       (if antlr-p
                                           "Consider factoring P X | P Y into P (X | Y); preserve labels, action timing, and precedence."
                                           "Consider factoring (or (and P X) (and P Y)) into (and P (or X Y)); preserve labels, action timing, and precedence."))
                                      (t "Consider giving alternatives distinct initial tokens or narrowing broad alternatives."))
                                (if antlr-p
                                    "If an existing semantic distinction separates alternatives, consider a pure, cheap {condition}? at the left edge; verify ANTLR predicate visibility and semantics."
                                    "If an existing semantic distinction separates alternatives, consider a pure, cheap (cnvrs:predicate callback) at the left edge; preserve accepted input.")
                                "Measure prediction costs on representative examples before changing the grammar.")
                               :alternatives (list i j) :overlap conflict
                               :shared-prefix (mapcar #'cnvrs::parser-expr-source shared)
                               :predicate-present (or (has-type-p a 'cnvrs::parser-predicate-expr)
                                                      (has-type-p b 'cnvrs::parser-predicate-expr)))
                         (dolist (alt (list a b))
                           (when (and (typep alt 'cnvrs::parser-sequence-expr)
                                      (not (typep alt 'cnvrs::parser-choice-expr)))
                             (let ((consumed nil))
                               (dolist (part (children alt))
                                 (when (and consumed (typep part 'cnvrs::parser-predicate-expr))
                                   (emit :late-predicate :info expr path
                                         "An overlapping alternative has a predicate after a consuming fragment."
                                         (list "Consider a left-edge guard only if it can be evaluated at entry with identical meaning; moving it may change semantics.")
                                         :alternatives (list i j))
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
      (make-analysis-report :diagnostics (nreverse findings) :complete-p complete
                            :statistics (list :rules (length ordered) :comparisons comparisons
                                              :max-comparisons max-comparisons)))))

(defun write-report (report &optional (stream *standard-output*))
  "Write a human-readable report; return REPORT."
  (dolist (diagnostic (analysis-report-diagnostics report))
    (let ((source (diagnostic-source diagnostic)))
      (format stream "~&~A ~A in ~A~@[ at line ~D~]: ~A~%"
              (diagnostic-severity diagnostic) (diagnostic-code diagnostic)
              (or (getf source :name) (diagnostic-rule diagnostic))
              (getf source :line) (diagnostic-message diagnostic))
      (when (getf source :text) (format stream "  ~A~%" (getf source :text)))
      (when (getf source :source-name) (format stream "  Source: ~A~%" (getf source :source-name)))
      (dolist (suggestion (diagnostic-suggestions diagnostic))
        (format stream "  ~A~%" suggestion))))
  (unless (analysis-report-complete-p report)
    (format stream "~&Analysis incomplete: alternative comparison budget exhausted.~%"))
  report)
