// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {stdError} from "forge-std/StdError.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ISignatureTransfer} from "permit2-relay/src/interfaces/ISignatureTransfer.sol";
import {SignatureVerification} from "permit2-relay/src/libraries/SignatureVerification.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";

import {Call3Value} from "../src/common/Multicall3.sol";
import {IRelayRouter} from "../src/interfaces/IRelayRouter.sol";
import {RelayApprovalProxy} from "../src/RelayApprovalProxy.sol";
import {RelayApprovalProxy_NonTstore} from "../src/RelayApprovalProxy_NonTstore.sol";
import {RelayApprovalProxyBase} from "../src/RelayApprovalProxyBase.sol";
import {RelayRouter} from "../src/RelayRouter.sol";
import {RelayRouter_NonTstore} from "../src/RelayRouter_NonTstore.sol";
import {TailEtcher, TailTyped} from "./invariant/LimitOrderTailBase.sol";
import {HostilePermit2} from "./mocks/HostilePermit2.sol";
import {TestERC20} from "./mocks/TestERC20.sol";
import {TestERC3009Fee} from "./mocks/TestERC3009Fee.sol";

/// @notice The entry points with a Permit2 that the owner allowed (`allowedPermit2TransferAndMulticall` and
///         `allowedPermit2TransferAndMulticallWithTail`). The allowed contract here checks no signature, so each
///         test shows what the proxy holds when that contract is wrong: the router gets the full amount of each
///         permitted token or the call reverts, the contract cannot start another proxy call, and a user who did
///         not approve the contract loses nothing.
abstract contract AllowedPermit2Suite is TailTyped {
    uint256 constant AMOUNT = 1 ether;
    bytes constant NO_SIGNATURE = "the allowed contract checks no signature";

    address router;
    RelayApprovalProxyBase proxy;
    HostilePermit2 allowed;
    TestERC20 token;

    /// @dev Approved the allowed contract, as a user of that Permit2 does
    address user = makeAddr("user");
    /// @dev Approved the canonical Permit2 and the proxy, and not the allowed contract
    address victim;
    uint256 victimKey;

    address relayer = makeAddr("relayer");
    address refundTo = makeAddr("refundTo");
    address bob = makeAddr("bob");

    /// @dev Deploy a router and a proxy that this contract owns, with the canonical Permit2
    function _deploy() internal virtual returns (address router_, RelayApprovalProxyBase proxy_);

    function setUp() public {
        new TailEtcher().etch();
        (router, proxy) = _deploy();
        allowed = new HostilePermit2();
        proxy.setPermit2(address(allowed), true);
        token = new TestERC20();

        (victim, victimKey) = makeAddrAndKey("victim");
        token.mint(user, 10 * AMOUNT);
        token.mint(victim, 10 * AMOUNT);
        vm.prank(user);
        token.approve(address(allowed), type(uint256).max);
        vm.startPrank(victim);
        token.approve(PERMIT2, type(uint256).max);
        token.approve(address(proxy), type(uint256).max);
        vm.stopPrank();
    }

    // The owner's list

    function test_onlyTheOwnerAllowsAPermit2() public {
        address other = address(new HostilePermit2());
        vm.prank(bob);
        vm.expectRevert(Ownable.Unauthorized.selector);
        proxy.setPermit2(other, true);
        assertFalse(proxy.isPermit2(other));

        vm.expectEmit(address(proxy));
        emit RelayApprovalProxyBase.Permit2Updated(other, true);
        proxy.setPermit2(other, true);
        assertTrue(proxy.isPermit2(other));
    }

    /// @notice `setPermit2` allows only a contract that answers with the domain of Permit2 for its own address and
    ///         chain. A copy of Permit2 that answers with the domain of the canonical one takes the signatures that
    ///         users made for the canonical one, so the owner cannot allow it
    function test_onlyAContractWithItsOwnPermit2DomainIsAllowed() public {
        address[4] memory withoutTheFunction = [address(0), bob, router, address(proxy)];
        for (uint256 i = 0; i < withoutTheFunction.length; i++) {
            vm.expectRevert(bytes(""));
            proxy.setPermit2(withoutTheFunction[i], true);
            assertFalse(proxy.isPermit2(withoutTheFunction[i]));
        }

        address copy = makeAddr("a copy of Permit2");
        vm.etch(copy, PERMIT2.code);
        assertEq(ISignatureTransfer(copy).DOMAIN_SEPARATOR(), ISignatureTransfer(PERMIT2).DOMAIN_SEPARATOR());
        vm.expectRevert(RelayApprovalProxyBase.InvalidPermit2.selector);
        proxy.setPermit2(copy, true);
        assertFalse(proxy.isPermit2(copy));

        HostilePermit2 other = new HostilePermit2();
        other.setDomainSeparator(keccak256("a different domain"));
        vm.expectRevert(RelayApprovalProxyBase.InvalidPermit2.selector);
        proxy.setPermit2(address(other), true);
        assertFalse(proxy.isPermit2(address(other)));

        // The domain of this one holds the chain id of its deployment, and the chain id is now a different one
        HostilePermit2 fromAnotherChain = new HostilePermit2();
        vm.chainId(block.chainid + 1);
        vm.expectRevert(RelayApprovalProxyBase.InvalidPermit2.selector);
        proxy.setPermit2(address(fromAnotherChain), true);
        assertFalse(proxy.isPermit2(address(fromAnotherChain)));
    }

    /// @notice The owner can also allow the canonical Permit2. A fill through the entry points with a named Permit2
    ///         then needs the user's signature for the canonical Permit2, with the same witness and the same relayer
    function test_theCanonicalPermit2OnTheListChecksTheSignature() public {
        proxy.setPermit2(PERMIT2, true);
        Call3Value[] memory calls = _transfer(bob, AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(address(token), AMOUNT);
        bytes memory signature =
            _signDigest(victimKey, _relayerDigest(permit, address(proxy), relayer, refundTo, calls));

        vm.expectRevert(SignatureVerification.InvalidSigner.selector);
        vm.prank(bob);
        proxy.allowedPermit2TransferAndMulticall(PERMIT2, victim, permit, calls, refundTo, address(0), META, signature);

        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticall(PERMIT2, victim, permit, calls, refundTo, address(0), META, signature);
        assertEq(token.balanceOf(bob), AMOUNT);

        permit.nonce = 2;
        RelayApprovalProxyBase.SweepWithMinimum memory tail = _tail(bob);
        signature = _signDigest(victimKey, _tailDigest(permit, address(proxy), relayer, refundTo, tail));
        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticallWithTail(
            PERMIT2, victim, permit, new Call3Value[](0), tail, refundTo, META, signature
        );
        assertEq(token.balanceOf(bob), 2 * AMOUNT);
        assertEq(token.balanceOf(victim), 8 * AMOUNT);
    }

    /// @notice The proxy allows no Permit2 at deploy. The Permit2 of the constructor has entry points of its own,
    ///         and the entry points with a named Permit2 do not take it until the owner allows it
    function test_noPermit2IsAllowedAtDeploy() public {
        (, RelayApprovalProxyBase fresh) = _deploy();
        assertFalse(fresh.isPermit2(PERMIT2));
        assertFalse(fresh.isPermit2(address(allowed)));

        assertFalse(proxy.isPermit2(PERMIT2));
        vm.expectRevert(RelayApprovalProxyBase.InvalidPermit2.selector);
        _fill(PERMIT2, victim, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT));
    }

    function test_anAddressThatIsNotAllowedRevertsAndIsNotCalled() public {
        HostilePermit2 other = new HostilePermit2();
        vm.prank(user);
        token.approve(address(other), type(uint256).max);

        vm.expectCall(address(other), bytes(""), 0);
        vm.expectRevert(RelayApprovalProxyBase.InvalidPermit2.selector);
        _fill(address(other), user, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT));

        vm.expectRevert(RelayApprovalProxyBase.InvalidPermit2.selector);
        _fillWithTail(address(other), user, _permit(address(token), AMOUNT), _tail(bob));
        assertEq(token.balanceOf(user), 10 * AMOUNT);
    }

    /// @notice Removal makes no call to the contract, so the owner can remove a contract that answers no more
    function test_removingAPermit2StopsTheFills() public {
        _fill(address(allowed), user, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT));

        vm.etch(address(allowed), "");
        vm.expectEmit(address(proxy));
        emit RelayApprovalProxyBase.Permit2Updated(address(allowed), false);
        proxy.setPermit2(address(allowed), false);
        assertFalse(proxy.isPermit2(address(allowed)));

        vm.expectRevert(RelayApprovalProxyBase.InvalidPermit2.selector);
        _fill(address(allowed), user, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT));
        assertEq(token.balanceOf(bob), AMOUNT);
    }

    // The transfer

    function test_anAllowedPermit2MovesTheTokensAndTheMulticallRuns() public {
        vm.expectEmit(address(proxy));
        emit RelayApprovalProxyBase.FundsMovement(user, router, address(token), AMOUNT, META);
        _fill(address(allowed), user, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT / 4));

        assertEq(token.balanceOf(user), 9 * AMOUNT);
        assertEq(token.balanceOf(bob), AMOUNT / 4);
        assertEq(token.balanceOf(refundTo), AMOUNT - AMOUNT / 4, "the rest goes to refundTo");
        assertEq(token.balanceOf(router), 0);
    }

    /// @notice `permit2TransferAndMulticall` runs only the multicall when the signature is empty. The entry points
    ///         with a named Permit2 have no such mode: the list is checked, and the named contract is called
    function test_anEmptySignatureDoesNotSkipTheNamedPermit2() public {
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(address(token), AMOUNT);

        vm.expectRevert(RelayApprovalProxyBase.InvalidPermit2.selector);
        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticall(bob, user, permit, new Call3Value[](0), refundTo, address(0), META, "");

        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticall(
            address(allowed), user, permit, _transfer(bob, AMOUNT), refundTo, address(0), META, ""
        );
        assertEq(token.balanceOf(bob), AMOUNT);
        assertEq(token.balanceOf(user), 9 * AMOUNT);
    }

    /// @notice One wei less is what a token that rounds a transfer down delivers
    function test_oneWeiLessThanThePermitNamesReverts() public {
        allowed.setAmounts(_amounts(AMOUNT - 1));
        vm.expectRevert(_insufficientTransfer(address(token)));
        _fill(address(allowed), user, _permit(address(token), AMOUNT), new Call3Value[](0));
        assertEq(token.balanceOf(user), 10 * AMOUNT);
    }

    /// @notice The check is a minimum: more than the permit names fills, and `refundTo` gets all of it
    function test_moreThanThePermitNamesFills() public {
        allowed.setAmounts(_amounts(AMOUNT + 1));
        _fill(address(allowed), user, _permit(address(token), AMOUNT), new Call3Value[](0));
        assertEq(token.balanceOf(refundTo), AMOUNT + 1);
        assertEq(token.balanceOf(router), 0);
    }

    /// @notice The router's balance must grow by the amount. Tokens that were on the router before the fill do
    ///         not count
    function test_tokensAlreadyOnTheRouterDoNotCount() public {
        token.mint(router, AMOUNT);
        allowed.setAmounts(_amounts(0));
        vm.expectRevert(_insufficientTransfer(address(token)));
        _fill(address(allowed), user, _permit(address(token), AMOUNT), new Call3Value[](0));
        assertEq(token.balanceOf(router), AMOUNT);
    }

    /// @notice The permit names the same token two times. The allowed contract moves only the larger of the two
    ///         amounts, so the router's balance grew by each single amount, and not by the total
    function test_theSameTokenTwoTimesComparesWithTheTotal() public {
        ISignatureTransfer.PermitBatchTransferFrom memory permit =
            _permit(address(token), AMOUNT, address(token), 2 * AMOUNT);

        allowed.setAmounts(_amounts(2 * AMOUNT, 0));
        vm.expectRevert(_insufficientTransfer(address(token)));
        _fill(address(allowed), user, permit, new Call3Value[](0));

        allowed.setMode(HostilePermit2.Mode.Honest);
        _fill(address(allowed), user, permit, new Call3Value[](0));
        assertEq(token.balanceOf(refundTo), 3 * AMOUNT);
    }

    function test_eachTokenOfThePermitIsChecked() public {
        TestERC20 second = new TestERC20();
        second.mint(user, AMOUNT);
        vm.prank(user);
        second.approve(address(allowed), type(uint256).max);

        ISignatureTransfer.PermitBatchTransferFrom memory permit =
            _permit(address(token), AMOUNT, address(second), AMOUNT);

        allowed.setAmounts(_amounts(AMOUNT, AMOUNT - 1));
        vm.expectRevert(_insufficientTransfer(address(second)));
        _fill(address(allowed), user, permit, new Call3Value[](0));

        allowed.setAmounts(_amounts(AMOUNT - 1, AMOUNT));
        vm.expectRevert(_insufficientTransfer(address(token)));
        _fill(address(allowed), user, permit, new Call3Value[](0));
        assertEq(token.balanceOf(user), 10 * AMOUNT);

        allowed.setMode(HostilePermit2.Mode.Honest);
        _fill(address(allowed), user, permit, new Call3Value[](0));
        assertEq(token.balanceOf(refundTo), AMOUNT);
        assertEq(second.balanceOf(refundTo), AMOUNT);

        // Each token is compared with its own balance before the fill: what the router held of the second token
        // does not count for it
        second.mint(router, AMOUNT);
        allowed.setAmounts(_amounts(AMOUNT, 0));
        vm.expectRevert(_insufficientTransfer(address(second)));
        _fill(address(allowed), user, permit, new Call3Value[](0));
    }

    /// @notice A total that does not fit in 256 bits cannot reach the router, so the call reverts. If the sum
    ///         wrapped, a permit for almost 2^256 would pass with no transfer
    function test_aTotalAboveUint256Reverts() public {
        allowed.setAmounts(_amounts(0, 0));
        vm.expectRevert(stdError.arithmeticError);
        _fill(
            address(allowed), user, _permit(address(token), type(uint256).max, address(token), 1), new Call3Value[](0)
        );

        token.mint(router, 1);
        allowed.setAmounts(_amounts(0));
        vm.expectRevert(stdError.arithmeticError);
        _fill(address(allowed), user, _permit(address(token), type(uint256).max), new Call3Value[](0));
    }

    function test_aFeeOnTransferTokenReverts() public {
        TestERC3009Fee feeToken = new TestERC3009Fee();
        feeToken.mint(user, AMOUNT);
        vm.prank(user);
        feeToken.approve(address(allowed), type(uint256).max);

        vm.expectRevert(_insufficientTransfer(address(feeToken)));
        _fill(address(allowed), user, _permit(address(feeToken), AMOUNT), new Call3Value[](0));
        assertEq(feeToken.balanceOf(user), AMOUNT);
    }

    function test_aZeroRefundToReverts() public {
        vm.expectRevert(RelayApprovalProxyBase.RefundToCannotBeZeroAddress.selector);
        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticall(
            address(allowed),
            user,
            _permit(address(token), AMOUNT),
            new Call3Value[](0),
            address(0),
            address(0),
            META,
            NO_SIGNATURE
        );
        assertEq(token.balanceOf(user), 10 * AMOUNT);
    }

    function test_theNativeValueGoesThroughTheRouter() public {
        Call3Value[] memory calls = new Call3Value[](1);
        calls[0] = Call3Value({target: bob, allowFailure: false, value: 0.25 ether, callData: ""});

        vm.deal(relayer, 1 ether);
        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticall{value: 1 ether}(
            address(allowed), user, _permit(address(token), AMOUNT), calls, refundTo, address(0), META, NO_SIGNATURE
        );
        assertEq(bob.balance, 0.25 ether);
        assertEq(refundTo.balance, 0.75 ether);
        assertEq(address(proxy).balance + router.balance, 0);
    }

    /// @notice The user signs the NFT recipient, and the router gets the one that the relayer passes
    function test_theNftRecipientIsSignedAndGoesToTheRouter() public {
        proxy.setPermit2(PERMIT2, true);
        Call3Value[] memory calls = _transfer(bob, AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(address(token), AMOUNT);
        // `_relayerDigest` signs the zero address as the NFT recipient
        bytes memory signature =
            _signDigest(victimKey, _relayerDigest(permit, address(proxy), relayer, refundTo, calls));
        vm.expectRevert(SignatureVerification.InvalidSigner.selector);
        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticall(PERMIT2, victim, permit, calls, refundTo, bob, META, signature);

        vm.expectCall(router, abi.encodeCall(IRelayRouter.multicall, (calls, refundTo, bob, META)));
        _fillTo(bob, calls);
        assertEq(token.balanceOf(bob), AMOUNT);
    }

    // An allowed contract that is not Permit2

    /// @notice The allowed contract calls entry points of the proxy during the transfer of a fill, with and without
    ///         a tail. Each call reverts with Reentrancy(), and the fill continues. A function of the owner refuses
    ///         the contract first
    function test_anAllowedPermit2CannotStartAnotherProxyCall() public {
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(address(token), AMOUNT);
        bytes[] memory attempts = new bytes[](5);
        attempts[0] = abi.encodeCall(
            proxy.transferAndMulticall, (new address[](0), new uint256[](0), new Call3Value[](0), bob, address(0), "")
        );
        attempts[1] = abi.encodeCall(
            proxy.allowedPermit2TransferAndMulticall,
            (address(allowed), victim, permit, _transfer(bob, AMOUNT), bob, address(0), "", NO_SIGNATURE)
        );
        attempts[2] = abi.encodeCall(
            proxy.allowedPermit2TransferAndMulticallWithTail,
            (address(allowed), victim, permit, new Call3Value[](0), _tail(bob), bob, "", NO_SIGNATURE)
        );
        attempts[3] = abi.encodeCall(
            proxy.permit2TransferAndMulticall, (victim, permit, new Call3Value[](0), bob, address(0), "", "")
        );
        attempts[4] = abi.encodeCall(proxy.setPermit2, (bob, true));

        for (uint256 i = 0; i < attempts.length; i++) {
            bytes4 refusal = i == 4 ? Ownable.Unauthorized.selector : RelayApprovalProxyBase.Reentrancy.selector;
            allowed.setCall(address(proxy), attempts[i]);

            _fill(address(allowed), user, permit, _transfer(bob, AMOUNT));
            assertFalse(allowed.callSucceeded());
            assertEq(bytes4(allowed.callReturnData()), refusal);

            _fillWithTail(address(allowed), user, permit, _tail(bob));
            assertFalse(allowed.callSucceeded());
            assertEq(bytes4(allowed.callReturnData()), refusal);
        }
        assertEq(token.balanceOf(bob), 10 * AMOUNT);
        assertEq(token.balanceOf(victim), 10 * AMOUNT);
        assertFalse(proxy.isPermit2(bob));
    }

    /// @notice The router has no caller on record during the transfer, so the allowed contract can call it, as each
    ///         account can at each time. The fill is the same
    function test_aCallToTheRouterDuringTheTransferChangesNothing() public {
        allowed.setCall(router, abi.encodeCall(IRelayRouter.multicall, (_transfer(bob, 0), bob, address(0), "")));
        _fill(address(allowed), user, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT));
        assertTrue(allowed.callSucceeded());
        assertEq(token.balanceOf(bob), AMOUNT);
        assertEq(token.balanceOf(user), 9 * AMOUNT);
    }

    function test_takingTheTokensBackThroughTheRouterReverts() public {
        allowed.setMode(HostilePermit2.Mode.TakeBackThroughRouter);
        vm.expectRevert(_insufficientTransfer(address(token)));
        _fill(address(allowed), user, _permit(address(token), AMOUNT), new Call3Value[](0));
        assertEq(token.balanceOf(user), 10 * AMOUNT);
        assertEq(token.balanceOf(address(allowed)), 0);
    }

    /// @notice The victim approved the canonical Permit2 and the proxy. An allowed contract has no approval from the
    ///         victim, so it cannot move the victim's tokens, and the proxy moves none for it
    function test_aUserWhoDidNotApproveTheAllowedPermit2LosesNothing() public {
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(allowed), 0, AMOUNT)
        );
        _fill(address(allowed), victim, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT));

        allowed.setAmounts(_amounts(0));
        vm.expectRevert(_insufficientTransfer(address(token)));
        _fill(address(allowed), victim, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT));

        assertEq(token.balanceOf(victim), 10 * AMOUNT);
        assertEq(token.balanceOf(bob), 0);
    }

    /// @notice A limit of the check: it proves that the router received the amount, and not that the amount came
    ///         from `user`. The allowed contract pays with its own funds and names the victim
    function test_knownLimit_theCheckProvesTheAmountAndNotItsSource() public {
        token.mint(address(allowed), AMOUNT);
        allowed.setMode(HostilePermit2.Mode.OwnFunds);

        vm.expectEmit(address(proxy));
        emit RelayApprovalProxyBase.FundsMovement(victim, router, address(token), AMOUNT, META);
        _fill(address(allowed), victim, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT));

        assertEq(token.balanceOf(victim), 10 * AMOUNT, "the victim paid nothing");
        assertEq(token.balanceOf(address(allowed)), 0, "the allowed contract paid");
        assertEq(token.balanceOf(bob), AMOUNT);
    }

    /// @notice A limit of the check in `setPermit2`: the proxy asks for the domain only when the owner allows the
    ///         contract. A contract that answers with the domain of a different Permit2 later still fills, until
    ///         the owner removes it. The owner cannot allow it again
    function test_knownLimit_theDomainIsCheckedOnlyWhenTheOwnerAllowsTheContract() public {
        allowed.setDomainSeparator(ISignatureTransfer(PERMIT2).DOMAIN_SEPARATOR());
        _fill(address(allowed), user, _permit(address(token), AMOUNT), _transfer(bob, AMOUNT));
        assertEq(token.balanceOf(bob), AMOUNT);

        proxy.setPermit2(address(allowed), false);
        vm.expectRevert(RelayApprovalProxyBase.InvalidPermit2.selector);
        proxy.setPermit2(address(allowed), true);
    }

    // The tail

    function test_tail_anAllowedPermit2FillsTheTail() public {
        vm.expectEmit(address(proxy));
        emit RelayApprovalProxyBase.FundsMovement(user, router, address(token), AMOUNT, META);
        _fillWithTail(address(allowed), user, _permit(address(token), AMOUNT), _tail(bob));
        assertEq(token.balanceOf(bob), AMOUNT);
        assertEq(token.balanceOf(router), 0);
    }

    /// @notice The rules of `permit2TransferAndMulticallWithTail` hold: the permit has one token, and a tail with an
    ///         order id deposits only into a depository that the owner allowed
    function test_tail_theRulesOfTheTailHold() public {
        vm.expectRevert(RelayApprovalProxyBase.InvalidTail.selector);
        _fillWithTail(address(allowed), user, _permit(address(token), AMOUNT, address(token), AMOUNT), _tail(bob));

        RelayApprovalProxyBase.SweepWithMinimum memory tail = _tail(DEPOSITORY);
        tail.orderId = keccak256("order");
        vm.expectRevert(RelayApprovalProxyBase.InvalidTail.selector);
        _fillWithTail(address(allowed), user, _permit(address(token), AMOUNT), tail);

        proxy.setDepository(DEPOSITORY, true);
        _fillWithTail(address(allowed), user, _permit(address(token), AMOUNT), tail);
        assertEq(token.balanceOf(DEPOSITORY), AMOUNT);
    }

    /// @notice The tail accepts one wei less than the permit names, so only the check of the transfer stops this
    ///         fill
    function test_tail_oneWeiLessThanThePermitNamesReverts() public {
        allowed.setAmounts(_amounts(AMOUNT - 1));
        RelayApprovalProxyBase.SweepWithMinimum memory tail = _tail(bob);
        tail.minAmount = AMOUNT - 1;
        vm.expectRevert(_insufficientTransfer(address(token)));
        _fillWithTail(address(allowed), user, _permit(address(token), AMOUNT), tail);
        assertEq(token.balanceOf(user), 10 * AMOUNT);
    }

    // The canonical path

    /// @notice The two entry points of the canonical Permit2 fill when that Permit2 is not on the list
    function test_theCanonicalEntryPointsDoNotNeedTheList() public {
        assertFalse(proxy.isPermit2(PERMIT2));

        Call3Value[] memory calls = _transfer(bob, AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(address(token), AMOUNT);
        bytes memory signature =
            _signDigest(victimKey, _relayerDigest(permit, address(proxy), relayer, refundTo, calls));
        vm.prank(relayer);
        proxy.permit2TransferAndMulticall(victim, permit, calls, refundTo, address(0), META, signature);

        permit.nonce = 2;
        RelayApprovalProxyBase.SweepWithMinimum memory tail = _tail(bob);
        signature = _signDigest(victimKey, _tailDigest(permit, address(proxy), relayer, refundTo, tail));
        vm.prank(relayer);
        proxy.permit2TransferAndMulticallWithTail(victim, permit, new Call3Value[](0), tail, refundTo, META, signature);

        assertEq(token.balanceOf(bob), 2 * AMOUNT);
        assertEq(token.balanceOf(victim), 8 * AMOUNT);
    }

    // Helpers

    function _fill(
        address permit2,
        address from,
        ISignatureTransfer.PermitBatchTransferFrom memory permit,
        Call3Value[] memory calls
    ) internal {
        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticall(permit2, from, permit, calls, refundTo, address(0), META, NO_SIGNATURE);
    }

    /// @dev A fill of AMOUNT from `user` through the allowed contract, with an NFT recipient
    function _fillTo(address nftRecipient, Call3Value[] memory calls) internal {
        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticall(
            address(allowed), user, _permit(address(token), AMOUNT), calls, refundTo, nftRecipient, META, NO_SIGNATURE
        );
    }

    function _fillWithTail(
        address permit2,
        address from,
        ISignatureTransfer.PermitBatchTransferFrom memory permit,
        RelayApprovalProxyBase.SweepWithMinimum memory tail
    ) internal {
        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticallWithTail(
            permit2, from, permit, new Call3Value[](0), tail, refundTo, META, NO_SIGNATURE
        );
    }

    function _permit(address permitted, uint256 amount)
        internal
        view
        returns (ISignatureTransfer.PermitBatchTransferFrom memory permit)
    {
        permit.permitted = new ISignatureTransfer.TokenPermissions[](1);
        permit.permitted[0] = ISignatureTransfer.TokenPermissions({token: permitted, amount: amount});
        permit.nonce = 1;
        permit.deadline = block.timestamp + 1 hours;
    }

    function _permit(address first, uint256 firstAmount, address second, uint256 secondAmount)
        internal
        view
        returns (ISignatureTransfer.PermitBatchTransferFrom memory permit)
    {
        permit = _permit(first, firstAmount);
        permit.permitted = new ISignatureTransfer.TokenPermissions[](2);
        permit.permitted[0] = ISignatureTransfer.TokenPermissions({token: first, amount: firstAmount});
        permit.permitted[1] = ISignatureTransfer.TokenPermissions({token: second, amount: secondAmount});
    }

    function _amounts(uint256 only) internal pure returns (uint256[] memory amounts) {
        amounts = new uint256[](1);
        amounts[0] = only;
    }

    function _amounts(uint256 first, uint256 second) internal pure returns (uint256[] memory amounts) {
        amounts = new uint256[](2);
        amounts[0] = first;
        amounts[1] = second;
    }

    function _insufficientTransfer(address permitted) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(RelayApprovalProxyBase.InsufficientTransfer.selector, permitted);
    }

    function _tail(address recipient) internal view returns (RelayApprovalProxyBase.SweepWithMinimum memory) {
        return RelayApprovalProxyBase.SweepWithMinimum({
            token: address(token), minAmount: AMOUNT, recipient: recipient, orderId: bytes32(0)
        });
    }

    function _transfer(address to, uint256 amount) internal view returns (Call3Value[] memory calls) {
        calls = new Call3Value[](1);
        calls[0] = Call3Value({
            target: address(token),
            allowFailure: false,
            value: 0,
            callData: abi.encodeCall(IERC20.transfer, (to, amount))
        });
    }
}

contract AllowedPermit2Test is AllowedPermit2Suite {
    function _deploy() internal override returns (address router_, RelayApprovalProxyBase proxy_) {
        router_ = address(new RelayRouter());
        proxy_ = new RelayApprovalProxy(address(this), router_, PERMIT2);
    }
}

/// @notice The same tests with the contracts for a chain that has no transient storage
contract AllowedPermit2NonTstoreTest is AllowedPermit2Suite {
    function _deploy() internal override returns (address router_, RelayApprovalProxyBase proxy_) {
        router_ = address(new RelayRouter_NonTstore());
        proxy_ = new RelayApprovalProxy_NonTstore(address(this), router_, PERMIT2);
    }
}
