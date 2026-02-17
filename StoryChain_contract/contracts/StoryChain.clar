;; title: StoryChain
;; version: 1.0.0
;; summary: Community narrative governance with plot voting and escrow-based content release via story token mechanics
;; description:
;;   StoryChain is a decentralised collaborative storytelling platform on Stacks.
;;   Community members earn STORY tokens by contributing plot proposals, cast votes
;;   to steer the narrative, and lock tokens in escrow to sponsor new story arcs.
;;   Approved arcs are released on-chain; rejected ones refund all escrowed tokens.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Story token supply
(define-constant MAX-SUPPLY u1000000000) ;; 1 billion micro-STORY

;; Voting windows (in blocks)
(define-constant VOTING-PERIOD u144)    ;; ~24 hours at 10 min/block
(define-constant MIN-QUORUM u3)         ;; minimum votes for a valid poll

;; Proposal/arc states
(define-constant STATE-PENDING u0)
(define-constant STATE-ACTIVE  u1)
(define-constant STATE-PASSED  u2)
(define-constant STATE-FAILED  u3)
(define-constant STATE-RELEASED u4)

;; Escrow minimum (micro-STORY)
(define-constant MIN-ESCROW u100)

;; Rewards
(define-constant PROPOSAL-REWARD  u50)  ;; tokens awarded per accepted proposal
(define-constant VOTE-REWARD      u10)  ;; tokens awarded per vote cast

;; Error codes
(define-constant ERR-NOT-OWNER          (err u100))
(define-constant ERR-ALREADY-INIT       (err u101))
(define-constant ERR-INSUFFICIENT-BAL   (err u102))
(define-constant ERR-INVALID-AMOUNT     (err u103))
(define-constant ERR-PROPOSAL-NOT-FOUND (err u104))
(define-constant ERR-ARC-NOT-FOUND      (err u105))
(define-constant ERR-ALREADY-VOTED      (err u106))
(define-constant ERR-VOTING-CLOSED      (err u107))
(define-constant ERR-VOTING-OPEN        (err u108))
(define-constant ERR-WRONG-STATE        (err u109))
(define-constant ERR-NO-ESCROW          (err u110))
(define-constant ERR-MAX-SUPPLY         (err u111))
(define-constant ERR-SELF-TRANSFER      (err u112))
(define-constant ERR-EMPTY-STRING       (err u113))

;; ============================================================
;; TOKEN DEFINITIONS
;; ============================================================

(define-fungible-token story-token MAX-SUPPLY)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var contract-initialized bool false)
(define-data-var total-minted         uint u0)
(define-data-var proposal-nonce       uint u0)
(define-data-var arc-nonce            uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Plot proposals submitted by community members
(define-map proposals
  { proposal-id: uint }
  {
    author:       principal,
    title:        (string-ascii 80),
    summary:      (string-ascii 256),
    votes-for:    uint,
    votes-against: uint,
    start-block:  uint,
    end-block:    uint,
    state:        uint          ;; STATE-PENDING | STATE-ACTIVE | STATE-PASSED | STATE-FAILED
  }
)

;; Tracks whether a given principal has voted on a proposal
(define-map proposal-votes
  { proposal-id: uint, voter: principal }
  { support: bool }
)

;; Story arcs - funded segments of the narrative, gated by escrow
(define-map story-arcs
  { arc-id: uint }
  {
    sponsor:      principal,
    proposal-id:  uint,
    title:        (string-ascii 80),
    content-hash: (string-ascii 64),  ;; SHA-256 / IPFS CID of off-chain content
    escrow-amount: uint,
    state:        uint                 ;; STATE-ACTIVE | STATE-PASSED | STATE-FAILED | STATE-RELEASED
  }
)

;; Escrow ledger: tokens locked per arc by sponsor
(define-map arc-escrow
  { arc-id: uint, sponsor: principal }
  { amount: uint }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (mint-to (recipient principal) (amount uint))
  (let ((new-total (+ (var-get total-minted) amount)))
    (asserts! (<= new-total MAX-SUPPLY) ERR-MAX-SUPPLY)
    (try! (ft-mint? story-token amount recipient))
    (var-set total-minted new-total)
    (ok true)
  )
)

(define-private (is-voting-open (proposal-id uint))
  (match (map-get? proposals { proposal-id: proposal-id })
    p (and
        (is-eq (get state p) STATE-ACTIVE)
        (>= stacks-block-height (get start-block p))
        (<  stacks-block-height (get end-block   p))
      )
    false
  )
)

;; ============================================================
;; PUBLIC FUNCTIONS
;; ============================================================

;; ----------------------------------------------------------
;; Initialise contract - mint genesis allocation to owner
;; ----------------------------------------------------------
(define-public (initialise (genesis-amount uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (not (var-get contract-initialized)) ERR-ALREADY-INIT)
    (asserts! (> genesis-amount u0) ERR-INVALID-AMOUNT)
    (try! (mint-to CONTRACT-OWNER genesis-amount))
    (var-set contract-initialized true)
    (ok true)
  )
)

;; ----------------------------------------------------------
;; STORY TOKEN - transfer
;; ----------------------------------------------------------
(define-public (transfer-tokens (amount uint) (recipient principal))
  (begin
    (asserts! (not (is-eq tx-sender recipient)) ERR-SELF-TRANSFER)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (ft-transfer? story-token amount tx-sender recipient)
  )
)

;; ----------------------------------------------------------
;; PROPOSALS - submit a plot proposal
;; ----------------------------------------------------------
(define-public (submit-proposal
    (title   (string-ascii 80))
    (summary (string-ascii 256))
  )
  (let
    (
      (pid      (+ (var-get proposal-nonce) u1))
      (start-blk stacks-block-height)
      (end-blk  (+ stacks-block-height VOTING-PERIOD))
    )
    (asserts! (> (len title) u0)   ERR-EMPTY-STRING)
    (asserts! (> (len summary) u0) ERR-EMPTY-STRING)
    (map-set proposals { proposal-id: pid }
      {
        author:        tx-sender,
        title:         title,
        summary:       summary,
        votes-for:     u0,
        votes-against: u0,
        start-block:   start-blk,
        end-block:     end-blk,
        state:         STATE-ACTIVE
      }
    )
    (var-set proposal-nonce pid)
    ;; reward the proposer
    (try! (mint-to tx-sender PROPOSAL-REWARD))
    (ok pid)
  )
)

;; ----------------------------------------------------------
;; VOTING - cast a vote on an active proposal
;; ----------------------------------------------------------
(define-public (cast-vote (proposal-id uint) (support bool))
  (let
    (
      (p (unwrap! (map-get? proposals { proposal-id: proposal-id }) ERR-PROPOSAL-NOT-FOUND))
    )
    (asserts! (is-voting-open proposal-id) ERR-VOTING-CLOSED)
    (asserts!
      (is-none (map-get? proposal-votes { proposal-id: proposal-id, voter: tx-sender }))
      ERR-ALREADY-VOTED
    )
    ;; record vote
    (map-set proposal-votes { proposal-id: proposal-id, voter: tx-sender } { support: support })
    ;; update tally
    (if support
      (map-set proposals { proposal-id: proposal-id }
        (merge p { votes-for: (+ (get votes-for p) u1) })
      )
      (map-set proposals { proposal-id: proposal-id }
        (merge p { votes-against: (+ (get votes-against p) u1) })
      )
    )
    ;; reward voter
    (try! (mint-to tx-sender VOTE-REWARD))
    (ok true)
  )
)

;; ----------------------------------------------------------
;; PROPOSALS - finalise once voting period has ended
;; ----------------------------------------------------------
(define-public (finalise-proposal (proposal-id uint))
  (let
    (
      (p (unwrap! (map-get? proposals { proposal-id: proposal-id }) ERR-PROPOSAL-NOT-FOUND))
    )
    (asserts! (is-eq (get state p) STATE-ACTIVE)      ERR-WRONG-STATE)
    (asserts! (>= stacks-block-height (get end-block p))     ERR-VOTING-OPEN)
    (let
      (
        (total-votes (+ (get votes-for p) (get votes-against p)))
        (passed      (and
                       (>= total-votes MIN-QUORUM)
                       (> (get votes-for p) (get votes-against p))
                     ))
        (new-state   (if passed STATE-PASSED STATE-FAILED))
      )
      (map-set proposals { proposal-id: proposal-id }
        (merge p { state: new-state })
      )
      (ok new-state)
    )
  )
)

;; ----------------------------------------------------------
;; STORY ARCS - create an arc backed by token escrow
;; ----------------------------------------------------------
(define-public (create-arc
    (proposal-id   uint)
    (title         (string-ascii 80))
    (content-hash  (string-ascii 64))
    (escrow-amount uint)
  )
  (let
    (
      (p   (unwrap! (map-get? proposals { proposal-id: proposal-id }) ERR-PROPOSAL-NOT-FOUND))
      (aid (+ (var-get arc-nonce) u1))
    )
    (asserts! (is-eq (get state p) STATE-PASSED) ERR-WRONG-STATE)
    (asserts! (> (len title) u0)        ERR-EMPTY-STRING)
    (asserts! (> (len content-hash) u0) ERR-EMPTY-STRING)
    (asserts! (>= escrow-amount MIN-ESCROW) ERR-INVALID-AMOUNT)
    ;; lock tokens in escrow (transfer to contract address)
    (try! (ft-transfer? story-token escrow-amount tx-sender (as-contract tx-sender)))
    ;; record escrow entry
    (map-set arc-escrow { arc-id: aid, sponsor: tx-sender } { amount: escrow-amount })
    ;; store arc
    (map-set story-arcs { arc-id: aid }
      {
        sponsor:       tx-sender,
        proposal-id:   proposal-id,
        title:         title,
        content-hash:  content-hash,
        escrow-amount: escrow-amount,
        state:         STATE-ACTIVE
      }
    )
    (var-set arc-nonce aid)
    (ok aid)
  )
)

;; ----------------------------------------------------------
;; STORY ARCS - approve arc and release escrowed tokens back
;;              to sponsor (content is now "live")
;; ----------------------------------------------------------
(define-public (approve-arc (arc-id uint))
  (let
    (
      (a   (unwrap! (map-get? story-arcs { arc-id: arc-id }) ERR-ARC-NOT-FOUND))
      (esc (unwrap! (map-get? arc-escrow { arc-id: arc-id, sponsor: (get sponsor a) }) ERR-NO-ESCROW))
    )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-eq (get state a) STATE-ACTIVE) ERR-WRONG-STATE)
    ;; release escrowed tokens back to sponsor
    (try! (as-contract (ft-transfer? story-token (get amount esc) tx-sender (get sponsor a))))
    ;; update arc state
    (map-set story-arcs { arc-id: arc-id }
      (merge a { state: STATE-RELEASED })
    )
    (map-delete arc-escrow { arc-id: arc-id, sponsor: (get sponsor a) })
    (ok true)
  )
)

;; ----------------------------------------------------------
;; STORY ARCS - reject arc and refund escrowed tokens
;; ----------------------------------------------------------
(define-public (reject-arc (arc-id uint))
  (let
    (
      (a   (unwrap! (map-get? story-arcs { arc-id: arc-id }) ERR-ARC-NOT-FOUND))
      (esc (unwrap! (map-get? arc-escrow { arc-id: arc-id, sponsor: (get sponsor a) }) ERR-NO-ESCROW))
    )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-eq (get state a) STATE-ACTIVE) ERR-WRONG-STATE)
    ;; refund escrowed tokens to sponsor
    (try! (as-contract (ft-transfer? story-token (get amount esc) tx-sender (get sponsor a))))
    ;; mark arc as failed
    (map-set story-arcs { arc-id: arc-id }
      (merge a { state: STATE-FAILED })
    )
    (map-delete arc-escrow { arc-id: arc-id, sponsor: (get sponsor a) })
    (ok true)
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

(define-read-only (get-token-balance (account principal))
  (ok (ft-get-balance story-token account))
)

(define-read-only (get-total-minted)
  (ok (var-get total-minted))
)

(define-read-only (get-proposal (proposal-id uint))
  (ok (map-get? proposals { proposal-id: proposal-id }))
)

(define-read-only (get-proposal-count)
  (ok (var-get proposal-nonce))
)

(define-read-only (get-vote (proposal-id uint) (voter principal))
  (ok (map-get? proposal-votes { proposal-id: proposal-id, voter: voter }))
)

(define-read-only (get-arc (arc-id uint))
  (ok (map-get? story-arcs { arc-id: arc-id }))
)

(define-read-only (get-arc-count)
  (ok (var-get arc-nonce))
)

(define-read-only (get-arc-escrow (arc-id uint) (sponsor principal))
  (ok (map-get? arc-escrow { arc-id: arc-id, sponsor: sponsor }))
)

(define-read-only (is-initialized)
  (ok (var-get contract-initialized))
)
