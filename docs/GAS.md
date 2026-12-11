# Gas — DormantLiquidityHook

Measured 2026-12-11 with Foundry (`forge test --match-contract GasBenchTest -vv`,
solc 0.8.26, Cancun, optimizer 200 runs, via-IR). Reproduce with that command;
`.gas-snapshot` (repo root) pins the deterministic suites
(`forge snapshot --check --match-contract 'DormantLiquidityHookTest|DormantLiquidityHookSecurityTest|GasBenchTest'`).

## Methodology — read before quoting

- The hook is deployed in tests via `deployCodeTo` at a flag-encoded address
  (`0x…1540`), so it does **not** appear in `forge test --gas-report` output.
  `test/GasBench.t.sol` therefore measures `gasleft()` deltas around each call.
- One measurement per test, state built in `setUp`, so storage slots start cold.
  Numbers **exclude** the 21,000 intrinsic gas and calldata, and **include** the
  CALL + ABI encoding from the test contract (notably the `PoolKey` struct for
  callbacks). In production, callbacks are invoked by PoolManager mid-transaction
  with the hook account already warm, so callback overhead there is lower than
  the empty-hookData figure below; user-facing calls (`register`, `heartbeat`, …)
  are close to a standalone transaction minus intrinsic/calldata.
- Mock PositionManager (`MockPositionNFT`) is cheaper than the real v4
  PositionManager ERC721; succession-with-transfer will cost more in production.

## Measured (gas, excl. intrinsic)

| Function | Gas | Notes |
|---|---:|---|
| `register` (with tokenId) | 182,337 | Fresh registration slots dominate. First-ever registration on a pool measured 226,051 (cold `poolLiveness` slot). One-time per position. |
| `afterAddLiquidity` opt-in register | 139,837 | Registry-only (`tokenId = 0`), pool already known. |
| `afterAddLiquidity` empty hookData | 15,236 | Mostly test-harness CALL/encoding; production overhead is a length + hooks check. Non-opted-in LPs pay ~nothing. |
| `heartbeat` | 16,483 | One packed-slot write + event. |
| `heartbeatWithSignature` | 8,255 | Warm registration (bench registers in-test); cold ≈ heartbeat + ecrecover (3,000) + hashing. Relayable by any keeper. |
| `afterSwap` (write, ≤1/hour/pool) | 19,007 | Throttled: at most one storage write per pool per hour, paid by that swapper. |
| `afterSwap` (throttled, no write) | 3,427 | The common case for swappers. |
| `markDormant` | 27,156 | Permissionless; keeper/indexer cost. |
| `activateSuccession` (NFT transfer) | 75,303 | Incl. mock ERC721 transfer; real PositionManager will be higher. |
| `activateSuccession` (claim only) | 66,421 | No approval: records claim, moves nothing. |
| `cancel` | 31,551 | Includes clearing the token-claim mapping (storage refund applies on-chain). |

## Design choices that keep hook overhead minimal

- **No return-delta flags, no `before*` callbacks** (permissions `0x1540`):
  the hook never sits in the swap/liquidity accounting path.
- **`afterSwap` throttle** (`ACTIVITY_THROTTLE = 1 hours`): pool-liveness is a
  coarse signal, so 99%+ of swaps do a single SLOAD and return.
- **Empty/malformed `hookData` is a no-op**, checked by length before decoding.
- **Packed storage**: `PoolLiveness` is one slot; the four `uint64` timing/nonce
  fields of `Registration` share one slot, so heartbeat touches one slot.
- Immutables (`poolManager`, `positionManager`, domain separator) avoid SLOADs.

## Known gas costs / future optimisation (not done, would change ABI)

- `Registration` spans 7 slots (owner / beneficiary / guardian / poolId /
  tokenId / packed-uint64s / status). Packing `status` next to `owner` would
  save one fresh-slot write (~20k) on `register` but changes the public
  `registrations()` getter tuple — only worth it pre-launch with a coordinated
  ABI break.
- `register` at ~182–226k is the price of an on-chain registry entry; it is
  one-time per position and comparable to minting the PositionManager NFT.
- `activateSuccession` makes up to 3 view calls + 1 transfer on the
  PositionManager (each wrapped in try/catch for safety, see SECURITY.md);
  `successionTransferReady()` lets beneficiaries pre-check off-chain for free.
