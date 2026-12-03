// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {GPv2Order} from '@cowprotocol/libraries/GPv2Order.sol';

/// @notice CoW's exact EIP-712 order hash without the legacy in-place assembly.
/// @dev Keeps memory-safe IR optimization available in the extended pool.
library BCoWOrderHash {
  /// @notice Hashes the static twelve-field order tuple with CoW's type hash.
  /// @param order Order to hash.
  /// @param domainSeparator Settlement signing domain.
  /// @return Typed order digest, identical to GPv2Order.hash.
  function hash(
    GPv2Order.Data memory order,
    bytes32 domainSeparator
  ) internal pure returns (bytes32) {
    bytes32 structHash;
    bytes32 typeHash = GPv2Order.TYPE_HASH;
    // Copy into scratch space beyond the free-memory pointer; never write before
    // the order allocation as the legacy in-place hashing routine does.
    assembly ('memory-safe') {
      let pointer := mload(0x40)
      mstore(pointer, typeHash)
      mcopy(add(pointer, 32), order, 384)
      structHash := keccak256(pointer, 416)
    }
    return keccak256(abi.encodePacked(hex'1901', domainSeparator, structHash));
  }
}
