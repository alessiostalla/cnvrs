(defpackage #:cnvrs/tests/source
  (:use #:cl)
  (:export #:run-tests))

(in-package #:cnvrs/tests/source)

(defvar *action-count* 0)

(defun count-action (input position)
  (declare (ignore input position))
  (incf *action-count*))

(defun allow-input (input position)
  (declare (ignore input position))
  t)

(defun external-tokens (source)
  (declare (ignore source))
  #(:id))

(defun imported (source &rest options)
  (apply #'cnvrs/antlr4:parse source
         :parser-package :cnvrs/tests/source :lexer-package :keyword options))

(defun tree-data (object)
  (cond ((cnvrs:node-p object)
         (list (cnvrs:node-rule object) (cnvrs:node-label object)
               (cnvrs:node-start object) (cnvrs:node-end object)
               (map 'list #'tree-data (cnvrs:node-children object))))
        ((cnvrs:lexeme-p object)
         (list (cnvrs:lexeme-kind object) (cnvrs:lexeme-text object)
               (cnvrs:lexeme-channel object) (cnvrs:lexeme-start object)
               (cnvrs:lexeme-end object)))
        (t object)))

(defun reload-source (definition)
  (let* ((name (intern "EXPORTED" :cnvrs/tests/source))
         (source (with-output-to-string (stream)
                   (cnvrs:write-grammar definition stream :name name))))
    (with-input-from-string (stream source)
      (load stream :verbose nil :print nil))
    (values (symbol-value name) source)))

(defun run-tests ()
  (let ((checks 0))
    (flet ((check (value description)
             (incf checks)
             (unless value (error "Source export: ~A" description))))
      (let* ((original
               (imported "grammar Expr;
                 start: value=expr EOF;
                 expr: <assoc=right> expr '^' expr #Power
                     | expr '*' expr #Product
                     | expr '+' expr #Sum
                     | INT #Number;
                 INT: DIGIT+;
                 fragment DIGIT: [0-9];
                 WS: [ \\t\\r\\n]+ -> skip;"))
             (compiled (cnvrs:ensure-compiled original)))
        (declare (ignore compiled))
        (multiple-value-bind (reloaded source) (reload-source original)
          (check (search "cnvrs:defparser" source) "public DEFPARSER")
          (check (search "cnvrs:defrule" source) "public DEFRULE")
          (check (not (search "cnvrs::" source)) "no private grammar operators")
          (check (find :cnvrs-fragment (cnvrs::parser-definition-rules reloaded) :key #'sixth)
                 "fragment declaration")
          (dolist (text '("1" "1+2*3" "1^2^3+4*5" " 12 + 34 "))
            (check (equalp (tree-data (cnvrs:parse original text))
                           (tree-data (cnvrs:parse reloaded text)))
                   "labels, precedence and token spans round-trip"))
          (check (handler-case (progn (cnvrs:parse reloaded "1+") nil)
                   (cnvrs:parse-error () t)) "invalid input still rejected")
          (check (equal source (with-output-to-string (stream)
                                 (cnvrs:write-grammar original stream :name 'exported)))
                 "deterministic output")))
      (let* ((original
               (imported "grammar CaseTest;
                  options { caseInsensitive=true; }
                  start: (WORD | LOWER | OTHER)+ EOF;
                  WORD: [a-z]+;
                  LOWER options {caseInsensitive=false;}: [\\p{Ll}]+;
                  OTHER: ~[a-z\\p{Ll}];"))
             (reloaded (reload-source original)))
        (dolist (text (list "ABC" "abc" (string (code-char #xe9)) "123"))
          (check (equalp (map 'list #'tree-data (cnvrs:lex original text))
                         (map 'list #'tree-data (cnvrs:lex reloaded text)))
                 "scalar/property sets and case options round-trip")))
      (let* ((lexer (imported "lexer grammar Mode;
                       OPEN: '<' -> more,pushMode(TAG);
                       WS: [ ]+ -> skip;
                       COMMENT: '#' -> channel(HIDDEN);
                       mode TAG;
                       WORD: [a-z]+ -> more;
                       CLOSE: '>' -> type(OPEN),popMode;"))
             (parser (imported "parser grammar Split;
                       options {tokenVocab=Mode;}
                       start: OPEN+ EOF;"
                               :token-vocabulary (list (cons "Mode" lexer))))
             (reloaded (reload-source parser)))
        (check (equalp (map 'list #'tree-data (cnvrs:lex lexer "<abc> #<def>"))
                       (map 'list #'tree-data
                            (cnvrs:lex (cnvrs:parser-lexer (cnvrs:ensure-compiled reloaded))
                                       "<abc> #<def>")))
               "attached lexer, modes, MORE, TYPE, channels and SKIP round-trip")
        (check (equalp (tree-data (cnvrs:parse parser "<abc> <def>"))
                       (tree-data (cnvrs:parse reloaded "<abc> <def>")))
               "split parser round-trips with its lexer"))
      (let* ((lexer (imported "lexer grammar Ordered; X:'x' -> more,skip;"))
             (reloaded (reload-source lexer)))
        (check (zerop (length (cnvrs:lex reloaded "xx")))
               "ordered commands survive export"))
      (let* ((original (imported "parser grammar Tokens; start: ID EOF;"))
             (reloaded (reload-source original)))
        (check (equalp (tree-data (cnvrs:parse original '(:id)))
                       (tree-data (cnvrs:parse reloaded '(:id))))
               "parser without attached lexer round-trips"))
      (let* ((original (imported "parser grammar ExternalName; start: ID EOF;"
                                 :lexer 'external-tokens))
             (reloaded (reload-source original)))
        (check (equalp (tree-data (cnvrs:parse original "x"))
                       (tree-data (cnvrs:parse reloaded "x")))
               "named external lexer round-trips"))
      (let* ((original (imported "grammar Callback;
                          start: {ok}? ID {done} EOF;
                          ID: [a-z]+;"
                                :callbacks '(("{ok}" . allow-input)
                                             ("{done}" . count-action))))
             (reloaded (reload-source original))
             (*action-count* 0))
        (cnvrs:parse reloaded "abc")
        (check (= *action-count* 1) "named predicate/action callbacks round-trip"))
      (let ((original (imported "grammar Closure; start: {done} EOF; X:'x';"
                                :callbacks (list (cons "{done}" (lambda (input at)
                                                                 (declare (ignore input at))))))))
        (let ((rejected nil))
          (check (string= "" (with-output-to-string (stream)
                               (handler-case (cnvrs:write-grammar original stream)
                                 (cnvrs:grammar-error () (setf rejected t)))))
                 "no partial stream output")
          (check rejected "function objects rejected")))
      (let* ((lexer (imported "lexer grammar External; ID:'x';"))
             (original (imported "parser grammar ExternalParser; start: ID EOF;"
                                 :lexer (cnvrs:ensure-compiled lexer))))
        (check (handler-case (progn (cnvrs:grammar-source-forms original) nil)
                 (cnvrs:grammar-error () t)) "compiled external lexer rejected"))
      (let* ((original (imported "grammar Print; start: 'x' EOF;"))
             (expected (with-output-to-string (stream)
                         (cnvrs:write-grammar original stream))))
        (let ((*package* (find-package :cnvrs))
              (*print-base* 16) (*print-radix* t) (*print-level* 1) (*print-length* 1))
          (check (equal expected (with-output-to-string (stream)
                                   (cnvrs:write-grammar original stream)))
                 "output independent of caller printer settings"))
        (check (equal expected
                      (with-output-to-string (stream)
                        (check (eq original (cnvrs:write-grammar original stream))
                               "stream return value")))
               "caller-provided string streams agree")
        (check (handler-case (progn (cnvrs:write-grammar original #p"unused.lisp") nil)
                 (type-error () t)) "writer requires an output stream")
        (check (null (cnvrs::parser-definition-compiled original))
               "export does not compile the input definition"))
      (let* ((original (imported "grammar Forms; start: ID EOF; ID:[a-z]+;"))
             (before (copy-tree (cnvrs::parser-definition-rules original)))
             (forms (cnvrs:grammar-source-forms original :name 'forms-export))
             (parser-form (find 'cnvrs:defparser forms :key #'car)))
        (check (and parser-form (eq (second parser-form) 'forms-export))
               "forms API returns DEFPARSER with requested name")
        (check (every (lambda (rule) (eq (car rule) 'cnvrs:defrule))
                      (cdddr parser-form)) "forms API returns structured DEFRULE forms")
        (mapc #'eval forms)
        (check (equalp (tree-data (cnvrs:parse original "abc"))
                       (tree-data (cnvrs:parse (symbol-value 'forms-export) "abc")))
               "unprinted forms evaluate to an equivalent grammar")
        (let ((rule (find 'start (cdddr parser-form) :key #'second)))
          (setf (car (third rule)) 'or))
        (check (equal before (cnvrs::parser-definition-rules original))
               "editing returned expressions leaves original definition unchanged"))
      ;; Remove the original packages before both LOAD and COMPILE-FILE. The
      ;; generated source must establish packages before reading its rule forms.
      (let* ((parser-package (make-package "CNVRS/TESTS/EXPORTED-PARSER" :use '(:cl)))
             (lexer-package (make-package "CNVRS/TESTS/EXPORTED-LEXER" :use '(:cl)))
             (pathname (merge-pathnames (format nil "cnvrs-source-~A.lisp" (symbol-name (gensym)))
                                       (uiop:temporary-directory)))
             (fasl nil))
        (unwind-protect
             (progn
               (shadow "SEQUENCE" parser-package)
               (export (intern "ID" lexer-package) lexer-package)
               (let* ((original (cnvrs/antlr4:parse
                                 "grammar Saved; sequence: ID EOF; ID:[a-z]+;"
                                 :parser-package parser-package :lexer-package lexer-package))
                      (name (cnvrs::parser-definition-name original)))
                 (with-open-file (stream pathname :direction :output :if-exists :supersede
                                                  :external-format :utf-8)
                   (check (eq original (cnvrs:write-grammar original stream)) "file stream return value")
                   (check (open-stream-p stream) "writer leaves caller's stream open"))
                 (makunbound name))
               (delete-package parser-package)
               (delete-package lexer-package)
               (load pathname :verbose nil :print nil)
               (check (string= "SEQUENCE" (symbol-name (cnvrs:node-rule
                         (cnvrs:parse (symbol-value (find-symbol "SAVED" "CNVRS/TESTS/EXPORTED-PARSER")) "abc"))))
                      "fresh package LOAD and CL shadowing")
               (delete-package "CNVRS/TESTS/EXPORTED-PARSER")
               (delete-package "CNVRS/TESTS/EXPORTED-LEXER")
               (multiple-value-bind (output warnings failure) (compile-file pathname)
                 (declare (ignore warnings))
                 (setf fasl output)
                 (check (not failure) "exported file compiles"))
               (delete-package "CNVRS/TESTS/EXPORTED-PARSER")
               (delete-package "CNVRS/TESTS/EXPORTED-LEXER")
               (load fasl :verbose nil :print nil)
               (check (cnvrs:node-p (cnvrs:parse (symbol-value (find-symbol "SAVED" "CNVRS/TESTS/EXPORTED-PARSER")) "abc"))
                      "FASL loads into fresh packages"))
          (when (probe-file pathname) (delete-file pathname))
          (when (and fasl (probe-file fasl)) (delete-file fasl))
          (dolist (name '("CNVRS/TESTS/EXPORTED-PARSER" "CNVRS/TESTS/EXPORTED-LEXER"))
            (when (find-package name) (delete-package name))))))
    (format t "~&~D source export checks passed.~%" checks)
    t))
