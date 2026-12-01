// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ISignatureTransfer} from "permit2-relay/src/interfaces/ISignatureTransfer.sol";
import {SignatureVerification} from "permit2-relay/src/libraries/SignatureVerification.sol";
import {InvalidNonce, SignatureExpired} from "permit2-relay/src/PermitErrors.sol";

import {Call3Value} from "../src/common/Multicall3.sol";
import {RelayApprovalProxy} from "../src/RelayApprovalProxy.sol";
import {RelayApprovalProxyBase} from "../src/RelayApprovalProxyBase.sol";
import {RelayRouter} from "../src/RelayRouter.sol";

/// @dev The functions of the live contract that the tests use. The contract is a diamond, and `facetAddress` is
///      zero for a function that it does not have on a chain
interface ILivePermit2 {
    error SpenderNotAllowed(address spender);

    function DOMAIN_SEPARATOR() external view returns (bytes32);

    function owner() external view returns (address);

    function facetAddress(bytes4 selector) external view returns (address);

    function addPermit2Spenders(address[] calldata spenders) external;

    function isPermit2SpenderAllowed(address spender) external view returns (bool);

    function invalidateUnorderedNonces(uint256 wordPos, uint256 mask) external;
}

interface IWrappedNative {
    function deposit() external payable;
}

/// @notice Fork tests of the entry points with an allowed Permit2, against a live contract that is not the canonical
///         Permit2: a router with a Permit2 facet, as it is on the chain. A user approves that router and signs a
///         Relay permit for its domain, and the owner of the proxy allows that router.
/// @dev    On a chain where the facet has a list of spenders, the owner of that router adds the proxy to it (a
///         prank here). The contract of each chain says whether the facet has that list, and `setUp` fails when
///         the chain does not agree: the steps before a fill on that chain are then different.
abstract contract AllowedPermit2ForkSuite is Test {
    address constant LIVE_PERMIT2 = 0xb300000b72DEAEb607a12d5f54773D1C19c7028d;
    address constant CANONICAL_PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant DEPOSITORY = 0x4cD00E387622C35bDDB9b4c962C136462338BC31;

    string constant BATCH_WITNESS_STUB =
        "PermitBatchWitnessTransferFrom(TokenPermissions[] permitted,address spender,uint256 nonce,uint256 deadline,";
    bytes32 constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");

    uint256 constant AMOUNT = 0.01 ether;
    bytes constant META = "allowed-permit2";
    bytes32 constant ORDER_ID = keccak256("allowed-permit2-order");

    RelayRouter router;
    RelayApprovalProxy proxy;
    IERC20 token;

    address user;
    uint256 userKey;
    address relayer = makeAddr("relayer");
    address refundTo = makeAddr("refundTo");
    address recipient = makeAddr("recipient");

    /// @dev The name of the chain in foundry.toml
    function _chain() internal pure virtual returns (string memory);

    /// @dev The wrapped native token of the chain
    function _wrappedNative() internal pure virtual returns (address);

    /// @dev Whether the facet keeps a list of spenders on the chain
    function _hasSpenderList() internal pure virtual returns (bool);

    /// @dev The event of the depository for a deposit of an ERC-20 token
    event RelayErc20Deposit(address from, address token, uint256 amount, bytes32 id);

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl(_chain()));
        router = new RelayRouter();
        proxy = new RelayApprovalProxy(address(this), address(router), CANONICAL_PERMIT2);
        proxy.setPermit2(LIVE_PERMIT2, true);
        proxy.setDepository(DEPOSITORY, true);
        token = IERC20(_wrappedNative());
        assertEq(
            ILivePermit2(LIVE_PERMIT2).facetAddress(ILivePermit2.isPermit2SpenderAllowed.selector) != address(0),
            _hasSpenderList(),
            "the list of spenders of the facet changed on this chain"
        );

        (user, userKey) = makeAddrAndKey("allowed-permit2-user");
        assertEq(user.code.length, 0);
        vm.deal(user, 1 ether);
        vm.startPrank(user);
        IWrappedNative(address(token)).deposit{value: 10 * AMOUNT}();
        token.approve(LIVE_PERMIT2, type(uint256).max);
        vm.stopPrank();
    }

    /// @notice What `setPermit2` demanded in `setUp`, computed here again: the domain of the live contract holds its
    ///         own address and its chain. Thus a signature for the canonical Permit2 is not valid for it
    function test_theDomainHoldsTheAddressAndTheChainOfTheContract() public view {
        bytes32 domainTypehash = keccak256("EIP712Domain(string name,uint256 chainId,address verifyingContract)");
        assertEq(
            ILivePermit2(LIVE_PERMIT2).DOMAIN_SEPARATOR(),
            keccak256(abi.encode(domainTypehash, keccak256("Permit2"), block.chainid, LIVE_PERMIT2))
        );
        assertNotEq(ILivePermit2(LIVE_PERMIT2).DOMAIN_SEPARATOR(), ILivePermit2(CANONICAL_PERMIT2).DOMAIN_SEPARATOR());
    }

    function test_relayerWitness_fillsAndDoesNotFillTwoTimes() public {
        _allowSpender();
        Call3Value[] memory calls = _transfer(AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(1);
        bytes memory signature = _sign(permit, proxy._RELAYER_WITNESS_TYPE_STRING(), _relayerWitness(calls));

        vm.expectEmit(address(proxy));
        emit RelayApprovalProxyBase.FundsMovement(user, address(router), address(token), AMOUNT, META);
        _fill(relayer, permit, calls, signature);

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(user), 9 * AMOUNT);
        assertEq(token.balanceOf(address(router)), 0);

        vm.expectRevert(InvalidNonce.selector);
        _fill(relayer, permit, calls, signature);
        assertEq(token.balanceOf(user), 9 * AMOUNT);
    }

    function test_tailWitness_sendsTheSignedMinimumToTheRecipient() public {
        _allowSpender();
        RelayApprovalProxyBase.SweepWithMinimum memory tail = _tail(recipient, bytes32(0));
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(2);
        bytes memory signature = _sign(permit, proxy._TAIL_WITNESS_TYPE_STRING(), _tailWitness(tail));

        vm.expectEmit(address(proxy));
        emit RelayApprovalProxyBase.FundsMovement(user, address(router), address(token), AMOUNT, META);
        _fillWithTail(permit, tail, signature);

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(user), 9 * AMOUNT);

        vm.expectRevert(InvalidNonce.selector);
        _fillWithTail(permit, tail, signature);
    }

    function test_tailWitness_depositsUnderTheOrderId() public {
        _allowSpender();
        RelayApprovalProxyBase.SweepWithMinimum memory tail = _tail(DEPOSITORY, ORDER_ID);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(3);
        bytes memory signature = _sign(permit, proxy._TAIL_WITNESS_TYPE_STRING(), _tailWitness(tail));
        uint256 depositoryBefore = token.balanceOf(DEPOSITORY);

        vm.expectEmit(DEPOSITORY);
        emit RelayErc20Deposit(user, address(token), AMOUNT, ORDER_ID);
        _fillWithTail(permit, tail, signature);

        assertEq(token.balanceOf(DEPOSITORY), depositoryBefore + AMOUNT);
        assertEq(token.balanceOf(user), 9 * AMOUNT);
        assertEq(token.allowance(address(router), DEPOSITORY), 0);
    }

    /// @notice The witness holds the relayer, so a different caller cannot use the signature
    function test_aDifferentRelayerCannotFill() public {
        _allowSpender();
        Call3Value[] memory calls = _transfer(AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(4);
        bytes memory signature = _sign(permit, proxy._RELAYER_WITNESS_TYPE_STRING(), _relayerWitness(calls));

        vm.expectRevert(SignatureVerification.InvalidSigner.selector);
        _fill(makeAddr("a different relayer"), permit, calls, signature);
        assertEq(token.balanceOf(user), 10 * AMOUNT);

        _fill(relayer, permit, calls, signature);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @notice A signature for the domain of the canonical Permit2 does not verify at the live contract
    function test_aSignatureForTheCanonicalPermit2DoesNotFill() public {
        _allowSpender();
        Call3Value[] memory calls = _transfer(AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(5);
        bytes32 witness = _relayerWitness(calls);
        string memory witnessTypeString = proxy._RELAYER_WITNESS_TYPE_STRING();

        bytes32 canonicalDomain = ILivePermit2(CANONICAL_PERMIT2).DOMAIN_SEPARATOR();
        vm.expectRevert(SignatureVerification.InvalidSigner.selector);
        _fill(relayer, permit, calls, _signFor(canonicalDomain, address(proxy), permit, witnessTypeString, witness));
        assertEq(token.balanceOf(user), 10 * AMOUNT);

        _fill(relayer, permit, calls, _sign(permit, witnessTypeString, witness));
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @notice The live contract signs its caller in as the spender. Thus the relayer cannot fill through the proxy
    ///         with a signature that names the relayer, or any address other than the proxy, as the spender
    function test_aSignatureForADifferentSpenderDoesNotFill() public {
        _allowSpender();
        Call3Value[] memory calls = _transfer(AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(8);
        bytes32 witness = _relayerWitness(calls);
        string memory witnessTypeString = proxy._RELAYER_WITNESS_TYPE_STRING();
        bytes32 domain = ILivePermit2(LIVE_PERMIT2).DOMAIN_SEPARATOR();

        vm.expectRevert(SignatureVerification.InvalidSigner.selector);
        _fill(relayer, permit, calls, _signFor(domain, relayer, permit, witnessTypeString, witness));
        assertEq(token.balanceOf(user), 10 * AMOUNT);

        _fill(relayer, permit, calls, _signFor(domain, address(proxy), permit, witnessTypeString, witness));
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    function test_aNonceThatTheUserInvalidatedDoesNotFill() public {
        _allowSpender();
        Call3Value[] memory calls = _transfer(AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(6);
        bytes memory signature = _sign(permit, proxy._RELAYER_WITNESS_TYPE_STRING(), _relayerWitness(calls));

        vm.prank(user);
        ILivePermit2(LIVE_PERMIT2).invalidateUnorderedNonces(0, 1 << 6);

        vm.expectRevert(InvalidNonce.selector);
        _fill(relayer, permit, calls, signature);
        assertEq(token.balanceOf(user), 10 * AMOUNT);

        permit.nonce = 7;
        _fill(relayer, permit, calls, _sign(permit, proxy._RELAYER_WITNESS_TYPE_STRING(), _relayerWitness(calls)));
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @notice The proxy checks no deadline: the live contract does. One second after the deadline the permit does
    ///         not fill, and at the deadline it fills
    function test_anExpiredPermitDoesNotFill() public {
        _allowSpender();
        Call3Value[] memory calls = _transfer(AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(10);
        bytes memory signature = _sign(permit, proxy._RELAYER_WITNESS_TYPE_STRING(), _relayerWitness(calls));

        vm.warp(permit.deadline + 1);
        vm.expectRevert(abi.encodeWithSelector(SignatureExpired.selector, permit.deadline));
        _fill(relayer, permit, calls, signature);
        assertEq(token.balanceOf(user), 10 * AMOUNT);

        vm.warp(permit.deadline);
        _fill(relayer, permit, calls, signature);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    function _fill(
        address caller,
        ISignatureTransfer.PermitBatchTransferFrom memory permit,
        Call3Value[] memory calls,
        bytes memory signature
    ) internal {
        vm.prank(caller);
        proxy.allowedPermit2TransferAndMulticall(
            LIVE_PERMIT2, user, permit, calls, refundTo, address(0), META, signature
        );
    }

    function _fillWithTail(
        ISignatureTransfer.PermitBatchTransferFrom memory permit,
        RelayApprovalProxyBase.SweepWithMinimum memory tail,
        bytes memory signature
    ) internal {
        vm.prank(relayer);
        proxy.allowedPermit2TransferAndMulticallWithTail(
            LIVE_PERMIT2, user, permit, new Call3Value[](0), tail, refundTo, META, signature
        );
    }

    function _allowSpender() internal {
        if (!_hasSpenderList()) {
            return;
        }
        address[] memory spenders = new address[](1);
        spenders[0] = address(proxy);
        vm.prank(ILivePermit2(LIVE_PERMIT2).owner());
        ILivePermit2(LIVE_PERMIT2).addPermit2Spenders(spenders);
        assertTrue(ILivePermit2(LIVE_PERMIT2).isPermit2SpenderAllowed(address(proxy)));
    }

    function _permit(uint256 nonce) internal view returns (ISignatureTransfer.PermitBatchTransferFrom memory permit) {
        permit.permitted = new ISignatureTransfer.TokenPermissions[](1);
        permit.permitted[0] = ISignatureTransfer.TokenPermissions({token: address(token), amount: AMOUNT});
        permit.nonce = nonce;
        permit.deadline = block.timestamp + 1 hours;
    }

    function _tail(address to, bytes32 orderId) internal view returns (RelayApprovalProxyBase.SweepWithMinimum memory) {
        return RelayApprovalProxyBase.SweepWithMinimum({
            token: address(token), minAmount: AMOUNT, recipient: to, orderId: orderId
        });
    }

    function _transfer(uint256 amount) internal view returns (Call3Value[] memory calls) {
        calls = new Call3Value[](1);
        calls[0] = Call3Value({
            target: address(token),
            allowFailure: false,
            value: 0,
            callData: abi.encodeCall(IERC20.transfer, (recipient, amount))
        });
    }

    function _relayerWitness(Call3Value[] memory calls) internal view returns (bytes32) {
        bytes32[] memory callHashes = new bytes32[](calls.length);
        for (uint256 i = 0; i < calls.length; i++) {
            callHashes[i] = keccak256(
                abi.encode(
                    proxy._CALL3VALUE_TYPEHASH(),
                    calls[i].target,
                    calls[i].allowFailure,
                    calls[i].value,
                    keccak256(calls[i].callData)
                )
            );
        }
        return keccak256(
            abi.encode(
                proxy._RELAYER_WITNESS_TYPEHASH(),
                relayer,
                uint256(0),
                refundTo,
                address(0),
                keccak256(META),
                keccak256(abi.encodePacked(callHashes))
            )
        );
    }

    function _tailWitness(RelayApprovalProxyBase.SweepWithMinimum memory tail) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                proxy._TAIL_WITNESS_TYPEHASH(),
                relayer,
                refundTo,
                keccak256(
                    abi.encode(
                        proxy._SWEEP_WITH_MINIMUM_TYPEHASH(), tail.token, tail.minAmount, tail.recipient, tail.orderId
                    )
                )
            )
        );
    }

    function _sign(
        ISignatureTransfer.PermitBatchTransferFrom memory permit,
        string memory witnessTypeString,
        bytes32 witness
    ) internal view returns (bytes memory) {
        return _signFor(
            ILivePermit2(LIVE_PERMIT2).DOMAIN_SEPARATOR(), address(proxy), permit, witnessTypeString, witness
        );
    }

    function _signFor(
        bytes32 domainSeparator,
        address spender,
        ISignatureTransfer.PermitBatchTransferFrom memory permit,
        string memory witnessTypeString,
        bytes32 witness
    ) internal view returns (bytes memory) {
        bytes32[] memory permissions = new bytes32[](permit.permitted.length);
        for (uint256 i = 0; i < permissions.length; i++) {
            permissions[i] = keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, permit.permitted[i]));
        }
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                domainSeparator,
                keccak256(
                    abi.encode(
                        keccak256(abi.encodePacked(BATCH_WITNESS_STUB, witnessTypeString)),
                        keccak256(abi.encodePacked(permissions)),
                        spender,
                        permit.nonce,
                        permit.deadline,
                        witness
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, digest);
        return abi.encodePacked(r, s, v);
    }
}

contract AllowedPermit2EthereumForkTest is AllowedPermit2ForkSuite {
    address constant STETH = 0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84;
    /// @dev The wstETH contract, which holds stETH
    address constant STETH_HOLDER = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;

    function _chain() internal pure override returns (string memory) {
        return "ethereum";
    }

    function _wrappedNative() internal pure override returns (address) {
        return 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    }

    function _hasSpenderList() internal pure override returns (bool) {
        return false;
    }

    /// @notice stETH keeps shares and rounds a transfer down, so the router receives less than the permit names and
    ///         the fill reverts. The entry points of the canonical Permit2 do not have this check
    function test_aTokenThatRoundsATransferDownDoesNotFill() public {
        _allowSpender();
        IERC20 stEth = IERC20(STETH);
        vm.prank(STETH_HOLDER);
        stEth.transfer(user, 10 * AMOUNT);
        vm.prank(user);
        stEth.approve(LIVE_PERMIT2, type(uint256).max);

        // The cause: a transfer of AMOUNT to an account that has no stETH, as the router, delivers less than AMOUNT
        address probe = makeAddr("probe");
        vm.prank(user);
        stEth.transfer(probe, AMOUNT);
        assertLt(stEth.balanceOf(probe), AMOUNT);
        assertEq(stEth.balanceOf(address(router)), 0);

        Call3Value[] memory calls = new Call3Value[](0);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(9);
        permit.permitted[0].token = STETH;
        bytes memory signature = _sign(permit, proxy._RELAYER_WITNESS_TYPE_STRING(), _relayerWitness(calls));
        uint256 userBefore = stEth.balanceOf(user);

        vm.expectRevert(abi.encodeWithSelector(RelayApprovalProxyBase.InsufficientTransfer.selector, STETH));
        _fill(relayer, permit, calls, signature);
        assertEq(stEth.balanceOf(user), userBefore);
    }
}

contract AllowedPermit2BnbForkTest is AllowedPermit2ForkSuite {
    function _chain() internal pure override returns (string memory) {
        return "bnb";
    }

    function _wrappedNative() internal pure override returns (address) {
        return 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    }

    function _hasSpenderList() internal pure override returns (bool) {
        return true;
    }

    /// @notice The facet keeps a list of spenders on this chain. The proxy fills only after the owner of the live
    ///         contract adds the proxy to that list
    function test_theProxyMustBeOnTheSpenderListOfTheFacet() public {
        Call3Value[] memory calls = _transfer(AMOUNT);
        ISignatureTransfer.PermitBatchTransferFrom memory permit = _permit(7);
        bytes memory signature = _sign(permit, proxy._RELAYER_WITNESS_TYPE_STRING(), _relayerWitness(calls));

        assertFalse(ILivePermit2(LIVE_PERMIT2).isPermit2SpenderAllowed(address(proxy)));
        vm.expectRevert(abi.encodeWithSelector(ILivePermit2.SpenderNotAllowed.selector, address(proxy)));
        _fill(relayer, permit, calls, signature);
        assertEq(token.balanceOf(user), 10 * AMOUNT);

        _allowSpender();
        _fill(relayer, permit, calls, signature);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }
}
