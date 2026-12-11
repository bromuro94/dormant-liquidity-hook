# Uniswap Foundation grant — reapplication draft (honest, do not submit as-is without Ivan review)

## What changed since the rejected application (11 Dec 2026)

Sov's feedback was correct: the previous proposal funded adding a price-limited swap
step inside our own inheritance vault — a standard integration any vault can build.
We are **not** resubmitting that. This proposal funds a **public-good v4 hook** that any
pool can adopt and any protocol can read, with working code and tests already public.

## Project: DormantLiquidityHook

Proof-of-life / succession for v4 LP positions. LPs opt in with a beneficiary and an
inactivity window; heartbeats (direct, guardian, or relayed EIP-712) keep the position
active; after inactivity + grace the beneficiary can activate succession and, if the
owner pre-approved the hook on the PositionManager NFT, receives the position NFT.
Dormant liquidity is recycled to a living owner instead of becoming zombie TVL.
The hook also exposes a throttled pool-liveness registry (registered/dormant positions,
last swap) for routers, indexers, and LP-collateral lenders.

Ecosystem benefit: (1) liquidity retention — dormant positions return to active owners
who rebalance and collect fees; (2) a neutral liveness primitive other protocols can
build on (collateral risk, insurance, estate tooling) instead of bespoke vaults;
(3) reference implementation of a minimal-permission, no-return-delta hook with
documented safety trade-offs for the Hook Incubator / hooks registry.

## Current state (verifiable, no inflated claims)

- Contract + 15/15 Foundry tests (registration, guardian + signed relayed heartbeat with
  replay protection, dormancy, grace revival, NFT-transfer succession, no-approval
  claim-only path, callback access control, throttled liveness writes).
- CREATE2 salt-mining deploy script for exact permission flags `0x1540`.
- No mainnet deployment, no users, no TVL, no audit yet. Solo builder (Ivan Ghisleni),
  prior work: AfterSignal Protocol (Reactive Network testnet, public repo).

## Ask: $14,000, milestone-based, 10 weeks

1. **$4,000 — Testnet hardening (weeks 1–4):** deploy on Unichain Sepolia + Base Sepolia,
   end-to-end demo with real PositionManager NFT succession, hookData opt-in via
   PositionManager, gas benchmarks, public demo + docs.
2. **$6,000 — Security + registry readiness (weeks 5–8):** independent security review
   (apply to UF Security Fund first; grant covers gap), fixes, invariant/fuzz suite,
   submission to v4 Hooks Registry, indexer-friendly events + subgraph/ponder template.
3. **$4,000 — Mainnet + adoption kit (weeks 9–10):** mainnet deploy (Unichain/Base),
   pool-creator integration guide, keeper/relayer reference (incl. Reactive Network
   callback example), first 3 pool integrations or documented outreach.

KYC, milestone reporting, and open-source (MIT) accepted. Parallel grant applications
for AfterSignal (different scope) disclosed on request; no double-funding of these
deliverables.

## Risks we flag ourselves

Inactivity is a proxy, not proof of death; NFT transfer needs owner pre-approval and is
revocable; adoption depends on pool creators choosing the hook. Milestones are scoped
so each tranche delivers public value even if adoption is slow.
