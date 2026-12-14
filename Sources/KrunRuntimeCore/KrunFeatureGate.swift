import ContainerResource
import ContainerizationError

/// Checks configuration constraints that can be decided before VM startup.
public enum KrunFeatureGate {
  /// Rejects unsupported guest features and incompatible mount or port requests.
  ///
  /// - Throws: An unsupported-feature error identifying the first violation.
  public static func validate(_ config: ContainerConfiguration) throws {
    if !config.publishedPorts.isEmpty && config.networks.isEmpty {
      throw unsupported("published TCP/UDP ports without a network attachment")
    }
    if config.rosetta {
      throw ContainerizationError(
        .unsupported,
        message:
          "container-krun-runtime does not support Rosetta; use Apple's official runtime for x86_64 emulation"
      )
    }
    if config.virtualization {
      throw unsupported("nested virtualization")
    }
    for mount in config.mounts {
      switch mount.type {
      case .tmpfs:
        break
      case .volume(_, let format, _, _):
        if format != "ext4" {
          throw unsupported("non-ext4 volume mounts")
        }
      case .virtiofs:
        break
      case .block:
        throw unsupported("direct block-device mounts")
      }
    }
  }

  /// Formats a feature rejection for the runtime client.
  public static func unsupported(_ feature: String) -> ContainerizationError {
    ContainerizationError(
      .unsupported,
      message: "container-krun-runtime does not support \(feature)"
    )
  }
}
