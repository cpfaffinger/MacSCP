import Foundation
import CommonCrypto

public enum AESCipherError: Error, LocalizedError {
    case invalidKeyLength
    case invalidIVLength
    case invalidBlockAlignment
    case cryptoFailure(CCCryptorStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength: return "Invalid AES key length."
        case .invalidIVLength: return "Invalid AES IV length (expected 16 bytes)."
        case .invalidBlockAlignment: return "Data length is not a multiple of 16-byte AES block size."
        case .cryptoFailure(let status): return "AES operation failed (CCCryptorStatus \(status))."
        }
    }
}

public enum AESCipher {
    /// AES-CBC encryption/decryption without padding (used by PuTTY PPK and OpenSSH CBC).
    public static func cryptCBC(
        data: Data,
        key: Data,
        iv: Data,
        encrypt: Bool
    ) throws -> Data {
        guard key.count == 16 || key.count == 24 || key.count == 32 else {
            throw AESCipherError.invalidKeyLength
        }
        guard iv.count == kCCBlockSizeAES128 else {
            throw AESCipherError.invalidIVLength
        }
        guard data.count % kCCBlockSizeAES128 == 0 else {
            throw AESCipherError.invalidBlockAlignment
        }
        if data.isEmpty { return Data() }

        let operation = CCOperation(encrypt ? kCCEncrypt : kCCDecrypt)
        var outBytes = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLength: size_t = 0

        let status = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                data.withUnsafeBytes { dataPtr in
                    CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(0), // No padding
                        keyPtr.baseAddress,
                        key.count,
                        ivPtr.baseAddress,
                        dataPtr.baseAddress,
                        data.count,
                        &outBytes,
                        outBytes.count,
                        &outLength
                    )
                }
            }
        }

        guard status == kCCSuccess else {
            throw AESCipherError.cryptoFailure(status)
        }
        return Data(outBytes.prefix(outLength))
    }

    /// AES-CTR encryption/decryption (used by encrypted OpenSSH private keys).
    public static func cryptCTR(
        data: Data,
        key: Data,
        iv: Data
    ) throws -> Data {
        guard key.count == 16 || key.count == 24 || key.count == 32 else {
            throw AESCipherError.invalidKeyLength
        }
        guard iv.count == kCCBlockSizeAES128 else {
            throw AESCipherError.invalidIVLength
        }
        if data.isEmpty { return Data() }

        var cryptor: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }

        guard createStatus == kCCSuccess, let cryptor else {
            throw AESCipherError.cryptoFailure(createStatus)
        }
        defer { CCCryptorRelease(cryptor) }

        var outBytes = [UInt8](repeating: 0, count: data.count)
        var moved: size_t = 0
        let updateStatus = data.withUnsafeBytes { dataPtr in
            CCCryptorUpdate(
                cryptor,
                dataPtr.baseAddress,
                data.count,
                &outBytes,
                outBytes.count,
                &moved
            )
        }
        guard updateStatus == kCCSuccess else {
            throw AESCipherError.cryptoFailure(updateStatus)
        }
        return Data(outBytes.prefix(moved))
    }
}
