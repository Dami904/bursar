# Bursar: pre-audit security review for Olympix

## 1. Summary

- **Project:** Bursar (`bursar/`, Foundry project in `bursar/contracts`)
- **Date:** 2026-12-01
- **Review level:** Max (Critical, High, Medium and Low), plus Slither static analysis and Foundry unit, fuzz and invariant tests
- **Solidity compiler:** 0.8.30 (`0.8.30+commit.73712a01`), optimizer on, 200 runs. `evm_version` is not set in `foundry.toml`, so Foundry's default applies; the build metadata shows `osaka` (see F-07).
- **Dependencies:** OpenZeppelin Contracts at `cab19933c33c2ad1d4c7a84864a3601dddfd16f3`, forge-std at `bf647bd6046f2f7da30d0c2bf435e5c76a780c1b` (installed from the repository's pinned submodule commits).

**What was reviewed, and what was not deployed.** The contracts already deployed on Arc mainnet are immutable and run an earlier version of this source (before commit `f75d022`). This review is of the repository source as it stands. Nothing was deployed, and no deployment file, script or UI was touched. The fixes below take effect only in a new deployment.

### Reviewed files

In scope: every production Solidity contract in `bursar/contracts/src`. Tests, mocks, deploy scripts and dependencies are out of scope.

| File                                   | SHA-256 before the review                                          | SHA-256 after the fixes                                                        |
| -------------------------------------- | ------------------------------------------------------------------ | ------------------------------------------------------------------------------ |
| `bursar/contracts/src/JobVault.sol`    | `32a2d6e4d6afbf0e5e1e6b16bdf1f5dd83249a3cea3c31b16b5e682117a1365d` | `a3f8897f5ffbdc76b154cbea6d21a356d0e1cf672f3219fa95b04ab452622887`             |
| `bursar/contracts/src/AuditAnchor.sol` | `5fd5871ef29df62dca5b7301e0fc752833b0391e2d83b7368502f0d1b30f498d` | `5fd5871ef29df62dca5b7301e0fc752833b0391e2d83b7368502f0d1b30f498d` (unchanged) |

### Behavior changes made by the fixes

No function signature, event, error or storage layout changed, so the ABI and the off-chain code that uses it are unaffected. Three behavior changes, all in `JobVault.sol`:

1. The constructor now reverts with `InvalidParams` if the USDC address has no code (F-06).
2. `createJob` now reverts with `InvalidParams` if the agent wallet is the vault's own address (F-05).
3. `setPayee` now reverts with `InvalidParams` if the payee is the vault's own address (F-05).

The rest of the diff is comments: the issuer-blocklist custody assumption (F-03) and the refund attribution trust assumption (F-01).

## 2. Findings

Line numbers refer to the source after the fixes. IDs F-01 to F-15 were assigned when the first review and the first Slither run finished and are used unchanged everywhere else. Nothing new was found in the re-review after the fixes.

| ID   | Severity      | Source                            | Title                                                                                                                          | File and line                                                    | Status         | Fix, or why it is still open                                                                                                                                                         |
| ---- | ------------- | --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------- | -------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| F-01 | High          | Review                            | A compromised operator can credit another job's returned USDC to its own job                                                   | `JobVault.sol:342-361` (`refund`, check at 349)                  | Open           | `refund` proves that unaccounted USDC arrived, not whose it is; fixing it means changing how refunds work (new vault design), so it needs your decision. Now documented in the code. |
| F-02 | Medium        | Review                            | Job id can be squatted by anyone who sees a pending `createJob`                                                                | `JobVault.sol:162-184` (`createJob`)                             | Open           | Binding ids to their creator changes how ids are made and needs a new vault; Bursar already freezes a job whose creator is not the signed-in owner.                                  |
| F-03 | Medium        | Review                            | One USDC issuer block on the vault freezes every job's funds                                                                   | `JobVault.sol:265-277`, `284-322`, `342-361` (all transfers out) | Accepted risk  | No contract-side route can bypass an issuer block; the assumption is now stated in the contract's documentation.                                                                     |
| F-04 | Low           | Review                            | Policy errors carry no job id, amount or limit                                                                                 | `JobVault.sol:125-129` (errors), `284-322` (`release`)           | Open           | Adding parameters changes the error ABI that Bursar's off-chain decoder uses, and that code is outside this review's scope.                                                          |
| F-05 | Low           | Review                            | The vault's own address was accepted as a payee or agent wallet, turning a payout into unattributed surplus (which feeds F-01) | `JobVault.sol:162-167`, `233-234`                                | Fixed          | `createJob` and `setPayee` now revert with `InvalidParams` for `address(this)`.                                                                                                      |
| F-06 | Low           | Review                            | The constructor accepted a USDC address with no code                                                                           | `JobVault.sol:149-154`                                           | Fixed          | The constructor now reverts with `InvalidParams` when the token address has no code. Arc's USDC at `0x3600...0000` has code (1,798 bytes on Arc mainnet).                            |
| F-07 | Informational | Review                            | `evm_version` is not pinned in `foundry.toml`, so the target EVM depends on the Foundry version                                | `bursar/contracts/foundry.toml`                                  | Open           | Outside the files this review may change; decide which EVM version Arc should be built for and pin it.                                                                               |
| F-08 | Informational | Review                            | `AuditAnchor` reports a zero operator address as `NotOperator`                                                                 | `AuditAnchor.sol:28-31`                                          | Accepted risk  | Cosmetic; a dedicated error would change the ABI.                                                                                                                                    |
| F-09 | Informational | Review                            | Deposits credit the requested amount, not the amount received, so a fee-on-transfer token would leave the vault short          | `JobVault.sol:392-404` (`_fund`)                                 | Accepted risk  | USDC takes no fee and the token is fixed at deployment; a balance-delta check would add cost for a case that cannot occur with USDC.                                                 |
| F-10 | Informational | Review                            | Owner setters still run on a closed job (they bump the policy version, move no money)                                          | `JobVault.sol:206-245`                                           | Accepted risk  | No money or access effect; a revert on closed jobs would change behavior Bursar may rely on.                                                                                         |
| F-11 | Low           | Slither (`timestamp`)             | `createJob` compares `block.timestamp` with the job's expiry                                                                   | `JobVault.sol:162-165`                                           | Accepted risk  | Expiries are measured in chain time on purpose; a few seconds of drift do not matter.                                                                                                |
| F-12 | Low           | Slither (`timestamp`)             | `release` compares `block.timestamp` with the job's expiry and the spending window                                             | `JobVault.sol:284-322`                                           | Accepted risk  | Same reason as F-11; boundaries are pinned by tests.                                                                                                                                 |
| F-13 | Low           | Slither (`timestamp`)             | `_checkApproval` compares `block.timestamp` with the approval deadline                                                         | `JobVault.sol:417-434`                                           | Accepted risk  | Same reason as F-11; the deadline boundary is pinned by a test.                                                                                                                      |
| F-14 | Low           | Slither (`timestamp`)             | `anchor` flagged for comparing decision counts                                                                                 | `AuditAnchor.sol:37-46`                                          | False positive | The compared values are decision counts, not time; Slither flags it only because the stored struct also holds a timestamp.                                                           |
| F-15 | Informational | Slither (`cyclomatic-complexity`) | `release` has complexity 13                                                                                                    | `JobVault.sol:284-322`                                           | Accepted risk  | The checks are a flat, fixed-order list on purpose so they read line for line against `packages/policy`; the order is pinned by a test.                                              |

Notes on how the findings were rated:

- F-01: one reviewer rated it Critical and the other High. It is rated High here because it needs a leaked operator key and a return that is sitting in the vault waiting for its refund call. It cannot touch money already credited to a job (tested).
- F-02: one reviewer rated it High. It is rated Medium here because it can block job creation but cannot move money, and Bursar freezes such a job instead of adopting it. This was previously raised as JV-02 in `docs/AUDIT-2026-10-07.md`.
- Slither with the repository's `slither.config.json` reports 0 results. That config turns off the `timestamp` and `cyclomatic-complexity` detectors, so those five results were found by running Slither without it (F-11 to F-15).

## 3. Tests

**Command run** (from the project root):

```
cd bursar/contracts && forge test
```

**Result:** 84 passed, 0 failed, 0 skipped (62 existing tests plus 22 added in this review). Fuzz runs: 1000. Invariant runs: 256, depth 64. `forge fmt --check` passes.

| Test file                                       | Passed | Failed |
| ----------------------------------------------- | ------ | ------ |
| `test/JobVault.t.sol` (existing)                | 47     | 0      |
| `test/JobVault.invariant.t.sol` (existing)      | 5      | 0      |
| `test/JobVault.delegation.t.sol` (existing)     | 4      | 0      |
| `test/PolicyParity.t.sol` (existing)            | 1      | 0      |
| `test/AuditAnchor.t.sol` (existing)             | 5      | 0      |
| `test/JobVault.review.t.sol` (new, 3 contracts) | 22     | 0      |

New tests in `test/JobVault.review.t.sol`, by finding:

| Finding | Tests                                                                                                                                                                                         |
| ------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| F-01    | `test_F01_compromisedOperatorCanCaptureAnotherJobsPendingReturn`, `test_F01_capturingNeedsUnaccountedUsdcAndNeverTouchesAccountedFunds`, `testFuzz_F01_refundNeverCreditsMoreThanWhatArrived` |
| F-02    | `test_F02_anyoneCanSquatAJobIdBeforeTheOwnerCreatesIt`, `test_F02_moneyPaidIntoASquattedJobGoesToTheSquatter`, `test_F02_squatterHasNoPowerOverOtherJobs`                                     |
| F-03    | `test_F03_aBlockedVaultCantPayOutAndKeepsEveryBalanceIntact`, `test_F03_aBlockedOwnerCantCloseButTheJobStaysSafe`                                                                             |
| F-04    | `test_F04_policyErrorsCarryNoContext`                                                                                                                                                         |
| F-05    | `test_F05_theVaultCannotBeAJobsAgentWallet`, `test_F05_theVaultCannotBeAPayee`, `test_F05_ordinaryPayeesAndAgentWalletsStillWork`                                                             |
| F-06    | `test_F06_constructorRejectsATokenAddressWithNoCode`, `test_F06_constructorRejectsAZeroOperatorAndAcceptsARealToken`                                                                          |
| F-07    | None (build configuration, not contract behavior)                                                                                                                                             |
| F-08    | `test_F08_anchorConstructorReportsAZeroOperatorAsNotOperator`                                                                                                                                 |
| F-09    | `test_F09_aFeeOnTransferTokenWouldLeaveTheVaultShort`                                                                                                                                         |
| F-10    | `test_F10_settersOnAClosedJobMoveNoMoneyAndDontReopenIt`                                                                                                                                      |
| F-11    | `test_F11_createJobExpiryMustBeStrictlyInTheFuture`                                                                                                                                           |
| F-12    | `test_F12_releaseIsAllowedUntilTheSecondBeforeExpiryAndWindowResetsExactlyAtItsEnd`                                                                                                           |
| F-13    | `test_F13_anApprovalIsValidThroughItsDeadlineSecondAndNotAfter`                                                                                                                               |
| F-14    | `test_F14_anchorStampsTheBlockTimeAndAllowsAnEqualDecisionCount`                                                                                                                              |
| F-15    | `test_F15_releaseReportsTheFirstBrokenRuleInTheDocumentedOrder`                                                                                                                               |

How to read them:

- The tests for F-05 and F-06 were run against the original `JobVault.sol`: `test_F05_theVaultCannotBeAJobsAgentWallet`, `test_F05_theVaultCannotBeAPayee` and `test_F06_constructorRejectsATokenAddressWithNoCode` fail there and pass with the fixes.
- Tests for findings that are still open (F-01, F-02, F-04, F-08, F-09, F-10) pin down today's behavior. If you later fix one of them, its test has to change on purpose.
- The existing tests (parity vectors, invariants, delegation, window, refund) all still pass unchanged.

**Slither** (Slither 0.11.6, from `bursar/contracts`):

```
slither . --json /tmp/slither-final-cfg.json
slither . --config-file <empty config {}> --json /tmp/slither-final.json --filter-paths "lib/|test/|script/"
```

The first run uses the repository config: 0 results. The second runs all default detectors on the two source files: 5 results (F-11 to F-15). Both were run before and after the fixes with the same results.

## 4. Open items

Every finding not marked Fixed:

| ID               | Status         | Risk in plain language                                                                                                                                                                                                                                                                                                       | What you need to decide                                                                                                                                                                                                                                                                                                                                              |
| ---------------- | -------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| F-01             | Open           | If Bursar's operator key leaks, an attacker can wait until an agent wallet sends a failed payment's money back to the vault, then credit that money to a job the attacker owns and withdraw it. Money already credited to a job is not exposed. The window is the time between the return arriving and Bursar's refund call. | Whether to change refunds in the next vault version so a return is tied to its sender (for example, `refund` pulls the money from the agent wallet itself), or to accept this as part of the operator-key trust model. Either way, tell Olympix which. The text in `docs/THREAT_MODEL.md` item 5 only mentions mix-ups inside one job, so you may want to update it. |
| F-02             | Open           | Someone watching pending transactions can create your job id first. Your own creation then fails and that id is unusable. No money is lost, and Bursar freezes such a job. Money paid into a squatted job belongs to the squatter, which is why the off-chain check before funding matters.                                  | Whether to bind ids to their creator on-chain in the next vault version (for example, the creator's address as part of the id).                                                                                                                                                                                                                                      |
| F-03             | Accepted risk  | If the USDC issuer blocks the vault's address, nobody can withdraw from any job until the block is lifted (balances stay intact, tested). A blocked owner likewise cannot close their own job.                                                                                                                               | Whether to document an incident procedure, or to split custody across several vault addresses in a future design.                                                                                                                                                                                                                                                    |
| F-04             | Open           | When a payment is refused, the error does not say which job, amount or limit caused it. This costs monitoring convenience only.                                                                                                                                                                                              | Whether to add parameters to these errors in the next vault version. That changes the ABI and Bursar's error decoding.                                                                                                                                                                                                                                               |
| F-07             | Open           | The EVM version the contracts are built for depends on the Foundry version (the build here used `osaka`). A different Foundry could build different bytecode. The build is not pinned, so this is a reproducibility risk.                                                                                                    | Pin `evm_version` in `foundry.toml` to the version Arc supports. This review was not allowed to change that file.                                                                                                                                                                                                                                                    |
| F-08             | Accepted risk  | Deploying `AuditAnchor` with a zero operator fails with a misleading error name. No funds or access are affected.                                                                                                                                                                                                            | None, unless you want a clearer error in a future deployment.                                                                                                                                                                                                                                                                                                        |
| F-09             | Accepted risk  | If the token were ever one that takes a fee on transfer, the vault would owe more than it holds. USDC does not do this.                                                                                                                                                                                                      | Confirm the vault will only ever be deployed with USDC.                                                                                                                                                                                                                                                                                                              |
| F-10             | Accepted risk  | The owner can still change rules on a closed job. No money moves and the job stays closed.                                                                                                                                                                                                                                   | None.                                                                                                                                                                                                                                                                                                                                                                |
| F-11, F-12, F-13 | Accepted risk  | Expiry, window and approval deadlines use chain time, which can drift by a few seconds. At hour-long windows this does not matter.                                                                                                                                                                                           | Confirm chain-time deadlines are acceptable (they are by design).                                                                                                                                                                                                                                                                                                    |
| F-14             | False positive | Slither confused a decision-count comparison with a time comparison.                                                                                                                                                                                                                                                         | None.                                                                                                                                                                                                                                                                                                                                                                |
| F-15             | Accepted risk  | `release` is one long list of checks. It is kept flat so it matches the off-chain policy engine line for line.                                                                                                                                                                                                               | None.                                                                                                                                                                                                                                                                                                                                                                |

Also worth knowing: the vaults already on Arc mainnet and testnet do not have F-05, F-06 or the earlier post-close refund fix, because they run code from before `f75d022` and cannot be changed. Any change you adopt applies only to a new deployment, which would also mean new Bursar configuration for the new addresses.

## 5. Audit Provenance

First review (before the fixes), exactly as the reviewers produced it:

| Subagent         | Dispatched | Files audited | Corpus rules cited                                                                                                         |
| ---------------- | ---------- | ------------- | -------------------------------------------------------------------------------------------------------------------------- |
| solidity-auditor | yes        | 9             | direct-erc20-transfer-bypasses-internal-ledger, centralized-stable-blocklist-frozen-vault, custom-error-context-parameters |

| Subagent           | Dispatched | Files audited | Corpus rules cited |
| ------------------ | ---------- | ------------- | ------------------ |
| functional-auditor | yes        | 7             | —                  |

Re-review after the fixes, exactly as the reviewers produced it:

| Subagent         | Dispatched | Files audited | Corpus rules cited              |
| ---------------- | ---------- | ------------- | ------------------------------- |
| solidity-auditor | yes        | 5             | custom-error-context-parameters |

| Subagent           | Dispatched | Files audited | Corpus rules cited |
| ------------------ | ---------- | ------------- | ------------------ |
| functional-auditor | yes        | 5             | —                  |

Notes: both reviews targeted chain ID 5042 (Arc mainnet). In its first report the functional reviewer described 5042 as Arc Testnet; that label is wrong (Arc Testnet is 5042002) and had no effect on its findings, because neither contract contains a hardcoded chain value. This is a best-effort review and is not a substitute for the Olympix audit or another independent audit.
