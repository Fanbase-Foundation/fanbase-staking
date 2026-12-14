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
 *   FANBASE_WETH      wrapped native token; only for a local chain, real networks
 *                     use the address written in _wrappedNative()
 *   FANBASE_SAFE      client Safe: proposes, executes and cancels in the Timelock
 *   FANBASE_TREASURY  receives the pool funding fee, the NFT platform fee and the swap protocol fee
 *
 * The deployer key is never read here: pass it to forge script with
 * --account (keystore) or --ledger. Always broadcast with --slow, so that
 * each transaction is sent only after the previous one succeeded.
 *
 * run() saves nothing: forge runs it before the transactions are sent. After
 * they are mined, run verify() against the same RPC:
 *   forge script ... --sig "verify()" --rpc-url <rpc>
 * It takes the addresses from the receipts of the broadcast, checks the real
 * on-chain state and only then saves deployments/<chain id>.json. Later runs
 * check the saved addresses again.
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
        0x039f7d2be2bce98b3487f802bf1c4de4a8cf3eb280497f191482a856b6bd3a72;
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
        // a network already deployed and verified is not deployed over by mistake
        require(!vm.exists(_deploymentsFile()), "already deployed: deployments file exists");
        Params memory p = _envParams();

        vm.startBroadcast();
        (, address deployer, ) = vm.readCallers();
        d = deploy(p, deployer);
        vm.stopBroadcast();

        // this runs on forge's local simulation, before anything is sent;
        // verify() repeats it on the real chain afterwards
        check(d, p, deployer);
        _log(d);
    }

    /**
     * @notice checks the deployment on the real chain after the transactions
     * are mined; the first time it takes the addresses from the receipts and saves them
     */
    function verify() external {
        Params memory p = _envParams();
        if (vm.exists(_deploymentsFile())) {
            (Deployment memory d, address deployer) = _load();
            _check(d, p, deployer, false);
        } else {
            string memory receipts = vm.readFile(_broadcastFile());
            (Deployment memory d, address deployer) = _fromReceipts(receipts);
            _check(d, p, deployer, false);
            _checkTimelockGrants(receipts, address(d.timelock), p.safe);
            _save(d, deployer);
            _log(d);
        }
        console.log("verified on chain", block.chainid);
    }

    function _envParams() internal view returns (Params memory p) {
        require(block.chainid == vm.envUint("FANBASE_CHAIN_ID"), "wrong network");
        p = Params({
            weth: block.chainid == LOCAL_CHAIN ? vm.envAddress("FANBASE_WETH") : _wrappedNative(block.chainid),
            safe: vm.envAddress("FANBASE_SAFE"),
            treasury: vm.envAddress("FANBASE_TREASURY")
        });
    }

    uint256 internal constant LOCAL_CHAIN = 31337;

    /// the wrapped native token of each network; the router keeps it for ever, and a token with the
    /// same symbol exists on other chains (bridged ether on Polygon is also called WETH)
    function _wrappedNative(uint256 chainId) internal pure returns (address) {
        if (chainId == 1) return 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // Ethereum, WETH
        if (chainId == 10) return 0x4200000000000000000000000000000000000006; // Optimism, WETH
        if (chainId == 56) return 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c; // BNB Chain, WBNB
        if (chainId == 137) return 0x0d500B1d8E8eF31E21C99d1Db9A6444d3ADf1270; // Polygon, WPOL
        if (chainId == 42161) return 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1; // Arbitrum One, WETH
        if (chainId == 43114) return 0xB31f66AA3C1e785363F0875A1B74E27b85FD66c7; // Avalanche, WAVAX
        if (chainId == 421614) return 0x980B62Da83eFf3D4576C647993b0c1D7faf17c73; // Arbitrum Sepolia, WETH
        revert("no wrapped native token for this network");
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
    ) public {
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
    ) internal {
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
        _sameRouter(d.swapRouter, d.swapFactory, p.weth);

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

    /// every role the Timelock gave at its creation must belong to the Safe or to the Timelock itself; after
    /// that only the Timelock can give roles, which takes a proposal of the Safe and the delay. Taken from the
    /// receipt, because many public RPCs do not serve old events
    function _checkTimelockGrants(string memory json, address timelock, address safe) internal view {
        uint256 grants;
        for (uint256 i; vm.keyExistsJson(json, _event(i)); ++i) {
            bytes32[] memory topics = vm.parseJsonBytes32Array(json, string.concat(_event(i), ".topics"));
            if (topics[0] != keccak256("RoleGranted(bytes32,address,address)")) continue;
            address account = address(uint160(uint256(topics[2])));
            require(account == safe || account == timelock, "timelock role given to a stranger");
            ++grants;
        }
        require(grants > 0, "no timelock role events");
    }

    /// event `i` of the first transaction, the creation of the Timelock
    function _event(uint256 i) internal pure returns (string memory) {
        return string.concat(_receipt(0), ".logs[", vm.toString(i), "]");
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
        require(block.chainid == LOCAL_CHAIN || p.weth == _wrappedNative(block.chainid), "wrong wrapped native token");
    }

    function _sameCode(address addr, string memory artifact) internal view {
        require(
            addr.codehash == keccak256(vm.getDeployedCode(artifact)),
            string.concat("code differs: ", artifact)
        );
    }

    /// the router keeps its factory and WETH in the code: compare with our build made here with the
    /// same two addresses (only in forge's memory, never sent)
    function _sameRouter(address router, address swapFactory, address weth) internal {
        address ours = _create(SWAP_ROUTER, SWAP_ROUTER_CODE_HASH, abi.encode(swapFactory, weth));
        require(router.codehash == ours.codehash, "code differs: router");
    }

    string internal constant DEPLOYMENTS_DIR = "deployments/";

    function _deploymentsFile() internal view returns (string memory) {
        return string.concat(DEPLOYMENTS_DIR, vm.toString(block.chainid), ".json");
    }

    /// written by forge when the transactions are really sent; a dry run goes to another folder
    function _broadcastFile() internal view returns (string memory) {
        return string.concat("broadcast/DeployFanbase.s.sol/", vm.toString(block.chainid), "/run-latest.json");
    }

    /// deploy() sends 10 transactions in this order; 7 and 8 set up the swap factory
    uint256 internal constant TRANSACTIONS = 10;

    /// @dev only a complete deployment is accepted: every transaction mined and successful
    function _fromReceipts(string memory json)
        internal
        view
        returns (Deployment memory d, address deployer)
    {
        require(
            vm.keyExistsJson(json, _receipt(TRANSACTIONS - 1)) && !vm.keyExistsJson(json, _receipt(TRANSACTIONS)),
            "deployment is not complete"
        );
        address[TRANSACTIONS] memory a;
        for (uint256 i; i < TRANSACTIONS; ++i) {
            string memory at = _receipt(i);
            require(vm.parseJsonUint(json, string.concat(at, ".status")) == 1, "a transaction failed");
            if (i != 7 && i != 8) a[i] = vm.parseJsonAddress(json, string.concat(at, ".contractAddress"));
        }
        deployer = vm.parseJsonAddress(json, string.concat(_receipt(0), ".from"));
        d.timelock = FanbaseTimelock(payable(a[0]));
        d.erc20Pool = a[1];
        d.erc721Pool = a[2];
        d.erc1155Pool = a[3];
        d.stakingFactory = FanbaseStakingFactory(a[4]);
        d.nftFactory = a[5];
        d.swapFactory = a[6];
        d.swapRouter = a[9];
    }

    function _receipt(uint256 i) internal pure returns (string memory) {
        return string.concat(".receipts[", vm.toString(i), "]");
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
