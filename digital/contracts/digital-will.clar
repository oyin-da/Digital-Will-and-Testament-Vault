;; Digital Will and Testament Vault Smart Contract
;; A secure, decentralized system for managing digital wills and inheritances

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-not-deceased (err u104))
(define-constant err-already-claimed (err u105))
(define-constant err-invalid-beneficiary (err u106))
(define-constant err-will-locked (err u107))
(define-constant err-inactivity-not-met (err u108))
(define-constant err-invalid-amount (err u109))

;; Data Variables
(define-data-var platform-fee uint u100) ;; 1% fee (in basis points)
(define-data-var inactivity-period uint u5184000) ;; ~1 year in blocks (~10 min blocks)

;; Data Maps
(define-map wills
    principal
    {
        created-at: uint,
        last-activity: uint,
        is-deceased: bool,
        executor: (optional principal),
        testament: (string-ascii 500),
        total-value: uint,
        is-locked: bool
    }
)

(define-map beneficiaries
    {testator: principal, beneficiary: principal}
    {
        allocation-percentage: uint,
        asset-description: (string-ascii 200),
        has-claimed: bool,
        claim-amount: uint
    }
)

(define-map executors
    principal
    (list 10 principal)
)

(define-map vault-balances
    principal
    uint
)

(define-map witness-confirmations
    {testator: principal, witness: principal}
    {
        confirmed: bool,
        confirmation-time: uint
    }
)

;; Read-only functions
(define-read-only (get-will (testator principal))
    (map-get? wills testator)
)

(define-read-only (get-beneficiary-info (testator principal) (beneficiary principal))
    (map-get? beneficiaries {testator: testator, beneficiary: beneficiary})
)

(define-read-only (get-vault-balance (testator principal))
    (default-to u0 (map-get? vault-balances testator))
)

(define-read-only (get-platform-fee)
    (var-get platform-fee)
)

(define-read-only (get-inactivity-period)
    (var-get inactivity-period)
)

(define-read-only (check-inactivity-threshold (testator principal))
    (match (map-get? wills testator)
        will (let ((blocks-passed (- block-height (get last-activity will))))
            (ok (>= blocks-passed (var-get inactivity-period))))
        (err err-not-found)
    )
)

(define-read-only (get-executor-assignments (executor principal))
    (default-to (list) (map-get? executors executor))
)

;; Public functions

;; Create a new will
(define-public (create-will (testament (string-ascii 500)) (executor (optional principal)))
    (let ((existing-will (map-get? wills tx-sender)))
        (asserts! (is-none existing-will) err-already-exists)
        (asserts! (> (len testament) u0) err-invalid-amount)
        (asserts! (match executor exec (not (is-eq exec tx-sender)) true) err-invalid-beneficiary)
        (ok (map-set wills tx-sender {
            created-at: block-height,
            last-activity: block-height,
            is-deceased: false,
            executor: executor,
            testament: testament,
            total-value: u0,
            is-locked: false
        }))
    )
)

;; Update will testament
(define-public (update-testament (new-testament (string-ascii 500)))
    (match (map-get? wills tx-sender)
        will (begin
            (asserts! (not (get is-locked will)) err-will-locked)
            (asserts! (not (get is-deceased will)) err-not-deceased)
            (ok (map-set wills tx-sender (merge will {
                testament: new-testament,
                last-activity: block-height
            })))
        )
        err-not-found
    )
)

;; Add beneficiary with allocation
(define-public (add-beneficiary 
    (beneficiary principal) 
    (allocation uint) 
    (description (string-ascii 200)))
    (match (map-get? wills tx-sender)
        will (begin
            (asserts! (not (get is-locked will)) err-will-locked)
            (asserts! (not (get is-deceased will)) err-not-deceased)
            (asserts! (<= allocation u100) err-invalid-amount)
            (asserts! (not (is-eq beneficiary tx-sender)) err-invalid-beneficiary)
            (map-set beneficiaries {testator: tx-sender, beneficiary: beneficiary} {
                allocation-percentage: allocation,
                asset-description: description,
                has-claimed: false,
                claim-amount: u0
            })
            (map-set wills tx-sender (merge will {last-activity: block-height}))
            (ok true)
        )
        err-not-found
    )
)

;; Deposit funds to vault
(define-public (deposit-to-vault (amount uint))
    (match (map-get? wills tx-sender)
        will (begin
            (asserts! (> amount u0) err-invalid-amount)
            (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
            (let ((current-balance (get-vault-balance tx-sender)))
                (map-set vault-balances tx-sender (+ current-balance amount))
                (map-set wills tx-sender (merge will {
                    total-value: (+ (get total-value will) amount),
                    last-activity: block-height
                }))
                (ok amount)
            )
        )
        err-not-found
    )
)

;; Record activity (heartbeat)
(define-public (record-activity)
    (match (map-get? wills tx-sender)
        will (begin
            (asserts! (not (get is-deceased will)) err-not-deceased)
            (ok (map-set wills tx-sender (merge will {
                last-activity: block-height
            })))
        )
        err-not-found
    )
)

;; Declare deceased (by executor or after inactivity)
(define-public (declare-deceased (testator principal))
    (match (map-get? wills testator)
        will (let (
            (is-executor (match (get executor will)
                exec (is-eq exec tx-sender)
                false))
            (blocks-passed (- block-height (get last-activity will)))
            (inactivity-met (>= blocks-passed (var-get inactivity-period)))
        )
            (asserts! (or is-executor inactivity-met) err-unauthorized)
            (asserts! (not (get is-deceased will)) err-not-deceased)
            (ok (map-set wills testator (merge will {
                is-deceased: true,
                is-locked: true
            })))
        )
        err-not-found
    )
)

;; Claim inheritance
(define-public (claim-inheritance (testator principal))
    (match (map-get? wills testator)
        will (match (map-get? beneficiaries {testator: testator, beneficiary: tx-sender})
            beneficiary-data (let (
                (vault-balance (get-vault-balance testator))
                (allocation (get allocation-percentage beneficiary-data))
                (claim-amount (/ (* vault-balance allocation) u100))
                (fee-amount (/ (* claim-amount (var-get platform-fee)) u10000))
                (net-amount (- claim-amount fee-amount))
            )
                (asserts! (get is-deceased will) err-not-deceased)
                (asserts! (not (get has-claimed beneficiary-data)) err-already-claimed)
                (asserts! (> vault-balance u0) err-invalid-amount)
                (try! (as-contract (stx-transfer? net-amount tx-sender tx-sender)))
                (try! (as-contract (stx-transfer? fee-amount tx-sender contract-owner)))
                (map-set beneficiaries {testator: testator, beneficiary: tx-sender}
                    (merge beneficiary-data {
                        has-claimed: true,
                        claim-amount: net-amount
                    }))
                (map-set vault-balances testator (- vault-balance claim-amount))
                (ok net-amount)
            )
            err-not-found
        )
        err-not-found
    )
)

;; Lock will (prevent modifications)
(define-public (lock-will)
    (match (map-get? wills tx-sender)
        will (begin
            (asserts! (not (get is-deceased will)) err-not-deceased)
            (ok (map-set wills tx-sender (merge will {
                is-locked: true,
                last-activity: block-height
            })))
        )
        err-not-found
    )
)

;; Add witness confirmation
(define-public (add-witness-confirmation (testator principal))
    (match (map-get? wills testator)
        will (begin
            (asserts! (not (is-eq tx-sender testator)) err-invalid-beneficiary)
            (map-set witness-confirmations {testator: testator, witness: tx-sender} {
                confirmed: true,
                confirmation-time: block-height
            })
            (ok true)
        )
        err-not-found
    )
)

;; Admin: Update platform fee
(define-public (set-platform-fee (new-fee uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (<= new-fee u1000) err-invalid-amount) ;; Max 10%
        (ok (var-set platform-fee new-fee))
    )
)

;; Admin: Update inactivity period
(define-public (set-inactivity-period (new-period uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (ok (var-set inactivity-period new-period))
    )
)