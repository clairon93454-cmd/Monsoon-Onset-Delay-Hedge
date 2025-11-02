;; catchup-rain-index
;; Monitors cumulative rainfall post-onset and compares against agronomic requirements
;; Calculates rainfall deficit indices for crop water needs

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-not-authorized (err u201))
(define-constant err-invalid-amount (err u202))
(define-constant err-invalid-period (err u203))
(define-constant err-no-data (err u204))
(define-constant err-invalid-region (err u205))
(define-constant err-onset-not-set (err u206))

;; Agronomic constants (in mm)
(define-constant optimal-21day-rainfall u150)
(define-constant minimum-21day-rainfall u75)
(define-constant critical-deficit-threshold u50)

;; Data Variables
(define-data-var contract-active bool true)
(define-data-var monitoring-window-days uint u21)

;; Data Maps
;; Store authorized data providers
(define-map authorized-providers principal bool)

;; Store cumulative rainfall data post-onset
(define-map post-onset-rainfall
  { region-id: uint, season-year: uint }
  {
    onset-date: uint,
    days-tracked: uint,
    cumulative-rainfall: uint,
    last-update-date: uint,
    deficit-index: uint,
    status: (string-ascii 20)
  }
)

;; Store daily incremental rainfall
(define-map daily-increments
  { region-id: uint, season-year: uint, day-number: uint }
  { rainfall-mm: uint, recorded-by: principal, timestamp: uint }
)

;; Store crop water requirements by growth stage
(define-map crop-water-needs
  uint
  {
    stage-name: (string-ascii 30),
    daily-requirement: uint,
    duration-days: uint,
    critical: bool
  }
)

;; Store regional adjustment factors
(define-map regional-factors
  uint
  {
    soil-type: (string-ascii 20),
    water-retention: uint,
    adjustment-factor: uint
  }
)

;; Authorization Functions
(define-public (authorize-provider (provider principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set authorized-providers provider true))
  )
)

(define-public (revoke-provider (provider principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-delete authorized-providers provider))
  )
)

(define-read-only (is-authorized-provider (provider principal))
  (default-to false (map-get? authorized-providers provider))
)

;; Configuration Functions
(define-public (set-monitoring-window (days uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (and (>= days u7) (<= days u45)) err-invalid-period)
    (ok (var-set monitoring-window-days days))
  )
)

(define-public (configure-crop-stage (stage-id uint) (name (string-ascii 30)) (daily-req uint) (duration uint) (critical bool))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set crop-water-needs stage-id
      {
        stage-name: name,
        daily-requirement: daily-req,
        duration-days: duration,
        critical: critical
      }
    ))
  )
)

(define-public (set-regional-factors (region-id uint) (soil (string-ascii 20)) (retention uint) (adjustment uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set regional-factors region-id
      {
        soil-type: soil,
        water-retention: retention,
        adjustment-factor: adjustment
      }
    ))
  )
)

;; Rainfall Tracking Functions
(define-public (initialize-tracking (region-id uint) (season-year uint) (onset-date uint))
  (begin
    (asserts! (is-authorized-provider tx-sender) err-not-authorized)
    (asserts! (> onset-date u0) err-invalid-period)
    (ok (map-set post-onset-rainfall
      { region-id: region-id, season-year: season-year }
      {
        onset-date: onset-date,
        days-tracked: u0,
        cumulative-rainfall: u0,
        last-update-date: onset-date,
        deficit-index: u0,
        status: "tracking"
      }
    ))
  )
)

(define-public (record-daily-increment (region-id uint) (season-year uint) (day-number uint) (rainfall-mm uint))
  (let
    (
      (tracking-data (unwrap! (map-get? post-onset-rainfall { region-id: region-id, season-year: season-year }) err-no-data))
      (new-cumulative (+ (get cumulative-rainfall tracking-data) rainfall-mm))
      (new-days (+ (get days-tracked tracking-data) u1))
    )
    (asserts! (is-authorized-provider tx-sender) err-not-authorized)
    (asserts! (<= rainfall-mm u200) err-invalid-amount)
    (asserts! (is-eq day-number new-days) err-invalid-period)
    
    ;; Record the daily increment
    (map-set daily-increments
      { region-id: region-id, season-year: season-year, day-number: day-number }
      {
        rainfall-mm: rainfall-mm,
        recorded-by: tx-sender,
        timestamp: stacks-block-height
      }
    )
    
    ;; Update cumulative tracking
    (ok (map-set post-onset-rainfall
      { region-id: region-id, season-year: season-year }
      (merge tracking-data {
        days-tracked: new-days,
        cumulative-rainfall: new-cumulative,
        last-update-date: (+ (get onset-date tracking-data) new-days)
      })
    ))
  )
)

;; Deficit Calculation Functions
(define-public (calculate-deficit (region-id uint) (season-year uint))
  (let
    (
      (tracking-data (unwrap! (map-get? post-onset-rainfall { region-id: region-id, season-year: season-year }) err-no-data))
      (cumulative (get cumulative-rainfall tracking-data))
      (days (get days-tracked tracking-data))
      (required-rainfall (get-required-rainfall days))
      (deficit (if (> required-rainfall cumulative)
        (- required-rainfall cumulative)
        u0
      ))
      (deficit-percentage (if (> required-rainfall u0)
        (/ (* deficit u100) required-rainfall)
        u0
      ))
      (status (determine-status deficit-percentage cumulative))
    )
    (asserts! (is-authorized-provider tx-sender) err-not-authorized)
    (ok (map-set post-onset-rainfall
      { region-id: region-id, season-year: season-year }
      (merge tracking-data {
        deficit-index: deficit,
        status: status
      })
    ))
  )
)

;; Helper Functions
(define-read-only (get-required-rainfall (days uint))
  (if (<= days (var-get monitoring-window-days))
    (/ (* optimal-21day-rainfall days) (var-get monitoring-window-days))
    optimal-21day-rainfall
  )
)

(define-read-only (determine-status (deficit-pct uint) (cumulative uint))
  (if (>= cumulative optimal-21day-rainfall)
    "sufficient"
    (if (>= cumulative minimum-21day-rainfall)
      "adequate"
      (if (>= deficit-pct u50)
        "critical"
        "deficit"
      )
    )
  )
)

;; Read-only Functions
(define-read-only (get-tracking-data (region-id uint) (season-year uint))
  (map-get? post-onset-rainfall { region-id: region-id, season-year: season-year })
)

(define-read-only (get-daily-increment (region-id uint) (season-year uint) (day-number uint))
  (map-get? daily-increments { region-id: region-id, season-year: season-year, day-number: day-number })
)

(define-read-only (get-deficit-index (region-id uint) (season-year uint))
  (match (map-get? post-onset-rainfall { region-id: region-id, season-year: season-year })
    data (ok (get deficit-index data))
    err-no-data
  )
)

(define-read-only (get-rainfall-status (region-id uint) (season-year uint))
  (match (map-get? post-onset-rainfall { region-id: region-id, season-year: season-year })
    data (ok (get status data))
    err-no-data
  )
)

(define-read-only (get-cumulative-rainfall (region-id uint) (season-year uint))
  (match (map-get? post-onset-rainfall { region-id: region-id, season-year: season-year })
    data (ok (get cumulative-rainfall data))
    err-no-data
  )
)

(define-read-only (is-deficit-critical (region-id uint) (season-year uint))
  (match (map-get? post-onset-rainfall { region-id: region-id, season-year: season-year })
    data (ok (>= (get deficit-index data) critical-deficit-threshold))
    err-no-data
  )
)

(define-read-only (get-monitoring-window)
  (var-get monitoring-window-days)
)

(define-read-only (get-crop-stage-info (stage-id uint))
  (map-get? crop-water-needs stage-id)
)

(define-read-only (get-regional-factors (region-id uint))
  (map-get? regional-factors region-id)
)

;; Administrative Functions
(define-public (finalize-tracking (region-id uint) (season-year uint))
  (let
    (
      (tracking-data (unwrap! (map-get? post-onset-rainfall { region-id: region-id, season-year: season-year }) err-no-data))
    )
    (asserts! (is-authorized-provider tx-sender) err-not-authorized)
    (asserts! (>= (get days-tracked tracking-data) (var-get monitoring-window-days)) err-invalid-period)
    (ok (map-set post-onset-rainfall
      { region-id: region-id, season-year: season-year }
      (merge tracking-data { status: "finalized" })
    ))
  )
)

(define-public (toggle-contract)
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (var-set contract-active (not (var-get contract-active))))
  )
)

(define-read-only (get-contract-status)
  (var-get contract-active)
)

;; title: catchup-rain-index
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

