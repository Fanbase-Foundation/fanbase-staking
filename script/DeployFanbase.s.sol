// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Script.sol";
import "@openzeppelin/contracts/governance/TimelockController.sol";

import "../contracts/Configuration.sol";
import "../contracts/PoolFactory.sol";
import "../contracts/ERC20StakingModuleFactory.sol";
import "../contracts/ERC721StakingModuleFactory.sol";
import "../contracts/ERC1155StakingModuleFactory.sol";
import "../contracts/ERC20CompetitiveRewardModuleFactory.sol";
import "../contracts/ERC20FriendlyRewardModuleFactory.sol";

// minimal interfaces for contracts built in the sibling repos with other compilers
interface INiftyswapFactory20Admin {
    function getOwner() external view returns (address);
}

interface IUniswapV2FactoryAdmin {
    function feeTo() external view returns (address);
    function feeToSetter() external view returns (address);
    function setFeeTo(address) external;
    function setFeeToSetter(address) external;
}

interface IUniswapV2RouterInfo {
    function factory() external view returns (address);
    function WETH() external view returns (address);
}

/**
 * @title Fanbase deployment
 *
 * @notice deploys all 11 Fanbase contracts in one run, hands every right to
 * one TimelockController run by the client Safe, then checks that the
 * deployer kept nothing.
 *
 * Repos must sit side by side and be built first:
 *   fanbase-staking (this repo), fanbase-nft-swap, fanbase-swap/core,
 *   fanbase-swap/periphery
 *
 * Inputs (environment):
 *   FANBASE_CHAIN_ID  chain id the run is meant for (guards the wrong network)
 *   FANBASE_WFNB      WFNB token of this network (the GYSR bonus token)
 *   FANBASE_WETH      wrapped native token of this network
 *   FANBASE_SAFE      client Safe: proposes, executes and cancels in the Timelock
 *   FANBASE_TREASURY  receives the pool spend fee and the swap protocol fee
 *
 * The deployer key is never read here: pass it to forge script with
 * --account (keystore) or --ledger.
 */
contract DeployFanbase is Script {
    // decisions recorded in PLAN.md
    uint256 public constant TIMELOCK_DELAY = 2 days;
    uint96 public constant POOL_SPEND_FEE = 0.2e18; // 20% of vested WFNB spent as GYSR
    bytes32 public constant SPEND_FEE_KEY = keccak256("gysr.core.pool.spend.fee");

    // Uniswap V2 pair init code hash hard-coded in UniswapV2Library.pairFor
    bytes32 public constant PAIR_INIT_CODE_HASH =
        0x96e8ac4277198ff8b6f785478aa9a39f403cb768dd02cbee326c3e7da348845f;

    // artifacts of the sibling repos
    string public constant NIFTYSWAP_FACTORY =
        "../fanbase-nft-swap/foundry_artifacts/NiftyswapFactory20.sol/NiftyswapFactory20.json";
    string public constant UNISWAP_FACTORY =
        "../fanbase-swap/core/out/UniswapV2Factory.sol/UniswapV2Factory.json";
    string public constant UNISWAP_PAIR =
        "../fanbase-swap/core/out/UniswapV2Pair.sol/UniswapV2Pair.json";
    string public constant UNISWAP_ROUTER =
        "../fanbase-swap/periphery/out/UniswapV2Router02.sol/UniswapV2Router02.json";

    struct Params {
        address wfnb;
        address weth;
        address safe;
        address treasury;
    }

    struct Deployment {
        TimelockController timelock;
        Configuration config;
        PoolFactory poolFactory;
        address erc20Staking;
        address erc721Staking;
        address erc1155Staking;
        address competitiveReward;
        address friendlyReward;
        address niftyswapFactory;
        address uniswapFactory;
        address uniswapRouter;
    }

    function run() external returns (Deployment memory d) {
        require(block.chainid == vm.envUint("FANBASE_CHAIN_ID"), "wrong network");
        Params memory p = Params({
            wfnb: vm.envAddress("FANBASE_WFNB"),
            weth: vm.envAddress("FANBASE_WETH"),
            safe: vm.envAddress("FANBASE_SAFE"),
            treasury: vm.envAddress("FANBASE_TREASURY")
        });

        vm.startBroadcast();
        (, address deployer, ) = vm.readCallers();
        d = deploy(p, deployer);
        vm.stopBroadcast();

        check(d, p, deployer);
        _log(d);
    }

    /**
     * @notice deploys and wires everything; every call is made by the deployer
     */
    function deploy(
        Params memory p,
        address deployer
    ) public returns (Deployment memory d) {
        _checkParams(p, deployer);
        require(
            keccak256(vm.getCode(UNISWAP_PAIR)) == PAIR_INIT_CODE_HASH,
            "pair build differs from router hash"
        );

        // admin: only the Safe proposes, executes and cancels; no separate admin
        address[] memory safeOnly = new address[](1);
        safeOnly[0] = p.safe;
        d.timelock = new TimelockController(
            TIMELOCK_DELAY,
            safeOnly,
            safeOnly,
            address(0)
        );
        address timelock = address(d.timelock);

        // staking
        d.config = new Configuration();
        d.config.setAddressUint96(SPEND_FEE_KEY, p.treasury, POOL_SPEND_FEE);
        d.poolFactory = new PoolFactory(p.wfnb, address(d.config));

        d.erc20Staking = address(new ERC20StakingModuleFactory());
        d.erc721Staking = address(new ERC721StakingModuleFactory());
        d.erc1155Staking = address(new ERC1155StakingModuleFactory());
        d.competitiveReward = address(new ERC20CompetitiveRewardModuleFactory());
        d.friendlyReward = address(new ERC20FriendlyRewardModuleFactory());

        d.poolFactory.setWhitelist(d.erc20Staking, 1);
        d.poolFactory.setWhitelist(d.erc721Staking, 1);
        d.poolFactory.setWhitelist(d.erc1155Staking, 1);
        d.poolFactory.setWhitelist(d.competitiveReward, 2);
        d.poolFactory.setWhitelist(d.friendlyReward, 2);

        d.config.transferControl(timelock);
        d.config.transferOwnership(timelock);
        d.poolFactory.transferControl(timelock);
        d.poolFactory.transferOwnership(timelock);

        // NFT exchange: the Timelock is the factory admin from the start
        d.niftyswapFactory = _create(NIFTYSWAP_FACTORY, abi.encode(timelock));

        // swap: fee to treasury, then the right to change it to the Timelock
        d.uniswapFactory = _create(UNISWAP_FACTORY, abi.encode(deployer));
        IUniswapV2FactoryAdmin(d.uniswapFactory).setFeeTo(p.treasury);
        IUniswapV2FactoryAdmin(d.uniswapFactory).setFeeToSetter(timelock);
        d.uniswapRouter = _create(
            UNISWAP_ROUTER,
            abi.encode(d.uniswapFactory, p.weth)
        );
    }

    /**
     * @notice checks the result on chain; reverts on any mismatch
     */
    function check(
        Deployment memory d,
        Params memory p,
        address deployer
    ) public view {
        TimelockController t = d.timelock;
        address timelock = address(t);

        // timelock: Safe only, 2 days, nobody else
        require(t.getMinDelay() == TIMELOCK_DELAY, "delay");
        require(t.hasRole(t.PROPOSER_ROLE(), p.safe), "safe proposer");
        require(t.hasRole(t.EXECUTOR_ROLE(), p.safe), "safe executor");
        require(t.hasRole(t.CANCELLER_ROLE(), p.safe), "safe canceller");
        require(t.hasRole(t.TIMELOCK_ADMIN_ROLE(), timelock), "self admin");
        require(!t.hasRole(t.TIMELOCK_ADMIN_ROLE(), p.safe), "safe admin");
        require(!t.hasRole(t.EXECUTOR_ROLE(), address(0)), "open executor");
        _noTimelockRole(t, deployer);

        // staking
        require(d.config.owner() == timelock, "config owner");
        require(d.config.controller() == timelock, "config controller");
        (address feeTo, uint256 fee) = d.config.getAddressUint96(SPEND_FEE_KEY);
        require(feeTo == p.treasury && fee == POOL_SPEND_FEE, "spend fee");
        require(d.poolFactory.owner() == timelock, "pool factory owner");
        require(d.poolFactory.controller() == timelock, "pool factory controller");
        require(
            uint256(d.poolFactory.whitelist(d.erc20Staking)) == 1 &&
                uint256(d.poolFactory.whitelist(d.erc721Staking)) == 1 &&
                uint256(d.poolFactory.whitelist(d.erc1155Staking)) == 1 &&
                uint256(d.poolFactory.whitelist(d.competitiveReward)) == 2 &&
                uint256(d.poolFactory.whitelist(d.friendlyReward)) == 2,
            "whitelist"
        );
        require(d.poolFactory.count() == 0, "pools");

        // NFT exchange
        require(
            INiftyswapFactory20Admin(d.niftyswapFactory).getOwner() == timelock,
            "niftyswap owner"
        );

        // swap
        IUniswapV2FactoryAdmin f = IUniswapV2FactoryAdmin(d.uniswapFactory);
        require(f.feeTo() == p.treasury, "swap fee receiver");
        require(f.feeToSetter() == timelock, "swap fee setter");
        IUniswapV2RouterInfo r = IUniswapV2RouterInfo(d.uniswapRouter);
        require(r.factory() == d.uniswapFactory && r.WETH() == p.weth, "router");

        // the deployer kept nothing
        require(
            d.config.owner() != deployer &&
                d.config.controller() != deployer &&
                d.poolFactory.owner() != deployer &&
                d.poolFactory.controller() != deployer &&
                INiftyswapFactory20Admin(d.niftyswapFactory).getOwner() != deployer &&
                f.feeToSetter() != deployer,
            "deployer kept a right"
        );
    }

    function _noTimelockRole(TimelockController t, address who) internal view {
        require(
            !t.hasRole(t.TIMELOCK_ADMIN_ROLE(), who) &&
                !t.hasRole(t.PROPOSER_ROLE(), who) &&
                !t.hasRole(t.EXECUTOR_ROLE(), who) &&
                !t.hasRole(t.CANCELLER_ROLE(), who),
            "deployer has a timelock role"
        );
    }

    function _checkParams(Params memory p, address deployer) internal view {
        require(p.wfnb.code.length > 0, "WFNB has no code");
        require(p.weth.code.length > 0, "WETH has no code");
        require(p.safe.code.length > 0, "Safe has no code");
        require(p.treasury != address(0), "treasury");
        require(
            p.safe != deployer && p.treasury != deployer,
            "deployer cannot be Safe or treasury"
        );
    }

    function _create(
        string memory artifact,
        bytes memory args
    ) internal returns (address addr) {
        bytes memory code = abi.encodePacked(vm.getCode(artifact), args);
        assembly {
            addr := create(0, add(code, 0x20), mload(code))
        }
        require(addr != address(0), artifact);
    }

    function _log(Deployment memory d) internal view {
        console.log("TimelockController", address(d.timelock));
        console.log("Configuration", address(d.config));
        console.log("PoolFactory", address(d.poolFactory));
        console.log("ERC20StakingModuleFactory", d.erc20Staking);
        console.log("ERC721StakingModuleFactory", d.erc721Staking);
        console.log("ERC1155StakingModuleFactory", d.erc1155Staking);
        console.log("ERC20CompetitiveRewardModuleFactory", d.competitiveReward);
        console.log("ERC20FriendlyRewardModuleFactory", d.friendlyReward);
        console.log("NiftyswapFactory20", d.niftyswapFactory);
        console.log("UniswapV2Factory", d.uniswapFactory);
        console.log("UniswapV2Router02", d.uniswapRouter);
    }
}
