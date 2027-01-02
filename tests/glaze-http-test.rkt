#lang racket/base
;; Exercise the actual Glaze routes using only the simulator.
(require rackunit json net/http-client racket/file racket/port racket/string
         glaze/server (only-in glaze/events make-event-bus) "../host/main.rkt"
         "../app/monitor-domain.rkt" "../app/state.rkt" (only-in "../racket/engine/bus.rkt" bus-subscribe!)
         "../racket/data/series.rkt")
(module+ test
  (define root (make-temporary-file "gptp-http-~a" 'directory))
  (define token "gptp-test-local-token")
  (define ticks (make-semaphore 0))
  (define unsubscribe
    (bus-subscribe! app-bus
      (lambda (name data) (when (eq? name 'series) (semaphore-post ticks)))))
  (define (start)
    (let loop ([attempt 0])
      (with-handlers ([exn:fail:network?
                       (lambda (e) (if (< attempt 40) (loop (add1 attempt)) (raise e)))])
        (start-server #:port (+ 20000 (random 45000)) #:public-dir root
                      #:api api #:events (make-event-bus) #:api-token token))))
  (dynamic-wind
    void
    (lambda ()
      (series-clear! app-offset-series)
      (series-clear! app-delay-series)
      (define-values (port shutdown) (start))
      (define (call method path [data #f] #:authorized? [authorized? #t])
        (define headers
          (append (if authorized? (list (string-append "X-Glaze-Token: " token)) '())
                  (if data '("Content-Type: application/json") '())))
        (define-values (status _headers in)
          (if data
              (http-sendrecv "127.0.0.1" path #:port port #:method method
                             #:headers headers #:data (jsexpr->string data))
              (http-sendrecv "127.0.0.1" path #:port port #:method method #:headers headers)))
        (values (bytes->string/utf-8 status)
                (dynamic-wind void (lambda () (port->string in)) (lambda () (close-input-port in)))))
      (define (ok? status) (string-contains? status " 200 "))
      (define (post path [data (hasheq)])
        (define-values (status body) (call "POST" path data))
        (check-true (ok? status) status)
        (string->jsexpr body))
      (dynamic-wind
        void
        (lambda ()
          (define-values (client-status client) (call "GET" "/glaze/api.js" #:authorized? #f))
          (check-true (ok? client-status))
          (for ([name '("monitorSnapshot" "captureStatus" "monitorSeries" "simulatorStart" "simulatorStop")])
            (check-true (string-contains? client name)))
          (define-values (denied _) (call "POST" "/api/simulator/start" (hasheq 'role "slave") #:authorized? #f))
          (check-false (ok? denied))
          (check-equal? (hash-ref (post "/api/monitor/snapshot") 'mode) "idle")
          (check-false (hash-ref (post "/api/capture/status") 'running))
          (define-values (bad _bad) (call "POST" "/api/simulator/start" (hasheq 'role 1)))
          (check-false (ok? bad))
          (define started (post "/api/simulator/start" (hasheq 'role "slave")))
          (check-true (hash-ref started 'ok))
          (check-equal? (hash-ref (hash-ref started 'status) 'mode) "sim")
          (for ([i (in-range 3)]) (check-not-false (sync/timeout 5 ticks)))
          (define window (post "/api/monitor/series" (hasheq 'seriesId "offset" 'limit 2)))
          (define points (hash-ref window 'points))
          (check-equal? (length points) 2)
          (check-true (andmap string? (map (lambda (point) (hash-ref point 'timestampNs)) points)))
          (check-equal? (hash-ref (post "/api/simulator/stop") 'mode) "idle")
          (check-equal? (hash-ref (post "/api/monitor/snapshot") 'offsetNs) 'null))
        shutdown))
    (lambda ()
      (domain:simulator-stop)
      (unsubscribe)
      (delete-directory/files root))))
