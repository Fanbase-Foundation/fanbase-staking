// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";

import "../../script/DeployFanbase.s.sol";

contract TestToken is ERC20("Test", "TST") {
    constructor() {
        _mint(msg.sender, 1e30);
    }
}

/// minimal wrapped ether for the tests: symbol WETH, 18 decimals, deposit mints
contract TestWETH is ERC20("Wrapped Ether", "WETH") {
    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }
}

interface IWETH {
    function deposit() external payable;
    function approve(address, uint256) external returns (bool);
}

interface IRouter {
    function addLiquidity(
        address tokenA,
        address tokenB,
        uint256 amountADesired,
        uint256 amountBDesired,
        uint256 amountAMin,
        uint256 amountBMin,
        address to,
        uint256 deadline
    ) external returns (uint256, uint256, uint256);

    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory);
}

interface ISwapFactory {
    function getPair(address, address) external view returns (address);
}

interface INftFactory {
    function createExchange(address, address, uint256) external;
    function tokensToExchange(address, address, uint256) external view returns (address);
    function setPlatformFee(address, uint256) external;
}

interface IExchangeAdmin {
    function setRoyaltyInfo(uint256, address) external;
    function getGlobalRoyaltyFee() external view returns (uint256);
}

/// stands in for the client Safe: a contract that only acts when told to
contract SafeStandIn {
    uint256 public threshold = 2;
    address[] internal owners = [address(0xA1), address(0xA2), address(0xA3)];

    function getThreshold() external view returns (uint256) {
        return threshold;
    }

    function getOwners() external view returns (address[] memory) {
        return owners;
    }

    function setThreshold(uint256 t) external {
        threshold = t;
    }

    function exec(address to, bytes calldata data) external returns (bytes memory) {
        (bool ok, bytes memory ret) = to.call(data);
        require(ok, "safe call failed");
        return ret;
    }
}

/// answers like our router but is not our code
contract FakeRouter {
    address public immutable factory;
    address public immutable WETH;

    constructor(address f, address w) {
        (factory, WETH) = (f, w);
    }
}

contract Multi1155 is ERC1155 {
    constructor(address to) ERC1155("") {
        _mint(to, 1, 100, "");
    }
}

contract DeployFanbaseTest is Test, DeployFanbase {
    function _ids1() internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = 1;
    }

    DeployFanbase.Deployment d;
    DeployFanbase.Params p;

    address deployer = makeAddr("deployer");
    address treasury = makeAddr("treasury");
    address user = makeAddr("user");
    SafeStandIn safe;
    TestToken wfnb;
    address weth;

    function setUp() public {
        vm.warp(1_700_000_000);
        safe = new SafeStandIn();
        wfnb = new TestToken();
        weth = address(new TestWETH());
        p = DeployFanbase.Params(weth, address(safe), treasury);

        // inside a forge script every call goes out from the deployer wallet;
        // the prank reproduces that for the internal deploy() call
        vm.startPrank(deployer, deployer);
        d = deploy(p, deployer);
        vm.stopPrank();
    }

    // ---------- audit 2026-12-11: only the reviewed builds are deployed ----------

    function test_buildDiffersFromReviewedCodeRefused() public {
        vm.expectRevert(bytes(string.concat("build differs from reviewed code: ", NFT_FACTORY)));
        this.createForTest(NFT_FACTORY, bytes32(uint256(NFT_FACTORY_CODE_HASH) ^ 1));
    }

    function createForTest(string memory artifact, bytes32 codeHash) external returns (address) {
        return _create(artifact, codeHash, abi.encode(address(1), treasury, NFT_PLATFORM_FEE));
    }

    function test_pinnedHashesMatchBuilds() public view {
        assertEq(keccak256(vm.getCode(NFT_FACTORY)), NFT_FACTORY_CODE_HASH);
        assertEq(keccak256(vm.getCode(SWAP_FACTORY)), SWAP_FACTORY_CODE_HASH);
        assertEq(keccak256(vm.getCode(SWAP_ROUTER)), SWAP_ROUTER_CODE_HASH);
    }

    /// the reviewed router build computes pair addresses with the hash of the reviewed pair build
    function test_routerUsesPairHash() public view {
        bytes memory code = vm.getCode(SWAP_ROUTER);
        bool found;
        for (uint256 i; i + 32 <= code.length && !found; ++i) {
            bytes32 w;
            assembly {
                w := mload(add(add(code, 0x20), i))
            }
            found = w == PAIR_INIT_CODE_HASH;
        }
        assertTrue(found);
    }

    // ---------- the run itself ----------

    function test_checkPasses() public {
        this.check(d, p, deployer);
    }

    function test_eightContractsWithCode() public view {
        address[8] memory all = [
            address(d.timelock), address(d.stakingFactory),
            d.erc20Pool, d.erc721Pool, d.erc1155Pool,
            d.nftFactory, d.swapFactory, d.swapRouter
        ];
        for (uint256 i; i < all.length; ++i) {
            assertGt(all[i].code.length, 0);
            for (uint256 j; j < i; ++j) assertTrue(all[i] != all[j]);
        }
    }

    function test_checkCatchesDeployerRight() public {
        // a deployment where the deployer still controls the swap fee must fail the check
        vm.prank(address(d.timelock));
        IFanbaseV2FactoryAdmin(d.swapFactory).setFeeToSetter(deployer);
        vm.expectRevert(bytes("swap fee setter"));
        this.check(d, p, deployer);
    }

    // ---------- second audit round: parameter checks, code checks, on-chain verify ----------

    function test_safeMustBeTwoOfThree() public {
        DeployFanbase.Params memory bad = p;
        bad.safe = address(wfnb); // a token by mistake
        vm.expectRevert();
        this.deploy(bad, deployer);

        safe.setThreshold(1);
        vm.expectRevert(bytes("Safe is not 2 of 3"));
        this.deploy(p, deployer);
        safe.setThreshold(2);
    }

    /// on a real network only its own wrapped native token is accepted, not a token with the same symbol
    function test_wrappedNativeIsFixedPerNetwork() public {
        uint256[7] memory chains = [uint256(1), 10, 56, 137, 42161, 43114, 421614];
        for (uint256 i; i < chains.length; ++i) {
            vm.chainId(chains[i]);
            vm.expectRevert(bytes("wrong wrapped native token"));
            this.deploy(p, deployer); // the WETH of this test
            address real = _wrappedNative(chains[i]);
            vm.etch(real, weth.code);
            DeployFanbase.Params memory good = p;
            good.weth = real;
            _checkParams(good, deployer);
            for (uint256 j; j < i; ++j) assertTrue(real != _wrappedNative(chains[j]));
        }
        vm.chainId(424242);
        vm.expectRevert(bytes("no wrapped native token for this network"));
        this.deploy(p, deployer);
    }

    function test_treasuryCannotBeWeth() public {
        DeployFanbase.Params memory bad = p;
        bad.treasury = weth;
        vm.expectRevert(bytes("same address in two roles"));
        this.deploy(bad, deployer);
    }

    function test_checkCatchesWrongCode() public {
        DeployFanbase.Deployment memory wrong = d;
        wrong.erc1155Pool = d.erc721Pool; // e.g. a wrong template saved
        vm.expectRevert(bytes("templates"));
        this.check(wrong, p, deployer);
    }

    // ---------- audit 2026-12-14: router code, timelock roles, addresses from receipts ----------

    function test_checkCatchesForeignRouter() public {
        DeployFanbase.Deployment memory wrong = d;
        wrong.swapRouter = address(new FakeRouter(d.swapFactory, weth));
        vm.expectRevert(bytes("code differs: router"));
        this.check(wrong, p, deployer);
    }

    function _rolesJson(address[4] memory accounts) internal pure returns (string memory json) {
        // as forge writes it: an event of another kind, then the roles given by the constructor
        json = string.concat('{"receipts":[{"logs":[{"topics":["', vm.toString(keccak256("MinDelayChange(uint256,uint256)")), '"]}');
        for (uint256 i; i < 4; ++i) {
            json = string.concat(
                json, ',{"topics":["', vm.toString(keccak256("RoleGranted(bytes32,address,address)")), '","',
                vm.toString(bytes32(i)), '","', vm.toString(bytes32(uint256(uint160(accounts[i])))), '","', vm.toString(bytes32(0)), '"]}'
            );
        }
        json = string.concat(json, "]}]}");
    }

    function checkGrantsForTest(string memory json, address timelock, address s) external view {
        _checkTimelockGrants(json, timelock, s);
    }

    function test_strangerWithTimelockRoleFound() public {
        address t = address(d.timelock);
        this.checkGrantsForTest(_rolesJson([t, address(safe), address(safe), address(safe)]), t, address(safe));
        for (uint256 i; i < 4; ++i) {
            address[4] memory a = [t, address(safe), address(safe), address(safe)];
            a[i] = user;
            string memory json = _rolesJson(a);
            vm.expectRevert(bytes("timelock role given to a stranger"));
            this.checkGrantsForTest(json, t, address(safe));
        }
        vm.expectRevert(bytes("no timelock role events"));
        this.checkGrantsForTest('{"receipts":[{"logs":[]}]}', t, address(safe));
    }

    function _receiptJson(uint256 i, bool ok) internal pure returns (string memory) {
        string memory created = i == 7 || i == 8
            ? "null"
            : string.concat('"', vm.toString(address(uint160(0x1000 + i))), '"');
        return string.concat(
            '{"status":"', ok ? "0x1" : "0x0", '","from":"0x00000000000000000000000000000000000000dE",',
            '"contractAddress":', created, "}"
        );
    }

    function _receiptsJson(uint256 n, uint256 failed) internal pure returns (string memory json) {
        json = '{"receipts":[';
        for (uint256 i; i < n; ++i) json = string.concat(json, i == 0 ? "" : ",", _receiptJson(i, i != failed));
        json = string.concat(json, "]}");
    }

    function fromReceiptsForTest(string memory json)
        external
        view
        returns (DeployFanbase.Deployment memory, address)
    {
        return _fromReceipts(json);
    }

    function test_addressesComeFromReceipts() public {
        (DeployFanbase.Deployment memory r, address from) = this.fromReceiptsForTest(_receiptsJson(10, 99));
        assertEq(from, address(0xdE));
        assertEq(address(r.timelock), address(0x1000));
        assertEq(r.erc20Pool, address(0x1001));
        assertEq(r.erc721Pool, address(0x1002));
        assertEq(r.erc1155Pool, address(0x1003));
        assertEq(address(r.stakingFactory), address(0x1004));
        assertEq(r.nftFactory, address(0x1005));
        assertEq(r.swapFactory, address(0x1006));
        assertEq(r.swapRouter, address(0x1009));
    }

    function test_unfinishedDeploymentRefused() public {
        vm.expectRevert(bytes("deployment is not complete"));
        this.fromReceiptsForTest(_receiptsJson(9, 99));
        vm.expectRevert(bytes("deployment is not complete"));
        this.fromReceiptsForTest(_receiptsJson(11, 99));
        vm.expectRevert(bytes("a transaction failed"));
        this.fromReceiptsForTest(_receiptsJson(10, 8));
    }

    function test_verifyStillPassesAfterPoolsExist() public {
        _check(d, p, deployer, false);
        d.stakingFactory.createERC1155Pool(address(new Multi1155(treasury)), _ids1(), address(wfnb), 10 days, 0, 0, "");
        vm.expectRevert(bytes("pools"));
        this.check(d, p, deployer);
        _check(d, p, deployer, false);
    }

    function test_badParamsRejected() public {
        DeployFanbase.Params memory bad = p;
        bad.safe = makeAddr("eoa");
        vm.expectRevert(bytes("Safe has no code"));
        this.deploy(bad, deployer);

        bad = p;
        bad.treasury = deployer;
        vm.expectRevert(bytes("deployer cannot be Safe or treasury"));
        this.deploy(bad, deployer);
    }

    // ---------- the deployer has no power left ----------

    function test_deployerCannotChangeAnything() public {
        vm.startPrank(deployer);
        vm.expectRevert(bytes("Ownable: caller is not the owner"));
        d.stakingFactory.setFundingFee(deployer, 500);
        vm.expectRevert(bytes("Ownable: caller is not the owner"));
        d.stakingFactory.transferOwnership(deployer);
        vm.expectRevert(bytes("FanbaseV2: FORBIDDEN"));
        IFanbaseV2FactoryAdmin(d.swapFactory).setFeeTo(deployer);
        vm.stopPrank();
    }

    // ---------- the Safe changes things only through the 2-day Timelock ----------

    function test_safeChangesFeeOnlyAfterTwoDays() public {
        address newTreasury = makeAddr("newTreasury");
        address target = address(d.stakingFactory);
        bytes memory call = abi.encodeCall(FanbaseStakingFactory.setFundingFee, (newTreasury, 300));
        FanbaseTimelock t = d.timelock;

        // the Safe cannot call the staking factory directly
        vm.expectRevert(bytes("safe call failed"));
        safe.exec(target, call);

        // shorter than 2 days is refused
        vm.expectRevert(bytes("safe call failed"));
        safe.exec(
            address(t),
            abi.encodeCall(t.schedule, (target, 0, call, 0, 0, 1 days))
        );

        safe.exec(
            address(t),
            abi.encodeCall(t.schedule, (target, 0, call, 0, 0, 2 days))
        );
        bytes memory execute = abi.encodeCall(t.execute, (target, 0, call, 0, 0));
        vm.expectRevert(bytes("safe call failed"));
        safe.exec(address(t), execute);

        // nobody but the Safe can execute
        vm.warp(block.timestamp + 2 days);
        vm.prank(user);
        vm.expectRevert();
        t.execute(target, 0, call, 0, 0);

        safe.exec(address(t), execute);
        (address feeTo, ) = d.stakingFactory.fundingFeeInfo();
        assertEq(feeTo, newTreasury);
    }

    // ---------- every part works after the hand-over ----------

    function test_swapWorksAndProtocolFeeGoesToTreasury() public {
        TestToken other = new TestToken();
        wfnb.transfer(user, 1_000_000e18);
        other.transfer(user, 1_000_000e18);

        vm.startPrank(user);
        wfnb.approve(d.swapRouter, type(uint256).max);
        other.approve(d.swapRouter, type(uint256).max);
        // the router derives the pair address from the hard-coded hash;
        // adding liquidity only works if it matches the pair our factory creates
        IRouter(d.swapRouter).addLiquidity(
            address(wfnb), address(other), 100_000e18, 100_000e18, 0, 0, user, block.timestamp
        );
        address[] memory path = new address[](2);
        path[0] = address(wfnb);
        path[1] = address(other);
        for (uint256 i; i < 5; ++i) {
            IRouter(d.swapRouter).swapExactTokensForTokens(10_000e18, 0, path, user, block.timestamp);
        }
        address pair = ISwapFactory(d.swapFactory).getPair(address(wfnb), address(other));
        // the protocol fee is minted on the next liquidity change
        IRouter(d.swapRouter).addLiquidity(
            address(wfnb), address(other), 1e18, 1e18, 0, 0, user, block.timestamp
        );
        vm.stopPrank();
        assertGt(IERC20(pair).balanceOf(treasury), 0, "protocol fee");
    }

    function test_stakingPoolPaysFundingFeeToTreasury() public {
        Multi1155 nft = new Multi1155(user);
        FanbaseERC1155Pool pool = FanbaseERC1155Pool(
            d.stakingFactory.createERC1155Pool(address(nft), _ids1(), address(wfnb), 10 days, 0, 0, "Fans")
        );
        wfnb.approve(address(pool), 1000e18);
        pool.fund(1000e18);
        assertEq(wfnb.balanceOf(treasury), 30e18);

        vm.startPrank(user);
        nft.setApprovalForAll(address(pool), true);
        pool.stake(_ids1(), _ids1());
        vm.warp(block.timestamp + 20 days);
        pool.claim();
        vm.warp(block.timestamp + 1); // claim restaked the shares in this block
        uint256[] memory ten = new uint256[](1);
        ten[0] = 1;
        pool.unstake(_ids1(), ten);
        vm.stopPrank();

        assertApproxEqAbs(wfnb.balanceOf(user), 970e18, 10 days); // the rate is rounded down per second
        assertEq(nft.balanceOf(user, 1), 100);
    }

    function test_nftExchangeAdminIsTimelock() public {
        Multi1155 nft = new Multi1155(user);
        INftFactory f = INftFactory(d.nftFactory);
        f.createExchange(address(nft), address(wfnb), 10);
        address ex = f.tokensToExchange(address(nft), address(wfnb), 10);

        // only the Timelock changes the platform fee
        vm.prank(deployer);
        vm.expectRevert();
        f.setPlatformFee(deployer, 500);
        vm.prank(address(d.timelock));
        f.setPlatformFee(treasury, 200);

        vm.prank(deployer);
        vm.expectRevert();
        IExchangeAdmin(ex).setRoyaltyInfo(100, deployer);

        vm.prank(address(d.timelock));
        IExchangeAdmin(ex).setRoyaltyInfo(100, treasury);
        assertEq(IExchangeAdmin(ex).getGlobalRoyaltyFee(), 100);
    }
}
