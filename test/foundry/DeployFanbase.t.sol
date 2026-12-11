// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";

import "../../script/DeployFanbase.s.sol";
import "../../contracts/Pool.sol";
import "../../contracts/ERC20FriendlyRewardModule.sol";
import "../../contracts/test/TestERC20.sol";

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
        weth = deployCode("../fanbase-swap/periphery/out/WETH9.sol/WETH9.json");
        p = DeployFanbase.Params(address(wfnb), weth, address(safe), treasury);

        // inside a forge script every call goes out from the deployer wallet;
        // the prank reproduces that for the internal deploy() call
        vm.startPrank(deployer, deployer);
        d = deploy(p, deployer);
        vm.stopPrank();
    }

    // ---------- the run itself ----------

    function test_checkPasses() public view {
        this.check(d, p, deployer);
    }

    function test_elevenContractsWithCode() public {
        address[11] memory all = [
            address(d.timelock), address(d.config), address(d.poolFactory),
            d.erc20Staking, d.erc721Staking, d.erc1155Staking,
            d.competitiveReward, d.friendlyReward,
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

    function test_wethMustBeWeth() public {
        DeployFanbase.Params memory bad = p;
        bad.weth = address(wfnb);
        vm.expectRevert(bytes("same address in two roles"));
        this.deploy(bad, deployer);

        bad.weth = address(new TestToken()); // some other token
        vm.expectRevert(bytes("WETH is not WETH"));
        this.deploy(bad, deployer);
    }

    function test_treasuryCannotBeAToken() public {
        DeployFanbase.Params memory bad = p;
        bad.treasury = address(wfnb);
        vm.expectRevert(bytes("same address in two roles"));
        this.deploy(bad, deployer);
    }

    function test_checkCatchesWrongCode() public {
        DeployFanbase.Deployment memory wrong = d;
        wrong.erc1155Staking = d.erc721Staking; // e.g. a wrong factory wired in
        // the whitelist check passes (both are type 1), the code check catches it
        vm.expectRevert();
        this.check(wrong, p, deployer);
    }

    function test_verifyStillPassesAfterPoolsExist() public {
        _check(d, p, deployer, false);
        d.poolFactory.create(
            d.erc1155Staking,
            d.friendlyReward,
            abi.encode(address(new Multi1155(treasury)), _ids1()),
            abi.encode(address(wfnb), uint256(1e18), uint256(0))
        );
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
        vm.expectRevert(bytes("oc2"));
        d.poolFactory.setWhitelist(deployer, 1);
        vm.expectRevert(bytes("oc2"));
        d.config.setAddressUint96(SPEND_FEE_KEY, deployer, 1e18);
        vm.expectRevert(bytes("oc1"));
        d.config.transferOwnership(deployer);
        vm.expectRevert(bytes("FanbaseV2: FORBIDDEN"));
        IFanbaseV2FactoryAdmin(d.swapFactory).setFeeTo(deployer);
        vm.stopPrank();
    }

    // ---------- the Safe changes things only through the 2-day Timelock ----------

    function test_safeChangesFeeOnlyAfterTwoDays() public {
        address newTreasury = makeAddr("newTreasury");
        bytes memory call = abi.encodeCall(
            Configuration.setAddressUint96,
            (SPEND_FEE_KEY, newTreasury, uint96(0.2e18))
        );
        FanbaseTimelock t = d.timelock;

        // the Safe cannot call the config directly
        vm.expectRevert(bytes("safe call failed"));
        safe.exec(address(d.config), call);

        // shorter than 2 days is refused
        vm.expectRevert(bytes("safe call failed"));
        safe.exec(
            address(t),
            abi.encodeCall(t.schedule, (address(d.config), 0, call, 0, 0, 1 days))
        );

        safe.exec(
            address(t),
            abi.encodeCall(t.schedule, (address(d.config), 0, call, 0, 0, 2 days))
        );
        bytes memory execute = abi.encodeCall(t.execute, (address(d.config), 0, call, 0, 0));
        vm.expectRevert(bytes("safe call failed"));
        safe.exec(address(t), execute);

        // nobody but the Safe can execute
        vm.warp(block.timestamp + 2 days);
        vm.prank(user);
        vm.expectRevert();
        t.execute(address(d.config), 0, call, 0, 0);

        safe.exec(address(t), execute);
        (address feeTo, ) = d.config.getAddressUint96(SPEND_FEE_KEY);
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

    function test_stakingPoolPaysSpendFeeToTreasury() public {
        Multi1155 nft = new Multi1155(user);
        Pool pool = Pool(
            d.poolFactory.create(
                d.erc1155Staking,
                d.friendlyReward,
                abi.encode(address(nft), _ids1()),
                abi.encode(address(wfnb), uint256(1e18), uint256(0))
            )
        );
        ERC20FriendlyRewardModule rm = ERC20FriendlyRewardModule(pool.rewardModule());
        wfnb.approve(address(rm), 1000e18);
        rm.fund(1000e18, 10 days);

        wfnb.transfer(user, 100e18);
        vm.startPrank(user);
        nft.setApprovalForAll(pool.stakingModule(), true);
        wfnb.approve(address(pool), 10e18);
        pool.stake(10, abi.encode(uint256(1)), abi.encode(uint256(10e18)));
        // after the funding has fully unlocked (SC-07 case)
        vm.warp(block.timestamp + 20 days);
        pool.unstake(10, abi.encode(uint256(1)), "");
        vm.stopPrank();

        // the 10 WFNB spent as bonus vest on unstake: 20% to the treasury
        assertEq(wfnb.balanceOf(treasury), 2e18);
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
