# Architecture — DormantLiquidityHook + Reactive Network automation

Status: **prototype, testnet-only, not audited, nothing in this document is deployed
yet.** The hook and the Reactive integration compile and pass local Foundry tests
(mock Reactive system contract). A live Lasna ↔ testnet loop is a grant milestone,
not a done claim.

## Components

| Component | Chain | Role |
|---|---|---|
| `DormantLiquidityHook` (`src/`) | Destination (Uniswap v4 chain) | Proof-of-life registry + succession. Minimal hook permissions (`0x1540`), no return-delta, cannot block exits or take fees. |
| `DormantLiquidityReactive` (`reactive/src/`) | Reactive Lasna (5318007) | RSC: subscribes to hook events + Cron100, mirrors claimable-at per position, requests callbacks. |
| `DormantHookCallbackReceiver` (`reactive/src/`) | Destination | Authenticated callback entry point; forwards `markDormant` / signed heartbeat to the hook; pays callback debt from a capped balance. |

```mermaid
flowchart LR
    subgraph DEST["Destination testnet (Base / Ethereum / Unichain Sepolia)"]
        HOOK["DormantLiquidityHook"]
        RECV["DormantHookCallbackReceiver"]
        PROXY["Reactive callback proxy"]
        RECV -->|"markDormant / heartbeatWithSignature"| HOOK
        PROXY -->|"callback (RVM id injected)"| RECV
    end
    subgraph LASNA["Reactive Lasna 5318007"]
        RSC["DormantLiquidityReactive (RSC)"]
        SYS["System contract 0x8888…8888"]
        RSC -->|"subscribe / requestCallbackV_1_0"| SYS
    end
    HOOK -.->|"PositionRegistered / Heartbeat / PositionDormant / Succession / Closed"| RSC
    SYS -.->|"Cron100 ticks"| RSC
    OWNER["LP owner (signs EIP-712 heartbeat)"] -->|"anyone queues signature"| RSC
    BEN["Beneficiary"] -->|"activateSuccession (never automated)"| HOOK
```

## Flows

### 1. Silence → dormant (keeperless)
1. Operator seeds the RSC once per position: `watchPosition(positionKey, owner,
   claimableAt, span, heartbeatNonce)`, read from the hook. This seeding step exists
   because the hook's events intentionally don't carry inactivity/grace periods;
   `PositionRegistered` alone only emits `PositionDiscovered` on the RSC.
2. Every `Heartbeat(positionKey, by, at)` event updates the mirror exactly:
   `claimableAt = at + span`, and re-arms the dormant callback.
3. On each Cron100 tick, positions with `block.timestamp >= claimableAt` and no
   queued heartbeat get exactly one `markDormant` callback request
   (`requestCallbackV_1_0`, 300k gas) to the receiver. `PositionDormant` observed
   on-chain stops further requests; `SuccessionActivated` / `RegistrationClosed`
   finish the position.
4. Succession itself is **not** automated: only the beneficiary can call
   `activateSuccession()` on the hook, and the NFT moves only with the owner's
   pre-approval. The RSC can never move funds.

### 2. Signed heartbeat relay (gasless for the owner)
1. Owner signs the hook's EIP-712 `Heartbeat(positionKey, nonce, issuedAt, deadline)` offline (hook enforces a 7-day max signature age and low-s signatures; the RSC mirrors both checks).
2. Anyone queues it on the RSC (`queueSignedHeartbeat`). The RSC recomputes the
   hook's domain separator for the destination chain and verifies the signature
   against the seeded owner/nonce **before** spending callback gas — garbage,
   expired, or replayed signatures are rejected on Lasna.
3. The RSC immediately requests a `relayHeartbeat` callback; the receiver forwards
   to `hook.heartbeatWithSignature(...)`. If no `Heartbeat` event confirms landing,
   Cron retries at most once per day until the deadline / 7-day signature-age limit, and **suppresses
   markDormant while a relay is in flight** (a revived owner must never be marked
   dormant because a callback was slow).
4. Known desync: if the owner heartbeats directly while a signature is queued, the
   hook nonce doesn't move but the mirror's does. `resyncPosition()` (operator)
   re-seeds claimable-at/nonce from live hook state.

### Callback authentication
Reactive delivers callbacks through a per-chain proxy and injects the RSC's RVM id
as the first `address` argument (the RSC sends `address(0)` as placeholder). The
receiver checks both: `msg.sender == callbackProxy` and `rvmId == authorizedRsc`.
Hook reverts are caught and emitted as `CallbackRejected` with `ok=false` instead
of propagating — a stale mirror (owner heartbeated just before delivery) is an
observable no-op, not a wedged callback. Note `markDormant` and
`heartbeatWithSignature` are permissionless on the hook anyway; authentication
protects the receiver/RSC balances from griefing, not the hook from callers.

## Supported chains (honest limits)

Per Reactive docs (dev.reactive.network/origins-and-destinations, checked
2026-12-11), testnet origins/destinations are exactly:

| Chain | ID | Callback proxy |
|---|---|---|
| Base Sepolia | 84532 | `0xa6eA49Ed671B8a4dfCDd34E36b7a75Ac79B8A5a6` |
| Ethereum Sepolia | 11155111 | `0xc9f36411C9897e7F959D99ffca2a0Ba7ee0D7bDA` |
| Unichain Sepolia | 1301 | `0x9299472A6399Fd1027ebF067571Eb3e3D7837FC4` |
| Reactive Lasna | 5318007 | `0x0000000000000000000000000000000000fffFfF` |

- **This build is testnet-only by construction**: the RSC constructor rejects
  mainnet destinations and any chain other than Lasna (local Anvil 31337 allowed
  for unit tests); deploy scripts enforce the same. Reactive mainnet destinations
  exist (Ethereum, Base, Unichain, Arbitrum, …) but enabling them is a deliberate
  post-audit change, not a config flip we claim today.
- Origin and destination must not mix mainnet/testnet (Reactive rule).
- A hook on a chain Reactive doesn't support gets no automation; the hook still
  works standalone with manual/keeper `markDormant` + signed heartbeats.
- One RSC watches one hook on one destination chain, max 100 positions (Cron loop
  bound). Scale-out = shard RSCs per pool/position set; pagination is future work.
- The RSC must stay funded with lREACT and the receiver with testnet ETH, or
  reactions/callbacks stop when debt can't be settled. Anyone may top up; only the
  operator may withdraw surplus. No user funds ever sit in either contract.
- Callback latency/finality is Reactive's, not ours; the design tolerates it
  (grace period ≥ 7 days, heartbeat revives until succession, daily relay retry).
- Inactivity is a proxy for death/incapacity, not proof. Not legal estate advice.

## Testing

`forge test` — hook suite + `test/DormantLiquidityReactive.t.sol` (mock system
contract etched at `0x8888…8888`, mock hook, plus receiver against the real hook).
These prove RSC/receiver logic and payload shapes; they do **not** prove live
cross-chain delivery. That requires the testnet deployment sequence in
`reactive/README.md`.
