import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
import CryptoKit

/// AES-128/256 in ECB mode (no padding) with the key schedule set up once.
/// Every other mode MEGA needs (CBC, CTR) is built on top of this.
final class ECBCipher {
    private var cryptor: CCCryptorRef?

    init(key: Data, encrypt: Bool) {
        let status = key.withUnsafeBytes { k in
            CCCryptorCreate(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode), k.baseAddress, key.count, nil, &cryptor)
        }
        precondition(status == kCCSuccess, "AES setup failed")
    }

    deinit { if let cryptor { CCCryptorRelease(cryptor) } }

    /// `data.count` must be a multiple of 16.
    func process(_ data: Data) -> Data {
        var out = Data(count: data.count)
        var moved = 0
        _ = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in
                CCCryptorUpdate(cryptor, i.baseAddress, data.count, o.baseAddress, data.count, &moved)
            }
        }
        return out
    }
}

enum Digest {
    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func hmacSHA256(key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func pbkdf2SHA512(password: Data, salt: Data, rounds: Int, length: Int) -> Data {
        var out = Data(count: length)
        _ = out.withUnsafeMutableBytes { o in
            password.withUnsafeBytes { p in
                salt.withUnsafeBytes { s in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         p.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                                         s.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), UInt32(rounds),
                                         o.baseAddress?.assumingMemoryBound(to: UInt8.self), length)
                }
            }
        }
        return out
    }
}
#endif

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }

    /// MEGA-style base64url without padding.
    init?(base64URL: String) {
        var s = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: ",", with: "")
        while s.count % 4 != 0 { s += "=" }
        self.init(base64Encoded: s)
    }

    var base64URLString: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func xor(_ a: Data, _ b: Data) -> Data {
        Data(zip(a, b).map { $0 ^ $1 })
    }
}
