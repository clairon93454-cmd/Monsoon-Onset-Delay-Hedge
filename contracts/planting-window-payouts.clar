;; planting-window-payouts
;; Manages farmer policy registrations, premium collection, and automated payouts
;; Executes condition-based disbursements for delayed onset and insufficient rainfall

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u300))
(define-constant err-not-authorized (err u301))
(define-constant err-insufficient-balance (err u302))
(define-constant err-already-registered (err u303))
(define-constant err-not-registered (err u304))
(define-constant err-season-closed (err u305))
(define-constant err-invalid-amount (err u306))
(define-constant err-payout-already-claimed (err u307))
(define-constant err-conditions-not-met (err u308))
(define-constant err-season-not-finalized (err u309))
(define-constant err-transfer-failed (err u310))

;; Payout constants (in basis points, 100 = 1%)
(define-constant max-payout-percentage u10000) ;; 100%
(define-constant delay-payout-rate u3000) ;; 30% for 7+ day delay
(define-constant deficit-payout-rate u5000) ;; 50% for critical deficit
(define-constant combined-payout-rate u8000) ;; 80% for both conditions

;; Minimum premium (in microSTX)
(define-constant min-premium-amount u1000000) ;; 1 STX
(define-constant max-coverage-amount u100000000) ;; 100 STX

;; Data Variables
(define-data-var contract-active bool true)
(define-data-var total-policies uint u0)
(define-data-var total-premiums-collected uint u0)
(define-data-var total-payouts-distributed uint u0)
(define-data-var reserve-pool uint u0)

;; Data Maps
;; Store farmer policy registrations
(define-map policies
  { farmer: principal, region-id: uint, season-year: uint }
  {
    coverage-amount: uint,
    premium-paid: uint,
    registration-date: uint,
    status: (string-ascii 20),
    payout-claimed: bool,
    payout-amount: uint
  }
)

;; Store season configurations
(define-map seasons
  { region-id: uint, season-year: uint }
  {
    registration-start: uint,
    registration-end: uint,
    expected-onset-date: uint,
    actual-onset-date: uint,
    season-status: (string-ascii 20),
    total-registered: uint,
    delay-days: uint,
    rainfall-deficit: uint
  }
)

;; Store payout calculations
(define-map payout-records
  { farmer: principal, region-id: uint, season-year: uint }
  {
    base-coverage: uint,
    delay-component: uint,
    deficit-component: uint,
    total-payout: uint,
    calculated-at: uint,
    disbursed: bool
  }
)

;; Store premium rates by region
(define-map premium-rates
  uint
  { rate-per-thousand: uint, base-premium: uint }
)

;; Track pool contributions
(define-map pool-contributions
  principal
  { total-contributed: uint, last-contribution: uint }
)

;; Administrative Functions
(define-public (configure-season (region-id uint) (season-year uint) (reg-start uint) (reg-end uint) (expected-onset uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set seasons
      { region-id: region-id, season-year: season-year }
      {
        registration-start: reg-start,
        registration-end: reg-end,
        expected-onset-date: expected-onset,
        actual-onset-date: u0,
        season-status: "open",
        total-registered: u0,
        delay-days: u0,
        rainfall-deficit: u0
      }
    ))
  )
)

(define-public (set-premium-rate (region-id uint) (rate uint) (base uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set premium-rates region-id
      { rate-per-thousand: rate, base-premium: base }
    ))
  )
)

(define-public (close-season-registration (region-id uint) (season-year uint))
  (let
    (
      (season-data (unwrap! (map-get? seasons { region-id: region-id, season-year: season-year }) err-not-registered))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set seasons
      { region-id: region-id, season-year: season-year }
      (merge season-data { season-status: "closed" })
    ))
  )
)

;; Policy Registration Functions
(define-public (register-policy (region-id uint) (season-year uint) (coverage-amount uint))
  (let
    (
      (season-data (unwrap! (map-get? seasons { region-id: region-id, season-year: season-year }) err-not-registered))
      (existing-policy (map-get? policies { farmer: tx-sender, region-id: region-id, season-year: season-year }))
      (premium (calculate-premium coverage-amount region-id))
      (policy-id (+ (var-get total-policies) u1))
    )
    (asserts! (var-get contract-active) err-season-closed)
    (asserts! (is-eq (get season-status season-data) "open") err-season-closed)
    (asserts! (is-none existing-policy) err-already-registered)
    (asserts! (>= coverage-amount min-premium-amount) err-invalid-amount)
    (asserts! (<= coverage-amount max-coverage-amount) err-invalid-amount)
    
    ;; Transfer premium from farmer
    (try! (stx-transfer? premium tx-sender (as-contract tx-sender)))
    
    ;; Create policy record
    (map-set policies
      { farmer: tx-sender, region-id: region-id, season-year: season-year }
      {
        coverage-amount: coverage-amount,
        premium-paid: premium,
        registration-date: stacks-block-height,
        status: "active",
        payout-claimed: false,
        payout-amount: u0
      }
    )
    
    ;; Update season statistics
    (map-set seasons
      { region-id: region-id, season-year: season-year }
      (merge season-data {
        total-registered: (+ (get total-registered season-data) u1)
      })
    )
    
    ;; Update global statistics
    (var-set total-policies policy-id)
    (var-set total-premiums-collected (+ (var-get total-premiums-collected) premium))
    (var-set reserve-pool (+ (var-get reserve-pool) premium))
    
    (ok policy-id)
  )
)

;; Premium Calculation
(define-read-only (calculate-premium (coverage-amount uint) (region-id uint))
  (let
    (
      (rate-data (default-to { rate-per-thousand: u50, base-premium: min-premium-amount }
        (map-get? premium-rates region-id)))
      (calculated-premium (/ (* coverage-amount (get rate-per-thousand rate-data)) u1000))
    )
    (if (> calculated-premium (get base-premium rate-data))
      calculated-premium
      (get base-premium rate-data)
    )
  )
)

;; Payout Calculation and Processing
(define-public (finalize-season (region-id uint) (season-year uint) (actual-onset uint) (delay-days uint) (deficit-amount uint))
  (let
    (
      (season-data (unwrap! (map-get? seasons { region-id: region-id, season-year: season-year }) err-not-registered))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-eq (get season-status season-data) "closed") err-season-closed)
    
    (ok (map-set seasons
      { region-id: region-id, season-year: season-year }
      (merge season-data {
        actual-onset-date: actual-onset,
        delay-days: delay-days,
        rainfall-deficit: deficit-amount,
        season-status: "finalized"
      })
    ))
  )
)

(define-public (calculate-payout (farmer principal) (region-id uint) (season-year uint))
  (let
    (
      (policy-data (unwrap! (map-get? policies { farmer: farmer, region-id: region-id, season-year: season-year }) err-not-registered))
      (season-data (unwrap! (map-get? seasons { region-id: region-id, season-year: season-year }) err-not-registered))
      (coverage (get coverage-amount policy-data))
      (delay (get delay-days season-data))
      (deficit (get rainfall-deficit season-data))
      (payout-percentage (determine-payout-percentage delay deficit))
      (payout-amount (/ (* coverage payout-percentage) u10000))
    )
    (asserts! (is-eq (get season-status season-data) "finalized") err-season-not-finalized)
    (asserts! (not (get payout-claimed policy-data)) err-payout-already-claimed)
    
    (map-set payout-records
      { farmer: farmer, region-id: region-id, season-year: season-year }
      {
        base-coverage: coverage,
        delay-component: (if (>= delay u7) delay-payout-rate u0),
        deficit-component: (if (>= deficit u50) deficit-payout-rate u0),
        total-payout: payout-amount,
        calculated-at: stacks-block-height,
        disbursed: false
      }
    )
    
    (ok payout-amount)
  )
)

(define-read-only (determine-payout-percentage (delay-days uint) (deficit-amount uint))
  (let
    (
      (has-delay (>= delay-days u7))
      (has-deficit (>= deficit-amount u50))
    )
    (if (and has-delay has-deficit)
      combined-payout-rate
      (if has-delay
        delay-payout-rate
        (if has-deficit
          deficit-payout-rate
          u0
        )
      )
    )
  )
)

(define-public (claim-payout (region-id uint) (season-year uint))
  (let
    (
      (policy-data (unwrap! (map-get? policies { farmer: tx-sender, region-id: region-id, season-year: season-year }) err-not-registered))
      (payout-data (unwrap! (map-get? payout-records { farmer: tx-sender, region-id: region-id, season-year: season-year }) err-conditions-not-met))
      (payout-amount (get total-payout payout-data))
    )
    (asserts! (not (get payout-claimed policy-data)) err-payout-already-claimed)
    (asserts! (not (get disbursed payout-data)) err-payout-already-claimed)
    (asserts! (> payout-amount u0) err-conditions-not-met)
    (asserts! (>= (var-get reserve-pool) payout-amount) err-insufficient-balance)
    
    ;; Transfer payout to farmer
    (try! (as-contract (stx-transfer? payout-amount tx-sender tx-sender)))
    
    ;; Update policy record
    (map-set policies
      { farmer: tx-sender, region-id: region-id, season-year: season-year }
      (merge policy-data {
        payout-claimed: true,
        payout-amount: payout-amount,
        status: "completed"
      })
    )
    
    ;; Update payout record
    (map-set payout-records
      { farmer: tx-sender, region-id: region-id, season-year: season-year }
      (merge payout-data { disbursed: true })
    )
    
    ;; Update global statistics
    (var-set reserve-pool (- (var-get reserve-pool) payout-amount))
    (var-set total-payouts-distributed (+ (var-get total-payouts-distributed) payout-amount))
    
    (ok payout-amount)
  )
)

;; Pool Management
(define-public (contribute-to-pool (amount uint))
  (let
    (
      (contributor-data (default-to { total-contributed: u0, last-contribution: u0 }
        (map-get? pool-contributions tx-sender)))
    )
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    (map-set pool-contributions tx-sender
      {
        total-contributed: (+ (get total-contributed contributor-data) amount),
        last-contribution: stacks-block-height
      }
    )
    
    (var-set reserve-pool (+ (var-get reserve-pool) amount))
    (ok true)
  )
)

;; Read-only Functions
(define-read-only (get-policy (farmer principal) (region-id uint) (season-year uint))
  (map-get? policies { farmer: farmer, region-id: region-id, season-year: season-year })
)

(define-read-only (get-season-info (region-id uint) (season-year uint))
  (map-get? seasons { region-id: region-id, season-year: season-year })
)

(define-read-only (get-payout-record (farmer principal) (region-id uint) (season-year uint))
  (map-get? payout-records { farmer: farmer, region-id: region-id, season-year: season-year })
)

(define-read-only (get-premium-rate (region-id uint))
  (map-get? premium-rates region-id)
)

(define-read-only (get-pool-balance)
  (var-get reserve-pool)
)

(define-read-only (get-total-policies)
  (var-get total-policies)
)

(define-read-only (get-total-premiums)
  (var-get total-premiums-collected)
)

(define-read-only (get-total-payouts)
  (var-get total-payouts-distributed)
)

(define-read-only (get-contributor-info (contributor principal))
  (map-get? pool-contributions contributor)
)

(define-read-only (is-eligible-for-payout (farmer principal) (region-id uint) (season-year uint))
  (match (map-get? policies { farmer: farmer, region-id: region-id, season-year: season-year })
    policy-data
      (match (map-get? seasons { region-id: region-id, season-year: season-year })
        season-data
          (ok (and
            (is-eq (get season-status season-data) "finalized")
            (not (get payout-claimed policy-data))
            (or
              (>= (get delay-days season-data) u7)
              (>= (get rainfall-deficit season-data) u50)
            )
          ))
        err-not-registered
      )
    err-not-registered
  )
)

;; Administrative Controls
(define-public (toggle-contract-status)
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (var-set contract-active (not (var-get contract-active))))
  )
)

(define-read-only (get-contract-status)
  (var-get contract-active)
)

;; title: planting-window-payouts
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

