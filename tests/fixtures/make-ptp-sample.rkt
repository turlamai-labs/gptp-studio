#lang racket/base

;; Regenerates tests/fixtures/ptp-sample.pcap — the fixed capture the CLI
;; contract tests parse. Six frames, all with documentation MACs and fixed
;; timestamps, so every field of the CLI output is reproducible:
;;   1 Sync (two-step, seq 1)        4 Pdelay_Req (seq 3)
;;   2 Follow_Up (seq 1)             5 a non-PTP Ethernet frame (IPv4-ish)
;;   3 Announce (seq 2)              6 Sync (two-step, seq 4)
;; Run: racket tests/fixtures/make-ptp-sample.rkt  (then review the bytes
;; with the `parse` command before committing).

(require racket/file
         racket/format
         racket/path
         "../../racket/capture/pcap-io.rkt"
         "../../racket/proto/encode.rkt")

(define gm-header
  (hasheq 'domain 0
          'flags #x0800
          'sequence-id 1
          'clock-id "a0:b0:0c:0d:0e:0f:10:11"
          'port-number 1
          'transport-specific #x1
          'correction-raw 0
          'control 0
          'log-interval -3))

(define (ptp-frame type header body)
  (build-ethernet-frame (build-ptp-message type header body)
                        #:src-mac "02:11:22:33:44:55"))

(define sync-1 (ptp-frame #x00 gm-header (timestamp->bytes 1000 0)))
(define followup-1
  (ptp-frame #x08 (hash-set* gm-header 'control 2 'sequence-id 1)
             (timestamp->bytes 1000 500000000)))
(define announce-body
  (bytes-append #"\x00\x25" #"\x00"
                #"\xF8" #"\xF8\x20\x20\xFE" #"\xF8"
                #"\xB6\x2F\x08\x11\x22\x33\x44\x55"
                #"\x00\x00" #"\xA0"))
(define announce-2
  (ptp-frame #x0B (hash-set* gm-header 'sequence-id 2 'control 2 'log-interval 1)
             announce-body))
(define pdelay-req-3
  (ptp-frame #x02 (hash-set gm-header 'sequence-id 3) (timestamp->bytes 1001 0)))
(define not-ptp
  (bytes-append #"\xFF\xFF\xFF\xFF\xFF\xFF" #"\x02\x11\x22\x33\x44\x55"
                #"\x08\x00" (make-bytes 34)))
(define sync-4 (ptp-frame #x00 (hash-set gm-header 'sequence-id 4)
                          (timestamp->bytes 1002 0)))

(define frames
  (for/list ([raw (in-list (list sync-1 followup-1 announce-2 pdelay-req-3 not-ptp sync-4))]
             [i (in-naturals)])
    (list (+ 1000.0 (* i 0.125))
          (bytes-length raw)
          (bytes-length raw)
          raw)))

(define out
  (simplify-path
   (build-path (find-system-path 'run-file) 'up 'up 'up "tests" "fixtures" "ptp-sample.pcap")))

;; Only when run directly; `raco test` must not touch the fixture.
(module+ main
  (make-directory* (path-only out))
  (write-capture-file out frames)
  (printf "wrote ~a (~a frames)~n" out (length frames)))
