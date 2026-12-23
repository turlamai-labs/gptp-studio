#lang racket/base

;; The agent operation table: every use case reachable without the
;; desktop window, with its typed parameters, result and permission.
;; `keel/cli` dispatches on it (see cli.rkt) and docs/AGENT-OPERATIONS.md is
;; rendered from it (`racket racket/support/operations.rkt > docs/AGENT-OPERATIONS.md`,
;; CI fails on drift). tests/cli-test.rkt pins the contract.

(require keel/error
         keel/json
         keel/operation
         keel/schema
         keel/value
         racket/format
         racket/list
         racket/path
         racket/string
         (for-syntax racket/base setup/getinfo)
         "../capture/live.rkt"
         "../capture/pcap-io.rkt"
         "../proto/decode.rkt"
         "engineering-report.rkt")

(provide agent-operations
         operations->markdown
         app-version
         parse-capture-summary
         capture-report
         file-error
         ->app-value)

;; ------------------------------------------------------------------- schema

(define capture-result-type
  (schema-record 'capture-result
                 (list (schema-field 'interface String)
                       (schema-field 'seconds Float64)
                       (schema-field 'frames Int64)
                       (schema-field 'ptpFrames Int64)
                       (schema-field 'path String)
                       (schema-field 'timestampSource String)
                       (schema-field 'timestampPrecision String))))

(define capture-summary-type
  (schema-record 'capture-summary
                 (list (schema-field 'file String)
                       (schema-field 'format String)
                       (schema-field 'linktype Int64)
                       (schema-field 'frames Int64)
                       (schema-field 'ptpFrames Int64)
                       (schema-field 'firstTs (optional-type Float64))
                       (schema-field 'lastTs (optional-type Float64))
                       (schema-field 'timestampPrecisions (list-type String))
                       (schema-field 'messageCounts Value)
                       (schema-field 'domains Value))))

(define parse-result-type
  (schema-record 'parse-result (list (schema-field 'summary (reference-type 'capture-summary)))))

(define report-result-type
  (schema-record 'report-result (list (schema-field 'report Value))))

(define app-schema
  (make-app-schema "gptp-studio" 1
                   #:records (list capture-result-type
                                   capture-summary-type
                                   parse-result-type
                                   report-result-type)))

;; ------------------------------------------------------------- app facts

;; The version is fixed when the module is compiled, so a shipped
;; executable reports the version it was built from instead of looking for
;; an info.rkt that is not installed with it.
(define-for-syntax (compile-time-version stx)
  ;; `stx` is an identifier from this module, not the use site: the version
  ;; comes from the repository this file lives in, wherever it is expanded.
  (define source (syntax-source stx))
  (define dir (and source (path->directory-path (simplify-path source))))
  (define repo (and dir (simplify-path (build-path dir 'up 'up 'up))))
  (define version
    (or (and repo
             (file-exists? (build-path repo "info.rkt"))
             (with-handlers ([exn:fail? (lambda (_) #f)])
               (define info ((get-info/full repo) 'version (lambda () #f)))
               (and (string? info) info)))
        "unknown"))
  (with-syntax ([version version]) #'version))

(define-syntax (app-version stx) (compile-time-version #'compile-time-version))

;; ------------------------------------------------------------ conversion

;; Decoder summaries are symbol-keyed hashes with symbols, numbers, lists
;; and 'null inside; app values use string keys. Records stay closed, so a
;; map type is used wherever the shape comes from the decoder.
(define (->app-value v)
  (cond
    [(hash? v)
     (apply hash
            (append*
             (for/list ([(k x) (in-hash v)])
               (list (if (symbol? k) (symbol->string k) k) (->app-value x)))))]
    [(list? v) (map ->app-value v)]
    [(vector? v) (map ->app-value (vector->list v))]
    [(symbol? v) (if (eq? v 'null) app-null (symbol->string v))]
    [(or (boolean? v) (string? v)) v]
    [(exact-integer? v) v]
    [(real? v) (exact->inexact v)]
    [(void? v) app-null]
    [else (format "~a" v)]))

;; ---------------------------------------------------------------- capture

(define (capture-handler input)
  (define iface (hash-ref input "interface"))
  (define seconds
    (let ([raw (hash-ref input "seconds" 10.0)])
      (cond
        [(not (and (real? raw) (positive? raw) (<= raw 86400)))
         (make-app-error "invalid-seconds" "seconds must be a number in (0, 86400]"
                         (hash "parameter" "seconds"))]
        [else (exact->inexact raw)])))
  (cond
    [(app-error? seconds) seconds]
    [else
     (define output
       (hash-ref input "output"
                 (format "gptp-~a-~a.pcap" iface (current-seconds))))
     (cond
       [(not (capture-supported?))
        (define reason (capture-unsupported-reason))
        (make-app-error "capture-unsupported"
                        (string-append "live capture needs libpcap on this host"
                                       (if reason (format " (~a)" reason) "")))]
       [else
        (define-values (cap err) (capture-open iface))
        (cond
          [(not cap)
           (make-app-error "capture-open-failed"
                           (format "cannot open ~a: ~a (opening a live interface needs CAP_NET_RAW or root on Linux)"
                                   iface (string-trim (or err ""))))]
          [else
           (define-values (frames ptp-count)
             (with-handlers ([exn:fail?
                              (lambda (e)
                                (capture-close cap)
                                (raise (make-app-error "capture-failed" (exn-message e))))])
               (collect-frames! cap iface seconds)))
           (define source (capture-timestamp-source cap))
           (define precision (capture-timestamp-precision cap))
           (capture-close cap)
           (write-capture-file (string->path output) frames)
           (hash "interface" iface
                 "seconds" seconds
                 "frames" (length frames)
                 "ptpFrames" ptp-count
                 "path" (path->string (simplify-path (string->path output)))
                 "timestampSource" (~a source)
                 "timestampPrecision" (~a precision))])])]))

;; Polls `cap` until `seconds` elapsed and returns the frames written to
;; the pcap and the PTP frame count.
(define (collect-frames! cap iface seconds)
  (define frames-rev '())
  (define ptp-count 0)
  (define deadline (+ (current-inexact-milliseconds) (* 1000 seconds)))
  (let loop ()
    (capture-poll! cap
                   (lambda (sec nsec caplen origlen bs)
                     (set! frames-rev
                           (cons (list (+ (exact->inexact sec) (/ nsec 1000000000.0))
                                       caplen origlen bs)
                                 frames-rev))
                     (when (hash-ref (decode-frame bs #:ts 0 #:iface iface #:source "live") 'is_ptp #f)
                       (set! ptp-count (add1 ptp-count)))))
    (when (< (current-inexact-milliseconds) deadline)
      (sleep 0.012)
      (loop)))
  (values (reverse frames-rev) ptp-count))

;; ----------------------------------------------------------- parse / report

;; Frames -> decoded packet hashes (same promotion the desktop import does).
(define (capture-file->packets path)
  (define-values (frames linktype) (read-capture-file path))
  (define packets
    (for/list ([f (in-list frames)])
      (define meta (and (>= (length f) 5) (hash? (list-ref f 4)) (list-ref f 4)))
      (define packet (decode-frame (list-ref f 3) #:ts (list-ref f 0) #:iface "offline"
                                   #:source (path->string path)))
      (if meta
          (hash-set* packet
                     'ts_sec (hash-ref meta 'ts_sec #f)
                     'ts_nsec (hash-ref meta 'ts_nsec #f)
                     'timestamp_source "pcap-file"
                     'timestamp_precision (hash-ref meta 'timestamp_precision "unknown"))
          packet)))
  (values packets linktype))

;; Raised when a capture file is missing, unreadable or not pcap/pcapng.
(define (file-error e)
  (make-app-error "capture-file-unusable" (exn-message e)))

(define (parse-capture-summary path)
  (with-handlers ([exn:fail? file-error]) (parse-capture-summary* path)))

(define (parse-capture-summary* path)
  (define-values (packets linktype) (capture-file->packets path))
  (define ptp (filter (lambda (p) (hash-ref p 'is_ptp #f)) packets))
  (define precisions
    (sort (remove-duplicates (filter string? (map (lambda (p) (hash-ref p 'timestamp_precision #f)) packets)))
          string<?))
  (define summary (summarize-packets packets))
  (hash "file" (path->string path)
        "format" (symbol->string (capture-file-format path))
        "linktype" linktype
        "frames" (length packets)
        "ptpFrames" (length ptp)
        "firstTs" (if (null? packets) app-null (exact->inexact (hash-ref (car packets) 'ts)))
        "lastTs" (if (null? packets) app-null (exact->inexact (hash-ref (last packets) 'ts)))
        "timestampPrecisions" precisions
        "messageCounts" (->app-value (hash-ref summary 'message_counts))
        "domains" (->app-value (hash-ref summary 'domains))))

(define (parse-handler input)
  (define summary (parse-capture-summary (string->path (hash-ref input "file"))))
  (if (app-error? summary) summary (hash "summary" summary)))

(define (capture-report path)
  (define summary (parse-capture-summary path))
  (if (app-error? summary)
      summary
      (let ()
        (define-values (packets ignored-linktype) (capture-file->packets path))
        (hash "schema_version" 1
              "app" (hash "name" "gPTP Studio" "version" app-version)
              "privacy" (hash "network_identifiers_redacted" #t
                              "note" "MAC addresses and IP addresses are omitted from this engineering report by default.")
              "accuracy_claim" "not-calibrated"
              "accuracy_note" "This report summarizes observed packets in one capture file; it does not establish end-to-end calibrated timing accuracy."
              "source" summary
              "packet_observations" (->app-value (summarize-packets packets))
              "synchronization" app-null
              "synchronization_note" "offset and mean path delay series come from the ptp4l log of a desktop session; a capture file alone carries no offset series."))))

(define (report-handler input)
  (define report (capture-report (string->path (hash-ref input "file"))))
  (cond
    [(app-error? report) report]
    [else
     (define output (hash-ref input "output" #f))
     (when output
       (call-with-output-file output #:exists 'replace
         (lambda (port) (write-app-json report port) (newline port))))
     (hash "report" report)]))

;; --------------------------------------------------------------- the table

(define (agent-operations)
  (make-operation-table
   (list
    (make-operation "capture"
                    (list (schema-parameter "interface" String)
                          (schema-parameter "seconds" (optional-type Float64))
                          (schema-parameter "output" (optional-type String)))
                    (reference-type 'capture-result)
                    '("invalid-seconds" "capture-unsupported" "capture-open-failed" "capture-failed")
                    #:description "Capture PTP frames from a network interface into a pcap file (BPF fixed: ether proto 0x88f7, PTP only; needs libpcap and interface permission)"
                    #:permission 'sensitive
                    #:handler capture-handler)
    (make-operation "parse"
                    (list (schema-parameter "file" String))
                    (reference-type 'parse-result)
                    '("capture-file-unusable")
                    #:description "Summarize a pcap or pcapng file: frame count, per-message counts, domains, timestamp precision"
                    #:permission 'read
                    #:handler parse-handler)
    (make-operation "report"
                    (list (schema-parameter "file" String)
                          (schema-parameter "output" (optional-type String)))
                    (reference-type 'report-result)
                    '("capture-file-unusable")
                    #:description "Build the capture-only engineering report; optionally also write it to a JSON file"
                    #:permission 'write
                    #:handler report-handler))
   app-schema))

;; ------------------------------------------------------------ doc rendering

(define (type->text type)
  (cond
    [(optional-type? type) (string-append (type->text (optional-type-element type)) "?")]
    [(list-type? type) (string-append "list<" (type->text (list-type-element type)) ">")]
    [(map-type? type) (string-append "map<string," (type->text (map-type-value type)) ">")]
    [(reference-type? type) (string-append "object<" (~a (reference-type-name type)) ">")]
    [(equal? type Unit) "null"]
    [(equal? type Value) "any JSON"]
    [(scalar-type? type) (~a (scalar-type-name type))]
    [else (~a type)]))

(define (operation->row operation)
  (define command (operation-command operation))
  (format "| `~a` | ~a | `~a` | ~a | ~a |"
          (schema-command-name command)
          (operation-description operation)
          (operation-permission operation)
          (string-join (map (lambda (p)
                              (format "`~a`: ~a"
                                      (schema-parameter-name p)
                                      (type->text (schema-parameter-type p))))
                            (schema-command-parameters command))
                        ", ")
          (string-join (map (lambda (code) (format "`~a`" code))
                            (schema-command-error-codes command))
                       " · ")))

(define (operations->markdown)
  (string-append
   "# gPTP Studio agent operations\n\n"
   "Generated from `racket/support/operations.rkt` — edit the table, not this file.\n\n"
   "Entry: `gptp-studio-cli <operation> key=value ...` (the desktop package ships the same CLI; `racket cli/main.rkt` runs it from a checkout). "
   "One-shot only: no MCP server, no local API. Output is one JSON object on stdout: the result on success, or `{\"error\":{\"code\",\"message\",\"data\"}}` on failure. "
   "Exit codes: 0 success · 1 the operation failed · 2 the command line was wrong. "
   "`--help` lists the operations; `<operation> --help` shows one operation's typed parameters. "
   "Ethernet MAC addresses never appear in the output; clock identities are kept, as in the desktop engineering report.\n\n"
   "| Operation | Description | Permission | Parameters | Error codes |\n"
   "|---|---|---|---|---|\n"
   (string-join (map operation->row
                      (sort (hash-values (operation-table-operations (agent-operations)))
                            string<? #:key (lambda (op)
                                             (schema-command-name (operation-command op)))))
                "\n")
   "\n"))

(module+ main
  ;; `racket racket/support/operations.rkt` regenerates the document.
  (display (operations->markdown)))
