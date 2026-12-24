#lang racket/base

;; Online update check, built on rivet/distribution — the family pattern
;; (taskly benchmark; pdfgist/syncpilot/regexmate/podlens/autarx): the feed
;; is an Ed25519-signed manifest wrapper (update-manifest.json, attached to
;; every GitHub release and fetched through the releases/latest/download
;; alias) that rivet's fetch-update-manifest fetches over HTTPS-only
;; with a built-in redirect budget (the GitHub release-asset 302 onto the
;; CDN), caps the body at 1 MiB, and signature-verifies before anything
;; else looks at the bytes. Selection policy (identity, channel, SemVer
;; precedence, rollout) is rivet's select-update; picking the artifact for
;; the running install (deb vs tarball) stays product policy here — rivet's
;; installer kinds have no deb/tarball pair (regexmate's pick-artifact
;; pattern).
;;
;; The check runs once at startup on a background thread (a slow network
;; must never delay first paint) and every failure folds to "no update":
;; the fetch is wrapped in a watchdog because rivet's socket has no read
;; timeout — a connection that stalls without RST/FIN would otherwise park
;; the startup thread forever.
;;
;; Trust chain: TLS authenticates nothing here; the Ed25519 signature
;; (made with a private key that never leaves the operator's vault)
;; decides what this build accepts, pinned via update-public-key-b64
;; below. The rotation anchor remains app/keys/updater/public.pem (the
;; test suite ties the two together). This retires the unsigned
;; latest.json scheme: pre-switch installs (<= 0.4.0) fetch a feed that no
;; longer exists, so they silently lose the automatic check and need a
;; one-off manual update (the release notes say so; the podlens/autarx
;; precedent).
;;
;; The product is a system deb: it never self-installs silently. The
;; download/stage/apply flow lives in racket/support/updater.rkt and only runs
;; when the operator clicks through the UI. Air-gapped hosts:
;; --no-update-check skips everything; GPTP_UPDATE_MANIFEST_URL (if set)
;; must be HTTPS — the signed scheme refuses plain HTTP by design.

(require crypto
         ;; rivet grew its own platform-symbol export; ours is the product
         ;; packaging spelling, so the upstream name is excluded here.
         (except-in rivet/distribution platform-symbol architecture-symbol)
         racket/string)

(provide app-update-identifier
         app-update-channel
         update-key-id
         update-public-key-b64
         ed25519-spki-prefix
         releases-page-url
         update-manifest-url
         github-update-manifest-url
         github-release-base
         edge-release-base
         artifact-url-on
         candidate-on-base
         embedded-public-key
         update-current-version
         make-updater-config
         platform-symbol
         architecture-symbol
         system-install?
         pick-artifact
         updates-window-open?
         check-for-update
         check-for-release-update
         update-info
         update-info-box
         update-manifest-box
         ;; re-exports the start-download eligibility needs: the
         ;; candidate's manifest carries the authenticated release
         ;; instant the window decision consumes
         update-candidate-manifest
         update-manifest-published-at
         call-under-watchdog!)

;; ---- product facts -------------------------------------------------------------

;; The feed's application identity. rivet.rktd has no identifier field; the
;; family convention is site.jrtx.<product>.
(define app-update-identifier "site.jrtx.gptp-studio")
(define app-update-channel 'stable)

;; Key id of the release signing key (the UPDATER_PRIVATE_KEY secret).
(define update-key-id "gptp-studio-2026-10")

;; Ed25519 public key, base64 of the raw 32 bytes — the tail of
;; app/keys/updater/public.pem's SPKI DER (the PEM body is the whole DER).
;; The private half lives only in the operator's vault plus the repo's
;; UPDATER_PRIVATE_KEY secret; it never ships. Rotate by shipping a build
;; that trusts the next key before signing releases exclusively with it
;; (rivet docs/release-and-updates.md).
(define update-public-key-b64
  "MlDmygu/WAI5F4TDyRzx5xswfR7i1H1J5XNbAH9rBEk=")

;; SubjectPublicKeyInfo DER prefix (hex 302a300506032b6570032100): the 12
;; bytes every raw Ed25519 public key is prefixed with to form its SPKI DER.
(define ed25519-spki-prefix
  (bytes 48 42 48 5 6 3 43 101 112 3 33 0))

(define (embedded-public-key)
  (datum->pk-key (bytes-append ed25519-spki-prefix
                               (base64-string->bytes update-public-key-b64))
                 'SubjectPublicKeyInfo))

;; The running version — set by app/backend.rkt from app/state.rkt's app-version.
;; A parameter (not a require of app/state.rkt) so the updater drags none
;; of the engine into scope and tests can drive the selection policy.
(define update-current-version (make-parameter "0.0.0"))

;; rivet release tooling emits these exact symbols into update manifests
(define (platform-symbol)
  (case (system-type 'os)
    [(macosx) 'macos]
    [(windows) 'windows]
    [else 'linux]))

(define (architecture-symbol)
  (case (system-type 'arch)
    [(aarch64 arm64) 'arm64]
    [else 'x64]))

;; Releases go out at 100% rollout and there is no per-install state file
;; to make a bucket sticky, so bucket 0 — which always sees the release
;; (the regexmate rule).
(define update-rollout-bucket 0)

;; Hard ceiling on any staged download; the signed per-artifact size is the
;; tighter bound rivet enforces first. 150 MB — the release artifacts are
;; well under; a runaway mirror cannot fill the disk.
(define maximum-download-bytes (* 150 1024 1024))

(define (make-updater-config [current-version (update-current-version)])
  (updater-config app-update-identifier
                  current-version
                  app-update-channel
                  (platform-symbol)
                  (architecture-symbol)
                  (embedded-public-key)
                  update-key-id
                  update-rollout-bucket
                  maximum-download-bytes
                  'app))

;; ---- the updates window (the commercial contract in code) ----------------------
;;
;; A perpetual entitlement carries updates_through — the instant official
;; updates stop being part of the purchase. Eligibility answers one
;; question about the candidate release: was it published at or before
;; that instant? The inputs are the signed feed's authenticated
;; published_at and the entitlement's cutoff — never the current date
;; (PRICING.md's authorization decision: "Use release time and
;; updates_through for update eligibility; the current date must not
;; suddenly invalidate an acquired version"). A release inside the window
;; therefore stays stageable forever, an expired window never degrades
;; the running install (perpetual rights: the last obtained official
;; version keeps working), and the renewal message explains a refusal.
;; Free and trial installs always update.

;; UTC RFC 3339 values in this shape ("YYYY-MM-DD" or
;; "YYYY-MM-DDTHH:MM:SSZ") compare chronologically as plain strings, so
;; no date parsing is involved. A date-only cutoff extends to that day's
;; end: the entitlement's day counts as entitled, and a host east of UTC
;; still updates on that morning — a one-year window does not need
;; sharper edges.
(define (normalize-cutoff through)
  (if (= (string-length through) 10)
      (string-append through "T23:59:59Z")
      through))

(define (updates-window-open? #:pro? pro?
                              #:updates-through through
                              #:release-published-at published-at)
  (cond
    [(not pro?) #t]
    [(not (string? through)) #t]
    ;; An authenticated candidate without a readable instant cannot prove
    ;; it is inside the window: refuse staging for gated installs
    ;; (fail-closed). The rivet manifest schema always carries one.
    [(not (string? published-at)) #f]
    [else (string<=? published-at (normalize-cutoff through))]))

;; ---- feed location -------------------------------------------------------------

(define releases-page-url
  "https://github.com/turlamai-labs/gptp-studio/releases/latest")

;; The signed feed is a release asset: each release attaches the freshly
;; signed update-manifest.json and this alias resolves to the latest one.
;; History: releases through 0.4.0 fetched an update-stable.json committed
;; to the repo's main branch; the release-asset migration retires that
;; location — pre-switch installs silently lose the automatic check and
;; need a one-off manual update (the same retirement the unsigned
;; latest.json scheme made before this).
;;
;; dl.jrtx.site is a Cloudflare worker in front of the GitHub release: the
;; same signed manifest and the same artifacts, served from a node that is
;; reachable from mainland China. The edge is tried first and GitHub remains
;; the fallback; nothing about trust changes, because the manifest signature
;; and the artifact SHA-256 are verified whichever host delivered the bytes.
(define github-release-base "https://github.com/turlamai-labs/gptp-studio/releases")
(define edge-release-base "https://dl.jrtx.site/turlamai-labs/gptp-studio/releases")

(define (update-manifest-url)
  (string-append edge-release-base "/latest/download/update-manifest.json"))

(define (github-update-manifest-url)
  (string-append github-release-base "/latest/download/update-manifest.json"))

;; The artifact URL named by the signed manifest, served by BASE when it is
;; a release asset of this repository. Any other URL is kept as it is, so
;; the feed is never rewritten for a host it does not name.
(define (artifact-url-on base url)
  (define prefix (string-append github-release-base "/download/"))
  (if (and base
           (string? url)
           (string-prefix? url prefix))
      (string-append base "/download/" (substring url (string-length prefix)))
      url))

;; The same candidate with its artifact fetched from the host that served
;; the manifest. Size and SHA-256 still come from the signed manifest.
(define (candidate-on-base candidate base)
  (and candidate
       (let ([artifact (update-candidate-artifact candidate)])
         (update-candidate
          (update-candidate-manifest candidate)
          (struct-copy update-artifact artifact
                       [url (artifact-url-on base (update-artifact-url artifact))])))))

;; ---- install shape -------------------------------------------------------------

;; System installs live under /opt or /usr (the deb); everything else is a
;; relocatable tarball. #:exe overrides the executable path so tests can
;; pretend.
(define (system-install? #:exe [exe (find-system-path 'run-file)])
  (and (path? exe)
       (let ([s (path->string exe)])
         (or (string-contains? s "/opt/") (string-contains? s "/usr/")))))

;; Product-side artifact pick over a verified manifest (rivet's
;; #:install-kind has no deb/tarball pair; regexmate's pick-artifact
;; pattern): deb for system installs, tarball otherwise. Matching is by
;; platform, architecture and installer kind, so an arm64 machine picks
;; the arm64 deb/tarball entries the release feed carries alongside the
;; x64 ones.
(define (pick-artifact manifest #:system-install? [system? (system-install?)])
  (define kind-wanted (if system? 'deb 'targz))
  (for/first ([a (in-list (update-manifest-artifacts manifest))]
              #:when (and (eq? (update-artifact-platform a) (platform-symbol))
                          (eq? (update-artifact-architecture a) (architecture-symbol))
                          (eq? (update-artifact-installer a) kind-wanted)
                          ;; a feed may carry several installables per
                          ;; platform (app/cli/tool); this product updates
                          ;; the app, and component #f is a legacy entry
                          (let ([c (update-artifact-component a)])
                            (or (not c) (eq? c 'app)))))
    a))

;; ---- transport -----------------------------------------------------------------
;; rivet owns the network leg: fetch-update-manifest enforces HTTPS, caps
;; the body, follows the release-asset redirects and verifies the Ed25519
;; signature before anything else looks at the bytes. Timeouts: rivet's
;; copy loop waits on read-bytes-avail! with no deadline — net/url ports
;; have no read timeout, so a connection that stalls without RST/FIN would
;; park the startup thread forever. The fetch runs on a supervised worker
;; thread that a watchdog breaks on the deadline (the taskly updater's
;; watchdog, regexmate's synchronous adaptation).

(define manifest-deadline-seconds 60)

;; Run THUNK (receiving a `touch` procedure that refreshes the stall clock)
;; on a worker thread under a watchdog. Returns the thunk's value; a
;; timeout or worker failure raises. The manifest fetch has no progress
;; surface and ignores `touch` (its deadline is the stall limit).
(define (call-under-watchdog! who stall-limit-seconds total-limit-seconds thunk)
  (define last-tick (box (current-seconds)))
  (define outcome (box #f))
  (define timed-out? (box #f))
  (define worker
    (thread
     (lambda ()
       (with-handlers ([(lambda (e) #t)
                        (lambda (e) (set-box! outcome (cons 'raised e)))])
         (set-box! outcome
                   (cons 'returned
                         (thunk (lambda ()
                                  (set-box! last-tick (current-seconds))))))))))
  (define started (current-seconds))
  (thread
   (lambda ()
     (let loop ()
       (cond
         [(sync/timeout stall-limit-seconds (thread-dead-evt worker)) (void)]
         [(or (> (- (current-seconds) (unbox last-tick)) stall-limit-seconds)
              (> (- (current-seconds) started) total-limit-seconds))
          (set-box! timed-out? #t)
          (break-thread worker)]
         [else (loop)]))))
  ;; The watchdog breaks the worker at the limits; wait a little past them
  ;; so the break lands before this call gives up on the worker.
  (unless (sync/timeout (+ total-limit-seconds 30) worker)
    (error who "update transfer outlived its watchdog budget"))
  (define record (unbox outcome))
  (cond
    [(and record (eq? (car record) 'returned)) (cdr record)]
    [(unbox timed-out?)
     (error who "update transfer timed out (stall or wall-clock limit)")]
    [(and record (eq? (car record) 'raised)) (raise (cdr record))]
    [else (error who "update worker failed without a result")]))

;; ---- check ---------------------------------------------------------------------

;; Fetch and verify the signed feed at url, apply rivet's selection policy
;; for the running install, and pick this install's artifact. Returns an
;; update-candidate, or #f when the release is not actionable for this
;; install (up to date, channel mismatch, rollout, no artifact for this
;; platform/arch/install shape). Raises on network or verification failure
;; — the startup caller folds those to "no update information".
(define (check-for-update url
                          #:current-version [current (update-current-version)])
  (define manifest
    (call-under-watchdog!
     'check-for-update
     manifest-deadline-seconds
     manifest-deadline-seconds
     (lambda (_touch)
       (fetch-update-manifest url
                              (embedded-public-key)
                              #:key-id update-key-id))))
  (define candidate (select-update (make-updater-config current) manifest))
  (and candidate
       (let ([artifact (pick-artifact manifest)])
         (and artifact (update-candidate manifest artifact)))))

;; The production check: the edge first, GitHub when the edge cannot be
;; reached or answers something that does not verify. Answers the candidate
;; with its artifact on the host that served the manifest, or #f.
(define (check-for-release-update
          #:current-version [current (update-current-version)])
  (define (check url)
    (check-for-update url #:current-version current))
  (define fetched
    (with-handlers ([exn:fail?
                     (lambda (_)
                       (cons (check (github-update-manifest-url)) github-release-base))])
      (cons (check (update-manifest-url)) edge-release-base)))
  (candidate-on-base (car fetched) (cdr fetched)))

;; UI-facing summary for the header pill. The rivet manifest schema carries
;; no free-form notes — the release page (which the pill links to) carries
;; them, so the pill's tooltip simply stays unset.
(define (update-info candidate)
  (define manifest (update-candidate-manifest candidate))
  (hasheq 'version (update-manifest-version manifest)
          'url releases-page-url
          'build (update-manifest-build manifest)
          'published-at (update-manifest-published-at manifest)))

;; ---- shared boxes (protocol unchanged since the glaze check) -------------------

;; Last successful check result (hasheq: version/url/...) or #f. The
;; startup thread writes it; /api/bootstrap reads it so the header pill
;; survives page reloads — the SSE broadcast is fire-and-forget and never
;; replays.
(define update-info-box (box #f))

;; The verified update-candidate (signed manifest + this install's
;; artifact) of the last successful check, or #f. The in-app updater
;; stages from this.
(define update-manifest-box (box #f))
