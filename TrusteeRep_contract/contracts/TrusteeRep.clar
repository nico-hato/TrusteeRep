;; TrusteeRep - Escrow Agent Reliability Registry
;; Tracks completion rates, dispute fairness, and applies time-locked scoring
;; for escrow agents on the Stacks blockchain.

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Constants
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-ALREADY-REGISTERED   (err u101))
(define-constant ERR-NOT-REGISTERED       (err u102))
(define-constant ERR-ESCROW-NOT-FOUND     (err u103))
(define-constant ERR-ESCROW-CLOSED        (err u104))
(define-constant ERR-NOT-PARTICIPANT      (err u105))
(define-constant ERR-ALREADY-RESOLVED     (err u106))
(define-constant ERR-SCORE-LOCKED         (err u107))
(define-constant ERR-INVALID-RATING       (err u108))
(define-constant ERR-NOT-AGENT            (err u109))
(define-constant ERR-DISPUTE-NOT-FOUND    (err u110))
(define-constant ERR-DISPUTE-RESOLVED     (err u111))
(define-constant ERR-NOT-ARBITRATOR       (err u112))
(define-constant ERR-SELF-REVIEW          (err u113))
(define-constant ERR-ALREADY-REVIEWED     (err u114))
(define-constant ERR-COOLDOWN-ACTIVE      (err u115))
(define-constant ERR-INVALID-PARAM        (err u116))

;; Scoring parameters
(define-constant SCORE-LOCK-BLOCKS        u144)   ;; ~24 h on Stacks (~10 min/block)
(define-constant DISPUTE-WEIGHT           u3)     ;; disputes count 3x vs normal completions
(define-constant MAX-RATING               u5)
(define-constant SCORE-PRECISION          u100)   ;; fixed-point x100
(define-constant REVIEW-COOLDOWN-BLOCKS   u72)    ;; ~12 h between reviews from same reviewer
(define-constant REPUTATION-DECAY-PERIOD  u1008)  ;; ~1 week; used for decay calculation
(define-constant INITIAL-SCORE            u300)   ;; 3.00 out of 5.00 (x100)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Data Maps & Vars
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Global escrow counter
(define-data-var escrow-nonce uint u0)
(define-data-var dispute-nonce uint u0)

;; Registered escrow agents
(define-map agents
  { agent: principal }
  {
    registered-at:      uint,   ;; block height
    display-name:       (string-ascii 64),
    total-escrows:      uint,
    completed:          uint,
    cancelled:          uint,
    disputed:           uint,
    disputes-won:       uint,   ;; agent ruled in favour
    disputes-lost:      uint,
    score:              uint,   ;; x100 fixed-point (0-500)
    score-locked-until: uint,   ;; block height when score can next change
    active:             bool
  }
)

;; Escrow job records
(define-map escrows
  { escrow-id: uint }
  {
    agent:       principal,
    buyer:       principal,
    seller:      principal,
    amount:      uint,           ;; in micro-STX
    created-at:  uint,
    resolved-at: uint,           ;; 0 = unresolved
    status:      (string-ascii 16)   ;; "open" | "completed" | "cancelled" | "disputed"
  }
)

;; Dispute records
(define-map disputes
  { dispute-id: uint }
  {
    escrow-id:    uint,
    opened-by:    principal,
    opened-at:    uint,
    arbitrator:   (optional principal),
    resolved-at:  uint,          ;; 0 = open
    ruling:       (string-ascii 16), ;; "" | "buyer" | "seller" | "agent"
    fair-ruling:  bool           ;; did arbitrator mark ruling as fair?
  }
)

;; Per-agent list of dispute IDs (for easy lookup)
(define-map agent-disputes
  { agent: principal, index: uint }
  { dispute-id: uint }
)
(define-map agent-dispute-count
  { agent: principal }
  { count: uint }
)

;; Peer reviews: one per reviewer per escrow
(define-map reviews
  { escrow-id: uint, reviewer: principal }
  {
    rating:       uint,          ;; 1-5
    submitted-at: uint,
    comment-len:  uint           ;; length of off-chain comment hash (not stored on-chain)
  }
)

;; Last review block per reviewer (for cooldown)
(define-map reviewer-last-review
  { reviewer: principal }
  { block: uint }
)

;; Approved arbitrators (set by contract owner)
(define-map arbitrators
  { arbitrator: principal }
  { active: bool }
)

;; Running rating stats per agent
(define-map agent-rating-stats
  { agent: principal }
  { total-rating: uint, rating-count: uint }
)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Private Helpers
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (is-arbitrator (who principal))
  (default-to false (get active (map-get? arbitrators { arbitrator: who })))
)

(define-private (agent-exists (agent principal))
  (is-some (map-get? agents { agent: agent }))
)

;; Clamp a uint between lo and hi (inclusive)
(define-private (clamp (val uint) (lo uint) (hi uint))
  (if (< val lo) lo (if (> val hi) hi val))
)

;; Return average rating in x100 form, or INITIAL-SCORE if no ratings yet
(define-private (get-avg-rating (agent principal))
  (match (map-get? agent-rating-stats { agent: agent })
    stats
      (if (> (get rating-count stats) u0)
        (/ (* (get total-rating stats) u100) (get rating-count stats))
        INITIAL-SCORE)
    INITIAL-SCORE
  )
)

;; Recalculate and persist an agent's composite score.
;;
;; Score = weighted average of three components mapped to 0-500:
;;   1. Completion rate  (completed / total-escrows)          weight 4
;;   2. Dispute fairness (1 - disputes-lost / disputes+1)     weight 3
;;   3. Average peer rating (already in 0-500 via x100)       weight 3
;;
;; Returns the new clamped score.
(define-private (recalculate-score (agent principal) (avg-rating uint))
  (match (map-get? agents { agent: agent })
    data
      (let (
        (total         (get total-escrows data))
        (completed     (get completed data))
        (dispute-count (get disputed data))
        (lost          (get disputes-lost data))
        ;; Completion-rate component mapped to 0-500
        (comp-score
          (if (> total u0)
            (/ (* completed u500) total)
            INITIAL-SCORE))
        ;; Dispute-fairness component mapped to 0-500:
        ;;   (dispute-count - lost) / (dispute-count + 1) * 500
        (fair-score
          (/ (* (- (+ dispute-count u1) lost) u500) (+ dispute-count u1)))
        ;; Rating component: avg-rating is already in x100 form (100-500)
        (rating-score (clamp avg-rating u0 u500))
        ;; Weighted composite (weights sum to 10 for easy division)
        (composite
          (/ (+ (* comp-score u4) (* fair-score u3) (* rating-score u3)) u10))
        (clamped (clamp composite u0 u500))
      )
        (map-set agents { agent: agent } (merge data { score: clamped }))
        clamped)
    u0
  )
)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Agent Registration
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Register the caller as an escrow agent.
(define-public (register-agent (display-name (string-ascii 64)))
  (begin
    (asserts! (not (agent-exists tx-sender)) ERR-ALREADY-REGISTERED)
    (asserts! (> (len display-name) u0) ERR-INVALID-PARAM)
    (map-set agents { agent: tx-sender }
      {
        registered-at:      stacks-block-height,
        display-name:       display-name,
        total-escrows:      u0,
        completed:          u0,
        cancelled:          u0,
        disputed:           u0,
        disputes-won:       u0,
        disputes-lost:      u0,
        score:              INITIAL-SCORE,
        score-locked-until: u0,
        active:             true
      })
    (map-set agent-rating-stats { agent: tx-sender }
      { total-rating: u0, rating-count: u0 })
    (ok true)
  )
)

;; Toggle the caller's agent profile active/inactive.
(define-public (set-agent-active (active bool))
  (match (map-get? agents { agent: tx-sender })
    data
      (begin
        (map-set agents { agent: tx-sender } (merge data { active: active }))
        (ok true))
    ERR-NOT-REGISTERED
  )
)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Arbitrator Management  (contract owner only)
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(define-public (add-arbitrator (arbitrator principal))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set arbitrators { arbitrator: arbitrator } { active: true })
    (ok true)
  )
)

(define-public (remove-arbitrator (arbitrator principal))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set arbitrators { arbitrator: arbitrator } { active: false })
    (ok true)
  )
)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Escrow Lifecycle
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Open a new escrow job assigned to a registered agent.
;; Caller becomes the buyer; seller is specified separately.
(define-public (open-escrow
    (agent  principal)
    (seller principal)
    (amount uint))
  (let ((escrow-id (+ (var-get escrow-nonce) u1)))
    (asserts! (agent-exists agent) ERR-NOT-REGISTERED)
    (asserts! (not (is-eq tx-sender agent))  ERR-SELF-REVIEW)
    (asserts! (not (is-eq tx-sender seller)) ERR-INVALID-PARAM)
    (asserts! (> amount u0) ERR-INVALID-PARAM)
    ;; Increment agent's total escrow counter
    (match (map-get? agents { agent: agent })
      data
        (map-set agents { agent: agent }
          (merge data { total-escrows: (+ (get total-escrows data) u1) }))
      true)
    (map-set escrows { escrow-id: escrow-id }
      {
        agent:       agent,
        buyer:       tx-sender,
        seller:      seller,
        amount:      amount,
        created-at:  stacks-block-height,
        resolved-at: u0,
        status:      "open"
      })
    (var-set escrow-nonce escrow-id)
    (ok escrow-id)
  )
)

;; Mark an escrow as completed. Callable by buyer or agent.
(define-public (complete-escrow (escrow-id uint))
  (match (map-get? escrows { escrow-id: escrow-id })
    escrow
      (begin
        (asserts! (is-eq (get status escrow) "open") ERR-ESCROW-CLOSED)
        (asserts!
          (or (is-eq tx-sender (get buyer escrow))
              (is-eq tx-sender (get agent escrow)))
          ERR-NOT-PARTICIPANT)
        (let ((agent (get agent escrow)))
          (map-set escrows { escrow-id: escrow-id }
            (merge escrow { status: "completed", resolved-at: stacks-block-height }))
          (match (map-get? agents { agent: agent })
            data
              (begin
                (map-set agents { agent: agent }
                  (merge data { completed: (+ (get completed data) u1) }))
                (recalculate-score agent (get-avg-rating agent)))
            u0))
        (ok true))
    ERR-ESCROW-NOT-FOUND
  )
)

;; Cancel an open escrow. Callable by buyer or agent.
(define-public (cancel-escrow (escrow-id uint))
  (match (map-get? escrows { escrow-id: escrow-id })
    escrow
      (begin
        (asserts! (is-eq (get status escrow) "open") ERR-ESCROW-CLOSED)
        (asserts!
          (or (is-eq tx-sender (get buyer escrow))
              (is-eq tx-sender (get agent escrow)))
          ERR-NOT-PARTICIPANT)
        (let ((agent (get agent escrow)))
          (map-set escrows { escrow-id: escrow-id }
            (merge escrow { status: "cancelled", resolved-at: stacks-block-height }))
          (match (map-get? agents { agent: agent })
            data
              (map-set agents { agent: agent }
                (merge data { cancelled: (+ (get cancelled data) u1) }))
            true))
        (ok true))
    ERR-ESCROW-NOT-FOUND
  )
)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Peer Reviews
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Submit a 1-5 star rating for an agent after their escrow is completed.
;; Only the buyer or seller of that specific escrow may review.
;; Enforces a per-reviewer cooldown of REVIEW-COOLDOWN-BLOCKS between reviews.
(define-public (submit-review
    (escrow-id uint)
    (rating    uint))
  (match (map-get? escrows { escrow-id: escrow-id })
    escrow
      (begin
        (asserts! (is-eq (get status escrow) "completed") ERR-ESCROW-CLOSED)
        (asserts!
          (or (is-eq tx-sender (get buyer escrow))
              (is-eq tx-sender (get seller escrow)))
          ERR-NOT-PARTICIPANT)
        (asserts! (not (is-eq tx-sender (get agent escrow))) ERR-SELF-REVIEW)
        (asserts! (and (>= rating u1) (<= rating MAX-RATING)) ERR-INVALID-RATING)
        (asserts!
          (is-none (map-get? reviews { escrow-id: escrow-id, reviewer: tx-sender }))
          ERR-ALREADY-REVIEWED)
        (let (
          (last-block (default-to u0
            (get block (map-get? reviewer-last-review { reviewer: tx-sender }))))
        )
          (asserts!
            (>= stacks-block-height (+ last-block REVIEW-COOLDOWN-BLOCKS))
            ERR-COOLDOWN-ACTIVE)
          (let ((agent (get agent escrow)))
            (map-set reviews
              { escrow-id: escrow-id, reviewer: tx-sender }
              { rating: rating, submitted-at: stacks-block-height, comment-len: u0 })
            (map-set reviewer-last-review { reviewer: tx-sender }
              { block: stacks-block-height })
            ;; Update running rating stats and recalculate composite score
            (match (map-get? agent-rating-stats { agent: agent })
              stats
                (let (
                  (new-total (+ (get total-rating stats) rating))
                  (new-count (+ (get rating-count stats) u1))
                )
                  (map-set agent-rating-stats { agent: agent }
                    { total-rating: new-total, rating-count: new-count })
                  (recalculate-score agent (/ (* new-total u100) new-count)))
              ;; First-ever rating for this agent
              (begin
                (map-set agent-rating-stats { agent: agent }
                  { total-rating: rating, rating-count: u1 })
                (recalculate-score agent (* rating u100))))
            (ok true))))
    ERR-ESCROW-NOT-FOUND
  )
)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Dispute System
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Open a dispute on a currently active escrow.
;; Only the buyer or seller (not the agent) may raise a dispute.
(define-public (open-dispute (escrow-id uint))
  (match (map-get? escrows { escrow-id: escrow-id })
    escrow
      (begin
        (asserts! (is-eq (get status escrow) "open") ERR-ESCROW-CLOSED)
        (asserts!
          (or (is-eq tx-sender (get buyer escrow))
              (is-eq tx-sender (get seller escrow)))
          ERR-NOT-PARTICIPANT)
        (let (
          (dispute-id (+ (var-get dispute-nonce) u1))
          (agent      (get agent escrow))
        )
          ;; Flag escrow as disputed
          (map-set escrows { escrow-id: escrow-id }
            (merge escrow { status: "disputed" }))
          ;; Increment agent's disputed counter
          (match (map-get? agents { agent: agent })
            data
              (map-set agents { agent: agent }
                (merge data { disputed: (+ (get disputed data) u1) }))
            true)
          ;; Record the dispute
          (map-set disputes { dispute-id: dispute-id }
            {
              escrow-id:   escrow-id,
              opened-by:   tx-sender,
              opened-at:   stacks-block-height,
              arbitrator:  none,
              resolved-at: u0,
              ruling:      "",
              fair-ruling: false
            })
          ;; Index dispute under the agent for efficient lookup
          (let ((idx (default-to u0
                  (get count (map-get? agent-dispute-count { agent: agent })))))
            (map-set agent-disputes { agent: agent, index: idx }
              { dispute-id: dispute-id })
            (map-set agent-dispute-count { agent: agent }
              { count: (+ idx u1) }))
          (var-set dispute-nonce dispute-id)
          (ok dispute-id)))
    ERR-ESCROW-NOT-FOUND
  )
)

;; Resolve a dispute. Only an approved arbitrator may call this.
;; ruling  : "buyer" | "seller" | "agent"
;; fair    : whether the arbitrator considers their ruling procedurally fair
;;
;; Effects on agent score:
;;   - Ruling against agent  -> disputes-lost++, score locked for 3x normal period
;;   - Ruling for agent      -> disputes-won++,  score locked for 1x normal period
(define-public (resolve-dispute
    (dispute-id uint)
    (ruling     (string-ascii 16))
    (fair       bool))
  (begin
    (asserts! (is-arbitrator tx-sender) ERR-NOT-ARBITRATOR)
    (match (map-get? disputes { dispute-id: dispute-id })
      dispute
        (begin
          (asserts! (is-eq (get resolved-at dispute) u0) ERR-DISPUTE-RESOLVED)
          (asserts!
            (or (is-eq ruling "buyer")
                (is-eq ruling "seller")
                (is-eq ruling "agent"))
            ERR-INVALID-PARAM)
          (let (
            (escrow-id  (get escrow-id dispute))
            (escrow     (unwrap! (map-get? escrows { escrow-id: escrow-id })
                                 ERR-ESCROW-NOT-FOUND))
            (agent      (get agent escrow))
            (agent-won  (is-eq ruling "agent"))
          )
            (map-set disputes { dispute-id: dispute-id }
              (merge dispute
                { arbitrator:  (some tx-sender),
                  resolved-at: stacks-block-height,
                  ruling:      ruling,
                  fair-ruling: fair }))
            (map-set escrows { escrow-id: escrow-id }
              (merge escrow { status: "completed", resolved-at: stacks-block-height }))
            ;; Update agent stats and recalculate score, discarding the uint result
            (begin
              (match (map-get? agents { agent: agent })
                data
                  (let (
                    (lock-duration
                      (if agent-won
                        SCORE-LOCK-BLOCKS
                        (* DISPUTE-WEIGHT SCORE-LOCK-BLOCKS)))
                  )
                    (map-set agents { agent: agent }
                      (merge data
                        { disputes-won:  (if agent-won
                                           (+ (get disputes-won data) u1)
                                           (get disputes-won data)),
                          disputes-lost: (if agent-won
                                           (get disputes-lost data)
                                           (+ (get disputes-lost data) u1)),
                          score-locked-until: (+ stacks-block-height lock-duration) }))
                    (recalculate-score agent (get-avg-rating agent)))
                u0)
              (ok true))))
      ERR-DISPUTE-NOT-FOUND
    )
  )
)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Time-Locked Score Mechanics
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Manual score adjustment by contract owner (governance / appeals).
;; Score is locked for SCORE-LOCK-BLOCKS after each adjustment.
;; delta-up is applied before delta-down.
(define-public (adjust-score
    (agent      principal)
    (delta-up   uint)
    (delta-down uint))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (agent-exists agent) ERR-NOT-REGISTERED)
    (match (map-get? agents { agent: agent })
      data
        (begin
          (asserts!
            (>= stacks-block-height (get score-locked-until data))
            ERR-SCORE-LOCKED)
          (let (
            (current (get score data))
            (raised  (+ current delta-up))
            (lowered (if (>= raised delta-down) (- raised delta-down) u0))
            (clamped (clamp lowered u0 u500))
          )
            (map-set agents { agent: agent }
              (merge data
                { score:              clamped,
                  score-locked-until: (+ stacks-block-height SCORE-LOCK-BLOCKS) }))
            (ok clamped)))
      ERR-NOT-REGISTERED
    )
  )
)

;; Apply natural score decay to an inactive agent.
;; Reduces score by 5 points (x100) per call, floored at INITIAL-SCORE.
;; Score is locked for SCORE-LOCK-BLOCKS after each decay application.
(define-public (apply-decay (agent principal))
  (begin
    (asserts! (agent-exists agent) ERR-NOT-REGISTERED)
    (match (map-get? agents { agent: agent })
      data
        (begin
          (asserts!
            (>= stacks-block-height (get score-locked-until data))
            ERR-SCORE-LOCKED)
          (let (
            (current     (get score data))
            (floor-score INITIAL-SCORE)
            (decayed     (if (> current (+ floor-score u5))
                           (- current u5)
                           floor-score))
          )
            (map-set agents { agent: agent }
              (merge data
                { score:              decayed,
                  score-locked-until: (+ stacks-block-height SCORE-LOCK-BLOCKS) }))
            (ok decayed)))
      ERR-NOT-REGISTERED
    )
  )
)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Read-Only Queries
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

;; Full agent profile record
(define-read-only (get-agent (agent principal))
  (map-get? agents { agent: agent })
)

;; Current composite reputation score (x100, range 0-500)
(define-read-only (get-score (agent principal))
  (match (map-get? agents { agent: agent })
    data (some (get score data))
    none
  )
)

;; Completion rate in basis points (0-10000)
(define-read-only (get-completion-rate (agent principal))
  (match (map-get? agents { agent: agent })
    data
      (if (> (get total-escrows data) u0)
        (some (/ (* (get completed data) u10000) (get total-escrows data)))
        (some u0))
    none
  )
)

;; Dispute win rate in basis points (10000 = perfect, 0 = all lost)
(define-read-only (get-dispute-fairness (agent principal))
  (match (map-get? agents { agent: agent })
    data
      (let ((total-disp (get disputed data)))
        (if (> total-disp u0)
          (some (/ (* (get disputes-won data) u10000) total-disp))
          (some u10000)))   ;; perfect score when no disputes on record
    none
  )
)

;; Average peer rating (x100 form, i.e. 100-500), or INITIAL-SCORE if none
(define-read-only (get-average-rating (agent principal))
  (match (map-get? agent-rating-stats { agent: agent })
    stats
      (if (> (get rating-count stats) u0)
        (some (/ (* (get total-rating stats) u100) (get rating-count stats)))
        (some INITIAL-SCORE))
    none
  )
)

;; Whether the agent's score is currently locked (true = locked)
(define-read-only (is-score-locked (agent principal))
  (match (map-get? agents { agent: agent })
    data (some (< stacks-block-height (get score-locked-until data)))
    none
  )
)

;; Block height at which the agent's score lock expires (0 = already unlocked)
(define-read-only (score-unlocks-at (agent principal))
  (match (map-get? agents { agent: agent })
    data (some (get score-locked-until data))
    none
  )
)

;; Full escrow record by ID
(define-read-only (get-escrow (escrow-id uint))
  (map-get? escrows { escrow-id: escrow-id })
)

;; Full dispute record by ID
(define-read-only (get-dispute (dispute-id uint))
  (map-get? disputes { dispute-id: dispute-id })
)

;; Retrieve a specific peer review
(define-read-only (get-review (escrow-id uint) (reviewer principal))
  (map-get? reviews { escrow-id: escrow-id, reviewer: reviewer })
)

;; Number of disputes indexed under an agent
(define-read-only (get-agent-dispute-count (agent principal))
  (default-to u0 (get count (map-get? agent-dispute-count { agent: agent })))
)

;; Retrieve a dispute ID from an agent's dispute index
(define-read-only (get-agent-dispute-at (agent principal) (index uint))
  (map-get? agent-disputes { agent: agent, index: index })
)

;; Latest escrow ID (global nonce)
(define-read-only (get-escrow-nonce)
  (var-get escrow-nonce)
)

;; Latest dispute ID (global nonce)
(define-read-only (get-dispute-nonce)
  (var-get dispute-nonce)
)

;; Check whether a principal is an active approved arbitrator
(define-read-only (check-arbitrator (who principal))
  (is-arbitrator who)
)
