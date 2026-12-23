#lang racket/base

;; The agent operation table: every use case reachable without the
;; desktop window, with its command, inputs, output JSON and permission.
;; The CLI dispatches on it and docs/AGENT-OPERATIONS.md is rendered from
;; it (`racket racket/support/operations.rkt > docs/AGENT-OPERATIONS.md`,
;; CI fails on drift). tests/cli-test.rkt pins the contract.

(require racket/format
         racket/string)

(provide agent-operations
         operations->markdown
         CLI-COMMANDS
         exit-ok exit-failure exit-usage exit-config)

(define exit-ok 0)
(define exit-failure 1)
(define exit-usage 2)
(define exit-config 3)

;; permission: 'read touches no device and writes nothing; 'file-write
;; writes a file the user asked for; 'bus-capture opens a network
;; interface (needs CAP_NET_RAW on Linux).
(define (agent-operations)
  (list
   (hasheq 'name "capture-to-file"
           'command "capture"
           'permission 'bus-capture
           'inputs "--interface <iface> [--seconds N] [--output <file>] (BPF fixed: ether proto 0x88f7, PTP only)"
           'output "{ok, command, interface, seconds, frames, ptpFrames, path, timestampSource, timestampPrecision}"
           'exit "0 · 3 libpcap missing on this host · 1 interface cannot be opened (permissions, name) · 2 usage")
   (hasheq 'name "parse-capture"
           'command "parse"
           'permission 'read
           'inputs "<file.pcap|file.pcapng>"
           'output "{ok, command, summary: {file, format, linktype, frames, ptpFrames, firstTs, lastTs, timestampPrecisions, messageCounts, domains}}"
           'exit "0 · 1 file missing, unreadable or not pcap/pcapng · 2 usage")
   (hasheq 'name "engineering-report"
           'command "report"
           'permission 'read
           'inputs "<file.pcap|file.pcapng> [--output <file.json>]"
           'output "{ok, command, report: {schema_version, app, privacy, accuracy_claim, source, packet_observations, synchronization}}"
           'exit "0 · 1 file unusable · 2 usage")
   (hasheq 'name "operation-table"
           'command "operations"
           'permission 'read
           'inputs "none"
           'output "the table itself as JSON"
           'exit "0")))

(define CLI-COMMANDS
  (map (lambda (op) (hash-ref op 'command)) (agent-operations)))

(define (operations->markdown)
  (define rows
    (for/list ([op (in-list (agent-operations))])
      (format "| `~a` | `~a` | ~a | ~a | ~a | ~a |"
              (hash-ref op 'name)
              (hash-ref op 'command)
              (hash-ref op 'permission)
              (hash-ref op 'inputs)
              (hash-ref op 'output)
              (hash-ref op 'exit))))
  (string-append
   "# gPTP Studio agent operations\n\n"
   "Generated from `racket/support/operations.rkt` — edit the table, not this file.\n\n"
   "Entry: `racket cli/main.rkt <command>`. One-shot only: no MCP server, no local API. "
   "Every command prints one JSON object; `ok` is the first field to check. "
   "Exit codes: 0 success · 1 failure · 2 usage error · 3 not supported on this host. "
   "Ethernet MAC addresses never appear in the output; clock identities are kept, as in the desktop engineering report.\n\n"
   "| Use case | Command | Permission | Inputs | Output | Exit codes |\n"
   "|---|---|---|---|---|---|\n"
   (string-join rows "\n")
   "\n"))

(module+ main
  ;; `racket racket/support/operations.rkt` regenerates the document.
  (display (operations->markdown)))
