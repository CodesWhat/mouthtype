import Foundation

/// Lowercase hex for a digest's bytes, so the SHA-256 and SHA-1 call sites share one formatter.
public enum DigestHex {
    public static func string<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
