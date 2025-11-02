;; onset-date-oracle
;; Tracks and validates monsoon onset dates based on climatological criteria
;; Records first sustained rainfall meeting agronomic thresholds

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-invalid-rainfall (err u102))
(define-constant err-invalid-date (err u103))
(define-constant err-onset-already-declared (err u104))
(define-constant err-no-onset-data (err u105))
(define-constant err-invalid-region (err u106))

;; Minimum rainfall threshold for onset (in mm)
(define-constant min-onset-rainfall u25)

;; Data Variables
(define-data-var contract-active bool true)
(define-data-var total-regions uint u0)

;; Data Maps
;; Store authorized oracle operators
(define-map authorized-oracles principal bool)

;; Store onset date for each region and season
(define-map onset-records
  { region-id: uint, season-year: uint }
  {
    onset-date: uint,
    total-rainfall: uint,
    verification-count: uint,
    is-confirmed: bool,
    recorded-at: uint
  }
)

;; Store daily rainfall measurements
(define-map daily-rainfall
  { region-id: uint, date: uint }
  { rainfall-mm: uint, oracle: principal, timestamp: uint }
)

;; Store region information
(define-map regions
  uint
  {
    name: (string-ascii 50),
    latitude: int,
    longitude: int,
    active: bool
  }
)

;; Store historical normal onset dates for comparison
(define-map normal-onset-dates
  uint
  { normal-date: uint, std-deviation: uint }
)

;; Authorization Functions
(define-public (add-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set authorized-oracles oracle true))
  )
)

(define-public (remove-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-delete authorized-oracles oracle))
  )
)

(define-read-only (is-authorized-oracle (oracle principal))
  (default-to false (map-get? authorized-oracles oracle))
)

;; Region Management
(define-public (register-region (name (string-ascii 50)) (lat int) (lon int))
  (let
    (
      (region-id (+ (var-get total-regions) u1))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set regions region-id
      {
        name: name,
        latitude: lat,
        longitude: lon,
        active: true
      }
    )
    (var-set total-regions region-id)
    (ok region-id)
  )
)

(define-public (set-normal-onset (region-id uint) (normal-date uint) (std-dev uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-some (map-get? regions region-id)) err-invalid-region)
    (ok (map-set normal-onset-dates region-id
      { normal-date: normal-date, std-deviation: std-dev }
    ))
  )
)

;; Rainfall Recording Functions
(define-public (record-daily-rainfall (region-id uint) (date uint) (rainfall-mm uint))
  (begin
    (asserts! (is-authorized-oracle tx-sender) err-not-authorized)
    (asserts! (is-some (map-get? regions region-id)) err-invalid-region)
    (asserts! (<= rainfall-mm u500) err-invalid-rainfall)
    (asserts! (> date u0) err-invalid-date)
    (ok (map-set daily-rainfall
      { region-id: region-id, date: date }
      {
        rainfall-mm: rainfall-mm,
        oracle: tx-sender,
        timestamp: stacks-block-height
      }
    ))
  )
)

;; Onset Declaration Functions
(define-public (declare-onset (region-id uint) (season-year uint) (onset-date uint) (total-rainfall uint))
  (let
    (
      (existing-onset (map-get? onset-records { region-id: region-id, season-year: season-year }))
    )
    (asserts! (is-authorized-oracle tx-sender) err-not-authorized)
    (asserts! (is-some (map-get? regions region-id)) err-invalid-region)
    (asserts! (is-none existing-onset) err-onset-already-declared)
    (asserts! (>= total-rainfall min-onset-rainfall) err-invalid-rainfall)
    (ok (map-set onset-records
      { region-id: region-id, season-year: season-year }
      {
        onset-date: onset-date,
        total-rainfall: total-rainfall,
        verification-count: u1,
        is-confirmed: false,
        recorded-at: stacks-block-height
      }
    ))
  )
)

(define-public (verify-onset (region-id uint) (season-year uint))
  (let
    (
      (onset-data (unwrap! (map-get? onset-records { region-id: region-id, season-year: season-year }) err-no-onset-data))
      (new-verification-count (+ (get verification-count onset-data) u1))
    )
    (asserts! (is-authorized-oracle tx-sender) err-not-authorized)
    (ok (map-set onset-records
      { region-id: region-id, season-year: season-year }
      (merge onset-data {
        verification-count: new-verification-count,
        is-confirmed: (>= new-verification-count u3)
      })
    ))
  )
)

;; Read-only Functions
(define-read-only (get-onset-date (region-id uint) (season-year uint))
  (map-get? onset-records { region-id: region-id, season-year: season-year })
)

(define-read-only (get-daily-rainfall (region-id uint) (date uint))
  (map-get? daily-rainfall { region-id: region-id, date: date })
)

(define-read-only (get-region-info (region-id uint))
  (map-get? regions region-id)
)

(define-read-only (get-normal-onset (region-id uint))
  (map-get? normal-onset-dates region-id)
)

(define-read-only (calculate-delay (region-id uint) (season-year uint))
  (let
    (
      (onset-data (unwrap! (map-get? onset-records { region-id: region-id, season-year: season-year }) err-no-onset-data))
      (normal-data (unwrap! (map-get? normal-onset-dates region-id) err-invalid-region))
      (actual-date (get onset-date onset-data))
      (normal-date (get normal-date normal-data))
    )
    (ok (if (> actual-date normal-date)
      (- actual-date normal-date)
      u0
    ))
  )
)

(define-read-only (is-onset-confirmed (region-id uint) (season-year uint))
  (match (map-get? onset-records { region-id: region-id, season-year: season-year })
    onset-data (ok (get is-confirmed onset-data))
    err-no-onset-data
  )
)

(define-read-only (get-total-regions)
  (ok (var-get total-regions))
)

;; Administrative Functions
(define-public (toggle-contract-status)
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (var-set contract-active (not (var-get contract-active))))
  )
)

(define-read-only (is-contract-active)
  (var-get contract-active)
)

;; title: onset-date-oracle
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

