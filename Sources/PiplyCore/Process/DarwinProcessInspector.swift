import Darwin
import Foundation

public struct DarwinProcessInspector: ProcessInspecting {
    private static let maxPathLength = 4096

    public init() {}

    public func liveIdentity(pid: Int32) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
        guard got == bsdSize else { return nil }

        var pathBuf = [CChar](repeating: 0, count: Self.maxPathLength)
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        let exePath: String
        if pathLen > 0 {
            exePath = pathBuf.withUnsafeBufferPointer { ptr in
                ptr.baseAddress.map { String(cString: $0) } ?? ""
            }
        } else {
            exePath = ""
        }
        let startUs = Int64(bsdInfo.pbi_start_tvsec) * 1_000_000 + Int64(bsdInfo.pbi_start_tvusec)
        let pgid = getpgid(pid)
        let sid = getsid(pid)
        return ProcessIdentity(
            pid: pid,
            pgid: pgid >= 0 ? pgid : Int32(bsdInfo.pbi_pgid),
            sid: sid >= 0 ? sid : pid,
            uid: bsdInfo.pbi_uid,
            startTimeEpochUs: startUs,
            executablePath: exePath
        )
    }

    public func listeningSockets(pid: Int32) -> [ListeningSocketInfo] {
        var result: [ListeningSocketInfo] = []
        for sock in tcpSocketInfos(pid: pid) where sock.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN {
            let family = sock.psi.soi_family
            let ini = sock.psi.soi_proto.pri_tcp.tcpsi_ini
            let localPort = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
            let extracted = extractAddress(
                family: family,
                v4: ini.insi_laddr.ina_46.i46a_addr4,
                v6: ini.insi_laddr.ina_6
            )
            result.append(ListeningSocketInfo(
                family: family,
                address: extracted.address,
                port: localPort,
                isLoopback: extracted.isLoopback,
                isWildcard: extracted.isWildcard
            ))
        }
        return result
    }

    public func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool {
        let sockets = listeningSockets(pid: expectedPid)
        return sockets.contains { $0.port == endpoint.port }
    }

    public func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool {
        for sock in tcpSocketInfos(pid: pid) where sock.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_ESTABLISHED {
            let family = sock.psi.soi_family
            guard family == expectedTuple.family else { continue }
            let ini = sock.psi.soi_proto.pri_tcp.tcpsi_ini
            let lport = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
            let fport = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport)))
            guard lport == expectedTuple.localPort && fport == expectedTuple.foreignPort else { continue }
            let localAddr = extractAddress(
                family: family,
                v4: ini.insi_laddr.ina_46.i46a_addr4,
                v6: ini.insi_laddr.ina_6
            ).address
            let foreignAddr = extractAddress(
                family: family,
                v4: ini.insi_faddr.ina_46.i46a_addr4,
                v6: ini.insi_faddr.ina_6
            ).address
            if localAddr == expectedTuple.localAddress && foreignAddr == expectedTuple.foreignAddress {
                return true
            }
        }
        return false
    }

    public func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? {
        guard let local = socketAddressInfo(fd: clientFd, peer: false),
              let remote = socketAddressInfo(fd: clientFd, peer: true),
              local.family == remote.family else {
            return nil
        }
        return EstablishedTCPTuple(
            family: local.family,
            localAddress: remote.address,
            localPort: remote.port,
            foreignAddress: local.address,
            foreignPort: local.port
        )
    }

    public func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? {
        var peerPid: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPid, &pidLen) == 0, peerPid > 0 else {
            return nil
        }
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen) == 0 else {
            return nil
        }
        return UnixPeerCredentials(pid: peerPid, uid: cred.cr_uid)
    }

    private func tcpSocketInfos(pid: Int32) -> [socket_fdinfo] {
        guard pid > 0 else { return [] }
        let bufSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufSize > 0 else { return [] }
        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let count = Int(bufSize) / fdStride + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(count * fdStride))
        guard filled > 0 else { return [] }

        let actualCount = Int(filled) / fdStride
        var sockets: [socket_fdinfo] = []
        let sockSize = Int32(MemoryLayout<socket_fdinfo>.stride)
        for idx in 0..<actualCount where fds[idx].proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let got = proc_pidfdinfo(pid, fds[idx].proc_fd, PROC_PIDFDSOCKETINFO, &info, sockSize)
            if got == sockSize && info.psi.soi_kind == SOCKINFO_TCP {
                sockets.append(info)
            }
        }
        return sockets
    }

    private struct ParsedAddress {
        let address: String
        let isLoopback: Bool
        let isWildcard: Bool
    }

    private struct SocketEndpointAddress {
        let family: Int32
        let address: String
        let port: Int
    }

    private func extractAddress(family: Int32, v4: in_addr, v6: in6_addr) -> ParsedAddress {
        if family == AF_INET {
            var addr = v4
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let text = inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
                .map { String(cString: $0) } ?? "0.0.0.0"
            let hostOrder = UInt32(bigEndian: addr.s_addr)
            let isLoopback = (hostOrder & 0xFF00_0000) == 0x7F00_0000
            let isWildcard = hostOrder == 0
            return ParsedAddress(address: text, isLoopback: isLoopback, isWildcard: isWildcard)
        }
        var addr6 = v6
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let text = inet_ntop(AF_INET6, &addr6, &buf, socklen_t(INET6_ADDRSTRLEN))
            .map { String(cString: $0) } ?? "::"
        let isLoopback = text == "::1" || text == "::ffff:127.0.0.1"
        let isWildcard = text == "::" || text == "0:0:0:0:0:0:0:0"
        return ParsedAddress(address: text, isLoopback: isLoopback, isWildcard: isWildcard)
    }

    private func socketAddressInfo(fd: Int32, peer: Bool) -> SocketEndpointAddress? {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &storage) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                peer ? getpeername(fd, sockPtr, &len) : getsockname(fd, sockPtr, &len)
            }
        }
        guard rc == 0 else { return nil }
        let family = Int32(storage.ss_family)
        if family == AF_INET {
            return withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { inPtr in
                    let parsed = extractAddress(family: AF_INET, v4: inPtr.pointee.sin_addr, v6: in6_addr())
                    let port = Int(UInt16(bigEndian: inPtr.pointee.sin_port))
                    return SocketEndpointAddress(family: AF_INET, address: parsed.address, port: port)
                }
            }
        }
        if family == AF_INET6 {
            return withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { in6Ptr in
                    let parsed = extractAddress(family: AF_INET6, v4: in_addr(), v6: in6Ptr.pointee.sin6_addr)
                    let port = Int(UInt16(bigEndian: in6Ptr.pointee.sin6_port))
                    return SocketEndpointAddress(family: AF_INET6, address: parsed.address, port: port)
                }
            }
        }
        return nil
    }
}
