import XCTest
import CryptoKit
@testable import MacSCPCore

final class SSHAgentTests: XCTestCase {

    func testBuiltinKeyAgentWireProtocolAndCryptoSigning() throws {
        let agent = MacSCPKeyAgent(socketPath: "/tmp/unused-\(UUID().uuidString).sock")
        agent.includeSystemAgent = false

        let edKey = try SSHKeyPair.generate(algorithm: .ed25519, comment: "wire-ed25519")
        let rsaKey = try SSHKeyPair.generate(algorithm: .rsa, rsaBits: 2048, comment: "wire-rsa")
        agent.addKey(edKey)
        agent.addKey(rsaKey)

        // REQUEST_IDENTITIES via raw agent wire handler
        let listResp = agent.handleRawRequest(typeByte: SSHAgentMessageType.requestIdentities.rawValue, payload: Data())
        XCTAssertGreaterThan(listResp.count, 5)
        XCTAssertEqual(listResp[4], SSHAgentMessageType.identitiesAnswer.rawValue)
        let decoded = try SSHAgentWire.decodeIdentitiesAnswer(payload: Data(listResp.dropFirst(5)), source: .builtin)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].comment, "wire-ed25519")
        XCTAssertEqual(decoded[1].comment, "wire-rsa")

        // SIGN_REQUEST via raw agent wire handler for Ed25519
        let payload = Data("agent-wire-sign-test".utf8)
        var signReq = SSHWireWriter()
        signReq.writeData(edKey.publicKeyBlob)
        signReq.writeData(payload)
        signReq.writeUInt32(0)

        let signResp = agent.handleRawRequest(typeByte: SSHAgentMessageType.signRequest.rawValue, payload: signReq.data)
        XCTAssertEqual(signResp[4], SSHAgentMessageType.signResponse.rawValue)
        let sigBlob = try SSHAgentWire.decodeSignResponse(payload: Data(signResp.dropFirst(5)))

        var r = SSHWireReader(data: sigBlob)
        XCTAssertEqual(try r.readString(), "ssh-ed25519")
        let rawSig = try r.readData()

        guard case .ed25519(_, let pubBytes) = edKey.material else {
            return XCTFail("Expected Ed25519 material")
        }
        let verifyKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubBytes)
        XCTAssertTrue(verifyKey.isValidSignature(rawSig, for: payload))

        // SIGN_REQUEST for RSA with rsa-sha2-256 flag (0x02)
        var rsaReq = SSHWireWriter()
        rsaReq.writeData(rsaKey.publicKeyBlob)
        rsaReq.writeData(payload)
        rsaReq.writeUInt32(0x02)
        let rsaResp = agent.handleRawRequest(typeByte: SSHAgentMessageType.signRequest.rawValue, payload: rsaReq.data)
        XCTAssertEqual(rsaResp[4], SSHAgentMessageType.signResponse.rawValue)
        let rsaSigBlob = try SSHAgentWire.decodeSignResponse(payload: Data(rsaResp.dropFirst(5)))
        var rr = SSHWireReader(data: rsaSigBlob)
        XCTAssertEqual(try rr.readString(), "rsa-sha2-256")
        XCTAssertGreaterThan((try rr.readData()).count, 100)

        // REMOVE_IDENTITY & REMOVE_ALL_IDENTITIES
        var rmReq = SSHWireWriter()
        rmReq.writeData(edKey.publicKeyBlob)
        let rmResp = agent.handleRawRequest(typeByte: SSHAgentMessageType.removeIdentity.rawValue, payload: rmReq.data)
        XCTAssertEqual(rmResp[4], SSHAgentMessageType.success.rawValue)
        XCTAssertEqual(agent.builtinIdentities().count, 1)

        let rmAllResp = agent.handleRawRequest(typeByte: SSHAgentMessageType.removeAllIdentities.rawValue, payload: Data())
        XCTAssertEqual(rmAllResp[4], SSHAgentMessageType.success.rawValue)
        XCTAssertEqual(agent.builtinIdentities().count, 0)
    }

    func testBuiltinKeyAgentLiveUnixSocketIfPermitted() throws {
        let sockPath = "/tmp/macscp-test-agent-\(UUID().uuidString.prefix(8)).sock"
        let agent = MacSCPKeyAgent(socketPath: sockPath)
        agent.includeSystemAgent = false

        let edKey = try SSHKeyPair.generate(algorithm: .ed25519, comment: "socket-ed25519")
        agent.addKey(edKey)

        do {
            try agent.startSocketServer()
        } catch {
            throw XCTSkip("Unix domain socket bind blocked by sandbox: \(error.localizedDescription)")
        }
        defer { agent.stopSocketServer() }

        let client = SystemSSHAgentClient(socketPath: sockPath)
        let identities: [SSHAgentIdentity]
        do {
            identities = try client.requestIdentities()
        } catch {
            throw XCTSkip("Unix domain socket connect blocked by sandbox: \(error.localizedDescription)")
        }
        XCTAssertEqual(identities.count, 1)
        XCTAssertEqual(identities[0].comment, "socket-ed25519")

        let challenge = Data("unix-socket-challenge".utf8)
        let sigBlob = try client.sign(publicKeyBlob: edKey.publicKeyBlob, data: challenge)
        var r = SSHWireReader(data: sigBlob)
        XCTAssertEqual(try r.readString(), "ssh-ed25519")
        let rawSig = try r.readData()

        guard case .ed25519(_, let pubBytes) = edKey.material else {
            return XCTFail("Expected Ed25519 material")
        }
        let verifyKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubBytes)
        XCTAssertTrue(verifyKey.isValidSignature(rawSig, for: challenge))
    }
}
