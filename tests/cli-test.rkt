#lang racket/base

;; CLI contract (issue #97): every command prints one sorted-key JSON
;; object, keeps output deterministic on the fixed fixture and uses the
;; documented exit codes. Golden files live in tests/golden; regenerate
;; with GPTP_STUDIO_UPDATE_GOLDEN=1 raco test tests/cli-test.rkt.

(require json
         rackunit
         racket/file
         racket/list
         racket/port
         racket/runtime-path
         racket/string
         "../racket/capture/live.rkt"
         "../racket/support/cli.rkt"
         "../racket/support/operations.rkt")

(define-runtime-path here ".")
(define repo-root (build-path here ".."))
(define fixture (build-path here "fixtures" "ptp-sample.pcap"))
(define golden-dir (build-path here "golden"))
(define update-golden? (equal? (getenv "GPTP_STUDIO_UPDATE_GOLDEN") "1"))

(define (run->jsexpr+code . argv)
  (define out (open-output-string))
  (define code (run argv out))
  (define text (get-output-string out))
  (values (with-input-from-string text read-json) code text))

;; Usage errors print the help text first; the JSON object is the last line.
(define (run->last-json+code . argv)
  (define out (open-output-string))
  (define code (run argv out))
  (define lines (string-split (get-output-string out) "\n"))
  (values (with-input-from-string (last (filter non-empty-string? lines)) read-json) code))

;; `text` is the command's own single-line output; it is written verbatim
;; when regenerating goldens and compared as JSON otherwise (the `file`
;; field carries the path as given, so it is dropped before comparing —
;; read-json may key hashes by symbol or by string depending on version).
(define (normalize v)
  (if (hash? v)
      (for/hasheq ([(k x) (in-hash v)]
                   #:unless (member k (list 'file "file" 'path "path")))
        (values k (normalize x)))
      v))

(define (check-golden name jsexpr text)
  (define expected-file (build-path golden-dir name))
  (cond
    [update-golden?
     (make-directory* golden-dir)
     (with-output-to-file expected-file
       (lambda () (displayln text))
       #:exists 'replace)]
    [else
     (define expected (with-input-from-file expected-file (lambda () (normalize (read-json)))))
     (check-equal? (normalize jsexpr) expected)]))

(define cli-suite
  (test-suite
   "cli"

   (test-case "operations table lists the four commands and matches the doc"
     (define-values (h code ignored-text) (run->jsexpr+code "operations"))
     (check-true (hash-ref h 'ok))
     (check-equal? code exit-ok)
     (check-equal? (map (lambda (op) (hash-ref op 'command)) (hash-ref h 'operations))
                   (list "capture" "parse" "report" "operations"))
     (define doc-path (build-path repo-root "docs" "AGENT-OPERATIONS.md"))
     (check-equal? (string-trim (file->string doc-path))
                   (string-trim (operations->markdown))
                   "docs/AGENT-OPERATIONS.md drifted from racket/support/operations.rkt; regenerate it"))

   (test-case "parse prints a deterministic summary of the fixture"
     (define-values (h code text) (run->jsexpr+code "parse" (path->string fixture)))
     (check-equal? code exit-ok)
     (check-true (hash-ref h 'ok))
     (define s (hash-ref h 'summary))
     (check-equal? (hash-ref s 'frames) 6)
     (check-equal? (hash-ref s 'ptpFrames) 5)
     (check-equal? (hash-ref s 'linktype) 1)
     (check-equal? (hash-ref s 'messageCounts)
                   (hasheq 'Announce 1 'Follow_Up 1 'PDelay_Req 1 'Sync 2))
     (check-equal? (hash-ref s 'domains) (list 0))
     (check-false (string-contains? text "02:11:22") "Ethernet MAC leaked into parse output")
     (check-golden "parse-sample.json" h text))

   (test-case "report is the capture-only engineering report"
     (define-values (h code text) (run->jsexpr+code "report" (path->string fixture)))
     (check-equal? code exit-ok)
     (define r (hash-ref h 'report))
     (check-equal? (hash-ref r 'schema_version) 1)
     (check-equal? (hash-ref r 'accuracy_claim) "not-calibrated")
     (check-equal? (hash-ref r 'synchronization) 'null)
     (check-equal? (hash-ref (hash-ref r 'packet_observations) 'ptp_packet_count) 5)
     (check-false (hash-has-key? r 'generated_at) "report must stay deterministic")
     (check-golden "report-sample.json" h text))

   (test-case "report --output writes the same JSON to the file"
     (define tmp (make-temporary-file "gptp-report-~a.json"))
     (dynamic-wind
       (lambda () (void))
       (lambda ()
         (define-values (h code ignored-text) (run->jsexpr+code "report" (path->string fixture)
                                                              "--output" (path->string tmp)))
         (check-equal? code exit-ok)
         (define on-disk (with-input-from-file tmp read-json))
         (check-equal? (normalize (hash-ref on-disk 'source))
                       (normalize (hash-ref (hash-ref h 'report) 'source))))
       (lambda () (delete-file tmp))))

   (test-case "usage errors exit 2 with a JSON error object"
     (define-values (h0 c0) (run->last-json+code))
     (check-equal? c0 exit-usage)
     (check-false (hash-ref h0 'ok))
     (define-values (h1 c1 ignored1) (run->jsexpr+code "parse"))
     (check-equal? c1 exit-usage)
     (check-equal? (hash-ref (hash-ref h1 'error) 'code) "usage")
     (define-values (h2 c2) (run->last-json+code "bogus"))
     (check-equal? c2 exit-usage)
     (check-false (hash-ref h2 'ok))
     (define-values (h3 c3 ignored2) (run->jsexpr+code "capture" "--interface" "eth0" "--seconds" "0"))
     (check-equal? c3 exit-usage))

   (test-case "missing or non-capture file exits 1"
     (define-values (h code ignored3) (run->jsexpr+code "parse" "/nonexistent/ptp.pcap"))
     (check-equal? code exit-failure)
     (check-equal? (hash-ref (hash-ref h 'error) 'code) "capture-file-unusable")
     (define tmp (make-temporary-file "not-a-capture-~a.pcap"))
     (dynamic-wind
       (lambda () (void))
       (lambda ()
         (call-with-output-file* tmp #:exists 'truncate (lambda (p) (display "hello" p)))
         (define-values (h2 code2 ignored4) (run->jsexpr+code "parse" (path->string tmp)))
         (check-equal? code2 exit-failure))
       (lambda () (delete-file tmp))))

   (test-case "capture exits 3 when libpcap is missing on this host"
     (unless (capture-supported?)
       (define-values (h code ignored5) (run->jsexpr+code "capture" "--interface" "eth0"))
       (check-equal? code exit-config)
       (check-false (hash-ref h 'ok))
       (check-equal? (hash-ref (hash-ref h 'error) 'code) "capture-unsupported")))))

(module+ test
  (require rackunit/text-ui)
  (run-tests cli-suite))
