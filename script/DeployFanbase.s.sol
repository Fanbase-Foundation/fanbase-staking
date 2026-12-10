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

interface ISafeInfo {
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
}

interface ITokenInfo {
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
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
 * --account (keystore) or --ledger. Always broadcast with --slow, so that
 * each transaction is sent only after the previous one succeeded.
 *
 * run() saves the addresses to deployments/<chain id>.json. After the
 * transactions are mined, run verify() against the same RPC to check the
 * real on-chain state: forge script ... --sig "verify()" --rpc-url <rpc>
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

    // the client Safe is 2 of 3 (PLAN.md)
    uint256 public constant SAFE_THRESHOLD = 2;
    uint256 public constant SAFE_OWNERS = 3;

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
        Params memory p = _envParams();

        vm.startBroadcast();
        (, address deployer, ) = vm.readCallers();
        d = deploy(p, deployer);
        vm.stopBroadcast();

        // this runs on forge's local simulation, before anything is sent;
        // verify() repeats it on the real chain afterwards
        check(d, p, deployer);
        _save(d, deployer);
        _log(d);
    }

    /**
     * @notice checks the deployment on the real chain after the transactions
     * are mined; reads the addresses saved by run()
     */
    function verify() external view {
        Params memory p = _envParams();
        (Deployment memory d, address deployer) = _load();
        _check(d, p, deployer, false);
        console.log("verified on chain", block.chainid);
    }

    function _envParams() internal view returns (Params memory p) {
        require(block.chainid == vm.envUint("FANBASE_CHAIN_ID"), "wrong network");
        p = Params({
            wfnb: vm.envAddress("FANBASE_WFNB"),
            weth: vm.envAddress("FANBASE_WETH"),
            safe: vm.envAddress("FANBASE_SAFE"),
            treasury: vm.envAddress("FANBASE_TREASURY")
        });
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
     * @notice checks a fresh deployment; reverts on any mismatch
     */
    function check(
        Deployment memory d,
        Params memory p,
        address deployer
    ) public view {
        _check(d, p, deployer, true);
    }

    /**
     * @param fresh right after the deploy no pool exists yet; later anyone may create pools
     */
    function _check(
        Deployment memory d,
        Params memory p,
        address deployer,
        bool fresh
    ) internal view {
        _checkParams(p, deployer);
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
        if (fresh) require(d.poolFactory.count() == 0, "pools");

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

        // the code on chain is our build (contracts without immutables)
        _sameCode(timelock, "TimelockController.sol:TimelockController");
        _sameCode(address(d.config), "Configuration.sol:Configuration");
        _sameCode(d.erc20Staking, "ERC20StakingModuleFactory.sol:ERC20StakingModuleFactory");
        _sameCode(d.erc721Staking, "ERC721StakingModuleFactory.sol:ERC721StakingModuleFactory");
        _sameCode(d.erc1155Staking, "ERC1155StakingModuleFactory.sol:ERC1155StakingModuleFactory");
        _sameCode(d.competitiveReward, "ERC20CompetitiveRewardModuleFactory.sol:ERC20CompetitiveRewardModuleFactory");
        _sameCode(d.friendlyReward, "ERC20FriendlyRewardModuleFactory.sol:ERC20FriendlyRewardModuleFactory");
        _sameCode(d.niftyswapFactory, NIFTYSWAP_FACTORY);
        _sameCode(d.uniswapFactory, UNISWAP_FACTORY);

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
        // no address used in two roles by mistake
        require(
            p.wfnb != p.weth &&
                p.safe != p.wfnb &&
                p.safe != p.weth &&
                p.treasury != p.wfnb &&
                p.treasury != p.weth,
            "same address in two roles"
        );
        // the Safe really is a 2 of 3 Safe; admin power given to anything else is lost
        require(
            ISafeInfo(p.safe).getThreshold() == SAFE_THRESHOLD &&
                ISafeInfo(p.safe).getOwners().length == SAFE_OWNERS,
            "Safe is not 2 of 3"
        );
        // the router's wrapped native token cannot be changed later
        require(
            keccak256(bytes(ITokenInfo(p.weth).symbol())) == keccak256("WETH") &&
                ITokenInfo(p.weth).decimals() == 18,
            "WETH is not WETH"
        );
    }

    function _sameCode(address addr, string memory artifact) internal view {
        require(
            addr.codehash == keccak256(vm.getDeployedCode(artifact)),
            string.concat("code differs: ", artifact)
        );
    }

    string internal constant DEPLOYMENTS_DIR = "deployments/";

    function _deploymentsFile() internal view returns (string memory) {
        return string.concat(DEPLOYMENTS_DIR, vm.toString(block.chainid), ".json");
    }

    function _save(Deployment memory d, address deployer) internal {
        string memory k = "deployment";
        vm.serializeAddress(k, "deployer", deployer);
        vm.serializeAddress(k, "TimelockController", address(d.timelock));
        vm.serializeAddress(k, "Configuration", address(d.config));
        vm.serializeAddress(k, "PoolFactory", address(d.poolFactory));
        vm.serializeAddress(k, "ERC20StakingModuleFactory", d.erc20Staking);
        vm.serializeAddress(k, "ERC721StakingModuleFactory", d.erc721Staking);
        vm.serializeAddress(k, "ERC1155StakingModuleFactory", d.erc1155Staking);
        vm.serializeAddress(k, "ERC20CompetitiveRewardModuleFactory", d.competitiveReward);
        vm.serializeAddress(k, "ERC20FriendlyRewardModuleFactory", d.friendlyReward);
        vm.serializeAddress(k, "NiftyswapFactory20", d.niftyswapFactory);
        vm.serializeAddress(k, "UniswapV2Factory", d.uniswapFactory);
        string memory json = vm.serializeAddress(k, "UniswapV2Router02", d.uniswapRouter);
        vm.createDir(DEPLOYMENTS_DIR, true);
        vm.writeJson(json, _deploymentsFile());
    }

    function _load() internal view returns (Deployment memory d, address deployer) {
        string memory json = vm.readFile(_deploymentsFile());
        deployer = vm.parseJsonAddress(json, ".deployer");
        d.timelock = TimelockController(payable(vm.parseJsonAddress(json, ".TimelockController")));
        d.config = Configuration(vm.parseJsonAddress(json, ".Configuration"));
        d.poolFactory = PoolFactory(vm.parseJsonAddress(json, ".PoolFactory"));
        d.erc20Staking = vm.parseJsonAddress(json, ".ERC20StakingModuleFactory");
        d.erc721Staking = vm.parseJsonAddress(json, ".ERC721StakingModuleFactory");
        d.erc1155Staking = vm.parseJsonAddress(json, ".ERC1155StakingModuleFactory");
        d.competitiveReward = vm.parseJsonAddress(json, ".ERC20CompetitiveRewardModuleFactory");
        d.friendlyReward = vm.parseJsonAddress(json, ".ERC20FriendlyRewardModuleFactory");
        d.niftyswapFactory = vm.parseJsonAddress(json, ".NiftyswapFactory20");
        d.uniswapFactory = vm.parseJsonAddress(json, ".UniswapV2Factory");
        d.uniswapRouter = vm.parseJsonAddress(json, ".UniswapV2Router02");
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
