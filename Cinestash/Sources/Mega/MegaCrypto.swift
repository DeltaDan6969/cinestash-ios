import Foundation

/// MEGA's client-side encryption: everything (names, keys, file bytes) is encrypted
/// with keys derived from the user's password. This file implements just the parts
/// needed to log in, read folder listings and stream-decrypt files.
enum MegaCrypto {
    // MARK: Basic block helpers

    static func encryptECB(_ data: Data, key: Data) -> Data { ECBCipher(key: key, encrypt: true).process(data) }
    static func decryptECB(_ data: Data, key: Data) -> Data { ECBCipher(key: key, encrypt: false).process(data) }

    /// AES-CBC with a zero IV (used for node attributes), built from ECB.
    static func decryptCBCZeroIV(_ data: Data, key: Data) -> Data {
        let usable = data.prefix(data.count - data.count % 16)
        let plain = decryptECB(Data(usable), key: key)
        var out = Data(capacity: plain.count)
        var previous = Data(count: 16)
        var offset = 0
        while offset < plain.count {
            let block = plain[plain.startIndex + offset ..< plain.startIndex + offset + 16]
            out.append(Data.xor(Data(block), previous))
            previous = Data(usable[usable.startIndex + offset ..< usable.startIndex + offset + 16])
            offset += 16
        }
        return out
    }

    // MARK: Password → key

    /// Accounts created since 2016 ("v2"): PBKDF2-HMAC-SHA512, 100,000 rounds.
    /// Returns (password key, user hash to send to the server).
    static func deriveV2(password: String, salt: Data) -> (key: Data, userHash: String) {
        let derived = Digest.pbkdf2SHA512(password: Data(password.utf8), salt: salt, rounds: 100_000, length: 32)
        return (derived.prefix(16), Data(derived.suffix(16)).base64URLString)
    }

    /// Older accounts ("v1"): 65,536 rounds of AES over the password.
    static func deriveV1(password: String, email: String) -> (key: Data, userHash: String) {
        let pwBytes = padded(Data(password.utf8))
        var pkey = Data([0x93, 0xC4, 0x67, 0xE3, 0x7D, 0xB0, 0xC7, 0xA4, 0xD1, 0xBE, 0x3F, 0x81, 0x01, 0x52, 0xCB, 0x56])
        let ciphers = stride(from: 0, to: pwBytes.count, by: 16).map { i in
            ECBCipher(key: Data(pwBytes[i ..< i + 16]), encrypt: true)
        }
        for _ in 0 ..< 0x10000 {
            for cipher in ciphers { pkey = cipher.process(pkey) }
        }

        // User hash: fold the e-mail into 16 bytes, then encrypt 16,384 times.
        let emailBytes = [UInt8](padded4(Data(email.lowercased().utf8)))
        var h = [UInt8](repeating: 0, count: 16)
        for (i, byte) in emailBytes.enumerated() { h[i % 16] ^= byte }
        let hasher = ECBCipher(key: pkey, encrypt: true)
        var hash = Data(h)
        for _ in 0 ..< 0x4000 { hash = hasher.process(hash) }
        // Words 0 and 2 of the result.
        let userHash = Data(hash[0 ..< 4] + hash[8 ..< 12]).base64URLString
        return (pkey, userHash)
    }

    /// Pads with zero bytes to a multiple of 16 (at least one block).
    private static func padded(_ data: Data) -> Data {
        var d = data
        if d.count % 16 != 0 { d.append(Data(count: 16 - d.count % 16)) }
        return d
    }

    /// Pads with zero bytes to a multiple of 4 (32-bit words).
    private static func padded4(_ data: Data) -> Data {
        var d = data
        if d.count % 4 != 0 { d.append(Data(count: 4 - d.count % 4)) }
        return d
    }

    // MARK: Session

    /// Decrypts the RSA-encrypted session ID returned by login.
    /// `privateKey` is the decrypted `privk` field: four MPIs (p, q, d, u).
    static func decryptSessionID(csid: Data, privateKey: Data) -> String? {
        var rest = privateKey
        var parts: [BigUInt] = []
        for _ in 0 ..< 3 {
            guard let (value, remaining) = readMPI(rest) else { return nil }
            parts.append(value)
            rest = remaining
        }
        guard let (cipher, _) = readMPI(csid) else { return nil }
        let n = parts[0] * parts[1]
        let plain = cipher.power(parts[2], modulus: n).bigEndianBytes()
        guard plain.count >= 43 else { return nil }
        return Data(plain.prefix(43)).base64URLString
    }

    /// MEGA "MPI": 2-byte big-endian bit length followed by the bytes.
    static func readMPI(_ data: Data) -> (BigUInt, Data)? {
        let b = [UInt8](data)
        guard b.count >= 2 else { return nil }
        let bits = Int(b[0]) << 8 | Int(b[1])
        let len = (bits + 7) / 8
        guard b.count >= 2 + len else { return nil }
        return (BigUInt(bigEndian: Data(b[2 ..< 2 + len])), Data(b[(2 + len)...]))
    }

    // MARK: Nodes

    /// Splits a 32-byte file key into the AES key, CTR nonce and MAC. Folder keys are 16 bytes.
    static func fileKeyParts(_ key: Data) -> (aesKey: Data, nonce: Data)? {
        if key.count == 16 { return (key, Data(count: 8)) }
        guard key.count == 32 else { return nil }
        let k = [UInt8](key)
        let aes = Data((0 ..< 16).map { k[$0] ^ k[$0 + 16] })
        return (aes, Data(k[16 ..< 24]))
    }

    /// Decrypts a node's attribute blob ("MEGA{...json...}").
    static func decryptAttributes(_ blob: Data, aesKey: Data) -> [String: Any]? {
        let plain = decryptCBCZeroIV(blob, key: aesKey)
        guard plain.count > 4, plain.prefix(4) == Data("MEGA".utf8) else { return nil }
        var json = Data(plain.dropFirst(4))
        while json.last == 0 { json.removeLast() }
        return (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
    }
}

/// Decrypts a MEGA file stream (AES-128-CTR) starting at any byte offset.
final class MegaCTRDecryptor: StreamTransform {
    private let cipher: ECBCipher
    private let nonce: Data
    private var counter: UInt64
    private var keystream = Data()

    init(aesKey: Data, nonce: Data, startOffset: Int64) {
        cipher = ECBCipher(key: aesKey, encrypt: true)
        self.nonce = nonce
        counter = UInt64(startOffset / 16)
        let skip = Int(startOffset % 16)
        if skip > 0 {
            keystream = Data(nextBlocks(1).dropFirst(skip))
        }
    }

    private func nextBlocks(_ count: Int) -> Data {
        // Build all counter blocks in one buffer (nonce ‖ big-endian counter).
        var counters = Data(count: count * 16)
        let nonceBytes = [UInt8](nonce.prefix(8))
        counters.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let base = raw.baseAddress!
            for i in 0 ..< count {
                let block = base + i * 16
                nonceBytes.withUnsafeBytes { block.copyMemory(from: $0.baseAddress!, byteCount: 8) }
                block.storeBytes(of: (counter &+ UInt64(i)).bigEndian, toByteOffset: 8, as: UInt64.self)
            }
        }
        counter &+= UInt64(count)
        return cipher.process(counters)
    }

    func process(_ data: Data) -> Data {
        if keystream.count < data.count {
            let needed = data.count - keystream.count
            keystream.append(nextBlocks((needed + 15) / 16))
        }
        var out = Data(count: data.count)
        let n = data.count
        out.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (d: UnsafeRawBufferPointer) in
                keystream.withUnsafeBytes { (k: UnsafeRawBufferPointer) in
                    // XOR 8 bytes at a time, then the tail.
                    let words = n / 8
                    for w in 0 ..< words {
                        let x = d.loadUnaligned(fromByteOffset: w * 8, as: UInt64.self)
                              ^ k.loadUnaligned(fromByteOffset: w * 8, as: UInt64.self)
                        o.storeBytes(of: x, toByteOffset: w * 8, as: UInt64.self)
                    }
                    for i in (words * 8) ..< n { o[i] = d[i] ^ k[i] }
                }
            }
        }
        keystream = keystream.count == n ? Data() : keystream.subdata(in: keystream.startIndex + n ..< keystream.endIndex)
        return out
    }
}
