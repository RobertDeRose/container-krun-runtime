import Foundation

/// Describes a network configuration rejected before native setup.
public struct KrunNativeVMNetError: Error, CustomStringConvertible {
  /// The field constraint that failed validation.
  public let description: String
}

extension KrunNetworkConfig {
  /// Checks the MAC, subnet inputs and complete bidirectional offload mask.
  ///
  /// - Throws: A native vmnet error for invalid fields or partial feature sets.
  public func validateNativeVMNet() throws {
    guard macAddress.count == 6, macAddress != [UInt8](repeating: 0, count: 6),
      macAddress[0] & 1 == 0
    else {
      throw KrunNativeVMNetError(description: "native vmnet requires a six-byte unicast MAC")
    }
    guard
      (features == 0 || features == KrunNetworkFeatures.nativeVMNetTCPOffload), flags == 0
    else {
      throw KrunNativeVMNetError(
        description: "native vmnet requires features=0 or native TCP offload and flags=0"
      )
    }
    for value in [ipv4Gateway, ipv4Mask] {
      guard (7...15).contains(value.utf8.count),
        value.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) })
      else {
        throw KrunNativeVMNetError(
          description: "native vmnet gateway and mask must be dotted-decimal IPv4 strings")
      }
    }
  }
}
