#lang racket/base

;; CLI contract (issue #97): every call prints one JSON object, keeps
;; output deterministic on the fixed fixture and uses the documented exit
;; codes (0 success · 1 the operation failed · 2 the command line was
;; wrong). Golden files live in tests/golden; regenerate with
;; GPTP_STUDIO_UPDATE_GOLDEN=1 raco test tests/cli-test.rkt.

(require keel/cli
         keel/json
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

;; `text` carries the `file` path as given, so that key is dropped before
;; comparing.
(define (normalize v)
  (if (hash? v)
      (for/hash ([(k x) (in-hash v)]
                  #:unless (member k (list "file" "path")))
        (values k (normalize x)))
      v))

(define (run->jsexpr+code . argv)
  (define out (open-output-string))
  (define code (run argv out))
  (define text (get-output-string out))
  (values (normalize (json-string->app-value (string-trim text))) code text))

(define (check-golden name jsexpr text)
  (define expected-file (build-path golden-dir name))
  (cond
    [update-golden?
     (make-directory* golden-dir)
     (with-output-to-file expected-file
       (lambda () (displayln text))
       #:exists 'replace)]
    [else
     (define expected (normalize (json-string->app-value (string-trim (file->string expected-file)))))
     (check-equal? jsexpr expected)]))

(define cli-suite
  (test-suite
   "cli"

   (test-case "the operation table lists capture, parse and report and matches the doc"
     (define-values (listing code ignored-text) (run->jsexpr+code "--help"))
     (check-equal? code exit-ok)
     (check-equal? (hash-ref listing "program") "gptp-studio")
     (check-equal? (map (lambda (op) (hash-ref op "name")) (hash-ref listing "operations"))
                   (list "capture" "parse" "report"))
     (define doc-path (build-path repo-root "docs" "AGENT-OPERATIONS.md"))
     (check-equal? (string-trim (file->string doc-path))
                   (string-trim (operations->markdown))
                   "docs/AGENT-OPERATIONS.md drifted from racket/support/operations.rkt; regenerate it"))

   (test-case "one operation's help shows its typed parameters"
     (define-values (help code ignored-text) (run->jsexpr+code "parse" "--help"))
     (check-equal? code exit-ok)
     (check-equal? (map (lambda (p) (hash-ref p "name")) (hash-ref help "parameters"))
                   (list "file")))

   (test-case "parse prints a deterministic summary of the fixture"
     (define-values (result code text) (run->jsexpr+code "parse" (format "file=~a" fixture)))
     (check-equal? code exit-ok)
     (define s (hash-ref result "summary"))
     (check-equal? (hash-ref s "frames") 6)
     (check-equal? (hash-ref s "ptpFrames") 5)
     (check-equal? (hash-ref s "linktype") 1)
     (check-equal? (hash-ref s "messageCounts")
                   (hash "Announce" 1 "Follow_Up" 1 "PDelay_Req" 1 "Sync" 2))
     (check-equal? (hash-ref s "domains") (list 0))
     (check-false (string-contains? text "02:11:22") "Ethernet MAC leaked into parse output")
     (check-golden "parse-sample.json" result text))

   (test-case "the flag spelling means the same as key=value"
     (define-values (flag-result code ignored-text)
       (run->jsexpr+code "parse" "--file" (path->string fixture)))
     (check-equal? code exit-ok)
     (define-values (eq-result code2 ignored2) (run->jsexpr+code "parse" (format "file=~a" fixture)))
     (check-equal? code2 exit-ok)
     (check-equal? (hash-ref flag-result "summary") (hash-ref eq-result "summary")))

   (test-case "report is the capture-only engineering report"
     (define-values (result code text) (run->jsexpr+code "report" (format "file=~a" fixture)))
     (check-equal? code exit-ok)
     (define r (hash-ref result "report"))
     (check-equal? (hash-ref r "schema_version") 1)
     (check-equal? (hash-ref r "accuracy_claim") "not-calibrated")
     (check-false (hash-has-key? r "generated_at") "report must stay deterministic")
     (check-equal? (hash-ref (hash-ref r "packet_observations") "ptp_packet_count") 5)
     (check-golden "report-sample.json" result text))

   (test-case "report output=<file> writes the same JSON to the file"
     (define tmp (make-temporary-file "gptp-report-~a.json"))
     (dynamic-wind
       (lambda () (void))
       (lambda ()
         (define-values (result code ignored-text)
           (run->jsexpr+code "report" (format "file=~a" fixture) (format "output=~a" tmp)))
         (check-equal? code exit-ok)
         (define on-disk (normalize (json-string->app-value (string-trim (file->string tmp)))))
         (check-equal? on-disk (normalize (hash-ref result "report"))))
       (lambda () (delete-file tmp))))

   (test-case "a wrong command line exits 2 with a usage error"
     (define-values (h0 c0 ignored0) (run->jsexpr+code "bogus"))
     (check-equal? c0 exit-usage-error)
     (check-equal? (hash-ref (hash-ref h0 "error") "code") "usage")
     (define-values (h1 c1 ignored1) (run->jsexpr+code "parse" "nope=1"))
     (check-equal? c1 exit-usage-error)
     (define-values (h2 c2 ignored2) (run->jsexpr+code "parse" "plain"))
     (check-equal? c2 exit-usage-error))

   (test-case "an out-of-range value is the operation's error, exit 1"
     (define-values (h3 c3 ignored3) (run->jsexpr+code "capture" "--interface" "eth0" "--seconds" "0"))
     (check-equal? c3 exit-operation-error)
     (check-equal? (hash-ref (hash-ref h3 "error") "code") "invalid-seconds"))

   (test-case "a missing parameter is the operation's error, exit 1"
     (define-values (h code ignored) (run->jsexpr+code "parse"))
     (check-equal? code exit-operation-error)
     (check-equal? (hash-ref (hash-ref h "error") "code") "invalid-args"))

   (test-case "missing or non-capture file exits 1"
     (define-values (h code ignored1) (run->jsexpr+code "parse" "file=/nonexistent/ptp.pcap"))
     (check-equal? code exit-operation-error)
     (check-equal? (hash-ref (hash-ref h "error") "code") "capture-file-unusable")
     (define tmp (make-temporary-file "not-a-capture-~a.pcap"))
     (dynamic-wind
       (lambda () (void))
       (lambda ()
         (call-with-output-file* tmp #:exists 'truncate (lambda (p) (display "hello" p)))
         (define-values (h2 code2 ignored2) (run->jsexpr+code "parse" (format "file=~a" tmp)))
         (check-equal? code2 exit-operation-error))
       (lambda () (delete-file tmp))))

   (test-case "capture reports a missing libpcap as its own error"
     (unless (capture-supported?)
       (define-values (h code ignored2) (run->jsexpr+code "capture" "interface=eth0"))
       (check-equal? code exit-operation-error)
       (check-equal? (hash-ref (hash-ref h "error") "code") "capture-unsupported")))))

(module+ test
  (require rackunit/text-ui)
  (run-tests cli-suite))
