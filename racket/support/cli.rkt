#lang racket/base

;; gPTP Studio CLI — the one-shot entry next to the desktop window
;; (issue #97): capture PTP frames to a pcap file, parse a capture, and
;; emit the capture-only engineering report. Every command prints one
;; JSON object (sorted keys) and exits 0 success · 1 failure · 2 usage ·
;; 3 not supported on this host. Ethernet MAC addresses never appear in
;; output; no MCP, no local API.

(require json
         racket/format
         racket/list
         racket/path
         racket/runtime-path
         racket/string
         setup/getinfo
         "../capture/live.rkt"
         "../capture/pcap-io.rkt"
         "../proto/decode.rkt"
         "engineering-report.rkt"
         "operations.rkt")

(provide run
         write-cli-json
         usage-text
         parse-capture-summary
         capture-report)

(define usage-text
  (string-append
   "usage: racket cli/main.rkt <command> ...\n"
   "commands:\n"
   "  capture --interface <iface> [--seconds N] [--output <file.pcap>]   PTP frames to a pcap file\n"
   "  parse <file.pcap|file.pcapng>                                       frames, PTP message counts, domains\n"
   "  report <file.pcap|file.pcapng> [--output <file.json>]              engineering report JSON\n"
   "  operations                                                          the agent operation table\n"))

(struct cli-error (code message exit) #:transparent)

(define (failure code message) (cli-error code message exit-failure))
(define (unsupported code message) (cli-error code message exit-config))

;; ------------------------------------------------------------- JSON writing

;; Sorted keys on one line: the output is a contract (golden tests), so
;; its shape must not depend on hash iteration order.
(define (write-cli-json out v)
  (cond
    [(hash? v)
     (display "{" out)
     (define keys (sort (hash-keys v) string<? #:key symbol->string))
     (for ([k (in-list keys)] [i (in-naturals)])
       (unless (zero? i) (display "," out))
       (display (jsexpr->string (symbol->string k)) out)
       (display ":" out)
       (write-cli-json out (hash-ref v k)))
     (display "}" out)]
    [(list? v)
     (display "[" out)
     (for ([item (in-list v)] [i (in-naturals)])
       (unless (zero? i) (display "," out))
       (write-cli-json out item))
     (display "]" out)]
    [(eq? v #t) (display "true" out)]
    [(eq? v #f) (display "false" out)]
    [(eq? v 'null) (display "null" out)]
    [(string? v) (display (jsexpr->string v) out)]
    [(number? v) (display (~a v) out)]
    [(symbol? v) (display (jsexpr->string (symbol->string v)) out)]
    [else (error 'cli "cannot serialize ~s" v)]))

(define (ok command . fields)
  (define h (make-hasheq (list (cons 'ok #t) (cons 'command command))))
  (let loop ([fs fields])
    (unless (null? fs)
      (hash-set! h (car fs) (cadr fs))
      (loop (cddr fs))))
  h)

(define (error-json command code message)
  (hasheq 'ok #f
          'command command
          'error (hasheq 'code code 'message message)))

;; -------------------------------------------------------------------- entry

(define (run argv [out (current-output-port)])
  (define current-command (make-parameter "unknown"))
  (with-handlers ([cli-error?
                   (lambda (e)
                     (emit out (error-json (current-command)
                                           (cli-error-code e)
                                           (cli-error-message e)))
                     (cli-error-exit e))]
                  [exn:fail?
                   (lambda (e)
                     (emit out (error-json (current-command) "internal" (exn-message e)))
                     exit-failure)])
    (cond
      [(null? argv)
       (display usage-text out)
       (emit out (error-json "unknown" "usage" "no command given"))
       exit-usage]
      [else
       (define command (car argv))
       (unless (member command CLI-COMMANDS)
         (display usage-text out)
         (raise (cli-error "unknown-command" (format "unknown command ~a" command) exit-usage)))
       (current-command command)
       (cond
         [(string=? command "capture") (cmd-capture (cdr argv) out)]
         [(string=? command "parse") (cmd-parse (cdr argv) out)]
         [(string=? command "report") (cmd-report (cdr argv) out)]
         [else (emit out (ok "operations" 'operations (agent-operations))) exit-ok])])))

(define (emit out v)
  (write-cli-json out v)
  (newline out))

;; -> (values option-hash positional-args)
(define (parse-options args spec)
  ;; spec: list of (flag takes-value?)
  (define opts (make-hash))
  (let loop ([rest args] [positional '()])
    (cond
      [(null? rest) (values opts (reverse positional))]
      [(assoc (car rest) spec)
       => (lambda (entry)
            (cond
              [(not (cadr entry))
               (hash-set! opts (car entry) #t)
               (loop (cdr rest) positional)]
              [(null? (cdr rest))
               (raise (cli-error "usage" (format "~a needs a value" (car rest)) exit-usage))]
              [else
               (hash-set! opts (car entry) (cadr rest))
               (loop (cddr rest) positional)]))]
      [(string-prefix? (car rest) "--")
       (raise (cli-error "usage" (format "unknown option ~a" (car rest)) exit-usage))]
      [else (loop (cdr rest) (cons (car rest) positional))])))

(define (require-arg opts flag [positional '()])
  (or (hash-ref opts flag #f)
      (and (pair? positional) (car positional))
      (raise (cli-error "usage" (format "~a is required" flag) exit-usage))))

;; --------------------------------------------------------------- app facts

(define-runtime-path repo-root "../..")

(define (app-version)
  (with-handlers ([exn:fail? (lambda (_) "unknown")])
    ((get-info/full (path->directory-path (simplify-path repo-root)))
     'version
     (lambda () "unknown"))))

;; ---------------------------------------------------------------- capture

(define (cmd-capture args out)
  (define-values (opts ignored-positional) (parse-options args '(("--interface" #t) ("--seconds" #t) ("--output" #t))))
  (define iface (require-arg opts "--interface"))
  (define seconds
    (let ([raw (hash-ref opts "--seconds" "10")])
      (define n (string->number raw))
      (unless (and (real? n) (positive? n) (<= n 86400))
        (raise (cli-error "usage" "--seconds must be a number in (0, 86400]" exit-usage)))
      n))
  (define output (hash-ref opts "--output" (format "gptp-~a-~a.pcap" iface (current-seconds))))
  (unless (capture-supported?)
    (raise (unsupported
            "capture-unsupported"
            (format "live capture needs libpcap on this host~a"
                    (let ([r (capture-unsupported-reason)])
                      (if r (format " (~a)" r) ""))))))
  (define-values (cap err) (capture-open iface))
  (unless cap
    (raise (failure "capture-open-failed"
                    (format "cannot open ~a: ~a (opening a live interface needs CAP_NET_RAW or root on Linux)"
                            iface (string-trim (or err ""))))))
  (define frames-rev '())
  (define ptp-count 0)
  (define deadline (+ (current-inexact-milliseconds) (* 1000 seconds)))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (capture-close cap)
                     (raise (failure "capture-failed" (exn-message e))))])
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
        (loop))))
  (define source (capture-timestamp-source cap))
  (define precision (capture-timestamp-precision cap))
  (capture-close cap)
  (define frames (reverse frames-rev))
  (write-capture-file (string->path output) frames)
  (emit out (ok "capture"
                'interface iface
                'seconds seconds
                'frames (length frames)
                'ptpFrames ptp-count
                'path (path->string (simplify-path (string->path output)))
                'timestampSource source
                'timestampPrecision precision))
  exit-ok)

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

(define (file-error e)
  (raise (failure "capture-file-unusable" (exn-message e))))

(define (parse-capture-summary path)
  (with-handlers ([exn:fail? file-error]) (parse-capture-summary* path)))

(define (parse-capture-summary* path)
  (define-values (packets linktype) (capture-file->packets path))
  (define ptp (filter (lambda (p) (hash-ref p 'is_ptp #f)) packets))
  (define precisions
    (sort (remove-duplicates (filter string? (map (lambda (p) (hash-ref p 'timestamp_precision #f)) packets)))
          string<?))
  (define summary (summarize-packets packets))
  (hasheq 'file (path->string path)
          'format (symbol->string (capture-file-format path))
          'linktype linktype
          'frames (length packets)
          'ptpFrames (length ptp)
          'firstTs (if (null? packets) 'null (hash-ref (car packets) 'ts))
          'lastTs (if (null? packets) 'null (hash-ref (last packets) 'ts))
          'timestampPrecisions precisions
          'messageCounts (hash-ref summary 'message_counts)
          'domains (hash-ref summary 'domains)))

(define (capture-report path)
  (define summary (parse-capture-summary path))
  (define-values (packets ignored-linktype) (capture-file->packets path))
  (hasheq 'schema_version 1
          'app (hasheq 'name "gPTP Studio" 'version (app-version))
          'privacy (hasheq 'network_identifiers_redacted #t
                           'note "MAC addresses and IP addresses are omitted from this engineering report by default.")
          'accuracy_claim "not-calibrated"
          'accuracy_note "This report summarizes observed packets in one capture file; it does not establish end-to-end calibrated timing accuracy."
          'source summary
          'packet_observations (summarize-packets packets)
          'synchronization 'null
          'synchronization_note "offset and mean path delay series come from the ptp4l log of a desktop session; a capture file alone carries no offset series."))

(define (cmd-parse args out)
  (define-values (ignored-opts positional) (parse-options args '()))
  (define file (require-arg (make-hash) "<file>" positional))
  (emit out (ok "parse" 'summary (parse-capture-summary (string->path file))))
  exit-ok)

(define (cmd-report args out)
  (define-values (opts positional) (parse-options args '(("--output" #t))))
  (define file (require-arg opts "<file>" positional))
  (define report (capture-report (string->path file)))
  (define output (hash-ref opts "--output" #f))
  (when output
    (call-with-output-file output #:exists 'replace
      (lambda (port) (write-cli-json port report) (newline port))))
  (emit out (ok "report" 'report report))
  exit-ok)
