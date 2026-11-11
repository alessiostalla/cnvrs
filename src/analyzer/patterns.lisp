(in-package #:cnvrs/analyzer)

(defun unlabel (expression)
  (if (typep expression 'cnvrs::parser-label-expr)
      (unlabel (cnvrs::parser-expr-body expression)) expression))

(defun sequence-key (parts)
  (let ((flat (loop for part in parts
                    append (if (eq (first part) :sequence) (rest part) (list part)))))
    (if (= (length flat) 1) (first flat) (cons :sequence flat))))

(defun recognition-key (expression)
  "Ignore tree annotations, retaining callbacks and precedence as barriers."
  (setf expression (unlabel expression))
  (typecase expression
    (cnvrs::parser-reference-expr
     (list :call (cnvrs::parser-expr-name expression) (cnvrs::parser-expr-precedence expression)))
    (cnvrs::parser-choice-expr (cons :choice (mapcar #'recognition-key (children expression))))
    (cnvrs::parser-sequence-expr (sequence-key (mapcar #'recognition-key (children expression))))
    (cnvrs::parser-optional-expr (list :optional (recognition-key (cnvrs::parser-expr-body expression))))
    (cnvrs::parser-star-expr (list :star (recognition-key (cnvrs::parser-expr-body expression))))
    (cnvrs::parser-plus-expr (list :plus (recognition-key (cnvrs::parser-expr-body expression))))
    (cnvrs::parser-noop-expr '(:sequence))
    ;; Folds carry precedence/tree construction semantics, unlike plain labels.
    (t (list :expression (cnvrs::parser-expr-source expression)))))

(defun annotations (expression &optional path)
  "Keep the labels hidden by recognition comparison at their original paths."
  (append
   (when (typep expression 'cnvrs::parser-label-expr)
     (list (list :path path :kind (if (typep expression 'cnvrs::parser-alt-label-expr)
                                    :alternative :element)
                 :name (cnvrs::parser-expr-label expression))))
   (loop for child in (children expression) for index from 0
         append (annotations child (append path (list index))))))

(defun semantic-sensitive-p (expression rules &optional (seen (make-hash-table :test 'eq)))
  (or (typep expression 'cnvrs::parser-callback-expr)
      (typep expression 'cnvrs::parser-precedence-expr)
      (if (typep expression 'cnvrs::parser-reference-expr)
          (let ((name (cnvrs::parser-expr-name expression)))
            (unless (gethash name seen)
              (setf (gethash name seen) t)
              (semantic-sensitive-p (gethash name rules) rules seen)))
          (some (lambda (x) (semantic-sensitive-p x rules seen)) (children expression)))))
(defun parts (expression)
  (setf expression (unlabel expression))
  (if (and (typep expression 'cnvrs::parser-sequence-expr)
           (not (typep expression 'cnvrs::parser-choice-expr)))
      (children expression) (list expression)))

(defun common-prefix (a b)
  (loop for x in (parts a) for y in (parts b)
        while (equal (recognition-key x) (recognition-key y))
        collect x))


(defun key-parts (key) (if (eq (first key) :sequence) (rest key) (list key)))

(defun coverage (a b &optional (limit 512))
  "Find a structural sublanguage of A covered by B, or the reverse.
Calls are opaque atoms. Optional/repetition exits are handled symbolically;
choice distribution is bounded and never expands referenced rule bodies."
  (let ((remaining limit) (limited nil) (memo (make-hash-table :test 'equal)))
    (labels
        ((spend () (if (plusp remaining) (progn (decf remaining) t)
                       (progn (setf limited t) nil)))
         (empty-p (key)
           (case (first key)
             (:sequence (every #'empty-p (rest key)))
             (:choice (some #'empty-p (rest key)))
             ((:optional :star) t)
             (:plus (empty-p (second key)))))
         (includes (big small)
           (let ((pair (list big small)))
             (multiple-value-bind (known found) (gethash pair memo)
               (if found known
                   (setf (gethash pair memo)
                         (and (spend)
                              (cond ((equal big small) t)
                                    ((eq (first small) :choice)
                                     (every (lambda (x) (includes big x)) (rest small)))
                                    ((eq (first big) :choice)
                                     (some (lambda (x) (includes x small)) (rest big)))
                                    (t (sequences (key-parts big) (key-parts small))))))))))
         (sequences (big small)
           (and (spend)
                (cond
                  ((null small) (every #'empty-p big))
                  ((null big) nil)
                  ((eq (caar small) :choice)
                   (every (lambda (x) (sequences big (append (key-parts x) (rest small))))
                          (cdar small)))
                  ((eq (caar small) :optional)
                   (and (sequences big (rest small))
                        (sequences big (append (key-parts (second (first small))) (rest small)))))
                  ((member (caar big) '(:optional :star))
                   (or (sequences (rest big) small)
                       ;; A single matching body suffices for this conservative
                       ;; subset proof; arbitrary star unfoldings are not tried.
                       (and (includes (second (first big)) (first small))
                            (sequences (rest big) (rest small)))))
                  (t (and (or (equal (first big) (first small))
                              ;; Recurse only when there is structural progress.
                              (and (or (eq (caar big) :choice) (eq (caar small) :sequence)
                                       (eq (caar big) :sequence))
                                   (includes (first big) (first small))))
                          (sequences (rest big) (rest small)))))))
         (variants (key)
           (unless (spend) (return-from variants nil))
           (case (first key)
             (:choice (loop for arm in (rest key) append (variants arm)))
             (:sequence
              (let ((result (list '(:sequence))))
                (dolist (part (rest key) result)
                  (let ((arms (variants part)) (next nil))
                    (dolist (prefix result)
                      (dolist (arm arms)
                        (unless (spend) (return))
                        (push (sequence-key (append (key-parts prefix) (key-parts arm))) next)))
                    (setf result (nreverse next))))))
             (otherwise (list key)))))
      (let* ((ak (recognition-key a)) (bk (recognition-key b))
             (all-a (includes bk ak)) (all-b (unless all-a (includes ak bk))))
        (cond (all-a (values (list :kind :full :covered 0 :covering 1 :fragment ak) limited))
              (all-b (values (list :kind :full :covered 1 :covering 0 :fragment bk) limited))
              (t
               (loop for small in (list ak bk) for big in (list bk ak) for direction from 0 do
                 (dolist (variant (variants small))
                   (when (and (not (equal variant small)) (includes big variant))
                     (return-from coverage
                       (values (list :kind :partial :covered direction :covering (- 1 direction)
                                     :fragment variant) limited)))))
               (values nil limited)))))))

(defstruct prefix-profile words (complete-p t))
(defstruct prefix-budget (used 0) (limited 0) total-limit state-limit word-limit depth)

(defun terminal-descriptor (expression)
  (typecase expression
    (cnvrs::parser-token-expr
     (let ((value (cnvrs::parser-expr-value expression)))
       (if (eq value cnvrs:+end-of-input+) '(:eof) (list :token value))))
    (cnvrs::parser-wildcard-expr '(:any))
    (cnvrs::parser-not-token-expr (list :except (cnvrs::parser-expr-excluded expression)))))

(defun token-prefixes (expression rules budget)
  "Explore pending-expression stacks to a token horizon under explicit caps.
A short word means an alternative can finish: its caller is deliberately unknown.
Callbacks and precedence tests are opaque, potentially successful epsilon edges."
  (let ((work (list (list nil (list expression)))) (seen (make-hash-table :test 'equal))
        (words nil) (word-count 0) (states 0) (complete t))
    (labels ((enqueue (tokens pending) (push (list tokens pending) work))
             (word (tokens)
               (let ((tokens (reverse tokens)))
                 (unless (member tokens words :test #'equal)
                   (push tokens words) (incf word-count)))))
      (loop while work do
        (when (or (>= states (prefix-budget-state-limit budget))
                  (>= (prefix-budget-used budget) (prefix-budget-total-limit budget))
                  (>= word-count (prefix-budget-word-limit budget)))
          (setf complete nil) (incf (prefix-budget-limited budget)) (return))
        (destructuring-bind (tokens pending) (pop work)
          (let ((key (list tokens pending)))
            (unless (gethash key seen)
              (setf (gethash key seen) t)
              (incf states) (incf (prefix-budget-used budget))
              (cond
                ((or (null pending) (= (length tokens) (prefix-budget-depth budget))) (word tokens))
                (t
                 (let* ((expr (first pending)) (tail (rest pending))
                        (repeat (and (consp expr) (eq (first expr) :repeat)))
                        (expr (if repeat (second expr) expr))
                        (terminal (unless repeat (terminal-descriptor expr))))
                   (cond
                     (repeat
                      (enqueue tokens (cons (cnvrs::parser-expr-body expr) pending))
                      (enqueue tokens tail))
                     (terminal (enqueue (cons terminal tokens) tail))
                     ((typep expr 'cnvrs::parser-reference-expr)
                      (enqueue tokens (cons (gethash (cnvrs::parser-expr-name expr) rules) tail)))
                     ((typep expr 'cnvrs::parser-choice-expr)
                      (dolist (child (reverse (children expr))) (enqueue tokens (cons child tail))))
                     ((typep expr 'cnvrs::parser-sequence-expr)
                      (enqueue tokens (append (children expr) tail)))
                     ((typep expr 'cnvrs::parser-optional-expr)
                      (enqueue tokens (cons (cnvrs::parser-expr-body expr) tail))
                      (enqueue tokens tail))
                     ((repetition-p expr)
                      (enqueue tokens (list* (cnvrs::parser-expr-body expr) (list :repeat expr) tail))
                      (when (typep expr 'cnvrs::parser-star-expr) (enqueue tokens tail)))
                     ((typep expr 'cnvrs::parser-unary-expr)
                      (enqueue tokens (cons (cnvrs::parser-expr-body expr) tail)))
                     (t (enqueue tokens tail)))))))))))
    (make-prefix-profile :words (nreverse words) :complete-p complete)))

(defun prefix-compatible-p (a b depth)
  (loop for x in a for y in b for i below depth always (token-overlap-p x y)))

(defun compare-prefixes (a b depth)
  (let ((complete (and (prefix-profile-complete-p a) (prefix-profile-complete-p b)))
        (left (prefix-profile-words a)) (right (prefix-profile-words b)))
    (loop for n from 1 to depth do
      (let ((compatible nil) (short nil) (example nil))
        (dolist (x left)
          (dolist (y right)
            (when (prefix-compatible-p x y n)
              (setf compatible t example (subseq x 0 (min n (length x))))
              (when (< (min (length x) (length y)) n) (setf short t)))))
        (when (and complete left right (not compatible))
          (return-from compare-prefixes (list :status :separated :separating-depth n :depth depth)))
        (when (= n depth)
          (return-from compare-prefixes
            (list :status (cond ((not complete) :limited) (short :short-alternative)
                                (t :overlap-through-bound))
                  :depth depth :example example)))))))

(defun finding-rank (code lookahead sensitive)
  (values
   (max 0 (- (case code
     (:nullable-repetition 100) (:redundant-alternative 95) (:overlapping-coverage 90)
     (:unbounded-shared-prefix 85) (:nullable-alternatives 75)
     (:late-predicate 65) (:continuation-overlap 30)
     (otherwise (case (getf lookahead :status)
                  (:separated 10) (:overlap-through-bound 60) (:limited 25)
                  (otherwise (if (eq code :shared-prefix) 40 20)))))
             (if sensitive 15 0)))
   (cond (sensitive :low)
         ((member code '(:redundant-alternative :overlapping-coverage :unbounded-shared-prefix
                         :nullable-repetition)) :high)
         ((eq (getf lookahead :status) :limited) :low)
         (t :medium))))

(defun format-fragment (key grammar antlr-p)
  "Render a structural coverage witness without expanding referenced rules."
  (labels ((name (symbol)
             (if antlr-p
                 (or (when grammar (getf (rule-source grammar symbol) :name))
                     (symbol-name symbol))
                 (prin1-to-string symbol)))
           (render (value)
             (case (first value)
               (:call (name (second value)))
               (:expression
                (let ((source (second value)))
                  (if (and antlr-p (symbolp source)) (symbol-name source) (prin1-to-string source))))
               (:sequence
                (if antlr-p (format nil "~{~A~^ ~}" (mapcar #'render (rest value)))
                    (format nil "(and~{ ~A~})" (mapcar #'render (rest value)))))
               (:choice
                (if antlr-p (format nil "(~{~A~^ | ~})" (mapcar #'render (rest value)))
                    (format nil "(or~{ ~A~})" (mapcar #'render (rest value)))))
               (otherwise
                (if antlr-p
                    (format nil "(~A)~A" (render (second value))
                            (case (first value) (:optional "?") (:star "*") (:plus "+")))
                    (format nil "(~A ~A)" (case (first value) (:optional "cnvrs:?") (:star "*") (:plus "+"))
                            (render (second value))))))))
    (render key)))
