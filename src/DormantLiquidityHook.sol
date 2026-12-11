// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {BeforeSwapDelta} from "v4-core/types/BeforeSwapDelta.sol";

/// @notice Minimal ERC721 surface of the v4 PositionManager (it is an ERC721).
interface IPositionNFT {
    function ownerOf(uint256 tokenId) external view returns (address);
    function getApproved(uint256 tokenId) external view returns (address);
    function isApprovedForAll(address owner, address operator) external view returns (bool);
    function transferFrom(address from, address to, uint256 tokenId) external;
}

/// @title DormantLiquidityHook — proof-of-life / succession for Uniswap v4 LP positions
/// @notice A public-good hook any v4 pool can adopt. LPs opt in by registering a
///         position with a beneficiary and an inactivity window. While the owner
///         heartbeats (directly, via a guardian, or via a relayed EIP-712 signature)
///         nothing changes. If heartbeats stop for `inactivityPeriod + gracePeriod`,
///         the position is marked dormant and the beneficiary may activate succession:
///         if the owner pre-approved this hook on the PositionManager NFT, the NFT is
///         transferred to the beneficiary, so the liquidity (and its fees) go to a
///         living owner instead of becoming zombie liquidity. Without pre-approval the
///         hook only records the claim on-chain; it never custodies or traps funds.
/// @dev Deliberately minimal permissions: afterInitialize, afterAddLiquidity,
///      afterRemoveLiquidity, afterSwap. No return-delta flags, no beforeRemoveLiquidity:
///      the hook cannot block withdrawals, alter swap amounts, or take a fee.
contract DormantLiquidityHook is IHooks {
    using PoolIdLibrary for PoolKey;

    IPoolManager public immutable poolManager;
    IPositionNFT public immutable positionManager; // may be address(0) => registry-only mode

    uint64 public constant MIN_INACTIVITY = 30 days;
    uint64 public constant MAX_INACTIVITY = 5 * 365 days;
    uint64 public constant MIN_GRACE = 7 days;
    uint64 public constant MAX_GRACE = 365 days;
    /// @dev afterSwap writes pool activity at most once per hour (gas hygiene).
    uint64 public constant ACTIVITY_THROTTLE = 1 hours;
    /// @dev A relayed signature proves liveness at signing time, not submission time:
    ///      reject heartbeats signed more than this long ago (withholding attack).
    uint64 public constant MAX_SIGNATURE_AGE = 7 days;
    uint256 internal constant SECP256K1N_HALF =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    enum Status {
        None,
        Active,
        Dormant, // inactivity + grace elapsed, succession claimable
        Succeeded, // beneficiary activated succession
        Closed // liquidity fully removed / registration cancelled by owner
    }

    struct Registration {
        address owner;
        address beneficiary;
        address guardian; // optional: may heartbeat on owner's behalf
        PoolId poolId;
        uint256 tokenId; // PositionManager NFT id, 0 = registry-only
        uint64 lastHeartbeat;
        uint64 inactivityPeriod;
        uint64 gracePeriod;
        uint64 heartbeatNonce;
        Status status;
    }

    struct PoolLiveness {
        uint64 lastSwapAt;
        uint64 registeredPositions;
        uint64 dormantPositions;
        bool initialized;
    }

    mapping(bytes32 positionKey => Registration) public registrations;
    /// @dev tokenId => positionKey for Active/Dormant registrations, so one NFT
    ///      cannot carry competing succession claims to different beneficiaries.
    mapping(uint256 tokenId => bytes32 positionKey) public tokenRegistration;
    uint256 private _successionLock;
    mapping(PoolId => PoolLiveness) public poolLiveness;

    bytes32 public immutable DOMAIN_SEPARATOR;
    uint256 public immutable initialChainId;
    bytes32 public constant HEARTBEAT_TYPEHASH =
        keccak256("Heartbeat(bytes32 positionKey,uint64 nonce,uint64 issuedAt,uint64 deadline)");

    /// @notice Fork-aware EIP-712 domain separator (DOMAIN_SEPARATOR is the value at
    ///         deployment chainId; use this view when signing).
    function domainSeparator() public view returns (bytes32) {
        if (block.chainid == initialChainId) return DOMAIN_SEPARATOR;
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("DormantLiquidityHook"),
                keccak256("1"),
                block.chainid,
                address(this)
            )
        );
    }

    event PoolRegistered(PoolId indexed poolId);
    event PositionRegistered(
        bytes32 indexed positionKey, PoolId indexed poolId, address indexed owner, address beneficiary, uint256 tokenId
    );
    event Heartbeat(bytes32 indexed positionKey, address indexed by, uint64 at);
    event BeneficiaryUpdated(bytes32 indexed positionKey, address beneficiary);
    event GuardianUpdated(bytes32 indexed positionKey, address guardian);
    event PositionDormant(bytes32 indexed positionKey, address indexed beneficiary);
    event SuccessionActivated(bytes32 indexed positionKey, address indexed beneficiary, bool nftTransferred);
    event RegistrationClosed(bytes32 indexed positionKey);

    error OnlyPoolManager();
    error InvalidBeneficiary();
    error InvalidPeriod();
    error AlreadyRegistered();
    error NotRegistered();
    error NotOwner();
    error NotYetDormant(uint64 claimableAt);
    error NotBeneficiary();
    error BadSignature();
    error SignatureExpired();
    error WrongStatus();
    error TokenAlreadyRegistered();
    error Reentrant();

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        _;
    }

    constructor(IPoolManager _poolManager, IPositionNFT _positionManager) {
        poolManager = _poolManager;
        positionManager = _positionManager;
        initialChainId = block.chainid;
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("DormantLiquidityHook"),
                keccak256("1"),
                block.chainid,
                address(this)
            )
        );
        // NOTE: in production deploy via CREATE2 salt-mining so the low 14 bits of the
        // address encode exactly getHookPermissions(); PoolManager enforces this.
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: true,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ------------------------------------------------------------------ registry

    function positionKeyFor(PoolId poolId, address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(poolId, owner, tickLower, tickUpper, salt));
    }

    /// @notice Opt a position into proof-of-life succession. Caller is the owner.
    /// @param tokenId PositionManager NFT id (0 for registry-only). For NFT transfer on
    ///        succession the owner must also approve this hook on the PositionManager.
    function register(
        PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        bytes32 salt,
        address beneficiary,
        address guardian,
        uint64 inactivityPeriod,
        uint64 gracePeriod,
        uint256 tokenId
    ) external returns (bytes32 positionKey) {
        PoolId poolId = key.toId();
        positionKey = positionKeyFor(poolId, msg.sender, tickLower, tickUpper, salt);
        _register(positionKey, poolId, msg.sender, beneficiary, guardian, inactivityPeriod, gracePeriod, tokenId);
    }

    function _register(
        bytes32 positionKey,
        PoolId poolId,
        address owner,
        address beneficiary,
        address guardian,
        uint64 inactivityPeriod,
        uint64 gracePeriod,
        uint256 tokenId
    ) internal {
        if (beneficiary == address(0) || beneficiary == owner) revert InvalidBeneficiary();
        if (inactivityPeriod < MIN_INACTIVITY || inactivityPeriod > MAX_INACTIVITY) revert InvalidPeriod();
        if (gracePeriod < MIN_GRACE || gracePeriod > MAX_GRACE) revert InvalidPeriod();
        Registration storage r = registrations[positionKey];
        if (r.status == Status.Active || r.status == Status.Dormant) revert AlreadyRegistered();
        if (tokenId != 0) {
            if (tokenRegistration[tokenId] != bytes32(0)) revert TokenAlreadyRegistered();
            if (address(positionManager) != address(0)) {
                // Only the NFT owner may attach succession to it. try/catch so a
                // burned/nonexistent token reverts with our error, not the NFT's.
                try positionManager.ownerOf(tokenId) returns (address nftOwner) {
                    if (nftOwner != owner) revert NotOwner();
                } catch {
                    revert NotOwner();
                }
            }
            tokenRegistration[tokenId] = positionKey;
        }
        r.owner = owner;
        r.beneficiary = beneficiary;
        r.guardian = guardian;
        r.poolId = poolId;
        r.tokenId = tokenId;
        r.lastHeartbeat = uint64(block.timestamp);
        r.inactivityPeriod = inactivityPeriod;
        r.gracePeriod = gracePeriod;
        r.status = Status.Active;
        poolLiveness[poolId].registeredPositions++;
        emit PositionRegistered(positionKey, poolId, owner, beneficiary, tokenId);
    }

    function heartbeat(bytes32 positionKey) external {
        Registration storage r = _active(positionKey);
        if (msg.sender != r.owner && msg.sender != r.guardian) revert NotOwner();
        _beat(positionKey, r, msg.sender);
    }

    /// @notice Gasless heartbeat: owner signs EIP-712, any keeper (incl. an automation
    ///         network / Reactive callback) relays it. Nonce prevents replay.
    function heartbeatWithSignature(
        bytes32 positionKey,
        uint64 issuedAt,
        uint64 deadline,
        uint8 v,
        bytes32 sigR,
        bytes32 sigS
    ) external {
        if (block.timestamp > deadline || issuedAt > block.timestamp || deadline < issuedAt) {
            revert SignatureExpired();
        }
        if (block.timestamp - issuedAt > MAX_SIGNATURE_AGE) revert SignatureExpired();
        // Reject malleable signatures (EIP-2): only low-s, v in {27, 28}.
        if (v != 27 && v != 28) revert BadSignature();
        if (uint256(sigS) > SECP256K1N_HALF) revert BadSignature();
        Registration storage r = _active(positionKey);
        bytes32 structHash =
            keccak256(abi.encode(HEARTBEAT_TYPEHASH, positionKey, r.heartbeatNonce, issuedAt, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSeparator(), structHash));
        address signer = ecrecover(digest, v, sigR, sigS);
        if (signer == address(0) || signer != r.owner) revert BadSignature();
        r.heartbeatNonce++;
        _beat(positionKey, r, msg.sender);
    }

    function _beat(bytes32 positionKey, Registration storage r, address by) internal {
        // A heartbeat during grace revives the position; after succession it cannot.
        if (r.status == Status.Dormant) {
            r.status = Status.Active;
            poolLiveness[r.poolId].dormantPositions--;
        }
        r.lastHeartbeat = uint64(block.timestamp);
        emit Heartbeat(positionKey, by, uint64(block.timestamp));
    }

    function setBeneficiary(bytes32 positionKey, address beneficiary) external {
        Registration storage r = _active(positionKey);
        if (msg.sender != r.owner) revert NotOwner();
        if (beneficiary == address(0) || beneficiary == r.owner) revert InvalidBeneficiary();
        r.beneficiary = beneficiary;
        emit BeneficiaryUpdated(positionKey, beneficiary);
    }

    function setGuardian(bytes32 positionKey, address guardian) external {
        Registration storage r = _active(positionKey);
        if (msg.sender != r.owner) revert NotOwner();
        r.guardian = guardian;
        emit GuardianUpdated(positionKey, guardian);
    }

    function cancel(bytes32 positionKey) external {
        Registration storage r = _active(positionKey);
        if (msg.sender != r.owner) revert NotOwner();
        _close(positionKey, r);
    }

    // ------------------------------------------------------------------ succession

    function claimableAt(bytes32 positionKey) public view returns (uint64) {
        Registration storage r = registrations[positionKey];
        if (r.status == Status.None) revert NotRegistered();
        return r.lastHeartbeat + r.inactivityPeriod + r.gracePeriod;
    }

    function isDormant(bytes32 positionKey) public view returns (bool) {
        Registration storage r = registrations[positionKey];
        return (r.status == Status.Active || r.status == Status.Dormant) && block.timestamp >= claimableAt(positionKey);
    }

    /// @notice Anyone may flag a position dormant once inactivity+grace elapsed
    ///         (indexers/keepers surface it; owner can still revive by heartbeat
    ///         until succession is activated).
    function markDormant(bytes32 positionKey) external {
        Registration storage r = _active(positionKey);
        if (r.status == Status.Dormant) return;
        uint64 at = claimableAt(positionKey);
        if (block.timestamp < at) revert NotYetDormant(at);
        r.status = Status.Dormant;
        poolLiveness[r.poolId].dormantPositions++;
        emit PositionDormant(positionKey, r.beneficiary);
    }

    /// @notice Beneficiary activates succession. Transfers the PositionManager NFT if
    ///         the owner pre-approved this hook; otherwise records the claim only.
    /// @notice True if activateSuccession would currently transfer the NFT.
    ///         Beneficiaries should check this first: activating without approval
    ///         records the claim and consumes the registration (no second chance).
    function successionTransferReady(bytes32 positionKey) public view returns (bool) {
        Registration storage r = registrations[positionKey];
        if (r.tokenId == 0 || address(positionManager) == address(0)) return false;
        try positionManager.ownerOf(r.tokenId) returns (address nftOwner) {
            if (nftOwner != r.owner) return false;
        } catch {
            return false;
        }
        try positionManager.getApproved(r.tokenId) returns (address approved) {
            if (approved == address(this)) return true;
        } catch {}
        try positionManager.isApprovedForAll(r.owner, address(this)) returns (bool ok) {
            return ok;
        } catch {
            return false;
        }
    }

    function activateSuccession(bytes32 positionKey) external returns (bool nftTransferred) {
        if (_successionLock != 0) revert Reentrant();
        _successionLock = 1;
        Registration storage r = registrations[positionKey];
        if (r.status == Status.None) revert NotRegistered();
        if (msg.sender != r.beneficiary) revert NotBeneficiary();
        uint64 at = claimableAt(positionKey);
        if (block.timestamp < at) revert NotYetDormant(at);
        if (r.status != Status.Active && r.status != Status.Dormant) revert WrongStatus();
        bool wasDormant = r.status == Status.Dormant;
        // Effects before interactions: status/counters/token-claim are final before
        // the external NFT call, so reentry (malicious PositionManager/beneficiary
        // hooks) cannot double-activate, heartbeat, or re-claim the same token.
        r.status = Status.Succeeded;
        if (wasDormant) poolLiveness[r.poolId].dormantPositions--;
        poolLiveness[r.poolId].registeredPositions--;
        uint256 tokenId = r.tokenId;
        address owner_ = r.owner;
        address beneficiary_ = r.beneficiary;
        if (tokenId != 0 && tokenRegistration[tokenId] == positionKey) {
            delete tokenRegistration[tokenId];
        }
        if (tokenId != 0 && address(positionManager) != address(0)) {
            // try/catch everywhere: a burned token, revoked approval or a reverting
            // PositionManager must not brick the on-chain claim record.
            bool approved;
            try positionManager.getApproved(tokenId) returns (address a) {
                approved = a == address(this);
            } catch {}
            if (!approved) {
                try positionManager.isApprovedForAll(owner_, address(this)) returns (bool ok) {
                    approved = ok;
                } catch {}
            }
            bool stillOwned;
            try positionManager.ownerOf(tokenId) returns (address o) {
                stillOwned = o == owner_;
            } catch {}
            if (approved && stillOwned) {
                try positionManager.transferFrom(owner_, beneficiary_, tokenId) {
                    nftTransferred = true;
                } catch {}
            }
        }
        _successionLock = 0;
        emit SuccessionActivated(positionKey, beneficiary_, nftTransferred);
    }

    function _nftOwnedBy(uint256 tokenId, address owner) internal view returns (bool) {
        if (tokenId == 0 || address(positionManager) == address(0)) return true;
        try positionManager.ownerOf(tokenId) returns (address o) {
            return o == owner;
        } catch {
            return false;
        }
    }

    function _active(bytes32 positionKey) internal view returns (Registration storage r) {
        r = registrations[positionKey];
        if (r.status == Status.None) revert NotRegistered();
        if (r.status == Status.Succeeded || r.status == Status.Closed) revert WrongStatus();
    }

    function _close(bytes32 positionKey, Registration storage r) internal {
        if (r.status == Status.Dormant) poolLiveness[r.poolId].dormantPositions--;
        poolLiveness[r.poolId].registeredPositions--;
        if (r.tokenId != 0 && tokenRegistration[r.tokenId] == positionKey) {
            delete tokenRegistration[r.tokenId];
        }
        r.status = Status.Closed;
        emit RegistrationClosed(positionKey);
    }

    // ------------------------------------------------------------------ hook callbacks

    function afterInitialize(address, PoolKey calldata key, uint160, int24)
        external
        onlyPoolManager
        returns (bytes4)
    {
        if (address(key.hooks) != address(this)) return IHooks.afterInitialize.selector;
        PoolId poolId = key.toId();
        poolLiveness[poolId].initialized = true;
        emit PoolRegistered(poolId);
        return IHooks.afterInitialize.selector;
    }

    /// @dev Optional opt-in at add-liquidity time: hookData =
    ///      abi.encode(owner, beneficiary, guardian, inactivityPeriod, gracePeriod, tokenId).
    ///      SECURITY: hookData is attacker-controlled and `sender` is whoever called
    ///      PoolManager (router/PositionManager, not necessarily the LP). Trusting an
    ///      encoded owner would let anyone register a victim's NFT to themselves as
    ///      beneficiary (ownership check passes: it only proves victim owns it), or
    ///      heartbeat/squat a victim's positionKey. So hookData is honoured ONLY when
    ///      owner == sender (direct PoolManager caller); otherwise it is ignored.
    ///      LPs going through PositionManager/routers must use register()/heartbeat()
    ///      directly. Malformed/invalid hookData is a no-op, never a revert: this hook
    ///      must not block adding liquidity.
    function afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata hookData
    ) external onlyPoolManager returns (bytes4, BalanceDelta) {
        if (hookData.length != 192 || address(key.hooks) != address(this)) {
            return (IHooks.afterAddLiquidity.selector, BalanceDelta.wrap(0));
        }
        (address owner, address beneficiary, address guardian, uint64 inactivity, uint64 grace, uint256 tokenId) =
            abi.decode(hookData, (address, address, address, uint64, uint64, uint256));
        if (owner != sender) return (IHooks.afterAddLiquidity.selector, BalanceDelta.wrap(0));
        PoolId poolId = key.toId();
        bytes32 positionKey = positionKeyFor(poolId, owner, params.tickLower, params.tickUpper, params.salt);
        Registration storage r = registrations[positionKey];
        if (r.status == Status.Active || r.status == Status.Dormant) {
            // Adding liquidity is itself a sign of life.
            if (r.owner == owner) _beat(positionKey, r, owner);
        } else if (
            beneficiary != address(0) && beneficiary != owner && inactivity >= MIN_INACTIVITY
                && inactivity <= MAX_INACTIVITY && grace >= MIN_GRACE && grace <= MAX_GRACE
                && (tokenId == 0 || tokenRegistration[tokenId] == bytes32(0))
                && _nftOwnedBy(tokenId, owner)
        ) {
            _register(positionKey, poolId, owner, beneficiary, guardian, inactivity, grace, tokenId);
        }
        return (IHooks.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    /// @dev hookData = abi.encode(owner); removal counts as a heartbeat (the hook
    ///      cannot know if liquidity hit zero, so it never auto-closes: owner uses
    ///      cancel()). Same sender==owner rule as afterAddLiquidity, else ignored,
    ///      so nobody can keep a victim's zombie position alive. Never reverts on
    ///      malformed hookData: exits must not be blockable.
    function afterRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata hookData
    ) external onlyPoolManager returns (bytes4, BalanceDelta) {
        if (hookData.length != 32 || address(key.hooks) != address(this)) {
            return (IHooks.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
        }
        address owner = abi.decode(hookData, (address));
        if (owner != sender) return (IHooks.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
        bytes32 positionKey = positionKeyFor(key.toId(), owner, params.tickLower, params.tickUpper, params.salt);
        Registration storage r = registrations[positionKey];
        if ((r.status == Status.Active || r.status == Status.Dormant) && r.owner == owner) {
            _beat(positionKey, r, owner);
        }
        return (IHooks.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
    }

    /// @dev Pool-level liveness signal for routers/indexers, throttled to 1 write/hour.
    function afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        if (address(key.hooks) != address(this)) return (IHooks.afterSwap.selector, 0);
        PoolLiveness storage p = poolLiveness[key.toId()];
        if (block.timestamp >= uint256(p.lastSwapAt) + ACTIVITY_THROTTLE) {
            p.lastSwapAt = uint64(block.timestamp);
        }
        return (IHooks.afterSwap.selector, 0);
    }

    // Unused callbacks (permissions off; present only to satisfy IHooks).
    function beforeInitialize(address, PoolKey calldata, uint160) external pure returns (bytes4) {
        revert WrongStatus();
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert WrongStatus();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert WrongStatus();
    }

    function beforeSwap(address, PoolKey calldata, SwapParams calldata, bytes calldata)
        external
        pure
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        revert WrongStatus();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert WrongStatus();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert WrongStatus();
    }
}
