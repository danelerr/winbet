// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable2Step, Ownable} from "openzeppelin-contracts/contracts/access/Ownable2Step.sol";
import {Pausable} from "openzeppelin-contracts/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

/// @title GolazoPool — Stake-Back Dynamic Pari-Mutuel (SB-DPM) markets
/// @notice Fully-collateralized betting markets for FIFA World Cup 2026,
///         settled in canonical USDC on Arbitrum.
///
///         The mechanism is a refinement of Pennock's Dynamic Pari-mutuel
///         Market maker (2004) with two changes that make it strictly safer
///         and friendlier on-chain:
///
///         1. SHARE ISSUANCE AT DYNAMIC PRICES. Betting `x` on outcome `i`
///            mints
///
///                Δq = x · (D + x) / (B + x)
///
///            shares, where B = S_i + v_i (outcome pool + virtual seed) and
///            D = T + V (total pool + total seed). The post-trade price makes
///            splitting a bet into chunks approach — but never beat — the
///            continuous-pricing integral, so there is no free lunch. Early
///            and contrarian bettors receive more shares per dollar, which
///            rewards early information and fixes the cold-start /
///            bet-at-the-last-second pathology of vanilla pari-mutuel.
///
///         2. STAKE-BACK SETTLEMENT WITH FEE ON LOSING STAKES ONLY. If
///            outcome k wins:
///
///                L          = T − S_k                (losing stakes)
///                fee        = L · feeBps / 10_000
///                profitPool = L − fee
///                payout(u)  = s_{u,k} + q_{u,k} · profitPool / Q_k
///
///            Winners always get at least their stake back, conservation
///            Σ payouts + fee == T holds exactly (up to floor-division dust
///            that stays in the market), and the no-losers case degenerates
///            gracefully into a full refund with zero fee — no special cases.
///
///         Virtual seeds v_i are priors used for PRICING ONLY: they are never
///         deposited, never paid out, and a mis-set seed can only skew the
///         relative split between bettors of the same outcome — it can never
///         threaten solvency. The contract never owes more than it holds.
///
/// @dev Trust model:
///      - `owner` (intended: a multisig) creates markets, tunes parameters,
///        rules on disputes and can void markets before resolution.
///      - `oracle` proposes results; anyone can dispute during the challenge
///        period by posting a USDC bond; an undisputed proposal can be
///        finalized permissionlessly.
///      - Claims and refunds are never pausable. Per-market `remaining`
///        accounting caps what each market can pay out, so a fault in one
///        market can never drain another market's funds.
///      - If the oracle or the owner go silent, anyone can void a stuck
///        market after `TIMEOUT`, unlocking full refunds. Funds can never be
///        locked forever.
contract GolazoPool is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    enum MarketState {
        None, // does not exist
        Open, // accepting bets until bettingCloseTime, then awaiting result
        ResultProposed, // oracle proposed a result; challenge period running
        Disputed, // someone posted a bond; awaiting owner ruling
        Resolved, // final outcome set; winners can claim
        Voided // cancelled; everyone can refund their full stake
    }

    struct Market {
        string description; // e.g. "WC2026 #17 MEX vs CAN — 1X2, 90' + stoppage"
        bytes32 rulesHash; // keccak256 of the full off-chain rules document
        uint64 bettingCloseTime; // no bets at/after this timestamp
        uint64 earliestResolveTime; // results may be proposed from here
        uint64 proposalTime; // when the current proposal was made
        uint64 settledTime; // when the market became Resolved/Voided
        uint32 challengePeriod; // snapshot of the global value at creation
        uint16 feeBps; // snapshot of the global value at creation
        uint16 referralShareBps; // share of the fee for referrers, snapshot
        uint8 outcomeCount; // 2..64 (3 for 1X2, up to 48+ for champion markets)
        uint8 proposedOutcome;
        uint8 finalOutcome;
        MarketState state;
        address disputer;
        uint256 disputeBondHeld;
        uint256 totalPool; // T: sum of all stakes ever placed
        uint256 totalSeed; // V: sum of virtual seeds (pricing only)
        uint256 winningStakePool; // S_k, snapshot at resolution
        uint256 winningShares; // Q_k, snapshot at resolution
        uint256 profitPool; // (T − S_k)(1 − f), snapshot at resolution
        uint256 remaining; // funds this market still owes (solvency cap)
        uint256 referralReserve; // fee slice reserved for referrer claims
    }

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    uint256 public constant MAX_FEE_BPS = 500; // 5%
    uint256 public constant BPS = 10_000;
    /// @notice Referrers can earn at most half of the protocol fee.
    uint256 public constant MAX_REFERRAL_SHARE_BPS = 5_000;
    /// @notice 64 covers 1X2, totals, group standings and a 48-team
    ///         tournament-champion market.
    uint8 public constant MAX_OUTCOMES = 64;
    uint32 public constant MIN_CHALLENGE_PERIOD = 10 minutes;
    uint32 public constant MAX_CHALLENGE_PERIOD = 7 days;
    /// @notice Virtual seed bounds per outcome (collateral units).
    uint256 public constant MIN_SEED = 1e6; // 1 USDC
    uint256 public constant MAX_SEED = 1_000_000e6; // 1M USDC
    /// @notice After this much silence a stuck market can be voided by anyone.
    uint256 public constant TIMEOUT = 30 days;
    /// @notice Unclaimed funds can be swept to treasury after this delay.
    uint256 public constant SWEEP_DELAY = 180 days;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    IERC20 public immutable collateral; // USDC (6 decimals on Arbitrum)

    address public oracle;
    address public treasury;
    /// @notice Additional role allowed to create markets (role separation:
    ///         market creation can be delegated to an ops key while disputes
    ///         and parameters stay with the owner multisig/timelock).
    address public marketCreator;
    uint16 public feeBps;
    uint16 public referralShareBps; // applied to markets created afterwards
    uint32 public challengePeriod;
    uint256 public disputeBond; // in collateral units
    uint256 public minBet; // in collateral units
    uint256 public accruedFees;

    uint256 public marketCount;
    mapping(uint256 marketId => Market) internal _markets;
    mapping(uint256 marketId => mapping(uint8 outcome => uint256)) public outcomePools; // S_i
    mapping(uint256 marketId => mapping(uint8 outcome => uint256)) public outcomeShares; // Q_i
    mapping(uint256 marketId => mapping(uint8 outcome => uint256)) public virtualSeed; // v_i
    mapping(uint256 marketId => mapping(uint8 outcome => mapping(address user => uint256))) public stakes;
    mapping(uint256 marketId => mapping(uint8 outcome => mapping(address user => uint256))) public shares;

    // Referrals: a user binds to a referrer once; losing referred stakes earn
    // the referrer a slice of the fee.
    mapping(address user => address) public referrerOf;
    mapping(uint256 marketId => mapping(uint8 outcome => mapping(address referrer => uint256))) public referredStakes;
    mapping(uint256 marketId => mapping(uint8 outcome => uint256)) public totalReferredStakes;
    mapping(uint256 marketId => mapping(address referrer => bool)) public referralClaimed;

    /// @notice Operators approved to move a holder's positions (used by the
    ///         ERC-1155 wrapper; analogous to ERC-1155 setApprovalForAll).
    mapping(address holder => mapping(address operator => bool)) public positionOperators;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event MarketCreated(
        uint256 indexed marketId,
        string description,
        bytes32 rulesHash,
        uint8 outcomeCount,
        uint64 bettingCloseTime,
        uint64 earliestResolveTime,
        uint16 feeBps,
        uint32 challengePeriod,
        uint256[] seeds
    );
    event BetPlaced(
        uint256 indexed marketId, address indexed bettor, uint8 indexed outcome, uint256 amount, uint256 sharesOut
    );
    event ResultProposed(uint256 indexed marketId, uint8 indexed outcome, address proposer);
    event ResultDisputed(uint256 indexed marketId, address indexed disputer, uint256 bond);
    event DisputeRuled(uint256 indexed marketId, bool overturned, bool voided, uint8 finalOutcome);
    event MarketResolved(uint256 indexed marketId, uint8 indexed outcome, uint256 totalPool, uint256 fee);
    event MarketVoided(uint256 indexed marketId, string reason);
    event Claimed(uint256 indexed marketId, address indexed bettor, uint256 payout);
    event Refunded(uint256 indexed marketId, address indexed bettor, uint256 amount);
    event UnclaimedSwept(uint256 indexed marketId, uint256 amount);
    event FeesWithdrawn(address indexed to, uint256 amount);
    event OracleUpdated(address oracle);
    event TreasuryUpdated(address treasury);
    event MarketCreatorUpdated(address marketCreator);
    event ParamsUpdated(uint16 feeBps, uint32 challengePeriod, uint256 disputeBond, uint256 minBet);
    event ReferralShareUpdated(uint16 referralShareBps);
    event ReferrerSet(address indexed user, address indexed referrer);
    event ReferralRewardClaimed(uint256 indexed marketId, address indexed referrer, uint256 reward);
    event PositionTransferred(
        uint256 indexed marketId, uint8 indexed outcome, address indexed from, address to, uint256 stake, uint256 shares
    );
    event PositionOperatorSet(address indexed holder, address indexed operator, bool approved);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error InvalidState(MarketState actual);
    error InvalidOutcome();
    error InvalidParams();
    error BettingClosed();
    error TooEarly();
    error TooLate();
    error NotOracle();
    error NothingToClaim();
    error ZeroAddress();
    error SlippageExceeded(uint256 sharesOut, uint256 minSharesOut);
    error NotAuthorized();
    error ReferrerAlreadySet();

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    constructor(
        IERC20 collateral_,
        address owner_,
        address oracle_,
        address treasury_,
        uint16 feeBps_,
        uint32 challengePeriod_,
        uint256 disputeBond_,
        uint256 minBet_
    ) Ownable(owner_) {
        if (address(collateral_) == address(0) || oracle_ == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        collateral = collateral_;
        oracle = oracle_;
        treasury = treasury_;
        _setParams(feeBps_, challengePeriod_, disputeBond_, minBet_);
    }

    // ---------------------------------------------------------------------
    // Market lifecycle — owner / oracle
    // ---------------------------------------------------------------------

    /// @notice Create a new market. Outcome indices are 0-based; for 1X2 use
    ///         0 = home win, 1 = draw, 2 = away win.
    /// @param rulesHash keccak256 of the complete off-chain rules document
    ///        (outcome definitions, 90'+stoppage clause, suspension and
    ///        postponement policy, data sources, ...). Stored immutably so
    ///        bettors, the oracle and dispute rulings all bind to the exact
    ///        same text. Must be non-zero.
    /// @param seeds Virtual liquidity per outcome (pricing prior). Set them
    ///        proportional to a sensible prior probability of each outcome —
    ///        e.g. [400e6, 300e6, 300e6] for a slight home favourite. Seeds
    ///        are never deposited nor paid out.
    function createMarket(
        string calldata description,
        bytes32 rulesHash,
        uint8 outcomeCount,
        uint64 bettingCloseTime,
        uint64 earliestResolveTime,
        uint256[] calldata seeds
    ) external whenNotPaused returns (uint256 marketId) {
        if (msg.sender != owner() && msg.sender != marketCreator) revert NotAuthorized();
        if (rulesHash == bytes32(0)) revert InvalidParams();
        if (outcomeCount < 2 || outcomeCount > MAX_OUTCOMES) revert InvalidParams();
        if (bettingCloseTime <= block.timestamp) revert InvalidParams();
        if (earliestResolveTime < bettingCloseTime) revert InvalidParams();
        if (seeds.length != outcomeCount) revert InvalidParams();

        marketId = ++marketCount;
        Market storage m = _markets[marketId];
        m.description = description;
        m.rulesHash = rulesHash;
        m.outcomeCount = outcomeCount;
        m.bettingCloseTime = bettingCloseTime;
        m.earliestResolveTime = earliestResolveTime;
        m.feeBps = feeBps;
        m.referralShareBps = referralShareBps;
        m.challengePeriod = challengePeriod;
        m.state = MarketState.Open;

        uint256 totalSeed;
        for (uint8 i = 0; i < outcomeCount; ++i) {
            if (seeds[i] < MIN_SEED || seeds[i] > MAX_SEED) revert InvalidParams();
            virtualSeed[marketId][i] = seeds[i];
            totalSeed += seeds[i];
        }
        m.totalSeed = totalSeed;

        emit MarketCreated(
            marketId,
            description,
            rulesHash,
            outcomeCount,
            bettingCloseTime,
            earliestResolveTime,
            feeBps,
            challengePeriod,
            seeds
        );
    }

    /// @notice Oracle proposes the result once the match should be over.
    function proposeResult(uint256 marketId, uint8 outcome) external {
        if (msg.sender != oracle) revert NotOracle();
        Market storage m = _markets[marketId];
        if (m.state != MarketState.Open) revert InvalidState(m.state);
        if (block.timestamp < m.earliestResolveTime) revert TooEarly();
        if (outcome >= m.outcomeCount) revert InvalidOutcome();

        m.proposedOutcome = outcome;
        m.proposalTime = uint64(block.timestamp);
        m.state = MarketState.ResultProposed;
        emit ResultProposed(marketId, outcome, msg.sender);
    }

    /// @notice Anyone can challenge a proposed result during the challenge
    ///         period by posting `disputeBond` in collateral. The bond is
    ///         returned if the owner overturns or voids; otherwise it is
    ///         added to protocol fees (anti-griefing).
    function disputeResult(uint256 marketId) external nonReentrant {
        Market storage m = _markets[marketId];
        if (m.state != MarketState.ResultProposed) revert InvalidState(m.state);
        if (block.timestamp >= m.proposalTime + m.challengePeriod) revert TooLate();

        m.state = MarketState.Disputed;
        m.disputer = msg.sender;
        m.disputeBondHeld = disputeBond;
        if (disputeBond > 0) collateral.safeTransferFrom(msg.sender, address(this), disputeBond);
        emit ResultDisputed(marketId, msg.sender, disputeBond);
    }

    /// @notice Owner ruling on a disputed market: confirm, overturn, or void.
    /// @param voidMarket_ if true the market is voided and everyone refunds.
    /// @param finalOutcome ignored when voiding.
    function ruleDispute(uint256 marketId, bool voidMarket_, uint8 finalOutcome) external onlyOwner nonReentrant {
        Market storage m = _markets[marketId];
        if (m.state != MarketState.Disputed) revert InvalidState(m.state);

        bool overturned = voidMarket_ || finalOutcome != m.proposedOutcome;
        address disputer = m.disputer;
        uint256 bond = m.disputeBondHeld;
        m.disputeBondHeld = 0;

        if (voidMarket_) {
            _void(marketId, m, "dispute ruling: void");
        } else {
            if (finalOutcome >= m.outcomeCount) revert InvalidOutcome();
            // A confirmed/changed outcome nobody bet on degrades to a void so
            // the pool is refunded rather than stranded.
            if (outcomePools[marketId][finalOutcome] == 0) {
                _void(marketId, m, "no winning stakes");
            } else {
                _resolve(marketId, m, finalOutcome);
            }
        }
        emit DisputeRuled(marketId, overturned, voidMarket_, finalOutcome);

        if (bond > 0) {
            if (overturned) {
                collateral.safeTransfer(disputer, bond); // disputer was right
            } else {
                accruedFees += bond; // griefing deterrent
            }
        }
    }

    /// @notice Owner may void a market before it is resolved (cancelled or
    ///         postponed match, ambiguous wording, oracle failure, ...).
    function voidMarket(uint256 marketId, string calldata reason) external onlyOwner nonReentrant {
        Market storage m = _markets[marketId];
        if (m.state != MarketState.Open && m.state != MarketState.ResultProposed && m.state != MarketState.Disputed) {
            revert InvalidState(m.state);
        }
        _returnDisputeBond(m);
        _void(marketId, m, reason);
    }

    // ---------------------------------------------------------------------
    // Market lifecycle — permissionless
    // ---------------------------------------------------------------------

    /// @notice Finalize an undisputed proposal after the challenge period.
    ///         If nobody bet on the winning outcome the market voids instead,
    ///         so every stake is refundable and no fee is taken.
    function finalize(uint256 marketId) external nonReentrant {
        Market storage m = _markets[marketId];
        if (m.state != MarketState.ResultProposed) revert InvalidState(m.state);
        if (block.timestamp < m.proposalTime + m.challengePeriod) revert TooEarly();

        if (outcomePools[marketId][m.proposedOutcome] == 0) {
            _void(marketId, m, "no winning stakes");
        } else {
            _resolve(marketId, m, m.proposedOutcome);
        }
    }

    /// @notice Failsafe: anyone can void a market that has been stuck for
    ///         `TIMEOUT` — either no result was ever proposed, or a dispute
    ///         was never ruled on. Guarantees funds cannot be locked forever.
    function voidTimedOut(uint256 marketId) external nonReentrant {
        Market storage m = _markets[marketId];
        if (m.state == MarketState.Open) {
            if (block.timestamp < uint256(m.earliestResolveTime) + TIMEOUT) revert TooEarly();
        } else if (m.state == MarketState.Disputed) {
            if (block.timestamp < uint256(m.proposalTime) + TIMEOUT) revert TooEarly();
        } else {
            revert InvalidState(m.state);
        }
        _returnDisputeBond(m);
        _void(marketId, m, "timeout");
    }

    /// @notice After `SWEEP_DELAY`, leftover unclaimed funds (and rounding
    ///         dust) of a settled market are sent to the treasury.
    function sweepUnclaimed(uint256 marketId) external nonReentrant {
        Market storage m = _markets[marketId];
        if (m.state != MarketState.Resolved && m.state != MarketState.Voided) revert InvalidState(m.state);
        if (block.timestamp < uint256(m.settledTime) + SWEEP_DELAY) revert TooEarly();

        uint256 amount = m.remaining + m.referralReserve;
        if (amount == 0) revert NothingToClaim();
        m.remaining = 0;
        m.referralReserve = 0;
        collateral.safeTransfer(treasury, amount);
        emit UnclaimedSwept(marketId, amount);
    }

    // ---------------------------------------------------------------------
    // Betting & settlement — users
    // ---------------------------------------------------------------------

    /// @notice Place a bet. Requires prior USDC approval. Mints
    ///         Δq = amount · (D + amount) / (B + amount) shares of `outcome`,
    ///         where B = S_i + v_i and D = T + V. Since B ≤ D this always
    ///         mints at least `amount` shares.
    /// @param minSharesOut Slippage guard: revert if bets landing before this
    ///        one worsened the share price past this floor (quote first via
    ///        quoteBet). Pass 0 to accept any price.
    /// @param deadline Timestamp after which this transaction is stale and
    ///        must revert. Pass type(uint256).max to skip.
    function bet(uint256 marketId, uint8 outcome, uint256 amount, uint256 minSharesOut, uint256 deadline)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 sharesOut)
    {
        return _bet(marketId, outcome, amount, minSharesOut, deadline);
    }

    /// @notice Same as bet() but bundles an EIP-2612 permit so approval and
    ///         bet happen in a single transaction (native USDC on Arbitrum
    ///         supports permit). The permit call is wrapped in try/catch:
    ///         a front-run permit cannot grief the bet.
    function betWithPermit(
        uint256 marketId,
        uint8 outcome,
        uint256 amount,
        uint256 minSharesOut,
        uint256 deadline,
        uint256 permitValue,
        uint256 permitDeadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant whenNotPaused returns (uint256 sharesOut) {
        try IERC20Permit(address(collateral)).permit(msg.sender, address(this), permitValue, permitDeadline, v, r, s) {}
            catch {}
        return _bet(marketId, outcome, amount, minSharesOut, deadline);
    }

    function _bet(uint256 marketId, uint8 outcome, uint256 amount, uint256 minSharesOut, uint256 deadline)
        internal
        returns (uint256 sharesOut)
    {
        if (block.timestamp > deadline) revert TooLate();
        Market storage m = _markets[marketId];
        if (m.state != MarketState.Open) revert InvalidState(m.state);
        if (block.timestamp >= m.bettingCloseTime) revert BettingClosed();
        if (outcome >= m.outcomeCount) revert InvalidOutcome();
        if (amount < minBet || amount == 0) revert InvalidParams();

        uint256 b = outcomePools[marketId][outcome] + virtualSeed[marketId][outcome];
        uint256 d = m.totalPool + m.totalSeed;
        sharesOut = amount * (d + amount) / (b + amount);
        if (sharesOut < minSharesOut) revert SlippageExceeded(sharesOut, minSharesOut);

        stakes[marketId][outcome][msg.sender] += amount;
        shares[marketId][outcome][msg.sender] += sharesOut;
        outcomePools[marketId][outcome] += amount;
        outcomeShares[marketId][outcome] += sharesOut;
        m.totalPool += amount;

        address referrer = referrerOf[msg.sender];
        if (referrer != address(0)) {
            referredStakes[marketId][outcome][referrer] += amount;
            totalReferredStakes[marketId][outcome] += amount;
        }

        collateral.safeTransferFrom(msg.sender, address(this), amount);
        emit BetPlaced(marketId, msg.sender, outcome, amount, sharesOut);
    }

    /// @notice Claim winnings from a resolved market. Pull-based and never
    ///         pausable.
    ///
    ///             payout = stake + shares · profitPool / winningShares
    ///
    ///         Winners always receive at least their stake back.
    function claim(uint256 marketId) external nonReentrant {
        Market storage m = _markets[marketId];
        if (m.state != MarketState.Resolved) revert InvalidState(m.state);

        uint256 payout = _settleClaim(marketId, m);
        collateral.safeTransfer(msg.sender, payout);
    }

    /// @notice Claim winnings from several resolved markets in one
    ///         transaction (one transfer). Markets that are not resolved or
    ///         where the caller holds nothing are skipped; reverts only if
    ///         nothing at all was claimable.
    function claimMany(uint256[] calldata marketIds) external nonReentrant {
        uint256 total;
        for (uint256 i = 0; i < marketIds.length; ++i) {
            Market storage m = _markets[marketIds[i]];
            if (m.state != MarketState.Resolved) continue;
            uint8 k = m.finalOutcome;
            if (stakes[marketIds[i]][k][msg.sender] == 0 && shares[marketIds[i]][k][msg.sender] == 0) continue;
            total += _settleClaim(marketIds[i], m);
        }
        if (total == 0) revert NothingToClaim();
        collateral.safeTransfer(msg.sender, total);
    }

    /// @dev Zeroes the caller's winning position and books the payout against
    ///      the market's remaining funds. Reverts if the position is empty.
    function _settleClaim(uint256 marketId, Market storage m) internal returns (uint256 payout) {
        uint8 k = m.finalOutcome;
        uint256 stake = stakes[marketId][k][msg.sender];
        uint256 q = shares[marketId][k][msg.sender];
        if (stake == 0 && q == 0) revert NothingToClaim();
        stakes[marketId][k][msg.sender] = 0;
        shares[marketId][k][msg.sender] = 0;

        payout = stake + q * m.profitPool / m.winningShares;
        m.remaining -= payout; // also a hard solvency cap for this market
        emit Claimed(marketId, msg.sender, payout);
    }

    /// @notice Refund all stakes (across every outcome) from a voided market.
    ///         Never pausable.
    function refund(uint256 marketId) external nonReentrant {
        Market storage m = _markets[marketId];
        if (m.state != MarketState.Voided) revert InvalidState(m.state);

        uint256 total;
        uint8 n = m.outcomeCount;
        for (uint8 i = 0; i < n; ++i) {
            uint256 s = stakes[marketId][i][msg.sender];
            if (s > 0) {
                stakes[marketId][i][msg.sender] = 0;
                shares[marketId][i][msg.sender] = 0;
                total += s;
            }
        }
        if (total == 0) revert NothingToClaim();
        m.remaining -= total;

        collateral.safeTransfer(msg.sender, total);
        emit Refunded(marketId, msg.sender, total);
    }

    // ---------------------------------------------------------------------
    // Positions & referrals
    // ---------------------------------------------------------------------

    /// @notice Bind the caller to a referrer (once, immutable). The referrer
    ///         earns `referralShareBps` of the fee charged on the caller's
    ///         losing stakes in markets created after the share was set.
    function setReferrer(address referrer) external {
        if (referrer == address(0)) revert ZeroAddress();
        if (referrer == msg.sender) revert InvalidParams();
        if (referrerOf[msg.sender] != address(0)) revert ReferrerAlreadySet();
        referrerOf[msg.sender] = referrer;
        emit ReferrerSet(msg.sender, referrer);
    }

    /// @notice Claim the referral reward for a resolved market: the snapshot
    ///         referral share of the fee on the caller's referred LOSING
    ///         stakes. Paid from the reserve set aside at resolution.
    function claimReferralReward(uint256 marketId) external nonReentrant {
        Market storage m = _markets[marketId];
        if (m.state != MarketState.Resolved) revert InvalidState(m.state);
        if (referralClaimed[marketId][msg.sender]) revert NothingToClaim();
        referralClaimed[marketId][msg.sender] = true;

        uint256 reward;
        for (uint8 i = 0; i < m.outcomeCount; ++i) {
            if (i == m.finalOutcome) continue;
            uint256 rs = referredStakes[marketId][i][msg.sender];
            if (rs > 0) reward += rs * m.feeBps * m.referralShareBps / (BPS * BPS);
        }
        if (reward == 0) revert NothingToClaim();
        m.referralReserve -= reward;

        collateral.safeTransfer(msg.sender, reward);
        emit ReferralRewardClaimed(marketId, msg.sender, reward);
    }

    /// @notice Approve/revoke an operator (e.g. the ERC-1155 positions
    ///         wrapper) to move the caller's positions.
    function setPositionOperator(address operator, bool approved) external {
        if (operator == address(0)) revert ZeroAddress();
        positionOperators[msg.sender][operator] = approved;
        emit PositionOperatorSet(msg.sender, operator, approved);
    }

    /// @notice Move (part of) a position to another address. Stake and share
    ///         amounts move independently: they are two separate claims
    ///         (stake-back vs profit share), and any split preserves the
    ///         market's conservation identity exactly. Enables OTC transfers
    ///         and the ERC-1155 secondary-market wrapper.
    function transferPosition(
        uint256 marketId,
        uint8 outcome,
        address from,
        address to,
        uint256 stakeAmount,
        uint256 shareAmount
    ) external {
        if (msg.sender != from && !positionOperators[from][msg.sender]) revert NotAuthorized();
        if (to == address(0)) revert ZeroAddress();
        Market storage m = _markets[marketId];
        if (m.state == MarketState.None) revert InvalidState(m.state);
        if (outcome >= m.outcomeCount) revert InvalidOutcome();
        if (stakeAmount == 0 && shareAmount == 0) revert InvalidParams();

        if (stakeAmount > 0) {
            stakes[marketId][outcome][from] -= stakeAmount; // reverts on underflow
            stakes[marketId][outcome][to] += stakeAmount;
        }
        if (shareAmount > 0) {
            shares[marketId][outcome][from] -= shareAmount;
            shares[marketId][outcome][to] += shareAmount;
        }
        emit PositionTransferred(marketId, outcome, from, to, stakeAmount, shareAmount);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function getMarket(uint256 marketId) external view returns (Market memory) {
        return _markets[marketId];
    }

    /// @notice Quote a bet: shares minted now and the estimated payout if the
    ///         outcome wins given the CURRENT pools. Indicative only — later
    ///         bets change both the profit pool and the share distribution.
    function quoteBet(uint256 marketId, uint8 outcome, uint256 amount)
        public
        view
        returns (uint256 sharesOut, uint256 estimatedPayoutIfWin)
    {
        Market storage m = _markets[marketId];
        if (outcome >= m.outcomeCount) revert InvalidOutcome();

        uint256 b = outcomePools[marketId][outcome] + virtualSeed[marketId][outcome];
        uint256 d = m.totalPool + m.totalSeed;
        sharesOut = amount * (d + amount) / (b + amount);

        uint256 losing = m.totalPool - outcomePools[marketId][outcome]; // L if `outcome` wins
        uint256 profit = losing - losing * m.feeBps / BPS;
        uint256 q = outcomeShares[marketId][outcome] + sharesOut;
        estimatedPayoutIfWin = amount + sharesOut * profit / q;
    }

    /// @notice Estimated decimal odds for betting `amount` on `outcome` right
    ///         now, scaled by 1e18 (e.g. 9.8x -> 9.8e18). Indicative only.
    function estimatedOdds(uint256 marketId, uint8 outcome, uint256 amount) external view returns (uint256) {
        if (amount == 0) return 0;
        (, uint256 payout) = quoteBet(marketId, outcome, amount);
        return payout * 1e18 / amount;
    }

    /// @notice Seed-smoothed implied probability of an outcome, scaled by
    ///         1e18 (1.0 = 1e18).
    function impliedProbability(uint256 marketId, uint8 outcome) external view returns (uint256) {
        Market storage m = _markets[marketId];
        uint256 b = outcomePools[marketId][outcome] + virtualSeed[marketId][outcome];
        uint256 d = m.totalPool + m.totalSeed;
        if (d == 0) return 0;
        return b * 1e18 / d;
    }

    /// @notice What `user` would receive right now from claim() or refund().
    function previewPayout(uint256 marketId, address user) external view returns (uint256) {
        Market storage m = _markets[marketId];
        if (m.state == MarketState.Resolved) {
            uint256 stake = stakes[marketId][m.finalOutcome][user];
            uint256 q = shares[marketId][m.finalOutcome][user];
            if (stake == 0 && q == 0) return 0;
            return stake + q * m.profitPool / m.winningShares;
        }
        if (m.state == MarketState.Voided) {
            uint256 total;
            for (uint8 i = 0; i < m.outcomeCount; ++i) {
                total += stakes[marketId][i][user];
            }
            return total;
        }
        return 0;
    }

    function getOutcomePools(uint256 marketId) external view returns (uint256[] memory pools) {
        Market storage m = _markets[marketId];
        pools = new uint256[](m.outcomeCount);
        for (uint8 i = 0; i < m.outcomeCount; ++i) {
            pools[i] = outcomePools[marketId][i];
        }
    }

    function getOutcomeShares(uint256 marketId) external view returns (uint256[] memory qs) {
        Market storage m = _markets[marketId];
        qs = new uint256[](m.outcomeCount);
        for (uint8 i = 0; i < m.outcomeCount; ++i) {
            qs[i] = outcomeShares[marketId][i];
        }
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setOracle(address oracle_) external onlyOwner {
        if (oracle_ == address(0)) revert ZeroAddress();
        oracle = oracle_;
        emit OracleUpdated(oracle_);
    }

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasuryUpdated(treasury_);
    }

    /// @notice Delegate market creation to an ops address (zero disables the
    ///         role and leaves creation owner-only).
    function setMarketCreator(address marketCreator_) external onlyOwner {
        marketCreator = marketCreator_;
        emit MarketCreatorUpdated(marketCreator_);
    }

    /// @notice Referrer share of the fee, applied to markets created
    ///         afterwards (snapshot per market). Capped at 50% of the fee.
    function setReferralShare(uint16 referralShareBps_) external onlyOwner {
        if (referralShareBps_ > MAX_REFERRAL_SHARE_BPS) revert InvalidParams();
        referralShareBps = referralShareBps_;
        emit ReferralShareUpdated(referralShareBps_);
    }

    /// @notice Updates apply only to markets created afterwards (per-market
    ///         snapshots keep the rules of live markets immutable).
    function setParams(uint16 feeBps_, uint32 challengePeriod_, uint256 disputeBond_, uint256 minBet_)
        external
        onlyOwner
    {
        _setParams(feeBps_, challengePeriod_, disputeBond_, minBet_);
    }

    function withdrawFees() external nonReentrant {
        uint256 amount = accruedFees;
        if (amount == 0) revert NothingToClaim();
        accruedFees = 0;
        collateral.safeTransfer(treasury, amount);
        emit FeesWithdrawn(treasury, amount);
    }

    /// @notice Pauses new markets and new bets only. Claims, refunds,
    ///         disputes and finalization keep working while paused.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _resolve(uint256 marketId, Market storage m, uint8 outcome) internal {
        uint256 winningStakePool = outcomePools[marketId][outcome];
        uint256 losing = m.totalPool - winningStakePool;
        uint256 fee = losing * m.feeBps / BPS; // fee on losing stakes only

        // Reserve the referrers' slice of the fee (earned on referred LOSING
        // stakes only) so withdrawFees can never strand referral claims.
        uint256 reserve;
        if (fee > 0 && m.referralShareBps > 0) {
            for (uint8 i = 0; i < m.outcomeCount; ++i) {
                if (i == outcome) continue;
                uint256 rs = totalReferredStakes[marketId][i];
                if (rs > 0) reserve += rs * m.feeBps * m.referralShareBps / (BPS * BPS);
            }
        }
        m.referralReserve = reserve;
        accruedFees += fee - reserve;

        m.finalOutcome = outcome;
        m.winningStakePool = winningStakePool;
        m.winningShares = outcomeShares[marketId][outcome];
        m.profitPool = losing - fee;
        m.remaining = m.totalPool - fee;
        m.settledTime = uint64(block.timestamp);
        m.state = MarketState.Resolved;
        emit MarketResolved(marketId, outcome, m.totalPool, fee);
    }

    function _void(uint256 marketId, Market storage m, string memory reason) internal {
        m.remaining = m.totalPool;
        m.settledTime = uint64(block.timestamp);
        m.state = MarketState.Voided;
        emit MarketVoided(marketId, reason);
    }

    function _returnDisputeBond(Market storage m) internal {
        uint256 bond = m.disputeBondHeld;
        if (bond > 0) {
            m.disputeBondHeld = 0;
            collateral.safeTransfer(m.disputer, bond);
        }
    }

    function _setParams(uint16 feeBps_, uint32 challengePeriod_, uint256 disputeBond_, uint256 minBet_) internal {
        if (feeBps_ > MAX_FEE_BPS) revert InvalidParams();
        if (challengePeriod_ < MIN_CHALLENGE_PERIOD || challengePeriod_ > MAX_CHALLENGE_PERIOD) revert InvalidParams();
        if (minBet_ == 0) revert InvalidParams();
        feeBps = feeBps_;
        challengePeriod = challengePeriod_;
        disputeBond = disputeBond_;
        minBet = minBet_;
        emit ParamsUpdated(feeBps_, challengePeriod_, disputeBond_, minBet_);
    }
}
