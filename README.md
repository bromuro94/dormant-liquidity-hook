# DormantLiquidityHook — proof-of-life / succession for Uniswap v4 LP positions

A public-good Uniswap v4 hook any pool can adopt. LP positions whose owners disappear
(lost keys, death, forgotten wallets) become **zombie liquidity**: fees accrue to nobody,
positions sit out of range forever, and pools/TVL look healthier than they are.
This hook lets an LP opt in to **proof-of-life succession** at the pool level, so dormant
liquidity is recycled to a living beneficiary instead of rotting.

Built by Ivan Ghisleni (AfterSignal). MIT. **Prototype — not audited, not deployed to mainnet.**

## How it works

1. **Opt in.** LP registers a position: `register(poolKey, tickLower, tickUpper, salt,
   beneficiary, guardian?, inactivityPeriod, gracePeriod, tokenId)` — or passes the same
   config as `hookData` when adding liquidity (`afterAddLiquidity`).
2. **Heartbeat.** Owner proves liveness by `heartbeat()`, via an optional guardian, via
   adding/removing liquidity, or gaslessly: owner signs an EIP-712 heartbeat and **any
   keeper relays it** (automation networks, Reactive Network callbacks, a family member).
3. **Dormancy.** If no heartbeat for `inactivityPeriod + gracePeriod`
   (bounds: 30d–5y inactivity, 7d–1y grace), anyone may `markDormant()`. The owner can
   still revive with a heartbeat until succession is activated.
4. **Succession.** The beneficiary calls `activateSuccession()`. If the owner
   pre-approved the hook on the v4 PositionManager NFT, the NFT transfers to the
   beneficiary — liquidity and future fees now belong to a living owner. Without
   pre-approval the hook only records the claim on-chain. **It never custodies, moves,
   or traps funds without the owner's explicit approval.**
5. **Pool liveness signal.** `afterSwap` records pool activity (throttled to one storage
   write/hour); `poolLiveness(poolId)` exposes registered/dormant position counts and
   last-swap time for routers, indexers, lending protocols using LP positions as
   collateral, and insurance products.

## Keeperless automation (Reactive Network, testnet)

`reactive/` contains a Reactive Smart Contract for Lasna that watches this hook's
`Heartbeat` / `PositionDormant` / registration events plus Cron ticks, mirrors each
position's claimable-at time, and requests callbacks to `markDormant()` after
silence — and relays owner-signed EIP-712 heartbeats (pre-verified on Lasna, retried
daily, dormancy suppressed while a relay is in flight). A destination-side receiver
authenticates the Reactive callback proxy + RVM id. Testnet-only by construction:
supported destinations are Base Sepolia, Ethereum Sepolia, Unichain Sepolia and
Lasna; succession itself is never automated. Not yet deployed live — see
[reactive/README.md](reactive/README.md) and [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Docs

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — components, flows, supported chains, honest limits
- [docs/DEMO_VIDEO_SCRIPT.md](docs/DEMO_VIDEO_SCRIPT.md) — 90s demo, TTS voiceover, no human voice
- [docs/GRANT_PITCH.md](docs/GRANT_PITCH.md) — grant pitch incl. Reactive milestones
- [reactive/README.md](reactive/README.md) — RSC/receiver contracts + testnet deploy runbook

## Why a hook (and why this is not a swap adapter)

Succession has to live where the position lives. Only a hook sees add/remove-liquidity
and swap activity in-pool, can be adopted by any pool creator in one `PoolKey`, and gives
every other protocol a shared, neutral liveness registry instead of N bespoke vaults.
It does not add a swap step, take a fee, or change pricing.

## Safety design

- **Minimal permissions:** `afterInitialize`, `afterAddLiquidity`,
  `afterRemoveLiquidity`, `afterSwap` only (address flags `0x1540`). No return-delta
  flags (no NoOp vector), no `beforeRemoveLiquidity` (cannot block exits), no fee.
- Callbacks are `onlyPoolManager`; empty `hookData` is a no-op, so non-opted-in LPs and
  swappers are unaffected except the throttled pool-activity write.
- NFT succession requires owner pre-approval on PositionManager + verified NFT
  ownership at registration; beneficiary-only activation; heartbeat revives during grace.
- EIP-712 heartbeat with nonce + issuedAt freshness (7d) + deadline (replay- and withholding-safe, low-s only).

## Known limitations (honest)

- `sender` in hook callbacks is the router/PositionManager, not the LP, so `hookData`
  opt-in is honoured only when the encoded owner == `sender` (direct PoolManager
  caller); otherwise it is ignored — trusting it would let anyone register a victim's
  NFT to themselves. LPs via PositionManager/routers use direct `register()`/`heartbeat()`.
  See `docs/SECURITY.md` (threat model, findings F-1…F-9) and `docs/GAS.md`.
- Without PositionManager pre-approval, succession is a recorded claim, not a transfer.
  Approval can be revoked by the owner at any time (by design).
- Inactivity is a proxy for death/incapacity, not proof; long defaults + grace + guardian
  are essential. This is not legal estate advice.
- Not audited. Testnet deployment + audit are grant milestones, not done claims.

## Develop

```bash
git submodule update --init --depth 1 lib/v4-periphery   # brings v4-core
forge test        # hook + Reactive suites (16 Reactive tests; invariant suite is slow)
forge test --match-contract DormantLiquidityReactiveTest   # Reactive integration only
POOL_MANAGER=0x... POSITION_MANAGER=0x... forge script script/Deploy.s.sol --rpc-url <testnet> --broadcast
```

Deploy script mines a CREATE2 salt so the hook address encodes exactly its permissions.
