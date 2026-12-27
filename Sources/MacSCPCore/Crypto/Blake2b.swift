import Foundation

/// Pure-Swift RFC 7693 BLAKE2b implementation (1..64 byte digest).
public enum Blake2b {
    private static let iv: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b,
        0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f,
        0x1f83d9abfb41bd6b, 0x5be0cd19137e2179
    ]

    private static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3]
    ]

    public static func hash(_ input: Data, digestLength: Int = 64, key: Data = Data()) -> Data {
        precondition(digestLength >= 1 && digestLength <= 64, "BLAKE2b digest length must be 1..64")
        precondition(key.count <= 64, "BLAKE2b key length must be <= 64")

        var h = iv
        h[0] ^= 0x01010000 ^ (UInt64(key.count) << 8) ^ UInt64(digestLength)

        var buffer = [UInt8]()
        if !key.isEmpty {
            buffer.append(contentsOf: key)
            buffer.append(contentsOf: repeatElement(0, count: 128 - key.count))
        }
        buffer.append(contentsOf: input)

        var t0: UInt64 = 0
        var t1: UInt64 = 0

        if buffer.isEmpty {
            let block = [UInt8](repeating: 0, count: 128)
            compress(&h, block: block, offset: 0, t0: 0, t1: 0, isFinal: true)
        } else {
            var offset = 0
            while offset + 128 < buffer.count {
                let (newT0, overflow) = t0.addingReportingOverflow(128)
                t0 = newT0
                if overflow { t1 &+= 1 }
                compress(&h, block: buffer, offset: offset, t0: t0, t1: t1, isFinal: false)
                offset += 128
            }
            let remaining = buffer.count - offset
            let (newT0, overflow) = t0.addingReportingOverflow(UInt64(remaining))
            t0 = newT0
            if overflow { t1 &+= 1 }
            var lastBlock = [UInt8](repeating: 0, count: 128)
            for i in 0..<remaining {
                lastBlock[i] = buffer[offset + i]
            }
            compress(&h, block: lastBlock, offset: 0, t0: t0, t1: t1, isFinal: true)
        }

        var output = [UInt8](repeating: 0, count: 64)
        for i in 0..<8 {
            var le = h[i].littleEndian
            withUnsafeBytes(of: &le) { ptr in
                for j in 0..<8 {
                    output[i * 8 + j] = ptr[j]
                }
            }
        }
        return Data(output.prefix(digestLength))
    }

    @inline(__always)
    private static func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 {
        (x >> n) | (x << (64 - n))
    }

    @inline(__always)
    private static func g(_ v: inout [UInt64], _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
        v[a] = v[a] &+ v[b] &+ x
        v[d] = rotr64(v[d] ^ v[a], 32)
        v[c] = v[c] &+ v[d]
        v[b] = rotr64(v[b] ^ v[c], 24)
        v[a] = v[a] &+ v[b] &+ y
        v[d] = rotr64(v[d] ^ v[a], 16)
        v[c] = v[c] &+ v[d]
        v[b] = rotr64(v[b] ^ v[c], 63)
    }

    private static func compress(
        _ h: inout [UInt64],
        block: [UInt8],
        offset: Int,
        t0: UInt64,
        t1: UInt64,
        isFinal: Bool
    ) {
        var m = [UInt64](repeating: 0, count: 16)
        for i in 0..<16 {
            let base = offset + i * 8
            var word: UInt64 = 0
            for j in 0..<8 {
                word |= UInt64(block[base + j]) << (UInt64(j) * 8)
            }
            m[i] = word
        }

        var v = [UInt64](repeating: 0, count: 16)
        for i in 0..<8 {
            v[i] = h[i]
            v[i + 8] = iv[i]
        }
        v[12] ^= t0
        v[13] ^= t1
        if isFinal {
            v[14] = ~v[14]
        }

        for r in 0..<12 {
            let s = sigma[r]
            g(&v, 0, 4, 8, 12, m[s[0]], m[s[1]])
            g(&v, 1, 5, 9, 13, m[s[2]], m[s[3]])
            g(&v, 2, 6, 10, 14, m[s[4]], m[s[5]])
            g(&v, 3, 7, 11, 15, m[s[6]], m[s[7]])
            g(&v, 0, 5, 10, 15, m[s[8]], m[s[9]])
            g(&v, 1, 6, 11, 12, m[s[10]], m[s[11]])
            g(&v, 2, 7, 8, 13, m[s[12]], m[s[13]])
            g(&v, 3, 4, 9, 14, m[s[14]], m[s[15]])
        }

        for i in 0..<8 {
            h[i] ^= v[i] ^ v[i + 8]
        }
    }
}
