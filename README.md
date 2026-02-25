# VoteLiq

AMM pool for Bitcoin governance token liquidity. VoteLiq enables synthetic voting-power derivatives for on-chain governance participation via GOV/STX pairs on the Stacks blockchain.

---

## Overview

VoteLiq combines a constant-product automated market maker (x * y = k) with an on-chain governance system. Liquidity providers deposit GOV and STX tokens, receive LP tokens proportional to their share, and can lock those LP tokens to gain time-weighted voting power. Swap fees accrue to the pool and are claimable by the contract owner.

---

## Features

- **Constant-product AMM** — GOV/STX trading pairs with a 0.30% swap fee
- **LP tokens** — Providers receive `vLIQ-LP` tokens representing their pool share
- **Voting power locks** — LP tokens can be escrowed for a fixed duration to earn multiplied voting power
- **Time-weighted multipliers** — Longer lock periods grant up to 3x voting power
- **On-chain governance** — Whitelisted proposers submit proposals; LP lockers vote FOR or AGAINST
- **Timelock execution** — Passed proposals are subject to a 2-day delay before execution
- **Fee accrual** — Swap fees accumulate on-chain and are swept by the contract owner via `claim-fees`
- **SIP-010 compatible tokens** — Both `vLIQ-LP` and `vLIQ-GOV` expose standard fungible token metadata

---

## Token Summary

| Token | Symbol | Decimals | Description |
|---|---|---|---|
| VoteLiq LP Token | vLIQ-LP | 6 | Pool share token minted on liquidity deposit |
| VoteLiq Governance Token | vLIQ-GOV | 6 | Synthetic governance token held in the pool |

---

## Voting Power Multipliers

Lock duration is measured in Stacks blocks. Multipliers are applied to the LP amount to compute voting power.

| Duration | Blocks | Multiplier |
|---|---|---|
| 1 week | 1,008 | 1.00x |
| 1 month | 4,320 | 1.25x |
| 3 months | 12,960 | 1.75x |
| 1 year | 52,560 | 3.00x |

---

## Governance Parameters

| Parameter | Value | Description |
|---|---|---|
| Voting period | 14,400 blocks (~10 days) | Window during which votes are accepted |
| Timelock period | 2,880 blocks (~2 days) | Delay between vote close and execution |
| Quorum | 10% of total voting power | Minimum participation required for validity |
| Pass threshold | 51% of cast votes | Minimum FOR share required to pass |

---

## Contract Functions

### Pool Initialization

#### `initialize-pool`
```
(initialize-pool (gov-amount uint) (stx-amount uint))
```
Seeds the AMM with the initial GOV and STX reserves. Sets the LP supply using the geometric mean of the two reserves. Adds the deployer to the proposer whitelist. Can only be called once.

| Parameter | Type | Description |
|---|---|---|
| gov-amount | uint | Micro-GOV tokens to deposit as initial reserve |
| stx-amount | uint | Micro-STX to deposit as initial reserve |

---

### Liquidity

#### `add-liquidity`
```
(add-liquidity (gov-amount uint) (stx-amount uint) (min-lp uint))
```
Deposits GOV and STX proportional to the current pool ratio. Mints `vLIQ-LP` tokens to the caller. The `gov-amount` parameter sets the maximum GOV willing to deposit; the actual amount consumed is calculated from `stx-amount` against the current ratio.

| Parameter | Type | Description |
|---|---|---|
| gov-amount | uint | Maximum micro-GOV to deposit |
| stx-amount | uint | Micro-STX to deposit |
| min-lp | uint | Minimum LP tokens to accept (slippage guard) |

Returns: `(ok uint)` — LP tokens minted.

---

#### `remove-liquidity`
```
(remove-liquidity (lp-amount uint) (min-gov uint) (min-stx uint))
```
Burns LP tokens and returns the caller's proportional share of GOV and STX reserves.

| Parameter | Type | Description |
|---|---|---|
| lp-amount | uint | LP tokens to burn |
| min-gov | uint | Minimum GOV to receive (slippage guard) |
| min-stx | uint | Minimum STX to receive (slippage guard) |

Returns: `(ok { gov-out: uint, stx-out: uint })`.

---

### Swaps

#### `swap-stx-for-gov`
```
(swap-stx-for-gov (stx-in uint) (min-gov uint))
```
Sells STX into the pool and receives GOV tokens. Applies a 0.30% fee on the input.

| Parameter | Type | Description |
|---|---|---|
| stx-in | uint | Micro-STX to sell |
| min-gov | uint | Minimum GOV to accept (slippage guard) |

Returns: `(ok uint)` — GOV tokens received.

---

#### `swap-gov-for-stx`
```
(swap-gov-for-stx (gov-in uint) (min-stx uint))
```
Sells GOV tokens into the pool and receives STX. Applies a 0.30% fee on the input.

| Parameter | Type | Description |
|---|---|---|
| gov-in | uint | Micro-GOV to sell |
| min-stx | uint | Minimum STX to accept (slippage guard) |

Returns: `(ok uint)` — Micro-STX received.

---

### Voting Power

#### `lock-for-voting`
```
(lock-for-voting (lp-amount uint) (lock-blocks uint))
```
Escrows LP tokens into the contract for a specified number of blocks and mints time-weighted voting power. Minimum lock duration is one week (1,008 blocks).

| Parameter | Type | Description |
|---|---|---|
| lp-amount | uint | LP tokens to lock |
| lock-blocks | uint | Lock duration in blocks (minimum 1,008) |

Returns: `(ok { lock-id: uint, vote-power: uint, unlock-block: uint })`.

---

#### `unlock-lp`
```
(unlock-lp (lock-id uint))
```
Releases escrowed LP tokens back to the caller once the lock has expired. Deducts the lock's voting power from the global tally and deletes the lock record.

| Parameter | Type | Description |
|---|---|---|
| lock-id | uint | Identifier of the lock to release |

Returns: `(ok true)`.

---

### Governance

#### `create-proposal`
```
(create-proposal (title (string-ascii 64)) (description (string-ascii 256)))
```
Submits a new on-chain governance proposal. Caller must be the contract owner or a whitelisted proposer. Voting opens immediately and closes after 14,400 blocks. Execution becomes available 2,880 blocks after voting closes.

| Parameter | Type | Description |
|---|---|---|
| title | string-ascii 64 | Short proposal title |
| description | string-ascii 256 | Proposal description |

Returns: `(ok uint)` — New proposal ID.

---

#### `cast-vote`
```
(cast-vote (proposal-id uint) (lock-id uint) (vote-for bool))
```
Casts a vote on an active proposal using the voting power of a lock owned by the caller. Each principal may vote once per proposal.

| Parameter | Type | Description |
|---|---|---|
| proposal-id | uint | Target proposal |
| lock-id | uint | Lock whose voting power is used |
| vote-for | bool | `true` for FOR, `false` for AGAINST |

Returns: `(ok true)`.

---

#### `execute-proposal`
```
(execute-proposal (proposal-id uint))
```
Marks a passed proposal as executed after its timelock has elapsed. The proposal must have met quorum and the 51% approval threshold. Integrations hook into this function to trigger downstream actions.

| Parameter | Type | Description |
|---|---|---|
| proposal-id | uint | Proposal to execute |

Returns: `(ok true)`.

---

#### `cancel-proposal`
```
(cancel-proposal (proposal-id uint))
```
Cancels a proposal before it executes. Only the original proposer or the contract owner may cancel.

| Parameter | Type | Description |
|---|---|---|
| proposal-id | uint | Proposal to cancel |

Returns: `(ok true)`.

---

### Admin

#### `add-proposer`
```
(add-proposer (who principal))
```
Grants proposal creation rights to the given principal. Restricted to the contract owner.

---

#### `remove-proposer`
```
(remove-proposer (who principal))
```
Revokes proposal creation rights from the given principal. Restricted to the contract owner.

---

#### `claim-fees`
```
(claim-fees)
```
Transfers all accumulated swap fees (both GOV and STX) to the contract owner and resets fee accumulators to zero. Restricted to the contract owner.

Returns: `(ok { fee-gov: uint, fee-stx: uint })`.

---

### Token Transfers

#### `transfer-lp`
```
(transfer-lp (amount uint) (from principal) (to principal) (memo (optional (buff 34))))
```
Transfers `vLIQ-LP` tokens. Caller must be the `from` principal.

---

#### `transfer-gov`
```
(transfer-gov (amount uint) (from principal) (to principal) (memo (optional (buff 34))))
```
Transfers `vLIQ-GOV` tokens. Caller must be the `from` principal.

---

### Read-Only Functions

| Function | Returns | Description |
|---|---|---|
| `get-pool-info` | Pool state tuple | Reserves, LP supply, fee accumulators, init flag |
| `get-lp-balance (who)` | uint | vLIQ-LP balance of a principal |
| `get-gov-balance (who)` | uint | vLIQ-GOV balance of a principal |
| `get-proposal (id)` | optional tuple | Full proposal record |
| `get-lock (id)` | optional tuple | Full lock record |
| `get-vote-record (proposal-id, voter)` | optional tuple | Vote cast by a principal |
| `get-total-vote-power` | uint | Sum of all active locked voting power |
| `is-proposer (who)` | bool | Whether a principal is whitelisted to propose |
| `get-swap-output (amount-in, reserve-in, reserve-out)` | uint | AMM output for a given input |
| `get-gov-for-stx (stx-amount)` | uint | GOV required to match a given STX deposit |
| `compute-vote-power (lp-amount, lock-blocks)` | uint | Voting power for an LP amount and lock duration |
| `proposal-passed? (id)` | bool | Whether a proposal has met quorum and approval threshold |

---

## Error Codes

| Code | Constant | Condition |
|---|---|---|
| u100 | ERR-NOT-AUTHORIZED | Caller lacks permission |
| u101 | ERR-POOL-ALREADY-EXISTS | Pool already initialized |
| u102 | ERR-POOL-NOT-FOUND | Pool not yet initialized |
| u103 | ERR-INSUFFICIENT-FUNDS | Insufficient token balance for deposit |
| u104 | ERR-SLIPPAGE-TOO-HIGH | Output below minimum threshold |
| u105 | ERR-ZERO-AMOUNT | Amount parameter is zero |
| u106 | ERR-ZERO-LIQUIDITY | Pool or LP supply is zero |
| u107 | ERR-INVALID-PROPOSAL | Proposal ID does not exist |
| u108 | ERR-PROPOSAL-EXPIRED | Voting period has ended |
| u109 | ERR-ALREADY-VOTED | Principal has already voted on this proposal |
| u110 | ERR-PROPOSAL-NOT-ACTIVE | Proposal is cancelled or not yet executable |
| u111 | ERR-PROPOSAL-NOT-PASSED | Proposal did not meet quorum or approval threshold |
| u112 | ERR-PROPOSAL-ALREADY-EXEC | Proposal has already been executed |
| u113 | ERR-LOCK-NOT-FOUND | Lock ID does not exist |
| u114 | ERR-LOCK-STILL-ACTIVE | Lock has not yet reached its unlock block |
| u115 | ERR-INVALID-LOCK-DURATION | Lock duration is below the minimum (1 week) |
| u116 | ERR-INSUFFICIENT-LP | Caller does not hold enough LP tokens |
| u117 | ERR-OVERFLOW | Arithmetic overflow |
| u118 | ERR-INVALID-PARAM | Invalid input parameter |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.x or later
- Node.js 18+ (optional, for test scripts)

### Setup

```bash
git clone https://github.com/your-org/voteliq
cd voteliq
clarinet check
```

This runs the Clarity type checker and linter against the contract source.

### Run Tests

```bash
clarinet test
```

Unit tests are located in the `tests/` directory. Clarinet executes them using the Deno runtime.

### Console (REPL)

```bash
clarinet console
```

Opens an interactive Clarity REPL with the contract pre-loaded. Useful for manually calling functions during development.

---

## Deployment

### Local Devnet

Start a local Stacks devnet with the contract automatically deployed:

```bash
clarinet integrate
```

The contract will be deployed to the address configured in `Clarinet.toml` under `[contracts.voteliq]`.

### Testnet

1. Configure your deployer wallet in `settings/Testnet.toml`.
2. Fund the deployer address with testnet STX from the [Stacks faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).
3. Deploy using the Stacks CLI:

```bash
stx deploy_contract voteliq contracts/voteliq.clar \
  --testnet \
  --fee 10000 \
  --nonce <nonce> \
  -t https://api.testnet.hiro.so \
  -k <private-key>
```

### Mainnet

1. Audit the contract thoroughly before mainnet deployment.
2. Configure your deployer wallet in `settings/Mainnet.toml`.
3. Deploy using the Stacks CLI targeting mainnet:

```bash
stx deploy_contract voteliq contracts/voteliq.clar \
  --fee 50000 \
  --nonce <nonce> \
  -t https://api.hiro.so \
  -k <private-key>
```

4. After deployment, call `initialize-pool` with the initial GOV and STX amounts to seed the AMM.

```clarity
(contract-call? .voteliq initialize-pool u1000000000 u500000000)
```

---

## Usage Example

**Initialize the pool**
```clarity
(contract-call? .voteliq initialize-pool u1000000000 u500000000)
```

**Add liquidity**
```clarity
(contract-call? .voteliq add-liquidity u1000000 u500000 u0)
```

**Swap STX for GOV**
```clarity
(contract-call? .voteliq swap-stx-for-gov u100000 u0)
```

**Lock LP tokens for voting (3-month lock)**
```clarity
(contract-call? .voteliq lock-for-voting u500000 u12960)
```

**Create and vote on a proposal**
```clarity
(contract-call? .voteliq create-proposal "Adjust fee to 0.25%" "Proposal to reduce swap fee from 30bps to 25bps.")
(contract-call? .voteliq cast-vote u1 u1 true)
```

**Execute a passed proposal after timelock**
```clarity
(contract-call? .voteliq execute-proposal u1)
```

---

## License

MIT