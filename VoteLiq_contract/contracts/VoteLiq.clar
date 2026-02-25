;; VoteLiq - AMM Pool for Bitcoin Governance Token Liquidity
;; Synthetic voting-power derivatives enabling on-chain governance participation via STX pairs.
;;
;; Architecture overview:
;;   - Constant-product AMM (x * y = k) for GOV/STX pairs
;;   - Liquidity providers receive LP tokens proportional to their share
;;   - Voting power is derived from LP token holdings + lock multipliers
;;   - Governance proposals can be created, voted on, and executed on-chain
;;   - Swap fees accrue to the pool and boost LP voting weight

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-AUTHORIZED         (err u100))
(define-constant ERR-POOL-ALREADY-EXISTS    (err u101))
(define-constant ERR-POOL-NOT-FOUND         (err u102))
(define-constant ERR-INSUFFICIENT-FUNDS     (err u103))
(define-constant ERR-SLIPPAGE-TOO-HIGH      (err u104))
(define-constant ERR-ZERO-AMOUNT            (err u105))
(define-constant ERR-ZERO-LIQUIDITY         (err u106))
(define-constant ERR-INVALID-PROPOSAL       (err u107))
(define-constant ERR-PROPOSAL-EXPIRED       (err u108))
(define-constant ERR-ALREADY-VOTED          (err u109))
(define-constant ERR-PROPOSAL-NOT-ACTIVE    (err u110))
(define-constant ERR-PROPOSAL-NOT-PASSED    (err u111))
(define-constant ERR-PROPOSAL-ALREADY-EXEC  (err u112))
(define-constant ERR-LOCK-NOT-FOUND         (err u113))
(define-constant ERR-LOCK-STILL-ACTIVE      (err u114))
(define-constant ERR-INVALID-LOCK-DURATION  (err u115))
(define-constant ERR-INSUFFICIENT-LP        (err u116))
(define-constant ERR-OVERFLOW               (err u117))
(define-constant ERR-INVALID-PARAM          (err u118))

;; Fee denominator: 10000 = 100%, so FEE-BPS = 30 means 0.30%
(define-constant FEE-BPS   u30)
(define-constant FEE-DENOM u10000)

;; Voting power lock multipliers (in basis points of LP amount)
;; 1 week   = 1.0x  (no bonus)  => 10000 / 10000 = 1.0
;; 1 month  = 1.25x             => 12500 / 10000 = 1.25
;; 3 months = 1.75x             => 17500 / 10000 = 1.75
;; 1 year   = 3.00x             => 30000 / 10000 = 3.0
(define-constant LOCK-MULT-1W u10000)
(define-constant LOCK-MULT-1M u12500)
(define-constant LOCK-MULT-3M u17500)
(define-constant LOCK-MULT-1Y u30000)
(define-constant MULT-DENOM   u10000)

(define-constant BLOCKS-PER-WEEK  u1008)
(define-constant BLOCKS-PER-MONTH u4320)
(define-constant BLOCKS-PER-3M    u12960)
(define-constant BLOCKS-PER-YEAR  u52560)

;; Governance constants
(define-constant VOTING-PERIOD      u14400)  ;; ~10 days in blocks
(define-constant TIMELOCK-PERIOD    u2880)   ;; ~2 days before execution
(define-constant QUORUM-BPS         u1000)   ;; 10% of total voting power required
(define-constant PASS-THRESHOLD-BPS u5100)   ;; 51% of votes must be FOR

;; ---------------------------------------------------------------------------
;; Data Variables
;; ---------------------------------------------------------------------------

(define-data-var pool-initialized   bool false)
(define-data-var pool-gov-reserve   uint u0)   ;; GOV token reserve (micro-units)
(define-data-var pool-stx-reserve   uint u0)   ;; STX reserve (micro-STX)
(define-data-var pool-lp-supply     uint u0)   ;; Total LP tokens minted
(define-data-var pool-fee-accum-gov uint u0)   ;; Accumulated GOV fees
(define-data-var pool-fee-accum-stx uint u0)   ;; Accumulated STX fees
(define-data-var next-proposal-id   uint u1)
(define-data-var next-lock-id       uint u1)
(define-data-var total-vote-power   uint u0)   ;; Sum of all active locked voting power

;; ---------------------------------------------------------------------------
;; Fungible Tokens
;; ---------------------------------------------------------------------------

;; LP token representing pool share
(define-fungible-token vliq-lp)

;; GOV synthetic token (the governance token held in the pool)
(define-fungible-token vliq-gov)

;; ---------------------------------------------------------------------------
;; Data Maps
;; ---------------------------------------------------------------------------

;; Vote power locks
(define-map vote-locks
  uint  ;; lock-id
  {
    owner:        principal,
    lp-amount:    uint,
    vote-power:   uint,
    unlock-block: uint,
    created-at:   uint
  }
)

;; Track owner lock count
(define-map owner-lock-count principal uint)

;; Governance proposals
(define-map proposals
  uint  ;; proposal-id
  {
    proposer:      principal,
    title:         (string-ascii 64),
    description:   (string-ascii 256),
    created-at:    uint,
    voting-ends:   uint,
    execute-after: uint,
    votes-for:     uint,
    votes-against: uint,
    executed:      bool,
    cancelled:     bool
  }
)

;; Track whether a principal has voted on a proposal
(define-map has-voted
  { proposal-id: uint, voter: principal }
  { vote-for: bool, power-used: uint }
)

;; Whitelist of addresses allowed to create proposals
(define-map proposer-whitelist principal bool)

;; ---------------------------------------------------------------------------
;; Read-Only Functions
;; ---------------------------------------------------------------------------

(define-read-only (get-pool-info)
  {
    initialized:   (var-get pool-initialized),
    gov-reserve:   (var-get pool-gov-reserve),
    stx-reserve:   (var-get pool-stx-reserve),
    lp-supply:     (var-get pool-lp-supply),
    fee-accum-gov: (var-get pool-fee-accum-gov),
    fee-accum-stx: (var-get pool-fee-accum-stx)
  }
)

(define-read-only (get-lp-balance (who principal))
  (ft-get-balance vliq-lp who)
)

(define-read-only (get-gov-balance (who principal))
  (ft-get-balance vliq-gov who)
)

(define-read-only (get-proposal (id uint))
  (map-get? proposals id)
)

(define-read-only (get-lock (id uint))
  (map-get? vote-locks id)
)

(define-read-only (get-vote-record (proposal-id uint) (voter principal))
  (map-get? has-voted { proposal-id: proposal-id, voter: voter })
)

(define-read-only (get-total-vote-power)
  (var-get total-vote-power)
)

(define-read-only (is-proposer (who principal))
  (default-to false (map-get? proposer-whitelist who))
)

;; Compute AMM output amount for a given input using constant-product formula:
;;   out = (reserve-out * amount-in-after-fee) / (reserve-in + amount-in-after-fee)
(define-read-only (get-swap-output
    (amount-in   uint)
    (reserve-in  uint)
    (reserve-out uint))
  (let (
    (amount-in-with-fee (/ (* amount-in (- FEE-DENOM FEE-BPS)) FEE-DENOM))
    (numerator          (* amount-in-with-fee reserve-out))
    (denominator        (+ reserve-in amount-in-with-fee))
  )
    (if (or (is-eq denominator u0) (is-eq reserve-out u0))
      u0
      (/ numerator denominator)
    )
  )
)

;; Compute how many GOV tokens must be paired with stx-amount for proportional deposit
(define-read-only (get-gov-for-stx (stx-amount uint))
  (let (
    (gov-res (var-get pool-gov-reserve))
    (stx-res (var-get pool-stx-reserve))
  )
    (if (or (is-eq stx-res u0) (is-eq gov-res u0))
      stx-amount
      (/ (* stx-amount gov-res) stx-res)
    )
  )
)

;; Compute voting power for an LP amount locked for lock-blocks blocks
(define-read-only (compute-vote-power (lp-amount uint) (lock-blocks uint))
  (let (
    (mult (if (>= lock-blocks BLOCKS-PER-YEAR)
            LOCK-MULT-1Y
            (if (>= lock-blocks BLOCKS-PER-3M)
              LOCK-MULT-3M
              (if (>= lock-blocks BLOCKS-PER-MONTH)
                LOCK-MULT-1M
                LOCK-MULT-1W
              )
            )
          ))
  )
    (/ (* lp-amount mult) MULT-DENOM)
  )
)

;; Check if a proposal has passed quorum and approval threshold
(define-read-only (proposal-passed? (id uint))
  (match (map-get? proposals id)
    proposal
      (let (
        (total-votes   (+ (get votes-for proposal) (get votes-against proposal)))
        (total-vp      (var-get total-vote-power))
        (quorum-needed (/ (* total-vp QUORUM-BPS) FEE-DENOM))
        (pass-needed   (/ (* total-votes PASS-THRESHOLD-BPS) FEE-DENOM))
      )
        (and
          (>= total-votes quorum-needed)
          (>= (get votes-for proposal) pass-needed)
          (not (get cancelled proposal))
        )
      )
    false
  )
)

;; ---------------------------------------------------------------------------
;; Private Helpers
;; ---------------------------------------------------------------------------

;; Integer square root (Newton's method, fully unrolled - no recursion).
;; isqrt-step performs one Newton iteration; if the estimate would grow, it
;; has already converged and we keep the current value.
(define-private (isqrt-step (x uint) (n uint))
  (let ((nx (/ (+ x (/ n x)) u2)))
    (if (>= nx x) x nx)
  )
)

;; 64 unrolled Newton steps are sufficient for any 128-bit uint.
;; The initial estimate (n+1)/2 is conservative; convergence is guaranteed
;; within ~64 halvings of the relative error.
(define-private (isqrt (n uint))
  (if (is-eq n u0)
    u0
    (let (
      (x0  (/ (+ n u1) u2))
      (x1  (isqrt-step x0  n))
      (x2  (isqrt-step x1  n))
      (x3  (isqrt-step x2  n))
      (x4  (isqrt-step x3  n))
      (x5  (isqrt-step x4  n))
      (x6  (isqrt-step x5  n))
      (x7  (isqrt-step x6  n))
      (x8  (isqrt-step x7  n))
      (x9  (isqrt-step x8  n))
      (x10 (isqrt-step x9  n))
      (x11 (isqrt-step x10 n))
      (x12 (isqrt-step x11 n))
      (x13 (isqrt-step x12 n))
      (x14 (isqrt-step x13 n))
      (x15 (isqrt-step x14 n))
      (x16 (isqrt-step x15 n))
      (x17 (isqrt-step x16 n))
      (x18 (isqrt-step x17 n))
      (x19 (isqrt-step x18 n))
      (x20 (isqrt-step x19 n))
      (x21 (isqrt-step x20 n))
      (x22 (isqrt-step x21 n))
      (x23 (isqrt-step x22 n))
      (x24 (isqrt-step x23 n))
      (x25 (isqrt-step x24 n))
      (x26 (isqrt-step x25 n))
      (x27 (isqrt-step x26 n))
      (x28 (isqrt-step x27 n))
      (x29 (isqrt-step x28 n))
      (x30 (isqrt-step x29 n))
      (x31 (isqrt-step x30 n))
      (x32 (isqrt-step x31 n))
      (x33 (isqrt-step x32 n))
      (x34 (isqrt-step x33 n))
      (x35 (isqrt-step x34 n))
      (x36 (isqrt-step x35 n))
      (x37 (isqrt-step x36 n))
      (x38 (isqrt-step x37 n))
      (x39 (isqrt-step x38 n))
      (x40 (isqrt-step x39 n))
      (x41 (isqrt-step x40 n))
      (x42 (isqrt-step x41 n))
      (x43 (isqrt-step x42 n))
      (x44 (isqrt-step x43 n))
      (x45 (isqrt-step x44 n))
      (x46 (isqrt-step x45 n))
      (x47 (isqrt-step x46 n))
      (x48 (isqrt-step x47 n))
      (x49 (isqrt-step x48 n))
      (x50 (isqrt-step x49 n))
      (x51 (isqrt-step x50 n))
      (x52 (isqrt-step x51 n))
      (x53 (isqrt-step x52 n))
      (x54 (isqrt-step x53 n))
      (x55 (isqrt-step x54 n))
      (x56 (isqrt-step x55 n))
      (x57 (isqrt-step x56 n))
      (x58 (isqrt-step x57 n))
      (x59 (isqrt-step x58 n))
      (x60 (isqrt-step x59 n))
      (x61 (isqrt-step x60 n))
      (x62 (isqrt-step x61 n))
      (x63 (isqrt-step x62 n))
      (x64 (isqrt-step x63 n))
    )
      x64
    )
  )
)

(define-private (mint-gov (amount uint) (recipient principal))
  (ft-mint? vliq-gov amount recipient)
)

(define-private (burn-gov (amount uint) (owner principal))
  (ft-burn? vliq-gov amount owner)
)

(define-private (mint-lp (amount uint) (recipient principal))
  (begin
    (var-set pool-lp-supply (+ (var-get pool-lp-supply) amount))
    (ft-mint? vliq-lp amount recipient)
  )
)

(define-private (burn-lp (amount uint) (owner principal))
  (begin
    (asserts! (>= (var-get pool-lp-supply) amount) ERR-ZERO-LIQUIDITY)
    (var-set pool-lp-supply (- (var-get pool-lp-supply) amount))
    (ft-burn? vliq-lp amount owner)
  )
)

;; ---------------------------------------------------------------------------
;; Pool Initialization
;; ---------------------------------------------------------------------------

;; Seed the AMM with initial GOV + STX liquidity.
;; gov-amount: micro-GOV to deposit
;; stx-amount: micro-STX to deposit
(define-public (initialize-pool (gov-amount uint) (stx-amount uint))
  (begin
    (asserts! (not (var-get pool-initialized)) ERR-POOL-ALREADY-EXISTS)
    (asserts! (> gov-amount u0) ERR-ZERO-AMOUNT)
    (asserts! (> stx-amount u0) ERR-ZERO-AMOUNT)

    ;; Pull STX from sender into contract
    (try! (stx-transfer? stx-amount tx-sender (as-contract tx-sender)))

    ;; Mint synthetic GOV tokens representing deposited governance tokens
    (try! (mint-gov gov-amount tx-sender))

    ;; Set reserves
    (var-set pool-gov-reserve gov-amount)
    (var-set pool-stx-reserve stx-amount)

    ;; Initial LP supply = geometric mean of reserves
    (let ((initial-lp (isqrt (* gov-amount stx-amount))))
      (asserts! (> initial-lp u0) ERR-ZERO-LIQUIDITY)
      (try! (mint-lp initial-lp tx-sender))
    )

    (var-set pool-initialized true)

    ;; Bootstrap: add deployer to proposer whitelist
    (map-set proposer-whitelist tx-sender true)

    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Add Liquidity
;; ---------------------------------------------------------------------------

;; Deposit proportional GOV + STX and receive LP tokens.
;; gov-amount: max GOV willing to deposit
;; stx-amount: STX to deposit (drives the ratio calculation)
;; min-lp:     minimum LP tokens to accept (slippage guard)
(define-public (add-liquidity
    (gov-amount uint)
    (stx-amount uint)
    (min-lp     uint))
  (let (
    (gov-res    (var-get pool-gov-reserve))
    (stx-res    (var-get pool-stx-reserve))
    (lp-supply  (var-get pool-lp-supply))
    (gov-needed (if (is-eq stx-res u0)
                  gov-amount
                  (/ (* stx-amount gov-res) stx-res)))
  )
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-FOUND)
    (asserts! (> stx-amount u0)          ERR-ZERO-AMOUNT)
    (asserts! (>= gov-amount gov-needed) ERR-INSUFFICIENT-FUNDS)

    (let (
      (lp-to-mint (if (is-eq lp-supply u0)
                    (isqrt (* gov-needed stx-amount))
                    (/ (* stx-amount lp-supply) stx-res)))
    )
      (asserts! (>= lp-to-mint min-lp) ERR-SLIPPAGE-TOO-HIGH)
      (asserts! (> lp-to-mint u0)      ERR-ZERO-LIQUIDITY)

      (try! (stx-transfer? stx-amount tx-sender (as-contract tx-sender)))
      (try! (mint-gov gov-needed tx-sender))

      (var-set pool-gov-reserve (+ gov-res gov-needed))
      (var-set pool-stx-reserve (+ stx-res stx-amount))

      (try! (mint-lp lp-to-mint tx-sender))

      (ok lp-to-mint)
    )
  )
)

;; ---------------------------------------------------------------------------
;; Remove Liquidity
;; ---------------------------------------------------------------------------

;; Burn LP tokens and withdraw proportional GOV + STX.
;; lp-amount: LP tokens to burn
;; min-gov:   minimum GOV to receive
;; min-stx:   minimum STX to receive
(define-public (remove-liquidity
    (lp-amount uint)
    (min-gov   uint)
    (min-stx   uint))
  (let (
    (gov-res   (var-get pool-gov-reserve))
    (stx-res   (var-get pool-stx-reserve))
    (lp-supply (var-get pool-lp-supply))
  )
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-FOUND)
    (asserts! (> lp-amount u0)           ERR-ZERO-AMOUNT)
    (asserts! (> lp-supply u0)           ERR-ZERO-LIQUIDITY)
    (asserts! (>= (ft-get-balance vliq-lp tx-sender) lp-amount) ERR-INSUFFICIENT-LP)

    (let (
      (gov-out (/ (* lp-amount gov-res) lp-supply))
      (stx-out (/ (* lp-amount stx-res) lp-supply))
    )
      (asserts! (>= gov-out min-gov) ERR-SLIPPAGE-TOO-HIGH)
      (asserts! (>= stx-out min-stx) ERR-SLIPPAGE-TOO-HIGH)
      (asserts! (> gov-out u0)       ERR-ZERO-AMOUNT)
      (asserts! (> stx-out u0)       ERR-ZERO-AMOUNT)

      (try! (burn-lp lp-amount tx-sender))
      (try! (burn-gov gov-out tx-sender))

      (var-set pool-gov-reserve (- gov-res gov-out))
      (var-set pool-stx-reserve (- stx-res stx-out))

      (try! (as-contract (stx-transfer? stx-out tx-sender tx-sender)))

      (ok { gov-out: gov-out, stx-out: stx-out })
    )
  )
)

;; ---------------------------------------------------------------------------
;; Swaps
;; ---------------------------------------------------------------------------

;; Sell STX, receive GOV tokens.
;; stx-in:  micro-STX to sell
;; min-gov: minimum GOV to accept
(define-public (swap-stx-for-gov (stx-in uint) (min-gov uint))
  (let (
    (gov-res (var-get pool-gov-reserve))
    (stx-res (var-get pool-stx-reserve))
  )
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-FOUND)
    (asserts! (> stx-in u0)              ERR-ZERO-AMOUNT)
    (asserts! (> gov-res u0)             ERR-ZERO-LIQUIDITY)

    (let (
      (gov-out (get-swap-output stx-in stx-res gov-res))
      (fee-stx (/ (* stx-in FEE-BPS) FEE-DENOM))
    )
      (asserts! (>= gov-out min-gov) ERR-SLIPPAGE-TOO-HIGH)
      (asserts! (> gov-out u0)       ERR-ZERO-AMOUNT)

      (try! (stx-transfer? stx-in tx-sender (as-contract tx-sender)))

      (var-set pool-stx-reserve (+ stx-res stx-in))
      (var-set pool-gov-reserve (- gov-res gov-out))
      (var-set pool-fee-accum-stx (+ (var-get pool-fee-accum-stx) fee-stx))

      (try! (mint-gov gov-out tx-sender))

      (ok gov-out)
    )
  )
)

;; Sell GOV tokens, receive STX.
;; gov-in:  micro-GOV to sell
;; min-stx: minimum STX to accept
(define-public (swap-gov-for-stx (gov-in uint) (min-stx uint))
  (let (
    (gov-res (var-get pool-gov-reserve))
    (stx-res (var-get pool-stx-reserve))
  )
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-FOUND)
    (asserts! (> gov-in u0)              ERR-ZERO-AMOUNT)
    (asserts! (> stx-res u0)             ERR-ZERO-LIQUIDITY)

    (let (
      (stx-out (get-swap-output gov-in gov-res stx-res))
      (fee-gov (/ (* gov-in FEE-BPS) FEE-DENOM))
    )
      (asserts! (>= stx-out min-stx) ERR-SLIPPAGE-TOO-HIGH)
      (asserts! (> stx-out u0)       ERR-ZERO-AMOUNT)

      (try! (burn-gov gov-in tx-sender))

      (var-set pool-gov-reserve (+ gov-res gov-in))
      (var-set pool-stx-reserve (- stx-res stx-out))
      (var-set pool-fee-accum-gov (+ (var-get pool-fee-accum-gov) fee-gov))

      (try! (as-contract (stx-transfer? stx-out tx-sender tx-sender)))

      (ok stx-out)
    )
  )
)

;; ---------------------------------------------------------------------------
;; Voting Power - Lock LP Tokens
;; ---------------------------------------------------------------------------

;; Lock LP tokens to obtain time-weighted voting power.
;; lp-amount:   LP tokens to lock (transferred to contract escrow)
;; lock-blocks: lock duration in blocks (minimum BLOCKS-PER-WEEK)
(define-public (lock-for-voting (lp-amount uint) (lock-blocks uint))
  (let (
    (lock-id      (var-get next-lock-id))
    (unlock-block (+ stacks-block-height lock-blocks))
    (vote-power   (compute-vote-power lp-amount lock-blocks))
  )
    (asserts! (var-get pool-initialized)            ERR-POOL-NOT-FOUND)
    (asserts! (> lp-amount u0)                      ERR-ZERO-AMOUNT)
    (asserts! (>= lock-blocks BLOCKS-PER-WEEK)      ERR-INVALID-LOCK-DURATION)
    (asserts! (>= (ft-get-balance vliq-lp tx-sender) lp-amount) ERR-INSUFFICIENT-LP)

    ;; Escrow LP tokens into contract
    (try! (ft-transfer? vliq-lp lp-amount tx-sender (as-contract tx-sender)))

    (map-set vote-locks lock-id
      {
        owner:        tx-sender,
        lp-amount:    lp-amount,
        vote-power:   vote-power,
        unlock-block: unlock-block,
        created-at:   stacks-block-height
      }
    )

    (map-set owner-lock-count tx-sender
      (+ (default-to u0 (map-get? owner-lock-count tx-sender)) u1)
    )

    (var-set total-vote-power (+ (var-get total-vote-power) vote-power))
    (var-set next-lock-id (+ lock-id u1))

    (ok { lock-id: lock-id, vote-power: vote-power, unlock-block: unlock-block })
  )
)

;; Release escrowed LP tokens from an expired lock.
;; lock-id: the lock to release
(define-public (unlock-lp (lock-id uint))
  (match (map-get? vote-locks lock-id)
    lock
      (begin
        (asserts! (is-eq (get owner lock) tx-sender)              ERR-NOT-AUTHORIZED)
        (asserts! (>= stacks-block-height (get unlock-block lock)) ERR-LOCK-STILL-ACTIVE)

        ;; Return escrowed LP tokens to owner
        (try! (as-contract (ft-transfer? vliq-lp (get lp-amount lock) tx-sender tx-sender)))

        ;; Deduct voting power from global tally
        (let ((vp (get vote-power lock)))
          (var-set total-vote-power
            (if (>= (var-get total-vote-power) vp)
              (- (var-get total-vote-power) vp)
              u0
            )
          )
        )

        (map-delete vote-locks lock-id)

        (ok true)
      )
    ERR-LOCK-NOT-FOUND
  )
)

;; ---------------------------------------------------------------------------
;; Governance - Proposals
;; ---------------------------------------------------------------------------

;; Submit a new on-chain governance proposal.
;; Caller must be the contract owner or a whitelisted proposer.
(define-public (create-proposal
    (title       (string-ascii 64))
    (description (string-ascii 256)))
  (let (
    (pid         (var-get next-proposal-id))
    (voting-ends (+ stacks-block-height VOTING-PERIOD))
    (exec-after  (+ voting-ends TIMELOCK-PERIOD))
  )
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-FOUND)
    (asserts!
      (or (is-eq tx-sender CONTRACT-OWNER)
          (default-to false (map-get? proposer-whitelist tx-sender)))
      ERR-NOT-AUTHORIZED
    )

    (map-set proposals pid
      {
        proposer:      tx-sender,
        title:         title,
        description:   description,
        created-at:    stacks-block-height,
        voting-ends:   voting-ends,
        execute-after: exec-after,
        votes-for:     u0,
        votes-against: u0,
        executed:      false,
        cancelled:     false
      }
    )

    (var-set next-proposal-id (+ pid u1))

    (ok pid)
  )
)

;; Cast a FOR or AGAINST vote on an active proposal using a vote lock.
;; proposal-id: target proposal
;; lock-id:     lock whose voting power is being used
;; vote-for:    true = FOR, false = AGAINST
(define-public (cast-vote
    (proposal-id uint)
    (lock-id     uint)
    (vote-for    bool))
  (match (map-get? proposals proposal-id)
    proposal
      (match (map-get? vote-locks lock-id)
        lock
          (begin
            (asserts! (is-eq (get owner lock) tx-sender)               ERR-NOT-AUTHORIZED)
            (asserts! (< stacks-block-height (get voting-ends proposal)) ERR-PROPOSAL-EXPIRED)
            (asserts! (not (get cancelled proposal))                    ERR-PROPOSAL-NOT-ACTIVE)
            (asserts! (is-none (map-get? has-voted
              { proposal-id: proposal-id, voter: tx-sender }))         ERR-ALREADY-VOTED)

            (let ((power (get vote-power lock)))
              (map-set has-voted
                { proposal-id: proposal-id, voter: tx-sender }
                { vote-for: vote-for, power-used: power }
              )

              (if vote-for
                (map-set proposals proposal-id
                  (merge proposal { votes-for: (+ (get votes-for proposal) power) })
                )
                (map-set proposals proposal-id
                  (merge proposal { votes-against: (+ (get votes-against proposal) power) })
                )
              )
            )

            (ok true)
          )
        ERR-LOCK-NOT-FOUND
      )
    ERR-INVALID-PROPOSAL
  )
)

;; Execute a passed proposal after its timelock has elapsed.
;; This records on-chain execution; integrations hook here to trigger actions.
(define-public (execute-proposal (proposal-id uint))
  (match (map-get? proposals proposal-id)
    proposal
      (begin
        (asserts! (not (get executed proposal))                          ERR-PROPOSAL-ALREADY-EXEC)
        (asserts! (not (get cancelled proposal))                         ERR-PROPOSAL-NOT-ACTIVE)
        (asserts! (>= stacks-block-height (get execute-after proposal))  ERR-PROPOSAL-NOT-ACTIVE)
        (asserts! (proposal-passed? proposal-id)                         ERR-PROPOSAL-NOT-PASSED)

        (map-set proposals proposal-id
          (merge proposal { executed: true })
        )

        (ok true)
      )
    ERR-INVALID-PROPOSAL
  )
)

;; Cancel a proposal before it executes.
;; Only the original proposer or contract owner may cancel.
(define-public (cancel-proposal (proposal-id uint))
  (match (map-get? proposals proposal-id)
    proposal
      (begin
        (asserts!
          (or (is-eq tx-sender CONTRACT-OWNER)
              (is-eq tx-sender (get proposer proposal)))
          ERR-NOT-AUTHORIZED
        )
        (asserts! (not (get executed proposal))  ERR-PROPOSAL-ALREADY-EXEC)
        (asserts! (not (get cancelled proposal)) ERR-PROPOSAL-NOT-ACTIVE)

        (map-set proposals proposal-id
          (merge proposal { cancelled: true })
        )

        (ok true)
      )
    ERR-INVALID-PROPOSAL
  )
)

;; ---------------------------------------------------------------------------
;; Admin Functions
;; ---------------------------------------------------------------------------

;; Grant proposal creation rights to an address
(define-public (add-proposer (who principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set proposer-whitelist who true)
    (ok true)
  )
)

;; Revoke proposal creation rights from an address
(define-public (remove-proposer (who principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-delete proposer-whitelist who)
    (ok true)
  )
)

;; Sweep accumulated swap fees to the contract owner
(define-public (claim-fees)
  (let (
    (fee-gov (var-get pool-fee-accum-gov))
    (fee-stx (var-get pool-fee-accum-stx))
  )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)

    (var-set pool-fee-accum-gov u0)
    (var-set pool-fee-accum-stx u0)

    (if (> fee-stx u0)
      (try! (as-contract (stx-transfer? fee-stx tx-sender tx-sender)))
      true
    )

    (if (> fee-gov u0)
      (try! (mint-gov fee-gov CONTRACT-OWNER))
      true
    )

    (ok { fee-gov: fee-gov, fee-stx: fee-stx })
  )
)

;; ---------------------------------------------------------------------------
;; Token Transfer Forwarding (SIP-010 pattern)
;; ---------------------------------------------------------------------------

(define-public (transfer-lp
    (amount uint)
    (from   principal)
    (to     principal)
    (memo   (optional (buff 34))))
  (begin
    (asserts! (is-eq from tx-sender) ERR-NOT-AUTHORIZED)
    (ft-transfer? vliq-lp amount from to)
  )
)

(define-public (transfer-gov
    (amount uint)
    (from   principal)
    (to     principal)
    (memo   (optional (buff 34))))
  (begin
    (asserts! (is-eq from tx-sender) ERR-NOT-AUTHORIZED)
    (ft-transfer? vliq-gov amount from to)
  )
)

;; ---------------------------------------------------------------------------
;; SIP-010 Read-Only Metadata - vliq-lp
;; ---------------------------------------------------------------------------

(define-read-only (get-lp-name)         (ok "VoteLiq LP Token"))
(define-read-only (get-lp-symbol)       (ok "vLIQ-LP"))
(define-read-only (get-lp-decimals)     (ok u6))
(define-read-only (get-lp-total-supply) (ok (var-get pool-lp-supply)))
(define-read-only (get-lp-token-uri)    (ok none))

;; ---------------------------------------------------------------------------
;; SIP-010 Read-Only Metadata - vliq-gov
;; ---------------------------------------------------------------------------

(define-read-only (get-gov-name)         (ok "VoteLiq Governance Token"))
(define-read-only (get-gov-symbol)       (ok "vLIQ-GOV"))
(define-read-only (get-gov-decimals)     (ok u6))
(define-read-only (get-gov-total-supply) (ok (ft-get-supply vliq-gov)))
(define-read-only (get-gov-token-uri)    (ok none))
