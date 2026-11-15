(in-package #:cnvrs)

(defun grammar-source-rule (rule)
  (destructuring-bind (name expression lexer-p skip channel mode
                       push-mode pop-mode set-mode &optional checkpoint) rule
    (let ((case-option nil))
      ;; Imported rules wrap case selection inside their command executor.
      ;; Keep command order intact (e.g. MORE followed by SKIP).
      (labels ((unwrap-case (form)
                 (cond ((and (consp form) (eq (first form) 'lexer-case))
                        (setf case-option (list :case-insensitive (third form)))
                        (second form))
                       ((and (consp form) (eq (first form) 'lexer-commands))
                        (list 'lexer-commands (unwrap-case (second form))
                              (third form)))
                       (t form))))
        (when lexer-p (setf expression (unwrap-case expression))))
      (append (list 'defrule name expression)
              (when lexer-p (list :lexer t))
              case-option
              (when skip (list :skip t))
              (unless (eq channel :default) (list :channel channel))
              (cond ((eq mode :cnvrs-fragment) (list :fragment t))
                    ((not (eq mode :default)) (list :mode mode)))
              (when push-mode (list :push-mode push-mode))
              (when pop-mode (list :pop-mode t))
              (when set-mode (list :set-mode set-mode))
              (when checkpoint (list :checkpoint t))))))

(defun grammar-source-forms (definition &key (name (and (parser-definition-p definition)
                                                      (parser-definition-name definition))))
  "Return a list of Lisp source forms defining DEFINITION, optionally renamed NAME.
Package declarations precede attached lexer and parser DEFPARSER forms. The
returned conses can be edited without changing DEFINITION. Imports are flattened;
ANTLR source metadata and runtime caches are omitted. Named callbacks and external
lexer functions remain references; function objects and compiled external lexers
signal GRAMMAR-ERROR. Exporting does not compile or evaluate the forms."
  (unless (parser-definition-p definition)
    (grammar-fail "GRAMMAR-SOURCE-FORMS needs a grammar definition, got ~S" definition))
  (unless (and (symbolp name) (symbol-package name) (not (keywordp name)))
    (grammar-fail "GRAMMAR-SOURCE-FORMS needs an interned non-keyword name, got ~S" name))
  (let ((definitions (make-hash-table :test 'eq))
        (active (make-hash-table :test 'eq))
        (names (make-hash-table :test 'eq))
        (forms nil)
        (packages nil))
    (labels ((visit (current current-name)
               (when (gethash current active)
                 (grammar-fail "Cyclic lexer dependency in WRITE-GRAMMAR"))
               (or (gethash current definitions)
                   (progn
                     (when (gethash current-name names)
                       (grammar-fail "Duplicate exported grammar name ~S" current-name))
                     (setf (gethash current-name names) t
                           (gethash current active) t)
                     (let* ((lexer (parser-definition-lexer current))
                            (lexer-form
                              (cond ((null lexer) nil)
                                    ((symbolp lexer) `(quote ,lexer))
                                    ((parser-definition-p lexer)
                                     (visit lexer
                                            (intern (concatenate 'string (symbol-name current-name) "-LEXER")
                                                    (symbol-package current-name))))
                                    (t (grammar-fail "Cannot export attached lexer of type ~S; attach its grammar definition or use a function name instead"
                                                     (type-of lexer)))))
                            (parser-package (parser-definition-parser-package current))
                            (lexer-package (parser-definition-lexer-package current)))
                       (pushnew parser-package packages)
                       (pushnew lexer-package packages)
                       (pushnew (symbol-package current-name) packages)
                       (push
                        `(defparser ,current-name
                           (:kind ,(parser-definition-kind current)
                            :parser-package ,(package-name parser-package)
                            :lexer-package ,(package-name lexer-package)
                            ,@(when (parser-definition-default-rule current)
                                (list :default-rule (parser-definition-default-rule current)))
                            ,@(when lexer-form (list :lexer lexer-form))
                            :cache-backend ',(parser-definition-cache-backend current)
                            :tree-builder ',(parser-definition-tree-builder current)
                            :full-context-strategy ',(parser-definition-full-context-strategy current))
                           ,@(mapcar #'grammar-source-rule (parser-definition-rules current)))
                        forms))
                     (remhash current active)
                     (setf (gethash current definitions) current-name)))))
      (visit definition name))
    (setf forms (nreverse forms))
    ;; Declare packages before the reader encounters qualified rule symbols.
    ;; Shadow locally owned names so CL name collisions survive a fresh image.
    (let ((symbols nil))
      (labels ((scan (object)
                 (cond ((functionp object)
                        (grammar-fail "Cannot export a function object; use named callbacks and tree builders"))
                       ((symbolp object)
                        (unless (symbol-package object)
                          (grammar-fail "Cannot export uninterned symbol ~S" object))
                        (pushnew object symbols))
                       ((consp object) (scan (car object)) (scan (cdr object))))))
        (scan forms))
      (copy-tree (append
       (loop for package in (nreverse packages)
             unless (member package (list (find-package :cl) (find-package :keyword)
                                          (find-package :cnvrs)))
               collect
               (let ((owned (remove-if-not (lambda (symbol) (eq (symbol-package symbol) package)) symbols)))
                 `(eval-when (:compile-toplevel :load-toplevel :execute)
                    (unless (find-package ,(package-name package))
                      (defpackage ,(package-name package)
                        (:use #:cl)
                        (:shadow ,@(sort (mapcar #'symbol-name owned) #'string<))
                        (:export ,@(sort (loop for symbol in owned
                                              when (eq (nth-value 1 (find-symbol (symbol-name symbol) package)) :external)
                                                collect (symbol-name symbol)) #'string<)))))))
       forms)))))

(defun write-grammar (definition stream &key (name (and (parser-definition-p definition)
                                                      (parser-definition-name definition))))
  "Write readable DEFPARSER/DEFRULE source for DEFINITION, optionally renamed :NAME.
STREAM must be an output stream. Return DEFINITION. Use WITH-OPEN-FILE to write a
file, or WITH-OUTPUT-TO-STRING to obtain text. Attached lexer definitions are
included before their parser. GRAMMAR-SOURCE-FORMS returns the unprinted forms.
Packages are created when absent. Load CNVRS and named callbacks before loading
the output. Function objects and compiled external lexers signal GRAMMAR-ERROR.
Imports are flattened; ANTLR source metadata and runtime caches are omitted."
  (check-type stream (and stream (satisfies output-stream-p)))
  (let* ((forms (grammar-source-forms definition :name name))
         (source
           (handler-case
               (with-output-to-string (stream)
                 ;; Qualify every non-keyword symbol independently of the
                 ;; caller's package imports, reader and printer customizations.
                 (let ((*package* (find-package :keyword))
                       (*readtable* (copy-readtable nil))
                       (*print-pprint-dispatch* (copy-pprint-dispatch nil))
                       (*print-readably* t) (*print-pretty* t)
                       (*print-case* :downcase) (*print-right-margin* 100)
                       (*print-base* 10) (*print-radix* nil)
                       (*print-level* nil) (*print-length* nil) (*print-circle* nil))
                   (write-line ";;; Generated CNVRS grammar. Load CNVRS before this file." stream)
                   (dolist (form forms)
                     (terpri stream)
                     (write form :stream stream)
                     (terpri stream))))
             (print-not-readable (condition)
               (grammar-fail "Cannot export grammar as readable source: ~A" condition)))))
    ;; Validate and render everything before writing to the caller's stream.
    (write-string source stream)
    definition))
