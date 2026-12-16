import Foundation

/// Minimal arbitrary-precision unsigned integer: just enough for MEGA's RSA login
/// (one modular exponentiation with a 2048-bit modulus).
struct BigUInt: Equatable {
    /// Little-endian 32-bit limbs, no trailing zero limbs.
    private(set) var limbs: [UInt32]

    init(limbs: [UInt32]) {
        self.limbs = limbs
        normalize()
    }

    init(_ value: UInt32) { self.init(limbs: [value]) }

    init(bigEndian bytes: Data) {
        var limbs: [UInt32] = []
        let b = [UInt8](bytes)
        var i = b.count
        while i > 0 {
            var limb: UInt32 = 0
            let start = max(0, i - 4)
            for j in start..<i { limb = (limb << 8) | UInt32(b[j]) }
            limbs.append(limb)
            i = start
        }
        self.init(limbs: limbs)
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(_ i: Int) -> Bool {
        let limb = i / 32
        return limb < limbs.count && (limbs[limb] >> UInt32(i % 32)) & 1 == 1
    }

    func bigEndianBytes() -> Data {
        var out: [UInt8] = []
        for limb in limbs.reversed() {
            out += [UInt8(truncatingIfNeeded: limb >> 24), UInt8(truncatingIfNeeded: limb >> 16),
                    UInt8(truncatingIfNeeded: limb >> 8), UInt8(truncatingIfNeeded: limb)]
        }
        while out.first == 0 { out.removeFirst() }
        return Data(out)
    }

    private mutating func normalize() {
        while limbs.last == 0 { limbs.removeLast() }
    }

    static func * (a: BigUInt, b: BigUInt) -> BigUInt {
        if a.isZero || b.isZero { return BigUInt(limbs: []) }
        var r = [UInt32](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            let ai = UInt64(a.limbs[i])
            for j in 0..<b.limbs.count {
                let t = ai * UInt64(b.limbs[j]) + UInt64(r[i + j]) + carry
                r[i + j] = UInt32(truncatingIfNeeded: t)
                carry = t >> 32
            }
            r[i + b.limbs.count] = UInt32(truncatingIfNeeded: carry)
        }
        return BigUInt(limbs: r)
    }

    /// Remainder of u / v (Knuth, The Art of Computer Programming vol. 2, Algorithm D).
    static func % (u: BigUInt, v: BigUInt) -> BigUInt {
        precondition(!v.isZero, "division by zero")
        if compare(u, v) < 0 { return u }
        let n = v.limbs.count
        let m = u.limbs.count
        if n == 1 {
            var rem: UInt64 = 0
            let d = UInt64(v.limbs[0])
            for i in stride(from: m - 1, through: 0, by: -1) {
                rem = ((rem << 32) | UInt64(u.limbs[i])) % d
            }
            return BigUInt(limbs: [UInt32(rem)])
        }

        let s = UInt32(v.limbs[n - 1].leadingZeroBitCount)
        func shl(_ x: UInt32, _ y: UInt32) -> UInt32 { s == 0 ? x : (x << s) | (y >> (32 - s)) }
        var vn = [UInt32](repeating: 0, count: n)
        for i in stride(from: n - 1, to: 0, by: -1) { vn[i] = shl(v.limbs[i], v.limbs[i - 1]) }
        vn[0] = v.limbs[0] << s
        var un = [UInt32](repeating: 0, count: m + 1)
        un[m] = s == 0 ? 0 : u.limbs[m - 1] >> (32 - s)
        for i in stride(from: m - 1, to: 0, by: -1) { un[i] = shl(u.limbs[i], u.limbs[i - 1]) }
        un[0] = u.limbs[0] << s

        let base: UInt64 = 1 << 32
        let vTop = UInt64(vn[n - 1])
        let vNext = UInt64(vn[n - 2])
        for j in stride(from: m - n, through: 0, by: -1) {
            let num = (UInt64(un[j + n]) << 32) | UInt64(un[j + n - 1])
            var qhat = num / vTop
            var rhat = num % vTop
            while qhat >= base || qhat * vNext > (rhat << 32) + UInt64(un[j + n - 2]) {
                qhat -= 1
                rhat += vTop
                if rhat >= base { break }
            }
            // Multiply and subtract.
            var borrow: Int64 = 0
            for i in 0..<n {
                let p = qhat * UInt64(vn[i])
                let t = Int64(un[i + j]) - borrow - Int64(p & 0xFFFF_FFFF)
                un[i + j] = UInt32(truncatingIfNeeded: t)
                borrow = Int64(p >> 32) - (t >> 32)
            }
            let t = Int64(un[j + n]) - borrow
            un[j + n] = UInt32(truncatingIfNeeded: t)
            if t < 0 {
                // qhat was one too large: add v back.
                var carry: UInt64 = 0
                for i in 0..<n {
                    let sum = UInt64(un[i + j]) + UInt64(vn[i]) + carry
                    un[i + j] = UInt32(truncatingIfNeeded: sum)
                    carry = sum >> 32
                }
                un[j + n] = un[j + n] &+ UInt32(truncatingIfNeeded: carry)
            }
        }
        var r = [UInt32](repeating: 0, count: n)
        for i in 0..<n {
            r[i] = s == 0 ? un[i] : (un[i] >> s) | (un[i + 1] << (32 - s))
        }
        return BigUInt(limbs: r)
    }

    static func compare(_ a: BigUInt, _ b: BigUInt) -> Int {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count ? -1 : 1 }
        for i in stride(from: a.limbs.count - 1, through: 0, by: -1) where a.limbs[i] != b.limbs[i] {
            return a.limbs[i] < b.limbs[i] ? -1 : 1
        }
        return 0
    }

    /// self^exponent mod modulus, square-and-multiply.
    func power(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        var result = BigUInt(1) % modulus
        let base = self % modulus
        for i in stride(from: exponent.bitWidth - 1, through: 0, by: -1) {
            result = (result * result) % modulus
            if exponent.bit(i) { result = (result * base) % modulus }
        }
        return result
    }
}
