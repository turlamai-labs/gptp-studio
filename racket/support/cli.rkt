#lang racket/base

;; gPTP Studio CLI: `keel/cli` over the operation table in operations.rkt.
;; Every call prints one JSON object on stdout (the result, or an error
;; object) and exits 0 success · 1 the operation failed · 2 the command
;; line was wrong. `--help` lists the operations. Ethernet MAC addresses
;; never appear in output; no MCP, no local API.

(require keel/cli
         "operations.rkt")

(provide run)

;; `argv` is a list or a vector of strings, as `current-command-line-arguments`
;; or a test supplies it.
(define (run argv [out (current-output-port)])
  (operations-cli (agent-operations) argv
                 #:program "gptp-studio"
                 #:version app-version
                 #:out out))

;; The shipped `gptp-studio-cli` executable (declared in rivet.rktd) starts
;; here; `racket cli/main.rkt` from a checkout runs the same code.
(module+ main
  (exit (run (current-command-line-arguments))))
