// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ISignatureTransfer} from "permit2-relay/src/interfaces/ISignatureTransfer.sol";

import {IRelayRouter} from "../../src/interfaces/IRelayRouter.sol";

/// @notice A contract with the batch witness function of Permit2 that checks no signature, no nonce and no
///         deadline. It answers with the domain of Permit2 for its own address, as the proxy's `setPermit2`
///         demands. The test sets what it does with the transfers, and one call that it makes before them.
contract HostilePermit2 {
    enum Mode {
        // Move the requested amounts from `owner`, as Permit2 does
        Honest,
        // Move the amounts that the test set, one for each entry of the permit, from `owner`
        SetAmounts,
        // Move the requested amounts from the funds of this contract, not from `owner`
        OwnFunds,
        // Move the requested amounts from `owner`, then take them from the router with its cleanup function
        TakeBackThroughRouter
    }

    bytes32 public DOMAIN_SEPARATOR;
    Mode public mode;
    uint256[] public amounts;
    address public callTarget;
    bytes public callData;
    bool public callSucceeded;
    bytes public callReturnData;

    constructor() {
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,uint256 chainId,address verifyingContract)"),
                keccak256("Permit2"),
                block.chainid,
                address(this)
            )
        );
    }

    function setDomainSeparator(bytes32 domainSeparator) external {
        DOMAIN_SEPARATOR = domainSeparator;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function setAmounts(uint256[] calldata amounts_) external {
        mode = Mode.SetAmounts;
        amounts = amounts_;
    }

    function setCall(address target, bytes calldata data) external {
        callTarget = target;
        callData = data;
    }

    function permitWitnessTransferFrom(
        ISignatureTransfer.PermitBatchTransferFrom memory permit,
        ISignatureTransfer.SignatureTransferDetails[] calldata transferDetails,
        address owner,
        bytes32,
        string calldata,
        bytes calldata
    ) external {
        if (callTarget != address(0)) {
            (callSucceeded, callReturnData) = callTarget.call(callData);
        }

        for (uint256 i = 0; i < transferDetails.length; i++) {
            IERC20 token = IERC20(permit.permitted[i].token);
            address to = transferDetails[i].to;
            uint256 amount = mode == Mode.SetAmounts ? amounts[i] : transferDetails[i].requestedAmount;

            if (mode == Mode.OwnFunds) {
                token.transfer(to, amount);
            } else {
                token.transferFrom(owner, to, amount);
            }

            if (mode == Mode.TakeBackThroughRouter) {
                address[] memory tokens = new address[](1);
                tokens[0] = address(token);
                address[] memory recipients = new address[](1);
                recipients[0] = address(this);
                IRelayRouter(to).cleanupErc20s(tokens, recipients, new uint256[](1), "");
            }
        }
    }
}
