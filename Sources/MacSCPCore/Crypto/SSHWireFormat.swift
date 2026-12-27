import Foundation

public enum SSHWireError: Error, LocalizedError, Equatable {
    case unexpectedEndOfData
    case invalidUTF8
    case invalidLength

    public var errorDescription: String? {
        switch self {
        case .unexpectedEndOfData: return "Unexpected end of SSH binary buffer."
        case .invalidUTF8: return "Invalid UTF-8 string in SSH binary buffer."
        case .invalidLength: return "Invalid length field in SSH binary buffer."
        }
    }
}

public struct SSHWireWriter {
    public private(set) var data = Data()

    public init() {}

    public mutating func writeByte(_ value: UInt8) {
        data.append(value)
    }

    public mutating func writeBool(_ value: Bool) {
        data.append(value ? 1 : 0)
    }

    public mutating func writeUInt32(_ value: UInt32) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    public mutating func writeUInt64(_ value: UInt64) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    public mutating func writeData(_ bytes: Data) {
        writeUInt32(UInt32(bytes.count))
        data.append(bytes)
    }

    public mutating func writeString(_ string: String) {
        writeData(Data(string.utf8))
    }

    /// Writes a positive arbitrary-precision integer in SSH `mpint` format (RFC 4251 Section 5).
    public mutating func writeMPInt(_ rawBigEndian: Data) {
        var bytes = [UInt8](rawBigEndian)
        while bytes.first == 0 {
            bytes.removeFirst()
        }
        if bytes.isEmpty {
            writeUInt32(0)
            return
        }
        if (bytes[0] & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        writeData(Data(bytes))
    }

    public mutating func writeRaw(_ bytes: Data) {
        data.append(bytes)
    }
}

public struct SSHWireReader {
    private let bytes: [UInt8]
    public private(set) var offset: Int = 0

    public init(data: Data) {
        self.bytes = [UInt8](data)
    }

    public var remainingCount: Int {
        max(0, bytes.count - offset)
    }

    public var isAtEnd: Bool {
        offset >= bytes.count
    }

    public mutating func readByte() throws -> UInt8 {
        guard offset < bytes.count else { throw SSHWireError.unexpectedEndOfData }
        let b = bytes[offset]
        offset += 1
        return b
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= bytes.count else { throw SSHWireError.unexpectedEndOfData }
        let value = (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
        offset += 4
        return value
    }

    public mutating func readUInt64() throws -> UInt64 {
        let hi = try readUInt32()
        let lo = try readUInt32()
        return (UInt64(hi) << 32) | UInt64(lo)
    }

    public mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= bytes.count else {
            throw SSHWireError.unexpectedEndOfData
        }
        let slice = Data(bytes[offset..<(offset + count)])
        offset += count
        return slice
    }

    public mutating func readData() throws -> Data {
        let len = Int(try readUInt32())
        guard len >= 0, offset + len <= bytes.count else {
            throw SSHWireError.invalidLength
        }
        return try readBytes(len)
    }

    public mutating func readString() throws -> String {
        let d = try readData()
        guard let str = String(data: d, encoding: .utf8) else {
            throw SSHWireError.invalidUTF8
        }
        return str
    }

    /// Reads an SSH `mpint` and returns normalized unsigned big-endian bytes (stripping leading 0x00 sign byte).
    public mutating func readMPIntUnsigned() throws -> Data {
        var raw = [UInt8](try readData())
        while raw.count > 1 && raw.first == 0 {
            raw.removeFirst()
        }
        return Data(raw)
    }

    public mutating func readRemaining() -> Data {
        guard offset < bytes.count else { return Data() }
        let d = Data(bytes[offset...])
        offset = bytes.count
        return d
    }
}
