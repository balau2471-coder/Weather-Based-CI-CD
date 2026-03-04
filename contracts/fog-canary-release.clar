;; Fog Canary Release Contract
;; Implements gradual rollouts that scale proportionally to visibility conditions

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u300))
(define-constant ERR-RELEASE-NOT-FOUND (err u301))
(define-constant ERR-INVALID-VISIBILITY (err u302))
(define-constant ERR-INVALID-PERCENTAGE (err u303))
(define-constant ERR-RELEASE-PAUSED (err u304))
(define-constant ERR-INVALID-STAGE (err u305))
(define-constant ERR-HEALTH-CHECK-FAILED (err u306))

;; Visibility levels (in meters)
(define-constant VISIBILITY-DENSE-FOG u50)
(define-constant VISIBILITY-THICK-FOG u200)
(define-constant VISIBILITY-MODERATE-FOG u500)
(define-constant VISIBILITY-LIGHT-FOG u1000)
(define-constant VISIBILITY-HAZY u2000)
(define-constant VISIBILITY-CLEAR u5000)

;; Rollout stages
(define-constant STAGE-CANARY u0)
(define-constant STAGE-TWENTY-PERCENT u1)
(define-constant STAGE-FIFTY-PERCENT u2)
(define-constant STAGE-EIGHTY-PERCENT u3)
(define-constant STAGE-FULL u4)

;; Release states
(define-constant STATE-PREPARING u0)
(define-constant STATE-ACTIVE u1)
(define-constant STATE-PAUSED u2)
(define-constant STATE-COMPLETED u3)
(define-constant STATE-ROLLED-BACK u4)

;; Data Variables
(define-data-var release-counter uint u0)
(define-data-var admin principal CONTRACT-OWNER)
(define-data-var auto-progression bool true)
(define-data-var canary-percentage uint u5)
(define-data-var health-check-interval uint u100)
(define-data-var min-visibility-threshold uint VISIBILITY-MODERATE-FOG)

;; Data Maps
(define-map releases
  { release-id: uint }
  {
    app-name: (string-ascii 64),
    version: (string-ascii 32),
    deployer: principal,
    current-stage: uint,
    state: uint,
    traffic-percentage: uint,
    visibility-condition: uint,
    created-at: uint,
    last-updated: uint,
    health-score: uint
  }
)

(define-map stage-history
  { release-id: uint, stage: uint }
  {
    started-at: uint,
    completed-at: (optional uint),
    visibility: uint,
    traffic-allocated: uint,
    errors: uint,
    success-rate: uint
  }
)

(define-map visibility-mappings
  { visibility-range: uint }
  { max-traffic-percentage: uint }
)

(define-map health-metrics
  { release-id: uint, timestamp: uint }
  {
    error-rate: uint,
    latency: uint,
    success-count: uint,
    failure-count: uint
  }
)

(define-map traffic-splits
  { release-id: uint }
  {
    canary-users: uint,
    stable-users: uint,
    total-requests: uint
  }
)

;; Private Functions
(define-private (calculate-traffic-from-visibility (visibility uint))
  (if (<= visibility VISIBILITY-DENSE-FOG)
    u5
    (if (<= visibility VISIBILITY-THICK-FOG)
      u10
      (if (<= visibility VISIBILITY-MODERATE-FOG)
        u20
        (if (<= visibility VISIBILITY-LIGHT-FOG)
          u50
          (if (<= visibility VISIBILITY-HAZY)
            u80
            u100
          )
        )
      )
    )
  )
)

(define-private (is-visibility-acceptable (visibility uint))
  (>= visibility (var-get min-visibility-threshold))
)

(define-private (calculate-health-score (error-rate uint) (success-count uint) (failure-count uint))
  (let
    (
      (total (+ success-count failure-count))
    )
    (if (is-eq total u0)
      u100
      (if (> error-rate u10)
        u0
        (/ (* (- u100 error-rate) success-count) total)
      )
    )
  )
)

;; Read-only Functions
(define-read-only (get-release (release-id uint))
  (map-get? releases { release-id: release-id })
)

(define-read-only (get-stage-info (release-id uint) (stage uint))
  (map-get? stage-history { release-id: release-id, stage: stage })
)

(define-read-only (get-health-metrics (release-id uint) (timestamp uint))
  (map-get? health-metrics { release-id: release-id, timestamp: timestamp })
)

(define-read-only (get-traffic-split (release-id uint))
  (map-get? traffic-splits { release-id: release-id })
)

(define-read-only (get-release-count)
  (var-get release-counter)
)

(define-read-only (is-auto-progression-enabled)
  (var-get auto-progression)
)

(define-read-only (get-recommended-traffic (visibility uint))
  (calculate-traffic-from-visibility visibility)
)

;; Public Functions
(define-public (create-release (app-name (string-ascii 64)) (version (string-ascii 32)) (visibility uint))
  (let
    (
      (release-id (+ (var-get release-counter) u1))
      (traffic (calculate-traffic-from-visibility visibility))
    )
    (asserts! (is-visibility-acceptable visibility) ERR-INVALID-VISIBILITY)
    
    (map-set releases
      { release-id: release-id }
      {
        app-name: app-name,
        version: version,
        deployer: tx-sender,
        current-stage: STAGE-CANARY,
        state: STATE-PREPARING,
        traffic-percentage: (var-get canary-percentage),
        visibility-condition: visibility,
        created-at: stacks-block-height,
        last-updated: stacks-block-height,
        health-score: u100
      }
    )
    
    (map-set traffic-splits
      { release-id: release-id }
      { canary-users: u0, stable-users: u0, total-requests: u0 }
    )
    
    (var-set release-counter release-id)
    (ok release-id)
  )
)

(define-public (start-release (release-id uint))
  (let
    (
      (release (unwrap! (map-get? releases { release-id: release-id }) ERR-RELEASE-NOT-FOUND))
    )
    (asserts! (or (is-eq tx-sender (get deployer release)) (is-eq tx-sender (var-get admin))) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get state release) STATE-PREPARING) ERR-INVALID-STAGE)
    
    (map-set releases
      { release-id: release-id }
      (merge release { state: STATE-ACTIVE, last-updated: stacks-block-height })
    )
    
    (map-set stage-history
      { release-id: release-id, stage: STAGE-CANARY }
      {
        started-at: stacks-block-height,
        completed-at: none,
        visibility: (get visibility-condition release),
        traffic-allocated: (var-get canary-percentage),
        errors: u0,
        success-rate: u100
      }
    )
    (ok true)
  )
)

(define-public (progress-stage (release-id uint) (new-visibility uint))
  (let
    (
      (release (unwrap! (map-get? releases { release-id: release-id }) ERR-RELEASE-NOT-FOUND))
      (current-stage (get current-stage release))
      (new-traffic (calculate-traffic-from-visibility new-visibility))
    )
    (asserts! (is-eq tx-sender (var-get admin)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get state release) STATE-ACTIVE) ERR-RELEASE-PAUSED)
    (asserts! (< current-stage STAGE-FULL) ERR-INVALID-STAGE)
    (asserts! (>= (get health-score release) u70) ERR-HEALTH-CHECK-FAILED)
    
    ;; Complete current stage
    (match (map-get? stage-history { release-id: release-id, stage: current-stage })
      current-stage-data
        (map-set stage-history
          { release-id: release-id, stage: current-stage }
          (merge current-stage-data { completed-at: (some stacks-block-height) })
        )
      false
    )
    
    ;; Progress to next stage
    (let
      (
        (next-stage (+ current-stage u1))
      )
      (map-set releases
        { release-id: release-id }
        (merge release {
          current-stage: next-stage,
          traffic-percentage: new-traffic,
          visibility-condition: new-visibility,
          last-updated: stacks-block-height
        })
      )
      
      (map-set stage-history
        { release-id: release-id, stage: next-stage }
        {
          started-at: stacks-block-height,
          completed-at: none,
          visibility: new-visibility,
          traffic-allocated: new-traffic,
          errors: u0,
          success-rate: u100
        }
      )
      (ok true)
    )
  )
)

(define-public (pause-release (release-id uint))
  (let
    (
      (release (unwrap! (map-get? releases { release-id: release-id }) ERR-RELEASE-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (var-get admin)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get state release) STATE-ACTIVE) ERR-INVALID-STAGE)
    
    (map-set releases
      { release-id: release-id }
      (merge release { state: STATE-PAUSED, last-updated: stacks-block-height })
    )
    (ok true)
  )
)

(define-public (resume-release (release-id uint) (current-visibility uint))
  (let
    (
      (release (unwrap! (map-get? releases { release-id: release-id }) ERR-RELEASE-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (var-get admin)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get state release) STATE-PAUSED) ERR-INVALID-STAGE)
    (asserts! (is-visibility-acceptable current-visibility) ERR-INVALID-VISIBILITY)
    
    (map-set releases
      { release-id: release-id }
      (merge release { 
        state: STATE-ACTIVE, 
        visibility-condition: current-visibility,
        last-updated: stacks-block-height 
      })
    )
    (ok true)
  )
)

(define-public (complete-release (release-id uint))
  (let
    (
      (release (unwrap! (map-get? releases { release-id: release-id }) ERR-RELEASE-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (var-get admin)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get current-stage release) STAGE-FULL) ERR-INVALID-STAGE)
    
    (map-set releases
      { release-id: release-id }
      (merge release { state: STATE-COMPLETED, traffic-percentage: u100, last-updated: stacks-block-height })
    )
    (ok true)
  )
)

(define-public (update-health-metrics (release-id uint) (error-rate uint) (success-count uint) (failure-count uint))
  (let
    (
      (release (unwrap! (map-get? releases { release-id: release-id }) ERR-RELEASE-NOT-FOUND))
      (health-score (calculate-health-score error-rate success-count failure-count))
    )
    (map-set health-metrics
      { release-id: release-id, timestamp: stacks-block-height }
      {
        error-rate: error-rate,
        latency: u0,
        success-count: success-count,
        failure-count: failure-count
      }
    )
    
    (map-set releases
      { release-id: release-id }
      (merge release { health-score: health-score, last-updated: stacks-block-height })
    )
    (ok true)
  )
)

(define-public (update-traffic-split (release-id uint) (canary uint) (stable uint))
  (let
    (
      (current-split (default-to { canary-users: u0, stable-users: u0, total-requests: u0 }
        (map-get? traffic-splits { release-id: release-id })))
    )
    (map-set traffic-splits
      { release-id: release-id }
      {
        canary-users: canary,
        stable-users: stable,
        total-requests: (+ canary stable)
      }
    )
    (ok true)
  )
)

(define-public (set-min-visibility-threshold (new-threshold uint))
  (begin
    (asserts! (is-eq tx-sender (var-get admin)) ERR-NOT-AUTHORIZED)
    (var-set min-visibility-threshold new-threshold)
    (ok true)
  )
)

(define-public (toggle-auto-progression)
  (begin
    (asserts! (is-eq tx-sender (var-get admin)) ERR-NOT-AUTHORIZED)
    (var-set auto-progression (not (var-get auto-progression)))
    (ok (var-get auto-progression))
  )
)

(define-public (transfer-admin (new-admin principal))
  (begin
    (asserts! (is-eq tx-sender (var-get admin)) ERR-NOT-AUTHORIZED)
    (var-set admin new-admin)
    (ok true)
  )
)

;; title: fog-canary-release
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

