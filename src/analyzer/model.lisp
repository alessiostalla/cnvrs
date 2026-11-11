(in-package #:cnvrs/analyzer)

;; Reports deliberately separate evidence from advice. A future runtime pass can
;; attach measured decision costs without changing static findings into timings.
(defstruct analysis-report (mode :static) diagnostics statistics (complete-p t))
(defstruct diagnostic code severity rule path source expression message suggestions evidence
  (priority 0) (confidence :low))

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

