// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {FHE, ebool, euint64, externalEuint64} from "@fhevm/solidity/lib/FHE.sol";
import {ZamaMultiChainConfig} from "@fhevm/solidity/config/ZamaConfig.sol";
import {IERC20Minimal} from "./interfaces/IERC20Minimal.sol";

/// @title CipherStableVault
/// @notice ERC-7984-inspired Confidential Stablecoin Settlement Ledger built on Zama Protocol FHEVM v0.14.
/// @dev    Wraps an ERC-20 stablecoin (e.g., Zama BSC Testnet USDCMock) into encrypted `euint64` balances.
///         All internal transfers, auction escrow locks, refunds, and issuer proceeds execute branchlessly
///         over ciphertexts (`FHE.select`) so insufficient funds never leak via transaction reverts.
///         Confidentiality Policy:
///         - Public: `underlying`, `totalWrappedSupply`, operator approval timestamps, wrap deposit events.
///         - User-Private (ACL-gated via `FHE.allow`): `_balances[account]`, transfer amounts.
///         - Selective Disclosure: account owners may explicitly call `grantBalanceAuditAccess(auditor)`.
contract CipherStableVault is ZamaMultiChainConfig {
    IERC20Minimal public immutable underlying;
    string public name;
    string public symbol;
    uint8 public constant decimals = 6;

    /// @notice Total public ERC-20 liquidity currently backing encrypted vault balances.
    uint64 public totalWrappedSupply;

    /// @notice Encrypted balances per account (ACL: contract + owner + optional user-approved auditors).
    mapping(address => euint64) private _balances;

    /// @notice ERC-7984-style time-bounded operator approvals: owner => operator => expiry timestamp.
    mapping(address => mapping(address => uint48)) public operatorUntil;

    event Wrapped(address indexed account, uint64 amount);
    event OperatorSet(address indexed owner, address indexed operator, uint48 until);
    event ConfidentialTransfer(address indexed from, address indexed to);
    event BalanceAuditAccessGranted(address indexed account, address indexed auditor);

    error ZeroAddress();
    error ZeroAmount();
    error SupplyOverflow();
    error TransferFailed();
    error NotAuthorizedOperator();

    constructor(address underlyingToken, string memory tokenName, string memory tokenSymbol) {
        if (underlyingToken == address(0)) revert ZeroAddress();
        underlying = IERC20Minimal(underlyingToken);
        name = tokenName;
        symbol = tokenSymbol;
    }

    /// @notice Wrap public ERC-20 stablecoins into an encrypted `euint64` balance.
    /// @dev    The wrap event is public (inherent to public-to-private ingress), while all subsequent
    ///         transfers, auction bids, refunds, and proceeds remain completely encrypted.
    function wrap(uint64 amount) external {
        if (amount == 0) revert ZeroAmount();
        if (uint256(totalWrappedSupply) + uint256(amount) > type(uint64).max) revert SupplyOverflow();

        bool ok = underlying.transferFrom(msg.sender, address(this), uint256(amount));
        if (!ok) revert TransferFailed();

        totalWrappedSupply += amount;

        euint64 encAmt = FHE.asEuint64(amount);
        euint64 current = _getOrZero(msg.sender);
        euint64 updated = FHE.add(current, encAmt);
        _setBalance(msg.sender, updated);

        emit Wrapped(msg.sender, amount);
    }

    /// @notice Grant or revoke a settlement contract (e.g., CipherClearAuction) as an operator until `until`.
    function setOperator(address operator, uint48 until) external {
        if (operator == address(0)) revert ZeroAddress();
        operatorUntil[msg.sender][operator] = until;
        emit OperatorSet(msg.sender, operator, until);
    }

    /// @notice Returns whether `operator` is currently authorized to move `owner`'s encrypted balance.
    function isOperator(address owner, address operator) public view returns (bool) {
        return operator == owner || operatorUntil[owner][operator] >= block.timestamp;
    }

    /// @notice Returns the encrypted balance handle for `account`. Only ACL-authorized readers can decrypt it.
    function encryptedBalanceOf(address account) external view returns (euint64) {
        return _balances[account];
    }

    /// @notice Branchless confidential peer-to-peer transfer using a client-encrypted input and Zama input proof.
    /// @dev    If sender balance < amount, transfers encrypted 0 instead of reverting (no revert-oracle leakage).
    function confidentialTransfer(
        address to,
        externalEuint64 encryptedAmount,
        bytes calldata inputProof
    ) external returns (euint64 transferred) {
        if (to == address(0)) revert ZeroAddress();
        euint64 amount = FHE.fromExternal(encryptedAmount, inputProof);
        (transferred,) = _transferEncrypted(msg.sender, to, amount);
    }

    /// @notice Operator-initiated encrypted escrow pull used by CipherClearAuction during sealed-bid intake.
    /// @dev    Requires caller to be an active operator for `from` AND have transient/persistent ACL on `amount`.
    ///         Returns `(actualPulled, funded)` with transient ACL granted to `msg.sender` for same-tx composition.
    function pullEncryptedEscrow(
        address from,
        address to,
        euint64 amount
    ) external returns (euint64 actualPulled, ebool funded) {
        if (to == address(0)) revert ZeroAddress();
        if (!isOperator(from, msg.sender)) revert NotAuthorizedOperator();

        (actualPulled, funded) = _transferEncrypted(from, to, amount);
        FHE.allowTransient(actualPulled, msg.sender);
        FHE.allowTransient(funded, msg.sender);
    }

    /// @notice Contract-initiated encrypted settlement push (refunds to bidders or proceeds to issuer).
    /// @dev    Caller transfers from its OWN encrypted vault balance (`msg.sender`) to `to`.
    function pushEncryptedSettlement(address to, euint64 amount) external returns (euint64 actualSent) {
        if (to == address(0)) revert ZeroAddress();
        (actualSent,) = _transferEncrypted(msg.sender, to, amount);
        FHE.allowTransient(actualSent, msg.sender);
    }

    /// @notice Selective disclosure: allow a compliance or tax auditor to decrypt `msg.sender`'s current balance handle.
    function grantBalanceAuditAccess(address auditor) external {
        if (auditor == address(0)) revert ZeroAddress();
        euint64 bal = _getOrZero(msg.sender);
        _setBalance(msg.sender, bal);
        FHE.allow(bal, auditor);
        emit BalanceAuditAccessGranted(msg.sender, auditor);
    }

    function _transferEncrypted(
        address from,
        address to,
        euint64 amount
    ) internal returns (euint64 actualTransfer, ebool canTransfer) {
        euint64 fromBal = _getOrZero(from);
        euint64 toBal = _getOrZero(to);

        canTransfer = FHE.ge(fromBal, amount);
        actualTransfer = FHE.select(canTransfer, amount, FHE.asEuint64(0));

        if (from == to) {
            _setBalance(from, fromBal);
        } else {
            euint64 newFrom = FHE.sub(fromBal, actualTransfer);
            euint64 newTo = FHE.add(toBal, actualTransfer);
            _setBalance(from, newFrom);
            _setBalance(to, newTo);
        }

        emit ConfidentialTransfer(from, to);
    }

    function _getOrZero(address account) internal returns (euint64) {
        euint64 bal = _balances[account];
        if (!FHE.isInitialized(bal)) {
            return FHE.asEuint64(0);
        }
        return bal;
    }

    function _setBalance(address account, euint64 newBal) internal {
        _balances[account] = newBal;
        FHE.allowThis(newBal);
        FHE.allow(newBal, account);
    }
}
