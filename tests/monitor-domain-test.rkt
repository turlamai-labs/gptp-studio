#lang racket/base
(require rackunit json
         "../app/monitor-domain.rkt"
         "../app/state.rkt"
         "../racket/engine/bus.rkt"
         "../racket/data/series.rkt")

(module+ test
  (check-equal? (hash-ref (domain:monitor-snapshot-json) 'mode) "idle")
  (check-exn exn:fail:contract? (lambda () (domain:simulator-start "real")))
  (check-exn exn:fail:contract? (lambda () (domain:series-window-json "offset" 0)))
  (series-clear! app-offset-series)
  (series-clear! app-delay-series)
  (define ticks (make-semaphore 0))
  (define unsubscribe
    (bus-subscribe! app-bus
      (lambda (name data)
        (when (eq? name 'series) (semaphore-post ticks)))))
  (dynamic-wind
    void
    (lambda ()
      (define result (domain:simulator-start "slave"))
      (check-true (hash-ref result 'ok))
      (check-equal? (hash-ref (hash-ref result 'status) 'mode) "sim")
      (for ([i (in-range 3)])
        (check-not-false (sync/timeout 5 ticks)))
      (define window (domain:series-window-json "offset" 5000))
      (check-true (jsexpr? window))
      (define points (hash-ref window 'points))
      (check-true (>= (length points) 3))
      (check-true (andmap string? (map (lambda (p) (hash-ref p 'timestampNs)) points))))
    (lambda () (domain:simulator-stop) (unsubscribe)))
  (check-equal? (hash-ref (domain:monitor-snapshot-json) 'mode) "idle")
  (check-equal? (hash-ref (domain:monitor-snapshot-json) 'offsetNs) 'null))
