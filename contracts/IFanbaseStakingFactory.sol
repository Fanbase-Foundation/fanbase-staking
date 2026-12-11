// SPDX-License-Identifier: MIT
// Fanbase staking: what a pool reads from its factory.
pragma solidity 0.8.18;

interface IFanbaseStakingFactory {
    /**
     * @return recipient address that receives the funding fee
     * @return fee fee taken from every pool funding, per 10000 (300 is 3%)
     */
    function fundingFeeInfo() external view returns (address recipient, uint256 fee);
}
