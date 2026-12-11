// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Script.sol";
import "../contracts/FanbaseTimelock.sol";

import "../contracts/FanbaseStakingFactory.sol";

// minimal interfaces for contracts built in the sibling repos with other compilers
interface IFnbswapFactory20Admin {
    function getOwner() external view returns (address);
    function platformFeeInfo() external view returns (address recipient, uint256 fee);
    function lpFeeAllowed(uint256 lpFee) external view returns (bool);
}

interface IFanbaseV2FactoryAdmin {
    function feeTo() external view returns (address);
    function feeToSetter() external view returns (address);
    function setFeeTo(address) external;
    function setFeeToSetter(address) external;
}

interface IFanbaseV2RouterInfo {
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
 * @notice deploys all 8 Fanbase contracts in one run, hands every right to
 * one FanbaseTimelock run by the client Safe, then checks that the
 * deployer kept nothing.
 *
 * Repos must sit side by side and be built first:
 *   fanbase-staking (this repo), fanbase-nft-swap, fanbase-swap/core,
 *   fanbase-swap/periphery
 *
 * Inputs (environment):
 *   FANBASE_CHAIN_ID  chain id the run is meant for (guards the wrong network)
 *   FANBASE_WETH      wrapped native token of this network
 *   FANBASE_SAFE      client Safe: proposes, executes and cancels in the Timelock
 *   FANBASE_TREASURY  receives the pool funding fee, the NFT platform fee and the swap protocol fee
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
    // staking pool funding fee per 10000: 3%, like Merkl (PLAN.md)
    uint256 public constant POOL_FUNDING_FEE = 300;

    // pair init code hash hard-coded in FanbaseV2Library.pairFor (fanbase-swap)
    bytes32 public constant PAIR_INIT_CODE_HASH =
        0x5fa74f34962a418c2cee0a022e7e7f080c3ad9db5bb8d674c342c5fb8ea4b2f9;

    // NFT exchange platform fee per 10000: 1%, like OpenSea (PLAN.md)
    uint256 public constant NFT_PLATFORM_FEE = 100;

    // artifacts of the sibling repos
    string public constant NFT_FACTORY =
        "../fanbase-nft-swap/foundry_artifacts/FnbswapFactory20.sol/FnbswapFactory20.json";
    string public constant SWAP_FACTORY =
        "../fanbase-swap/core/out/FanbaseV2Factory.sol/FanbaseV2Factory.json";
    string public constant SWAP_PAIR =
        "../fanbase-swap/core/out/FanbaseV2Pair.sol/FanbaseV2Pair.json";
    string public constant SWAP_ROUTER =
        "../fanbase-swap/periphery/out/FanbaseV2Router02.sol/FanbaseV2Router02.json";

    // keccak256 of the creation code of each artifact, built from the committed source;
    // a stale or changed build is refused, so only reviewed code is deployed.
    // After a reviewed source change, rebuild and update these with:
    // cast keccak $(jq -r .bytecode.object <artifact>)
    bytes32 public constant NFT_FACTORY_CODE_HASH =
        0x4e3fc4960f90bfab95dee7fe92c2b83b0d6bc9960042f3cd9df2728e82a9aa70;
    bytes32 public constant SWAP_FACTORY_CODE_HASH =
        0x12cf8cac61e4bb94d3e3709cd8a4c7cd43848ef29ba44034b544188909a253f9;
    bytes32 public constant SWAP_ROUTER_CODE_HASH =
        0x67991b26f036b90e44312cc6d856cbd66d42e3611d19536a1a1d531937e7658c;

    // the client Safe is 2 of 3 (PLAN.md)
    uint256 public constant SAFE_THRESHOLD = 2;
    uint256 public constant SAFE_OWNERS = 3;

    struct Params {
        address weth;
        address safe;
        address treasury;
    }

    struct Deployment {
        FanbaseTimelock timelock;
        FanbaseStakingFactory stakingFactory;
        address erc20Pool;
        address erc721Pool;
        address erc1155Pool;
        address nftFactory;
        address swapFactory;
        address swapRouter;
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
            keccak256(vm.getCode(SWAP_PAIR)) == PAIR_INIT_CODE_HASH,
            "pair build differs from router hash"
        );

        // admin: only the Safe proposes, executes and cancels; no separate admin
        address[] memory safeOnly = new address[](1);
        safeOnly[0] = p.safe;
        d.timelock = new FanbaseTimelock(
            TIMELOCK_DELAY,
            safeOnly,
            safeOnly,
            address(0)
        );
        address timelock = address(d.timelock);

        // staking: three pool templates and the factory that clones them;
        // the Timelock owns the factory, the funding fee goes to the treasury
        d.erc20Pool = address(new FanbaseERC20Pool());
        d.erc721Pool = address(new FanbaseERC721Pool());
        d.erc1155Pool = address(new FanbaseERC1155Pool());
        d.stakingFactory = new FanbaseStakingFactory(
            timelock,
            d.erc20Pool,
            d.erc721Pool,
            d.erc1155Pool,
            p.treasury,
            POOL_FUNDING_FEE
        );

        // NFT exchange: the Timelock is the factory admin from the start,
        // the platform fee goes to the treasury
        d.nftFactory = _create(NFT_FACTORY, NFT_FACTORY_CODE_HASH, abi.encode(timelock, p.treasury, NFT_PLATFORM_FEE));

        // swap: fee to treasury, then the right to change it to the Timelock
        d.swapFactory = _create(SWAP_FACTORY, SWAP_FACTORY_CODE_HASH, abi.encode(deployer));
        IFanbaseV2FactoryAdmin(d.swapFactory).setFeeTo(p.treasury);
        IFanbaseV2FactoryAdmin(d.swapFactory).setFeeToSetter(timelock);
        d.swapRouter = _create(
            SWAP_ROUTER,
            SWAP_ROUTER_CODE_HASH,
            abi.encode(d.swapFactory, p.weth)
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
        FanbaseTimelock t = d.timelock;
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
        FanbaseStakingFactory sf = d.stakingFactory;
        require(sf.owner() == timelock, "staking factory owner");
        (address poolFeeTo, uint256 poolFee) = sf.fundingFeeInfo();
        require(poolFeeTo == p.treasury && poolFee == POOL_FUNDING_FEE, "pool funding fee");
        require(
            sf.erc20Template() == d.erc20Pool &&
                sf.erc721Template() == d.erc721Pool &&
                sf.erc1155Template() == d.erc1155Pool,
            "templates"
        );
        if (fresh) require(sf.poolCount() == 0, "pools");

        // NFT exchange
        IFnbswapFactory20Admin n = IFnbswapFactory20Admin(d.nftFactory);
        require(n.getOwner() == timelock, "nft exchange owner");
        (address nftFeeTo, uint256 nftFee) = n.platformFeeInfo();
        require(nftFeeTo == p.treasury && nftFee == NFT_PLATFORM_FEE, "nft platform fee");
        if (fresh) {
            require(n.lpFeeAllowed(5) && n.lpFeeAllowed(10) && n.lpFeeAllowed(30), "nft lp fees");
        }

        // swap
        IFanbaseV2FactoryAdmin f = IFanbaseV2FactoryAdmin(d.swapFactory);
        require(f.feeTo() == p.treasury, "swap fee receiver");
        require(f.feeToSetter() == timelock, "swap fee setter");
        IFanbaseV2RouterInfo r = IFanbaseV2RouterInfo(d.swapRouter);
        require(r.factory() == d.swapFactory && r.WETH() == p.weth, "router");

        // the code on chain is our build (contracts without immutables)
        _sameCode(timelock, "FanbaseTimelock.sol:FanbaseTimelock");
        _sameCode(address(sf), "FanbaseStakingFactory.sol:FanbaseStakingFactory");
        _sameCode(d.erc20Pool, "FanbaseERC20Pool.sol:FanbaseERC20Pool");
        _sameCode(d.erc721Pool, "FanbaseERC721Pool.sol:FanbaseERC721Pool");
        _sameCode(d.erc1155Pool, "FanbaseERC1155Pool.sol:FanbaseERC1155Pool");
        _sameCode(d.nftFactory, NFT_FACTORY);
        _sameCode(d.swapFactory, SWAP_FACTORY);

        // the deployer kept nothing
        require(
            sf.owner() != deployer &&
                n.getOwner() != deployer &&
                f.feeToSetter() != deployer,
            "deployer kept a right"
        );
    }

    function _noTimelockRole(FanbaseTimelock t, address who) internal view {
        require(
            !t.hasRole(t.TIMELOCK_ADMIN_ROLE(), who) &&
                !t.hasRole(t.PROPOSER_ROLE(), who) &&
                !t.hasRole(t.EXECUTOR_ROLE(), who) &&
                !t.hasRole(t.CANCELLER_ROLE(), who),
            "deployer has a timelock role"
        );
    }

    function _checkParams(Params memory p, address deployer) internal view {
        require(p.weth.code.length > 0, "WETH has no code");
        require(p.safe.code.length > 0, "Safe has no code");
        require(p.treasury != address(0), "treasury");
        require(
            p.safe != deployer && p.treasury != deployer,
            "deployer cannot be Safe or treasury"
        );
        // no address used in two roles by mistake
        require(
            p.safe != p.weth && p.treasury != p.weth && p.safe != p.treasury,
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
        vm.serializeAddress(k, "FanbaseTimelock", address(d.timelock));
        vm.serializeAddress(k, "FanbaseStakingFactory", address(d.stakingFactory));
        vm.serializeAddress(k, "FanbaseERC20Pool", d.erc20Pool);
        vm.serializeAddress(k, "FanbaseERC721Pool", d.erc721Pool);
        vm.serializeAddress(k, "FanbaseERC1155Pool", d.erc1155Pool);
        vm.serializeAddress(k, "FnbswapFactory20", d.nftFactory);
        vm.serializeAddress(k, "FanbaseV2Factory", d.swapFactory);
        string memory json = vm.serializeAddress(k, "FanbaseV2Router02", d.swapRouter);
        vm.createDir(DEPLOYMENTS_DIR, true);
        vm.writeJson(json, _deploymentsFile());
    }

    function _load() internal view returns (Deployment memory d, address deployer) {
        string memory json = vm.readFile(_deploymentsFile());
        deployer = vm.parseJsonAddress(json, ".deployer");
        d.timelock = FanbaseTimelock(payable(vm.parseJsonAddress(json, ".FanbaseTimelock")));
        d.stakingFactory = FanbaseStakingFactory(vm.parseJsonAddress(json, ".FanbaseStakingFactory"));
        d.erc20Pool = vm.parseJsonAddress(json, ".FanbaseERC20Pool");
        d.erc721Pool = vm.parseJsonAddress(json, ".FanbaseERC721Pool");
        d.erc1155Pool = vm.parseJsonAddress(json, ".FanbaseERC1155Pool");
        d.nftFactory = vm.parseJsonAddress(json, ".FnbswapFactory20");
        d.swapFactory = vm.parseJsonAddress(json, ".FanbaseV2Factory");
        d.swapRouter = vm.parseJsonAddress(json, ".FanbaseV2Router02");
    }

    function _create(
        string memory artifact,
        bytes32 codeHash,
        bytes memory args
    ) internal returns (address addr) {
        bytes memory creation = vm.getCode(artifact);
        require(keccak256(creation) == codeHash, string.concat("build differs from reviewed code: ", artifact));
        bytes memory code = abi.encodePacked(creation, args);
        assembly {
            addr := create(0, add(code, 0x20), mload(code))
        }
        require(addr != address(0), artifact);
    }

    function _log(Deployment memory d) internal pure {
        console.log("FanbaseTimelock", address(d.timelock));
        console.log("FanbaseStakingFactory", address(d.stakingFactory));
        console.log("FanbaseERC20Pool", d.erc20Pool);
        console.log("FanbaseERC721Pool", d.erc721Pool);
        console.log("FanbaseERC1155Pool", d.erc1155Pool);
        console.log("FnbswapFactory20", d.nftFactory);
        console.log("FanbaseV2Factory", d.swapFactory);
        console.log("FanbaseV2Router02", d.swapRouter);
    }
}
