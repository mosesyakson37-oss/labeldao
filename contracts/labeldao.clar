;; LabelDAO - Decentralized ML Dataset Annotation Platform
;; A smart contract for rewarding contributors who provide quality annotations for ML datasets

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-insufficient-funds (err u103))
(define-constant err-unauthorized (err u104))
(define-constant err-invalid-input (err u105))
(define-constant err-dataset-inactive (err u106))
(define-constant err-already-annotated (err u107))
(define-constant err-invalid-validation (err u108))
(define-constant err-insufficient-stake (err u109))
(define-constant err-proposal-expired (err u110))

;; Token parameters
(define-constant total-supply u1000000)
(define-constant reward-pool-percentage u70)
(define-constant dao-treasury-percentage u20)
(define-constant dev-fund-percentage u10)

;; System parameters
(define-constant min-validators u3)
(define-constant min-stake-amount u100)
(define-constant annotation-reward-base u10)
(define-constant validation-reward u5)
(define-constant proposal-duration u144) ;; blocks (approximately 24 hours)

;; Data Variables
(define-data-var next-dataset-id uint u1)
(define-data-var next-annotation-id uint u1)
(define-data-var next-proposal-id uint u1)
(define-data-var total-tokens-distributed uint u0)
(define-data-var dao-treasury-balance uint u0)
(define-data-var dev-fund-balance uint u0)
(define-data-var reward-pool-balance uint u700000)

;; Data Maps

;; User balances and reputation
(define-map user-balances principal uint)
(define-map user-reputation principal uint)
(define-map user-stakes principal uint)
(define-map user-annotation-count principal uint)
(define-map user-validation-count principal uint)

;; Dataset structure
(define-map datasets uint {
    creator: principal,
    title: (string-ascii 128),
    description: (string-ascii 512),
    data-points: uint,
    completed-annotations: uint,
    reward-per-annotation: uint,
    status: (string-ascii 16), ;; "active", "paused", "completed"
    created-at: uint,
    total-reward-pool: uint
})

;; Annotation structure
(define-map annotations uint {
    dataset-id: uint,
    data-point-id: uint,
    annotator: principal,
    label: (string-ascii 256),
    confidence: uint, ;; 1-100 scale
    submitted-at: uint,
    validation-count: uint,
    consensus-score: uint,
    reward-claimed: bool
})

;; Validation structure
(define-map validations {annotation-id: uint, validator: principal} {
    is-correct: bool,
    feedback: (string-ascii 256),
    validated-at: uint,
    reward-claimed: bool
})

;; Proposal structure for governance
(define-map proposals uint {
    proposer: principal,
    title: (string-ascii 128),
    description: (string-ascii 512),
    proposal-type: (string-ascii 32),
    target-value: uint,
    votes-for: uint,
    votes-against: uint,
    status: (string-ascii 16), ;; "active", "passed", "rejected", "executed"
    created-at: uint,
    expires-at: uint
})

;; Proposal votes tracking
(define-map proposal-votes {proposal-id: uint, voter: principal} bool)

;; Dataset annotations tracking (which users annotated which data points)
(define-map dataset-user-annotations {dataset-id: uint, data-point-id: uint, user: principal} uint)

;; Helper Functions

;; Get user balance
(define-read-only (get-balance (user principal))
    (default-to u0 (map-get? user-balances user)))

;; Get user reputation
(define-read-only (get-reputation (user principal))
    (default-to u0 (map-get? user-reputation user)))

;; Get user stake
(define-read-only (get-user-stake (user principal))
    (default-to u0 (map-get? user-stakes user)))

;; Transfer tokens between users
(define-private (transfer-tokens (from principal) (to principal) (amount uint))
    (let ((from-balance (get-balance from))
          (to-balance (get-balance to)))
        (if (>= from-balance amount)
            (begin
                (map-set user-balances from (- from-balance amount))
                (map-set user-balances to (+ to-balance amount))
                (ok true))
            (err u103))))

;; Update user reputation
(define-private (update-reputation (user principal) (change int))
    (let ((current-rep (get-reputation user)))
        (begin
            (if (> change 0)
                (map-set user-reputation user (+ current-rep (to-uint change)))
                (if (> current-rep (to-uint (- 0 change)))
                    (map-set user-reputation user (- current-rep (to-uint (- 0 change))))
                    (map-set user-reputation user u0)))
            (ok true))))

;; Calculate annotation reward based on quality metrics
(define-private (calculate-annotation-reward (consensus-score uint) (user-rep uint))
    (let ((base-reward annotation-reward-base)
          (reputation-multiplier (/ user-rep u10))
          (consensus-multiplier (/ consensus-score u10)))
        (+ base-reward (+ reputation-multiplier consensus-multiplier))))

;; Dataset Management Functions

;; Create a new dataset
(define-public (create-dataset (title (string-ascii 128)) 
                              (description (string-ascii 512)) 
                              (data-points uint) 
                              (reward-per-annotation uint))
    (let ((dataset-id (var-get next-dataset-id))
          (total-reward (* data-points reward-per-annotation)))
        (begin
            (asserts! (> data-points u0) err-invalid-input)
            (asserts! (> reward-per-annotation u0) err-invalid-input)
            (asserts! (>= (get-balance tx-sender) total-reward) err-insufficient-funds)
            (try! (transfer-tokens tx-sender (as-contract tx-sender) total-reward))
            (map-set datasets dataset-id {
                creator: tx-sender,
                title: title,
                description: description,
                data-points: data-points,
                completed-annotations: u0,
                reward-per-annotation: reward-per-annotation,
                status: "active",
                created-at: stacks-block-height,
                total-reward-pool: total-reward
            })
            (var-set next-dataset-id (+ dataset-id u1))
            (ok dataset-id))))

;; Get dataset information
(define-read-only (get-dataset-info (dataset-id uint))
    (map-get? datasets dataset-id))

;; Update dataset status (owner only)
(define-public (update-dataset-status (dataset-id uint) (new-status (string-ascii 16)))
    (let ((dataset (unwrap! (map-get? datasets dataset-id) err-not-found)))
        (begin
            (asserts! (is-eq tx-sender (get creator dataset)) err-unauthorized)
            (map-set datasets dataset-id (merge dataset {status: new-status}))
            (ok true))))

;; Annotation Functions

;; Submit annotation for a data point
(define-public (submit-annotation (dataset-id uint) 
                                 (data-point-id uint) 
                                 (label (string-ascii 256)) 
                                 (confidence uint))
    (let ((annotation-id (var-get next-annotation-id))
          (dataset (unwrap! (map-get? datasets dataset-id) err-not-found))
          (user-stake (get-user-stake tx-sender)))
        (begin
            (asserts! (is-eq (get status dataset) "active") err-dataset-inactive)
            (asserts! (>= user-stake min-stake-amount) err-insufficient-stake)
            (asserts! (and (>= confidence u1) (<= confidence u100)) err-invalid-input)
            (asserts! (< data-point-id (get data-points dataset)) err-invalid-input)
            (asserts! (is-none (map-get? dataset-user-annotations {dataset-id: dataset-id, data-point-id: data-point-id, user: tx-sender})) err-already-annotated)
            
            (map-set annotations annotation-id {
                dataset-id: dataset-id,
                data-point-id: data-point-id,
                annotator: tx-sender,
                label: label,
                confidence: confidence,
                submitted-at: stacks-block-height,
                validation-count: u0,
                consensus-score: u0,
                reward-claimed: false
            })
            
            (map-set dataset-user-annotations {dataset-id: dataset-id, data-point-id: data-point-id, user: tx-sender} annotation-id)
            
            ;; Update user annotation count
            (map-set user-annotation-count tx-sender 
                (+ (default-to u0 (map-get? user-annotation-count tx-sender)) u1))
            
            (var-set next-annotation-id (+ annotation-id u1))
            (ok annotation-id))))

;; Validate an annotation
(define-public (validate-annotation (annotation-id uint) 
                                  (is-correct bool) 
                                  (feedback (string-ascii 256)))
    (let ((annotation (unwrap! (map-get? annotations annotation-id) err-not-found))
          (user-stake (get-user-stake tx-sender)))
        (begin
            (asserts! (>= user-stake min-stake-amount) err-insufficient-stake)
            (asserts! (not (is-eq tx-sender (get annotator annotation))) err-unauthorized)
            (asserts! (is-none (map-get? validations {annotation-id: annotation-id, validator: tx-sender})) err-already-exists)
            
            (map-set validations {annotation-id: annotation-id, validator: tx-sender} {
                is-correct: is-correct,
                feedback: feedback,
                validated-at: stacks-block-height,
                reward-claimed: false
            })
            
            ;; Update annotation validation count
            (let ((new-validation-count (+ (get validation-count annotation) u1)))
                (map-set annotations annotation-id 
                    (merge annotation {validation-count: new-validation-count}))
                
                ;; Update consensus score if enough validations
                (if (>= new-validation-count min-validators)
                    (let ((consensus-score (calculate-consensus-score annotation-id)))
                        (map-set annotations annotation-id 
                            (merge annotation {consensus-score: consensus-score, validation-count: new-validation-count})))
                    true))
            
            ;; Update user validation count
            (map-set user-validation-count tx-sender 
                (+ (default-to u0 (map-get? user-validation-count tx-sender)) u1))
            
            (ok true))))

;; Calculate consensus score for an annotation
(define-private (calculate-consensus-score (annotation-id uint))
    ;; Simplified consensus calculation - in practice would iterate through validations
    ;; For this implementation, return a score between 0-100 based on validation count
    (let ((annotation (unwrap-panic (map-get? annotations annotation-id)))
          (score (* (get validation-count annotation) u10)))
        (if (<= score u100) score u100)))

;; Get annotation details
(define-read-only (get-annotation (annotation-id uint))
    (map-get? annotations annotation-id))

;; Reward System Functions

;; Claim rewards for annotations
(define-public (claim-annotation-rewards (annotation-id uint))
    (let ((annotation (unwrap! (map-get? annotations annotation-id) err-not-found))
          (dataset (unwrap! (map-get? datasets (get dataset-id annotation)) err-not-found)))
        (begin
            (asserts! (is-eq tx-sender (get annotator annotation)) err-unauthorized)
            (asserts! (not (get reward-claimed annotation)) err-already-exists)
            (asserts! (>= (get validation-count annotation) min-validators) err-invalid-validation)
            
            (let ((reward-amount (calculate-annotation-reward 
                                    (get consensus-score annotation) 
                                    (get-reputation tx-sender))))
                (begin
                    (try! (as-contract (transfer-tokens tx-sender tx-sender reward-amount)))
                    (map-set annotations annotation-id (merge annotation {reward-claimed: true}))
                    (let ((dummy (update-reputation tx-sender (to-int (/ (get consensus-score annotation) u10)))))
                        (ok reward-amount)))))))

;; Claim validation rewards
(define-public (claim-validation-rewards (annotation-id uint))
    (let ((validation (unwrap! (map-get? validations {annotation-id: annotation-id, validator: tx-sender}) err-not-found)))
        (begin
            (asserts! (not (get reward-claimed validation)) err-already-exists)
            (try! (as-contract (transfer-tokens tx-sender tx-sender validation-reward)))
            (map-set validations {annotation-id: annotation-id, validator: tx-sender} 
                (merge validation {reward-claimed: true}))
            (let ((dummy (update-reputation tx-sender 1)))
                (ok validation-reward)))))

;; Staking Functions

;; Stake tokens to participate in the system
(define-public (stake-tokens (amount uint))
    (begin
        (asserts! (> amount u0) err-invalid-input)
        (asserts! (>= (get-balance tx-sender) amount) err-insufficient-funds)
        (try! (transfer-tokens tx-sender (as-contract tx-sender) amount))
        (map-set user-stakes tx-sender (+ (get-user-stake tx-sender) amount))
        (ok true)))

;; Unstake tokens (simplified - in production would have lock periods)
(define-public (unstake-tokens (amount uint))
    (let ((current-stake (get-user-stake tx-sender)))
        (begin
            (asserts! (>= current-stake amount) err-insufficient-funds)
            (asserts! (>= (- current-stake amount) min-stake-amount) err-insufficient-stake)
            (try! (as-contract (transfer-tokens (as-contract tx-sender) tx-sender amount)))
            (map-set user-stakes tx-sender (- current-stake amount))
            (ok true))))

;; Governance Functions

;; Create a governance proposal
(define-public (create-proposal (title (string-ascii 128)) 
                               (description (string-ascii 512)) 
                               (proposal-type (string-ascii 32)) 
                               (target-value uint))
    (let ((proposal-id (var-get next-proposal-id))
          (user-stake (get-user-stake tx-sender)))
        (begin
            (asserts! (>= user-stake (* min-stake-amount u10)) err-insufficient-stake)
            (map-set proposals proposal-id {
                proposer: tx-sender,
                title: title,
                description: description,
                proposal-type: proposal-type,
                target-value: target-value,
                votes-for: u0,
                votes-against: u0,
                status: "active",
                created-at: stacks-block-height,
                expires-at: (+ stacks-block-height proposal-duration)
            })
            (var-set next-proposal-id (+ proposal-id u1))
            (ok proposal-id))))

;; Vote on a proposal
(define-public (vote-on-proposal (proposal-id uint) (vote-for bool))
    (let ((proposal (unwrap! (map-get? proposals proposal-id) err-not-found))
          (user-stake (get-user-stake tx-sender)))
        (begin
            (asserts! (> user-stake u0) err-insufficient-stake)
            (asserts! (is-eq (get status proposal) "active") err-invalid-input)
            (asserts! (< stacks-block-height (get expires-at proposal)) err-proposal-expired)
            (asserts! (is-none (map-get? proposal-votes {proposal-id: proposal-id, voter: tx-sender})) err-already-exists)
            
            (map-set proposal-votes {proposal-id: proposal-id, voter: tx-sender} vote-for)
            
            (if vote-for
                (map-set proposals proposal-id 
                    (merge proposal {votes-for: (+ (get votes-for proposal) user-stake)}))
                (map-set proposals proposal-id 
                    (merge proposal {votes-against: (+ (get votes-against proposal) user-stake)})))
            
            (ok true))))

;; Execute approved proposal (simplified)
(define-public (execute-proposal (proposal-id uint))
    (let ((proposal (unwrap! (map-get? proposals proposal-id) err-not-found)))
        (begin
            (asserts! (is-eq (get status proposal) "active") err-invalid-input)
            (asserts! (>= stacks-block-height (get expires-at proposal)) err-invalid-input)
            (asserts! (> (get votes-for proposal) (get votes-against proposal)) err-invalid-input)
            
            (map-set proposals proposal-id (merge proposal {status: "executed"}))
            (ok true))))

;; Administrative Functions (Contract Owner Only)

;; Initialize user balance (for testing/setup)
(define-public (mint-tokens (recipient principal) (amount uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (map-set user-balances recipient (+ (get-balance recipient) amount))
        (ok true)))

;; Get system statistics
(define-read-only (get-system-stats)
    {
        total-datasets: (- (var-get next-dataset-id) u1),
        total-annotations: (- (var-get next-annotation-id) u1),
        total-proposals: (- (var-get next-proposal-id) u1),
        tokens-distributed: (var-get total-tokens-distributed),
        reward-pool-balance: (var-get reward-pool-balance),
        dao-treasury-balance: (var-get dao-treasury-balance),
        dev-fund-balance: (var-get dev-fund-balance)
    })

;; Get user statistics
(define-read-only (get-user-stats (user principal))
    {
        balance: (get-balance user),
        reputation: (get-reputation user),
        stake: (get-user-stake user),
        annotations: (default-to u0 (map-get? user-annotation-count user)),
        validations: (default-to u0 (map-get? user-validation-count user))
    })

;; Get proposal details
(define-read-only (get-proposal (proposal-id uint))
    (map-get? proposals proposal-id))

;; Initialize contract (setup initial balances)
(define-private (initialize-contract)
    (begin
        (var-set dao-treasury-balance (* total-supply (/ dao-treasury-percentage u100)))
        (var-set dev-fund-balance (* total-supply (/ dev-fund-percentage u100)))
        (var-set reward-pool-balance (* total-supply (/ reward-pool-percentage u100)))
        (map-set user-balances contract-owner u50000) ;; Give owner initial tokens for testing
        (ok true)))

;; Call initialization
(initialize-contract)

