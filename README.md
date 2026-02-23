# TrusteeRep

A Clarity smart contract for tracking escrow agent reliability on the Stacks blockchain. TrusteeRep maintains composite reputation scores for escrow agents by combining completion rates, dispute fairness outcomes, and time-locked peer review mechanics.

---

## Features

- **Agent Registration** — Escrow agents self-register with a display name and start with a neutral score of 3.00/5.00.
- **Escrow Lifecycle Management** — Open, complete, and cancel escrow jobs with automatic agent stat tracking.
- **Composite Scoring** — Scores are calculated from a weighted combination of completion rate (40%), dispute fairness (30%), and peer ratings (30%), stored as fixed-point integers multiplied by 100 (range: 0–500).
- **Peer Reviews** — Buyers and sellers submit 1–5 star ratings per completed escrow, with a per-reviewer cooldown of ~12 hours between submissions.
- **Dispute System** — Buyers or sellers can raise disputes on open escrows. Approved arbitrators resolve disputes with a ruling and fairness flag.
- **Time-Locked Scores** — Score changes are locked for ~24 hours after any update. Dispute losses extend the lock to ~72 hours.
- **Score Decay** — Inactive agents can have their scores decremented by 5 points per call, floored at the initial score of 3.00.
- **Governance Adjustments** — The contract owner can manually adjust agent scores within the time-lock constraints.

---

## Contract Functions

### Agent Registration

#### `register-agent`
| Parameter | Type | Description |
|---|---|---|
| `display-name` | `string-ascii 64` | Human-readable agent name |

Registers the transaction sender as an escrow agent. Fails if already registered or if the display name is empty. Initializes score to 300 (3.00 x100).

---

#### `set-agent-active`
| Parameter | Type | Description |
|---|---|---|
| `active` | `bool` | New active status |

Toggles the caller's agent profile between active and inactive states.

---

### Arbitrator Management (Owner Only)

#### `add-arbitrator`
| Parameter | Type | Description |
|---|---|---|
| `arbitrator` | `principal` | Principal to approve as arbitrator |

Approves a principal to resolve disputes. Restricted to the contract owner.

---

#### `remove-arbitrator`
| Parameter | Type | Description |
|---|---|---|
| `arbitrator` | `principal` | Principal to remove |

Revokes arbitrator status. Restricted to the contract owner.

---

### Escrow Lifecycle

#### `open-escrow`
| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Registered escrow agent |
| `seller` | `principal` | Seller in the transaction |
| `amount` | `uint` | Amount in micro-STX |

Opens a new escrow job. The caller becomes the buyer. Increments the agent's total escrow counter and returns the new escrow ID.

---

#### `complete-escrow`
| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to complete |

Marks an open escrow as completed and updates the agent's completion count. Triggers a score recalculation. Callable by the buyer or agent.

---

#### `cancel-escrow`
| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to cancel |

Marks an open escrow as cancelled and increments the agent's cancellation count. Callable by the buyer or agent.

---

### Peer Reviews

#### `submit-review`
| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the completed escrow |
| `rating` | `uint` | Star rating from 1 to 5 |

Submits a peer rating for the agent on a completed escrow. Only the buyer or seller of that escrow may review. Enforces one review per reviewer per escrow and a cooldown of 72 blocks (~12 hours) between reviews from the same principal. Triggers a composite score recalculation.

---

### Dispute System

#### `open-dispute`
| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the open escrow |

Opens a dispute on an active escrow. Only the buyer or seller may raise a dispute. Marks the escrow as disputed, increments the agent's disputed counter, and indexes the dispute under the agent. Returns the new dispute ID.

---

#### `resolve-dispute`
| Parameter | Type | Description |
|---|---|---|
| `dispute-id` | `uint` | ID of the dispute to resolve |
| `ruling` | `string-ascii 16` | One of `"buyer"`, `"seller"`, or `"agent"` |
| `fair` | `bool` | Whether the arbitrator considers the ruling procedurally fair |

Resolves a dispute. Restricted to approved arbitrators. If the ruling is against the agent, `disputes-lost` is incremented and the score lock is extended to 3x the normal lock period (~72 hours). If the ruling favors the agent, `disputes-won` is incremented and the normal lock period (~24 hours) applies. Marks the underlying escrow as completed.

---

### Time-Locked Score Mechanics

#### `adjust-score`
| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Agent whose score to adjust |
| `delta-up` | `uint` | Amount to add (applied first) |
| `delta-down` | `uint` | Amount to subtract (applied after delta-up) |

Manual score adjustment for governance and appeals. Restricted to the contract owner. Fails if the score is currently locked. Locks the score for `SCORE-LOCK-BLOCKS` after adjustment. Returns the new clamped score.

---

#### `apply-decay`
| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Agent to apply decay to |

Reduces an agent's score by 5 points (x100), floored at the initial score of 300. Fails if the score is currently locked. Locks the score for `SCORE-LOCK-BLOCKS` after each application.

---

### Read-Only Queries

| Function | Parameters | Returns |
|---|---|---|
| `get-agent` | `agent: principal` | Full agent profile record or `none` |
| `get-score` | `agent: principal` | Composite score (x100, 0–500) or `none` |
| `get-completion-rate` | `agent: principal` | Completion rate in basis points (0–10000) or `none` |
| `get-dispute-fairness` | `agent: principal` | Dispute win rate in basis points (0–10000) or `none` |
| `get-average-rating` | `agent: principal` | Average peer rating (x100, 100–500) or `none` |
| `is-score-locked` | `agent: principal` | `true` if score is currently locked |
| `score-unlocks-at` | `agent: principal` | Block height when the score lock expires |
| `get-escrow` | `escrow-id: uint` | Full escrow record or `none` |
| `get-dispute` | `dispute-id: uint` | Full dispute record or `none` |
| `get-review` | `escrow-id: uint, reviewer: principal` | Peer review record or `none` |
| `get-agent-dispute-count` | `agent: principal` | Number of disputes indexed under agent |
| `get-agent-dispute-at` | `agent: principal, index: uint` | Dispute ID at the given index |
| `get-escrow-nonce` | — | Latest escrow ID |
| `get-dispute-nonce` | — | Latest dispute ID |
| `check-arbitrator` | `who: principal` | `true` if principal is an active arbitrator |

---

## Score Calculation

The composite score is a weighted average of three components, each mapped to the range 0–500: