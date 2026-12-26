import Darwin
import Foundation

public protocol PeerIdentityProving: Sendable {
    func verifyConnectedPeer(
        fd: Int32,
        endpoint: LocalEndpoint,
        expectedIdentity: ProcessIdentity
    ) throws
}

public struct DarwinPeerIdentityProver: PeerIdentityProving {
    private let inspector: any ProcessInspecting

    public init(inspector: any ProcessInspecting = DarwinProcessInspector()) {
        self.inspector = inspector
    }

    public func verifyConnectedPeer(
        fd: Int32,
        endpoint: LocalEndpoint,
        expectedIdentity: ProcessIdentity
    ) throws {
        switch endpoint {
        case .unixSocket:
            try verifyUnixPeer(fd: fd, expected: expectedIdentity)
        case .loopbackTCP:
            try verifyLoopbackTCPPeer(fd: fd, expected: expectedIdentity)
        }
    }

    private func verifyUnixPeer(fd: Int32, expected: ProcessIdentity) throws {
        guard let creds = inspector.unixPeerCredentials(fd: fd) else {
            throw PiplyError(
                code: .identityUnverified,
                message: "Unable to read Unix peer credentials on connected control socket."
            )
        }
        guard creds.uid == getuid() else {
            throw PiplyError(
                code: .identityUnverified,
                message: "Unix control peer UID \(creds.uid) does not match current user."
            )
        }
        guard let live = inspector.liveIdentity(pid: creds.pid),
              live.matchesStableIdentity(expected) else {
            throw PiplyError(
                code: .identityUnverified,
                message: "Unix control peer PID \(creds.pid) does not match expected managed instance."
            )
        }
    }

    private func verifyLoopbackTCPPeer(fd: Int32, expected: ProcessIdentity) throws {
        guard let initialLive = inspector.liveIdentity(pid: expected.pid),
              initialLive.matchesStableIdentity(expected) else {
            throw PiplyError(
                code: .identityUnverified,
                message: "Expected PID \(expected.pid) identity does not match before TCP peer verification."
            )
        }
        guard let reversed = inspector.reversedPeerTCPTuple(clientFd: fd) else {
            throw PiplyError(
                code: .identityUnverified,
                message: "Unable to extract TCP 4-tuple for connected control descriptor."
            )
        }
        // Loopback connect() completes before the peer's accept() thread installs the fd into PROC_PIDLISTFDS.
        let deadline = Date().addingTimeInterval(0.10)
        var matched = false
        while true {
            if inspector.hasEstablishedTCPPeer(pid: expected.pid, expectedTuple: reversed) {
                matched = true
                break
            }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.002)
        }
        guard matched else {
            throw PiplyError(
                code: .identityUnverified,
                message: "Connected TCP control socket is not established in expected PID \(expected.pid)."
            )
        }
        guard let live = inspector.liveIdentity(pid: expected.pid),
              live.matchesStableIdentity(expected) else {
            throw PiplyError(
                code: .identityUnverified,
                message: "Expected PID \(expected.pid) identity drifted during TCP peer verification."
            )
        }
    }
}
