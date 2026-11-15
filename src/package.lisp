(defpackage #:cnvrs
  (:use #:cl)
  (:shadow #:parse-error)
  (:export #:seq #:? #:*? #:+? #:?? #:range #:unicode-property #:codepoint-set #:one-of #:not-one-of #:any #:eof
           #:label #:alt-label #:token #:token-category #:not-token #:predicate #:action #:right
           #:def-token-category #:token-category-members #:token-categories
           #:source-order-precedence #:lexer-commands
           #:and #:or #:* #:+
           #:compile-grammar #:compile-lexer #:parse #:lex
           #:make-incremental-parser #:parse-incrementally
           #:incremental-parser-tree #:incremental-parser-restart-position
           #:parser-checkpoint-rules
           #:make-lexer-state #:lexer-next-token #:*lexer-state*
           #:lexer-state-source #:lexer-state-start-line #:lexer-state-start-column
           #:lexer-simulator #:lexer-state-position #:lexer-state-line #:lexer-state-column #:lexer-state-start
           #:lexer-state-mode #:lexer-state-mode-stack #:lexer-state-type #:lexer-state-channel #:lexer-state-text
           #:lexeme-line #:lexeme-column #:skip-character
           #:lexical-error-failed-position #:lexical-error-line #:lexical-error-column
           #:input-token-at #:input-token-count
           #:ensure-compiled #:clone-compiled #:clear-cache
           #:make-parse-node #:parse-node-components
           #:parse-build-tree-p #:parse-rule-enter #:parse-token-consumed
           #:parse-rule-exit
           #:make-cache #:cache-get-or-compute #:cache-clear #:cache-count
           #:cache-entries
           #:parser-cache-backend #:parser-full-context-strategy
           #:compiled-lexer-cache-backend
           #:compiled-lexer-cache
           #:parser-p #:parser-states #:parser-starts #:parser-stops
           #:parser-default-rule #:parser-lexer #:parser-rewrites
           #:parser-metadata #:parser-source-rules #:parser-prediction-simulator #:parser-definition-metadata
           #:parser-definition-parser-package #:parser-definition-lexer-package
           #:parser-tree-builder #:parser-runner #:parser-node-runner
           #:parser-decisions
           #:state-id #:state-edges #:state-stop-rule #:state-exit-alternative
           #:state-direct-lookahead
           #:transition-kind #:transition-target #:transition-value
           #:compiled-lexer-p #:compiled-lexer-states
           #:compiled-lexer-metadata
           #:compiled-lexer-mode-starts #:compiled-lexer-kinds
           #:compiled-lexer-skips #:compiled-lexer-channels
           #:compiled-lexer-push-modes #:compiled-lexer-pop-modes
           #:compiled-lexer-set-modes
           #:lx-state-edges #:lx-state-accept
           #:lx-edge-kind #:lx-edge-target #:lx-edge-value
           #:defparser #:use #:defrule #:with-mode #:write-grammar #:grammar-source-forms
           #:parser-definition-p #:lexer-matcher
           #:grammar-error #:parse-error
           #:lexical-error #:lexical-error-position #:lexical-error-character
           #:lexer-mode-error #:lexer-mode-error-mode
           #:make-lexeme #:lexeme-p #:lexeme-kind #:lexeme-text
           #:lexeme-start #:lexeme-end #:lexeme-channel
           #:parse-error-position #:parse-error-token #:parse-error-expected
           #:mismatched-token #:no-viable-alternative #:unexpected-input
           #:parse-error-rule #:+end-of-input+
           #:insert-tokens #:delete-tokens
           #:choose-alternative
           #:discard-input #:recovery-p #:recovery-action #:recovery-condition
           #:recovery-token #:inserted-token-p #:inserted-token-expected
           #:inserted-token-value #:inserted-token-position
           #:node-p #:node-rule #:node-children #:node-start #:node-end
           #:node-label))

(in-package #:cnvrs)

#+sbcl (declaim (optimize (speed 3) (safety 1) (debug 0)
                           (space 0) (compilation-speed 0)))
