import Foundation

/// Pure-Swift RFC 9106 Argon2 (v1.3: Argon2d, Argon2i, Argon2id) for PuTTY PPK v3.
public enum Argon2 {
    public enum Variant: UInt32, Sendable {
        case argon2d = 0
        case argon2i = 1
        case argon2id = 2

        public var ppkName: String {
            switch self {
            case .argon2d: return "Argon2d"
            case .argon2i: return "Argon2i"
            case .argon2id: return "Argon2id"
            }
        }

        public init?(ppkName: String) {
            switch ppkName.lowercased() {
            case "argon2d": self = .argon2d
            case "argon2i": self = .argon2i
            case "argon2id": self = .argon2id
            default: return nil
            }
        }
    }

    public enum Argon2Error: Error, LocalizedError {
        case invalidParameters(String)

        public var errorDescription: String? {
            switch self {
            case .invalidParameters(let msg): return "Invalid Argon2 parameters: \(msg)"
            }
        }
    }

    private static let version: UInt32 = 0x13
    private static let syncPoints: Int = 4
    private static let qwordsInBlock: Int = 128

    public static func deriveKey(
        variant: Variant,
        password: Data,
        salt: Data,
        memoryKiB: UInt32,
        passes: UInt32,
        parallelism: UInt32,
        tagLength: Int,
        secret: Data = Data(),
        associatedData: Data = Data()
    ) throws -> Data {
        guard parallelism >= 1 else { throw Argon2Error.invalidParameters("parallelism < 1") }
        guard passes >= 1 else { throw Argon2Error.invalidParameters("passes < 1") }
        guard tagLength >= 4 else { throw Argon2Error.invalidParameters("tagLength < 4") }
        let minMemory = 8 * parallelism
        guard memoryKiB >= minMemory else {
            throw Argon2Error.invalidParameters("memoryKiB (\(memoryKiB)) < \(minMemory)")
        }

        let p = Int(parallelism)
        let segmentLength = Int(memoryKiB) / (syncPoints * p)
        let laneLength = segmentLength * syncPoints
        let mPrime = laneLength * p

        // H_0 = BLAKE2b-64(...)
        var h0Input = Data()
        appendLE32(&h0Input, parallelism)
        appendLE32(&h0Input, UInt32(tagLength))
        appendLE32(&h0Input, memoryKiB)
        appendLE32(&h0Input, passes)
        appendLE32(&h0Input, version)
        appendLE32(&h0Input, variant.rawValue)
        appendLE32(&h0Input, UInt32(password.count))
        h0Input.append(password)
        appendLE32(&h0Input, UInt32(salt.count))
        h0Input.append(salt)
        appendLE32(&h0Input, UInt32(secret.count))
        h0Input.append(secret)
        appendLE32(&h0Input, UInt32(associatedData.count))
        h0Input.append(associatedData)

        let h0 = Blake2b.hash(h0Input, digestLength: 64)

        // Flat memory array of blocks: memory[lane * laneLength + idx]
        var memory = [[UInt64]](repeating: [UInt64](repeating: 0, count: qwordsInBlock), count: mPrime)

        // Initialize first two blocks in each lane
        for lane in 0..<p {
            var b0In = h0
            appendLE32(&b0In, 0)
            appendLE32(&b0In, UInt32(lane))
            memory[lane * laneLength] = bytesToBlock(hPrime(b0In, outputLength: 1024))

            var b1In = h0
            appendLE32(&b1In, 1)
            appendLE32(&b1In, UInt32(lane))
            memory[lane * laneLength + 1] = bytesToBlock(hPrime(b1In, outputLength: 1024))
        }

        let zeroBlock = [UInt64](repeating: 0, count: qwordsInBlock)

        // Fill passes
        for pass in 0..<Int(passes) {
            for slice in 0..<syncPoints {
                let dataIndependent = (variant == .argon2i) || (variant == .argon2id && pass == 0 && slice < 2)

                for lane in 0..<p {
                    var addressBlock = [UInt64](repeating: 0, count: qwordsInBlock)
                    var inputBlock = [UInt64](repeating: 0, count: qwordsInBlock)
                    if dataIndependent {
                        inputBlock[0] = UInt64(pass)
                        inputBlock[1] = UInt64(lane)
                        inputBlock[2] = UInt64(slice)
                        inputBlock[3] = UInt64(mPrime)
                        inputBlock[4] = UInt64(passes)
                        inputBlock[5] = UInt64(variant.rawValue)
                    }

                    let startingIndex = (pass == 0 && slice == 0) ? 2 : 0
                    let laneOffset = lane * laneLength

                    for index in startingIndex..<segmentLength {
                        let currentOffset = slice * segmentLength + index
                        let prevOffset = (currentOffset == 0) ? (laneLength - 1) : (currentOffset - 1)

                        let pseudoRand: UInt64
                        if dataIndependent {
                            if index % qwordsInBlock == 0 || (pass == 0 && slice == 0 && index == 2) {
                                // Generate next address block
                                if index == 2 && pass == 0 && slice == 0 {
                                    inputBlock[6] = 1
                                    let tmp = compress(zeroBlock, inputBlock)
                                    addressBlock = compress(zeroBlock, tmp)
                                } else if index % qwordsInBlock == 0 {
                                    inputBlock[6] &+= 1
                                    let tmp = compress(zeroBlock, inputBlock)
                                    addressBlock = compress(zeroBlock, tmp)
                                }
                            }
                            pseudoRand = addressBlock[index % qwordsInBlock]
                        } else {
                            pseudoRand = memory[laneOffset + prevOffset][0]
                        }

                        let j1 = UInt32(truncatingIfNeeded: pseudoRand)
                        let j2 = UInt32(truncatingIfNeeded: pseudoRand >> 32)

                        var refLane = Int(j2) % p
                        if pass == 0 && slice == 0 {
                            refLane = lane
                        }

                        let refIndex = indexAlpha(
                            pass: pass,
                            slice: slice,
                            index: index,
                            segmentLength: segmentLength,
                            laneLength: laneLength,
                            sameLane: refLane == lane,
                            j1: j1
                        )

                        let prevBlock = memory[laneOffset + prevOffset]
                        let refBlock = memory[refLane * laneLength + refIndex]
                        let computed = compress(prevBlock, refBlock)

                        if pass == 0 {
                            memory[laneOffset + currentOffset] = computed
                        } else {
                            var existing = memory[laneOffset + currentOffset]
                            for k in 0..<qwordsInBlock {
                                existing[k] ^= computed[k]
                            }
                            memory[laneOffset + currentOffset] = existing
                        }
                    }
                }
            }
        }

        // Finalization: XOR last block of each lane
        var finalBlock = memory[laneLength - 1]
        for lane in 1..<p {
            let last = memory[lane * laneLength + laneLength - 1]
            for k in 0..<qwordsInBlock {
                finalBlock[k] ^= last[k]
            }
        }

        return hPrime(blockToBytes(finalBlock), outputLength: tagLength)
    }

    private static func indexAlpha(
        pass: Int,
        slice: Int,
        index: Int,
        segmentLength: Int,
        laneLength: Int,
        sameLane: Bool,
        j1: UInt32
    ) -> Int {
        let referenceAreaSize: Int
        if pass == 0 {
            if slice == 0 {
                referenceAreaSize = index - 1
            } else if sameLane {
                referenceAreaSize = slice * segmentLength + index - 1
            } else {
                referenceAreaSize = slice * segmentLength + (index == 0 ? -1 : 0)
            }
        } else {
            if sameLane {
                referenceAreaSize = laneLength - segmentLength + index - 1
            } else {
                referenceAreaSize = laneLength - segmentLength + (index == 0 ? -1 : 0)
            }
        }

        var relativePosition = UInt64(j1)
        relativePosition = (relativePosition &* relativePosition) >> 32
        relativePosition = UInt64(referenceAreaSize) &- 1 &- ((UInt64(referenceAreaSize) &* relativePosition) >> 32)

        let startPosition: Int
        if pass != 0 {
            startPosition = (slice == syncPoints - 1) ? 0 : (slice + 1) * segmentLength
        } else {
            startPosition = 0
        }

        return (startPosition + Int(relativePosition)) % laneLength
    }

    private static func hPrime(_ input: Data, outputLength: Int) -> Data {
        var prefixed = Data()
        appendLE32(&prefixed, UInt32(outputLength))
        prefixed.append(input)

        if outputLength <= 64 {
            return Blake2b.hash(prefixed, digestLength: outputLength)
        }

        let r = ((outputLength + 31) / 32) - 2
        var result = Data(capacity: outputLength)
        var v = Blake2b.hash(prefixed, digestLength: 64)
        result.append(v.prefix(32))

        if r >= 2 {
            for _ in 2...r {
                v = Blake2b.hash(v, digestLength: 64)
                result.append(v.prefix(32))
            }
        }

        let remaining = outputLength - 32 * r
        let last = Blake2b.hash(v, digestLength: remaining)
        result.append(last)
        return result
    }

    private static func compress(_ x: [UInt64], _ y: [UInt64]) -> [UInt64] {
        var r = [UInt64](repeating: 0, count: qwordsInBlock)
        for i in 0..<qwordsInBlock {
            r[i] = x[i] ^ y[i]
        }
        var z = r

        // Row-wise permutation P
        for i in 0..<8 {
            let b = i * 16
            blake2Round(
                &z,
                b + 0, b + 1, b + 2, b + 3, b + 4, b + 5, b + 6, b + 7,
                b + 8, b + 9, b + 10, b + 11, b + 12, b + 13, b + 14, b + 15
            )
        }

        // Column-wise permutation P
        for i in 0..<8 {
            let b = i * 2
            blake2Round(
                &z,
                b + 0, b + 1, b + 16, b + 17, b + 32, b + 33, b + 48, b + 49,
                b + 64, b + 65, b + 80, b + 81, b + 96, b + 97, b + 112, b + 113
            )
        }

        for i in 0..<qwordsInBlock {
            z[i] ^= r[i]
        }
        return z
    }

    @inline(__always)
    private static func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 {
        (x >> n) | (x << (64 - n))
    }

    @inline(__always)
    private static func fBlaMka(_ x: UInt64, _ y: UInt64) -> UInt64 {
        let m: UInt64 = 0xFFFFFFFF
        let xy = (x & m) &* (y & m)
        return x &+ y &+ (xy << 1)
    }

    @inline(__always)
    private static func gb(_ v: inout [UInt64], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
        v[a] = fBlaMka(v[a], v[b])
        v[d] = rotr64(v[d] ^ v[a], 32)
        v[c] = fBlaMka(v[c], v[d])
        v[b] = rotr64(v[b] ^ v[c], 24)
        v[a] = fBlaMka(v[a], v[b])
        v[d] = rotr64(v[d] ^ v[a], 16)
        v[c] = fBlaMka(v[c], v[d])
        v[b] = rotr64(v[b] ^ v[c], 63)
    }

    @inline(__always)
    private static func blake2Round(
        _ v: inout [UInt64],
        _ v0: Int, _ v1: Int, _ v2: Int, _ v3: Int,
        _ v4: Int, _ v5: Int, _ v6: Int, _ v7: Int,
        _ v8: Int, _ v9: Int, _ v10: Int, _ v11: Int,
        _ v12: Int, _ v13: Int, _ v14: Int, _ v15: Int
    ) {
        gb(&v, v0, v4, v8, v12)
        gb(&v, v1, v5, v9, v13)
        gb(&v, v2, v6, v10, v14)
        gb(&v, v3, v7, v11, v15)
        gb(&v, v0, v5, v10, v15)
        gb(&v, v1, v6, v11, v12)
        gb(&v, v2, v7, v8, v13)
        gb(&v, v3, v4, v9, v14)
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func bytesToBlock(_ data: Data) -> [UInt64] {
        let bytes = [UInt8](data)
        var block = [UInt64](repeating: 0, count: qwordsInBlock)
        for i in 0..<qwordsInBlock {
            let base = i * 8
            var w: UInt64 = 0
            for j in 0..<8 {
                w |= UInt64(bytes[base + j]) << (UInt64(j) * 8)
            }
            block[i] = w
        }
        return block
    }

    private static func blockToBytes(_ block: [UInt64]) -> Data {
        var bytes = [UInt8](repeating: 0, count: 1024)
        for i in 0..<qwordsInBlock {
            var le = block[i].littleEndian
            withUnsafeBytes(of: &le) { ptr in
                for j in 0..<8 {
                    bytes[i * 8 + j] = ptr[j]
                }
            }
        }
        return Data(bytes)
    }
}
