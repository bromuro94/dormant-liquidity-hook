# Security analysis — DormantLiquidityHook

Prototype, **not audited, not deployed**. This document is the internal threat
model + review performed 2026-12-11 alongside the fuzz/invariant/security test
suites. Permissions are unchanged throughout: `0x1540`
(`afterInitialize | afterAddLiquidity | afterRemoveLiquidity | afterSwap`,
no return-delta flags, no `beforeRemoveLiquidity`).

## Trust model

| Actor | Trusted for | NOT trusted for |
|---|---|---|
| PoolManager (immutable) | Calling callbacks only for pools using this hook; honest `sender` | — (if PoolManager is malicious, v4 itself is broken) |
| PositionManager (immutable, may be `address(0)`) | ERC721 ownership/approval semantics | Liveness: its calls may revert (paused/burned) — handled, see below |
| Owner | Own beneficiary/guardian/period choices; NFT pre-approval | Other owners' positions |
| Guardian | Heartbeating (can keep a position alive forever — by design) | Changing beneficiary, cancelling, activating succession |
| Beneficiary | Activating succession after dormancy | Anything before `claimableAt`, or if owner revives |
| Keeper / anyone | `markDormant`, relaying signed heartbeats | Forging heartbeats, griefing (bounded, below) |
| Router / `sender` in callbacks | Nothing beyond being the PoolManager caller | Naming an `owner` in hookData (see F-1) |

Core invariants the design protects:

1. The hook **never custodies funds/NFTs** and cannot block withdrawals,
   alter swap amounts, or take fees (permission set).
2. An NFT moves **only** to the registered beneficiary, **only** after
   `lastHeartbeat + inactivityPeriod + gracePeriod`, **only** if the owner
   pre-approved the hook on the PositionManager and still owns the NFT.
3. The owner can always revive (heartbeat), reconfigure, or cancel until
   succession is activated.

## Findings fixed in this review (with regression tests)

### F-1 · CRITICAL — hookData owner spoofing → succession theft / squatting
`afterAddLiquidity` trusted `owner` from hookData. `sender` is the router/
PositionManager, not the LP, and `_register`'s check
`positionManager.ownerOf(tokenId) == owner` only proves the *victim* owns the
NFT — so anyone adding dust liquidity could register a victim's NFT with
**themselves as beneficiary**, minimum periods (30d + 7d), and activate
succession later if the victim ever approved the hook (e.g. `isApprovedForAll`
for a legitimate position). Registry-only variant squatted the victim's
`positionKey` (blocking their own registration); `afterRemoveLiquidity`
similarly let anyone heartbeat a victim's position forever, defeating
succession (griefing zombie liquidity alive).

**Fix:** hookData is honoured only when `owner == sender` (direct PoolManager
caller). Otherwise it is ignored. Consequence, documented in code/README: LPs
adding liquidity through PositionManager/routers must call
`register()`/`heartbeat()` directly — a deliberate security-over-convenience
trade. Tests: `test_hookDataCannotRegisterVictimNFTToAttacker`,
`testFuzz_hookDataSpoofIgnored`.

### F-2 · HIGH — signed-heartbeat withholding
A relayed EIP-712 heartbeat proved liveness at *signing* time but was accepted
until `deadline`, so a keeper could withhold a signature and submit it months
later to revive a dormant position / block succession.

**Fix (breaking ABI/typehash change):**
`Heartbeat(bytes32 positionKey,uint64 nonce,uint64 issuedAt,uint64 deadline)`,
`heartbeatWithSignature(positionKey, issuedAt, deadline, v, r, s)`, rejecting
signatures older than `MAX_SIGNATURE_AGE = 7 days`, future-dated, or
`deadline < issuedAt`. ⚠️ Any relayer/Reactive receiver built against the old
ABI must be updated. Tests: `testFuzz_signedHeartbeat`,
`test_nonceNotResetOnReregister`.

### F-3 · MEDIUM — ecrecover malleability
High-`s` signatures (and `v ∉ {27,28}`) were accepted. The nonce already
blocked replay of the malleated twin, but canonical-signature hygiene matters
if signatures are ever indexed/compared off-chain. **Fix:** EIP-2 low-`s` +
`v` check. Test: `testFuzz_signedHeartbeat` (malleate branch).

### F-4 · MEDIUM — duplicate succession claims on one NFT
The same `tokenId` could be registered under many positionKeys/beneficiaries;
first activation won, others recorded misleading claims. **Fix:**
`tokenRegistration[tokenId]` uniqueness for live registrations, cleared on
cancel/succession. Test: `test_duplicateTokenRegistrationBlocked`,
invariant `invariant_tokenRegistrationConsistent`.

### F-5 · MEDIUM — reverting PositionManager bricks succession/registration
`ownerOf`/`getApproved`/`transferFrom` reverts (burned token, paused
PositionManager) reverted the whole call: the beneficiary could not even
record the claim, and registration errors were opaque. **Fix:** try/catch on
all PositionManager calls; succession always records the claim and reports
`nftTransferred`; registration reverts with `NotOwner`. Added
`successionTransferReady()` so beneficiaries can pre-check (activating
without approval consumes the registration — no second chance).
Tests: `test_successionSurvivesRevertingNFT`, `test_registerBurnedTokenRevertsNotOwner`.

### F-6 · MEDIUM — malformed hookData could block liquidity operations
`abi.decode` on arbitrary hookData, and `_register` reverts (bad periods/
beneficiary), propagated out of `afterAddLiquidity` — breaking the "cannot
block" promise for anyone passing non-empty hookData. **Fix:** exact-length
checks (192 / 32 bytes) and pre-validation; invalid hookData is a no-op,
never a revert. Test: `test_malformedHookDataNeverReverts`.

### F-7 · LOW — pool counter drift
`registeredPositions` only ever incremented (re-registration double-counted;
cancel/succession never decremented), corrupting the liveness signal routers
would consume. **Fix:** counters track live registrations exactly.
Tests: `test_poolCountersConsistent`, invariant
`invariant_poolCountersMatchRegistrations`.

### F-8 · LOW — reentrancy surface at NFT transfer
Status was already set before `transferFrom` (CEI), but counters/token-claim
were not final and there was no lock. **Fix:** all effects (status, counters,
token-claim deletion) before external calls + a succession reentrancy lock.
Test: `test_reentrantPositionManagerCannotDoubleActivate` (malicious
PositionManager reenters `activateSuccession` and `heartbeat`).

### F-9 · LOW — fork replay of heartbeat signatures
`DOMAIN_SEPARATOR` baked in the deployment `chainId`. **Fix:** fork-aware
`domainSeparator()` view (signers should use it; the immutable remains the
deployment-chain value). Also: callbacks now ignore `PoolKey`s whose
`hooks != address(this)` (defence in depth; test `test_foreignPoolKeyIgnored`),
and the misleading "full removal closes registration" comment was corrected
(the hook cannot know remaining liquidity; removal = heartbeat, `cancel()`
closes).

## Known issues / accepted risks (not fixed — by design or documented)

- **Approval race / scope.** Succession needs owner pre-approval on the
  PositionManager. `isApprovedForAll(hook)` exposes *all* the owner's position
  NFTs to any live registration naming them — prefer per-token
  `approve(hook, tokenId)`. Approval can be revoked any time before
  activation (owner's right; beneficiary should check
  `successionTransferReady()` and expect a race with owner revival/
  beneficiary-change/cancel right up to activation — owner wins ties by
  design, this is proof-of-life, not a timelock vault). `cancel()` cannot
  revoke the NFT approval for you: revoke it on the PositionManager too.
- **Guardian trust.** A guardian can heartbeat forever, indefinitely blocking
  succession (e.g. a compromised/malicious guardian, or `guardian ==
  beneficiary` footgun). Mitigation is owner's: rotate/remove guardian
  (`setGuardian`), choose guardians who are not the beneficiary.
- **Timestamp dependence.** Dormancy uses `block.timestamp`; validator drift
  (seconds) is negligible against the 37-day minimum window. `uint64`
  timestamps overflow in year ~2554 at the earliest relevant bound; period
  addition is checked arithmetic.
- **Beneficiary is a contract.** Transfer uses `transferFrom`, not
  `safeTransferFrom` (no receiver hook = smaller reentrancy surface), so an
  NFT can land in a contract that cannot manage it. Beneficiaries should be
  EOAs or ERC721-capable contracts. Likewise a beneficiary who loses their
  key before activation strands the claim; owner can still revive/cancel.
- **Inactivity ≠ death.** False positives (long holiday, lost-but-recoverable
  keys, guardian failure) are mitigated only by period bounds
  (30d–5y + 7d–1y grace), heartbeat channels, and owner revival until
  activation. Not legal estate advice.
- **Griefing bounds.** `markDormant` is permissionless but idempotent and
  purely informational. Registration spam costs the spammer ~182k gas/entry
  and only inflates their own pool's counter with real (self-owned) entries;
  counters should be treated as a signal, not proof of distinct LPs.
  `afterSwap` writes are throttled to 1/hour/pool. Signed-heartbeat relaying
  cannot be griefed beyond the 7-day freshness window.
- **Registry-only mode** (`positionManager == address(0)` or `tokenId == 0`):
  succession is an on-chain claim record only; nothing moves. Indexers must
  not present it as a transfer.
- **No admin, no pause, no upgradeability.** Immutables only; a bug means
  redeploy + re-register. Pools adopt the hook per-PoolKey, so blast radius
  is opt-in pools, and exits are never blockable.
- **`register()` does not verify the pool exists** or tick ordering: a
  registration for a non-existent pool is inert (no callbacks will fire) and
  only affects that poolId's counter. Acceptable; indexers should join with
  `PoolRegistered`/`initialized`.

## Test coverage for this analysis

- `test/DormantLiquidityHook.t.sol` — 15 unit tests (lifecycle, permissions).
- `test/DormantLiquidityHook.fuzz.t.sol` — 10 fuzz tests × 256 runs (bounds,
  dormancy boundary, caller authorisation, signature freshness/malleability/
  replay, swap throttle, hookData spoofing, beneficiary updates).
- `test/DormantLiquidityHook.invariant.t.sol` — 5 invariants, handler-driven,
  64 runs × 48 depth (counter consistency, token-claim consistency, terminal
  states + nonce monotonicity, live-registration sanity, NFT never custodied).
- `test/DormantLiquidityHook.security.t.sol` — 11 regression tests for F-1…F-9.
- `test/GasBench.t.sol` — 11 gas measurements with ceilings (docs/GAS.md).

Still missing before any mainnet consideration: independent audit, fork tests
against the real PoolManager/PositionManager, CREATE2 salt-mining deployment
verification, and a formal check that callback selectors/flags match the
deployed address (`0x1540`).
