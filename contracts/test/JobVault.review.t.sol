// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {JobVault} from "../src/JobVault.sol";
import {AuditAnchor} from "../src/AuditAnchor.sol";
import {BaseTest} from "./Base.t.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

/// @dev USDC stand-in whose issuer can block an address: any transfer from or to it reverts.
contract BlockableUSDC is MockUSDC {
    error Blocked(address account);

    mapping(address => bool) public blocked;

    function setBlocked(address account, bool isBlocked) external {
        blocked[account] = isBlocked;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (blocked[from]) revert Blocked(from);
        if (blocked[to]) revert Blocked(to);
        super._update(from, to, value);
    }
}

/// @dev A token that keeps 1% of every transfer. USDC doesn't; it shows what the vault assumes.
contract FeeUSDC is MockUSDC {
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(0), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

/// @notice Tests written for the Olympix pre-audit review. Test names start with the finding ID
///         from OLYMPIX_SUBMISSION.md. Tests for a finding that is still open pin down today's
///         behaviour, so a later fix has to change them on purpose.
contract JobVaultReviewTest is BaseTest {
    bytes32 internal constant ATTACKER_JOB = keccak256("attacker-job");
    address internal attackerWallet = makeAddr("attackerWallet");

    /// @dev The operator's own job, funded with `amount` of the operator's own money and fully
    ///      released to the operator's own wallet, so it has an operation to attach a refund to.
    function _attackerJobWithReleasedOp(uint128 amount) internal {
        usdc.mint(operator, amount);
        vm.startPrank(operator);
        usdc.approve(address(vault), amount);
        JobVault.JobParams memory p = _params();
        p.agentWallet = attackerWallet;
        vault.createJob(ATTACKER_JOB, p);
        vault.fund(ATTACKER_JOB, amount);
        uint64 version = vault.getJob(ATTACKER_JOB).policyVersion;
        vault.release(ATTACKER_JOB, "att-op", attackerWallet, amount, version, _noApproval());
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ F-01 (open)

    /// Open finding: the vault can't tell whose returned USDC it is looking at, so a compromised
    /// operator can credit another job's pending return to its own job and close that job.
    function test_F01_compromisedOperatorCanCaptureAnotherJobsPendingReturn() public {
        _openJob();
        _release("op-1", agentWallet, 200_000);
        _attackerJobWithReleasedOp(200_000);
        uint256 attackerStart = 200_000; // what the operator put in

        vm.prank(agentWallet);
        usdc.transfer(address(vault), 200_000); // the victim's failed payment comes back

        vm.startPrank(operator);
        vault.refund(ATTACKER_JOB, "att-op", 200_000);
        vault.closeJob(ATTACKER_JOB);
        vm.stopPrank();

        // The attacker now holds its own 200_000 twice over: one in the wallet, one back from close.
        assertEq(usdc.balanceOf(attackerWallet) + usdc.balanceOf(operator), attackerStart * 2);
        // And the victim's own refund can no longer be credited.
        vm.prank(operator);
        vm.expectRevert(JobVault.RefundNotReceived.selector);
        vault.refund(JOB, "op-1", 200_000);
    }

    /// The limit of the same weakness: with nothing waiting in the vault, the operator can't pull
    /// anything out of money that is already accounted to a job.
    function test_F01_capturingNeedsUnaccountedUsdcAndNeverTouchesAccountedFunds() public {
        _openJob();
        _release("op-1", agentWallet, 200_000);
        _attackerJobWithReleasedOp(200_000);
        uint256 accountedBefore = vault.accounted();

        vm.prank(operator);
        vm.expectRevert(JobVault.RefundNotReceived.selector);
        vault.refund(ATTACKER_JOB, "att-op", 200_000);

        assertEq(vault.accounted(), accountedBefore);
        assertEq(vault.available(JOB), BUDGET - 200_000);
        assertGe(usdc.balanceOf(address(vault)), vault.accounted());
    }

    function testFuzz_F01_refundNeverCreditsMoreThanWhatArrived(uint128 returned, uint128 asked) public {
        returned = uint128(bound(returned, 0, 200_000));
        asked = uint128(bound(asked, 1, 200_000));
        _openJob();
        _release("op-1", agentWallet, 200_000);
        _attackerJobWithReleasedOp(200_000);
        if (returned > 0) {
            vm.prank(agentWallet);
            usdc.transfer(address(vault), returned);
        }
        vm.prank(operator);
        try vault.refund(ATTACKER_JOB, "att-op", asked) {
            assertLe(asked, returned);
        } catch {
            assertGt(asked, returned);
        }
        assertGe(usdc.balanceOf(address(vault)), vault.accounted());
    }

    // ------------------------------------------------------------------ F-02 (open)

    /// Open finding: a job id is first come, first served, so whoever sees a pending creation can
    /// create the same id first. The real owner's call then reverts.
    function test_F02_anyoneCanSquatAJobIdBeforeTheOwnerCreatesIt() public {
        vm.prank(stranger);
        vault.createJob(JOB, _params());
        vm.prank(owner);
        vm.expectRevert(JobVault.JobExists.selector);
        vault.createJob(JOB, _params());
        assertEq(vault.getJob(JOB).owner, stranger);
    }

    /// Money paid into a squatted job belongs to the squatter, which is why Bursar checks the
    /// creator before it funds a job.
    function test_F02_moneyPaidIntoASquattedJobGoesToTheSquatter() public {
        vm.prank(stranger);
        vault.createJob(JOB, _params());
        vm.prank(owner);
        vault.fund(JOB, 300_000);
        vm.prank(stranger);
        vault.closeJob(JOB);
        assertEq(usdc.balanceOf(stranger), 300_000);
    }

    /// A squatter gets one id and nothing else: other jobs stay with their owners.
    function test_F02_squatterHasNoPowerOverOtherJobs() public {
        _openJob();
        vm.startPrank(stranger);
        vault.createJob(keccak256("squatted"), _params());
        vm.expectRevert(JobVault.NotOwner.selector);
        vault.closeJob(JOB);
        vm.expectRevert(JobVault.NotAuthorized.selector);
        vault.pause(JOB);
        vm.stopPrank();
        assertEq(vault.available(JOB), BUDGET);
    }

    // ------------------------------------------------------------------ F-04 (open)

    /// Open finding: the policy errors carry no values, only their 4-byte selector.
    function test_F04_policyErrorsCarryNoContext() public {
        _openJob();
        uint64 version = _version();
        vm.prank(operator);
        (bool ok, bytes memory ret) = address(vault)
            .call(
                abi.encodeCall(JobVault.release, (JOB, bytes32("op-1"), stranger, uint128(1), version, _noApproval()))
            );
        assertFalse(ok);
        assertEq(ret.length, 4);
        assertEq(bytes4(ret), JobVault.PayeeNotAllowed.selector);

        vm.prank(operator);
        (ok, ret) = address(vault)
            .call(abi.encodeCall(JobVault.release, (JOB, bytes32("op-1"), payee, PER_TX + 1, version, _noApproval())));
        assertFalse(ok);
        assertEq(ret.length, 4);
        assertEq(bytes4(ret), JobVault.PerTxCapExceeded.selector);
    }

    // ------------------------------------------------------------------ F-05 (fixed)

    function test_F05_theVaultCannotBeAJobsAgentWallet() public {
        JobVault.JobParams memory p = _params();
        p.agentWallet = address(vault);
        vm.prank(owner);
        vm.expectRevert(JobVault.InvalidParams.selector);
        vault.createJob(JOB, p);
    }

    function test_F05_theVaultCannotBeAPayee() public {
        _openJob();
        vm.prank(owner);
        vm.expectRevert(JobVault.InvalidParams.selector);
        vault.setPayee(JOB, address(vault), true);
    }

    function test_F05_ordinaryPayeesAndAgentWalletsStillWork() public {
        _openJob();
        vm.prank(owner);
        vault.setPayee(JOB, stranger, true);
        _release("op-1", stranger, 100_000);
        _release("op-2", agentWallet, 100_000);
        assertEq(usdc.balanceOf(stranger), 100_000);
        assertEq(usdc.balanceOf(agentWallet), 100_000);
    }

    // ------------------------------------------------------------------ F-06 (fixed)

    function test_F06_constructorRejectsATokenAddressWithNoCode() public {
        vm.expectRevert(JobVault.InvalidParams.selector);
        new JobVault(IERC20(makeAddr("not a contract")), operator);
        vm.expectRevert(JobVault.InvalidParams.selector);
        new JobVault(IERC20(address(0)), operator);
    }

    function test_F06_constructorRejectsAZeroOperatorAndAcceptsARealToken() public {
        vm.expectRevert(JobVault.InvalidParams.selector);
        new JobVault(usdc, address(0));
        JobVault ok = new JobVault(usdc, operator);
        assertEq(address(ok.usdc()), address(usdc));
        assertEq(ok.operator(), operator);
    }

    // ------------------------------------------------------------------ F-08 (accepted)

    function test_F08_anchorConstructorReportsAZeroOperatorAsNotOperator() public {
        vm.expectRevert(AuditAnchor.NotOperator.selector);
        new AuditAnchor(address(0));
    }

    // ------------------------------------------------------------------ F-10 (accepted)

    /// The owner's setters still run on a closed job. They move no money and the job stays closed.
    function test_F10_settersOnAClosedJobMoveNoMoneyAndDontReopenIt() public {
        _openJob();
        vm.startPrank(owner);
        vault.closeJob(JOB);
        uint64 versionAtClose = _version();
        vault.setPayee(JOB, stranger, true);
        vault.setBudget(JOB, BUDGET + 1);
        vm.stopPrank();
        assertEq(_version(), versionAtClose + 2);
        assertEq(uint8(vault.getJob(JOB).status), uint8(JobVault.Status.Closed));
        assertEq(vault.available(JOB), 0);

        uint64 version = _version();
        vm.prank(operator);
        vm.expectRevert(JobVault.JobNotActive.selector);
        vault.release(JOB, "op-1", stranger, 1, version, _noApproval());
    }

    // ------------------------------------------------------------------ F-11 .. F-14 (timestamps)

    function test_F11_createJobExpiryMustBeStrictlyInTheFuture() public {
        JobVault.JobParams memory p = _params();
        p.expiry = uint64(block.timestamp);
        vm.prank(owner);
        vm.expectRevert(JobVault.InvalidParams.selector);
        vault.createJob(JOB, p);
        p.expiry = uint64(block.timestamp + 1);
        vm.prank(owner);
        vault.createJob(JOB, p);
        assertEq(vault.getJob(JOB).windowStart, block.timestamp);
    }

    function test_F12_releaseIsAllowedUntilTheSecondBeforeExpiryAndWindowResetsExactlyAtItsEnd() public {
        _openJob();
        vm.prank(owner);
        vault.setLimits(JOB, 300_000, BUDGET, 300_000, WINDOW);
        uint64 windowEnds = vault.getJob(JOB).windowStart + WINDOW;

        vm.warp(windowEnds - 1);
        _release("op-1", payee, 300_000);
        uint64 version = _version();
        vm.prank(operator);
        vm.expectRevert(JobVault.RateLimited.selector);
        vault.release(JOB, "op-2", payee, 1, version, _noApproval());

        vm.warp(windowEnds);
        _release("op-2", payee, 1);
        assertEq(vault.getJob(JOB).windowStart, windowEnds);
        assertEq(vault.getJob(JOB).windowSpent, 1);

        uint64 expiry = vault.getJob(JOB).expiry;
        vm.warp(expiry - 1);
        _release("op-3", payee, 1);
        vm.warp(expiry);
        version = _version();
        vm.prank(operator);
        vm.expectRevert(JobVault.JobExpired.selector);
        vault.release(JOB, "op-4", payee, 1, version, _noApproval());
    }

    function test_F13_anApprovalIsValidThroughItsDeadlineSecondAndNotAfter() public {
        _openJob();
        uint64 version = _version();
        uint64 deadline = uint64(block.timestamp + 100);
        JobVault.Approval memory a = _approval(approverKey, "op-1", payee, 300_000, version, deadline);

        vm.warp(deadline);
        vm.prank(operator);
        vault.release(JOB, "op-1", payee, 300_000, version, a);
        assertEq(usdc.balanceOf(payee), 300_000);

        JobVault.Approval memory b = _approval(approverKey, "op-2", payee, 300_000, version, deadline);
        vm.warp(deadline + 1);
        vm.prank(operator);
        vm.expectRevert(JobVault.BadApproval.selector);
        vault.release(JOB, "op-2", payee, 300_000, version, b);
    }

    function test_F14_anchorStampsTheBlockTimeAndAllowsAnEqualDecisionCount() public {
        AuditAnchor anchor = new AuditAnchor(operator);
        vm.warp(1_800_000_000);
        vm.startPrank(operator);
        anchor.anchor(keccak256("a"), 1, 5);
        anchor.anchor(keccak256("b"), 2, 5); // equal count is allowed on purpose
        vm.stopPrank();
        (, uint64 decisions, uint64 timestamp) = anchor.anchors(2);
        assertEq(decisions, 5);
        assertEq(timestamp, 1_800_000_000);
        assertEq(anchor.latestSeq(), 2);
    }

    // ------------------------------------------------------------------ F-15 (release check order)

    /// When a release breaks several rules at once, the first rule in the documented order is the
    /// one reported, which is the order the off-chain policy engine uses.
    function test_F15_releaseReportsTheFirstBrokenRuleInTheDocumentedOrder() public {
        _openJob();
        uint64 version = _version();
        vm.startPrank(operator);
        // unknown payee AND over the per-payment cap: payee comes first
        vm.expectRevert(JobVault.PayeeNotAllowed.selector);
        vault.release(JOB, "op-1", stranger, PER_TX + 1, version, _noApproval());
        // over the per-payment cap AND over the budget: the per-payment cap comes first
        vm.expectRevert(JobVault.PerTxCapExceeded.selector);
        vault.release(JOB, "op-1", payee, BUDGET + 1, version, _noApproval());
        // zero amount AND unknown payee: zero amount comes first
        vm.expectRevert(JobVault.ZeroAmount.selector);
        vault.release(JOB, "op-1", stranger, 0, version, _noApproval());
        vm.stopPrank();

        vm.prank(owner);
        vault.pause(JOB);
        vm.prank(operator);
        vm.expectRevert(JobVault.JobNotActive.selector); // before every other rule
        vault.release(JOB, "op-1", stranger, 0, version, _noApproval());
    }
}

/// @dev F-03: what happens to the vault when the USDC issuer blocks its address.
contract JobVaultBlocklistTest is BaseTest {
    BlockableUSDC internal token;

    function setUp() public override {
        vm.warp(1_790_000_000);
        token = new BlockableUSDC();
        usdc = token;
        vault = _deployVault();
        usdc.mint(owner, 100_000_000);
        vm.prank(owner);
        usdc.approve(address(vault), type(uint256).max);
    }

    /// Accepted risk: while the vault is blocked, nothing can leave it, and nothing is lost.
    function test_F03_aBlockedVaultCantPayOutAndKeepsEveryBalanceIntact() public {
        _openJob();
        token.setBlocked(address(vault), true);

        uint64 version = _version();
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(BlockableUSDC.Blocked.selector, address(vault)));
        vault.release(JOB, "op-1", payee, 100_000, version, _noApproval());

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(BlockableUSDC.Blocked.selector, address(vault)));
        vault.closeJob(JOB);

        // Every revert rolled back: the job is still active and still owed its money.
        assertEq(uint8(vault.getJob(JOB).status), uint8(JobVault.Status.Active));
        assertEq(vault.available(JOB), BUDGET);
        assertEq(vault.accounted(), BUDGET);

        // Once the issuer lifts the block, the owner gets everything back.
        token.setBlocked(address(vault), false);
        uint256 before = usdc.balanceOf(owner);
        vm.prank(owner);
        vault.closeJob(JOB);
        assertEq(usdc.balanceOf(owner) - before, BUDGET);
    }

    /// An owner the issuer has blocked can't close their job: the payout reverts and the job stays open.
    function test_F03_aBlockedOwnerCantCloseButTheJobStaysSafe() public {
        _openJob();
        token.setBlocked(owner, true);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(BlockableUSDC.Blocked.selector, owner));
        vault.closeJob(JOB);
        assertEq(uint8(vault.getJob(JOB).status), uint8(JobVault.Status.Active));
        assertEq(vault.available(JOB), BUDGET);
    }
}

/// @dev F-09: the vault credits what it was asked to pull, not what arrived.
contract JobVaultFeeTokenTest is BaseTest {
    function setUp() public override {
        vm.warp(1_790_000_000);
        usdc = new FeeUSDC();
        vault = _deployVault();
        usdc.mint(owner, 100_000_000);
        vm.prank(owner);
        usdc.approve(address(vault), type(uint256).max);
    }

    /// Accepted risk: with a token that skims transfers the vault would owe more than it holds.
    /// USDC takes no fee, so this documents the assumption rather than a reachable state.
    function test_F09_aFeeOnTransferTokenWouldLeaveTheVaultShort() public {
        vm.prank(owner);
        vault.createJob(JOB, _params());
        vm.prank(owner);
        vault.fund(JOB, 100_000);
        assertEq(vault.accounted(), 100_000);
        assertEq(usdc.balanceOf(address(vault)), 99_000);
    }
}
