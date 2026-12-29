import CommonCrypto
import Foundation
import Security

public enum RcloneObscureError: Error { case invalidText, failed }

/// The form in which the engine keeps passwords in its configuration, done here
/// so that a renewed login never leaves the process. The key is a constant of
/// rclone (fs/config/obscure): this hides the value from a glance, no more.
public enum RcloneObscure {
    private static let key: [UInt8] = [
        0x9c, 0x93, 0x5b, 0x48, 0x73, 0x0a, 0x55, 0x4d, 0x6b, 0xfd, 0x7c, 0x63, 0xc8, 0x86, 0xa9, 0x2b,
        0xd3, 0x90, 0x19, 0x8e, 0xb8, 0x12, 0x8a, 0xfb, 0xf4, 0xde, 0x16, 0x2b, 0x8b, 0x95, 0xf6, 0x38
    ]

    public static func obscure(_ value: String) throws -> String {
        var iv = Data(count: kCCBlockSizeAES128)
        let status = iv.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw RcloneObscureError.failed }
        return try obscure(value, iv: iv)
    }

    /// With a start value of the caller's, for the test vectors only.
    package static func obscure(_ value: String, iv: Data) throws -> String {
        text(iv + (try crypt(Data(value.utf8), iv: iv)))
    }

    public static func reveal(_ obscured: String) throws -> String {
        let padded = obscured.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - obscured.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), bytes.count >= kCCBlockSizeAES128, text(bytes) == obscured,
              let value = String(data: try crypt(bytes.dropFirst(kCCBlockSizeAES128), iv: bytes.prefix(kCCBlockSizeAES128)), encoding: .utf8) else {
            throw RcloneObscureError.invalidText
        }
        return value
    }

    private static func text(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// AES-256 in counter mode, where both directions are the same.
    private static func crypt(_ input: Data, iv: Data) throws -> Data {
        guard iv.count == kCCBlockSizeAES128 else { throw RcloneObscureError.failed }
        let source = [UInt8](input), start = [UInt8](iv)
        var output = [UInt8](repeating: 0, count: source.count), count = 0, cryptor: CCCryptorRef?
        guard CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                      start, key, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor) == kCCSuccess,
              let cryptor else { throw RcloneObscureError.failed }
        defer { CCCryptorRelease(cryptor) }
        guard CCCryptorUpdate(cryptor, source, source.count, &output, output.count, &count) == kCCSuccess,
              count == source.count else { throw RcloneObscureError.failed }
        return Data(output)
    }
}
