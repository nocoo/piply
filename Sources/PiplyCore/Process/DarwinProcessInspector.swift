import Darwin
import Foundation

public struct DarwinProcessInspector: ProcessInspecting {
    private static let maxPathLength = 4096

    public init() {}

    public func liveIdentity(pid: Int32) -> ProcessIdentity? {
        guard case let .alive(ident) = observeProcess(pid: pid) else { return nil }
        return ident
    }

    public func observeProcess(pid: Int32) -> ProcessLivenessObservation {
        guard pid > 0 else { return .gone }
        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
        guard got == bsdSize else {
            if isZombieViaSysctl(pid: pid) {
                return .gone
            }
            return (kill(pid, 0) == -1 && errno == ESRCH) ? .gone : .unknown
        }
        if bsdInfo.pbi_status == SZOMB {
            return .gone
        }
        var pathBuf = [CChar](repeating: 0, count: Self.maxPathLength)
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        guard pathLen > 0,
              let exePath = pathBuf.withUnsafeBufferPointer({ $0.baseAddress.map { String(cString: $0) } }),
              !exePath.isEmpty else {
            // Missing executable path on a live PID is inconclusive, never a stable-identity mismatch (R3-P1-04).
            if isZombieViaSysctl(pid: pid) || (kill(pid, 0) == -1 && errno == ESRCH) {
                return .gone
            }
            return .unknown
        }
        let startUs = Int64(bsdInfo.pbi_start_tvsec) * 1_000_000 + Int64(bsdInfo.pbi_start_tvusec)
        let pgid = getpgid(pid)
        let sid = getsid(pid)
        return .alive(ProcessIdentity(
            pid: pid,
            pgid: pgid >= 0 ? pgid : Int32(bsdInfo.pbi_pgid),
            sid: sid >= 0 ? sid : pid,
            uid: bsdInfo.pbi_uid,
            startTimeEpochUs: startUs,
            executablePath: exePath
        ))
    }

    private func isZombieViaSysctl(pid: Int32) -> Bool {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = sysctl(&mib, UInt32(mib.count), &kp, &size, nil, 0)
        return rc == 0 && size == MemoryLayout<kinfo_proc>.stride && Int32(kp.kp_proc.p_stat) == SZOMB
    }

    public func listeningSockets(pid: Int32) -> [ListeningSocketInfo] {
        inspectListeningSockets(pid: pid) ?? []
    }

    public func inspectListeningSockets(pid: Int32) -> [ListeningSocketInfo]? {
        var result: [ListeningSocketInfo] = []
        let ok = visitTCPSockets(pid: pid) { sock in
            guard sock.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { return true }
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
            return true
        }
        return ok ? result : nil
    }

    public func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool {
        let target = normalizeEndpointHost(endpoint.host)
        let sockets = listeningSockets(pid: expectedPid)
        return sockets.contains { sock in
            guard sock.port == endpoint.port else { return false }
            if target.family == AF_INET {
                return sock.family == AF_INET && (sock.address == target.address || sock.isWildcard)
            }
            if target.family == AF_INET6 {
                return sock.family == AF_INET6 && (sock.address == target.address || sock.isWildcard)
            }
            return sock.address == target.address
        }
    }

    public func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool {
        var matched = false
        _ = visitTCPSockets(pid: pid) { sock in
            guard sock.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_ESTABLISHED else { return true }
            let family = sock.psi.soi_family
            guard family == expectedTuple.family else { return true }
            let ini = sock.psi.soi_proto.pri_tcp.tcpsi_ini
            let lport = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
            let fport = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport)))
            guard lport == expectedTuple.localPort && fport == expectedTuple.foreignPort else { return true }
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
                matched = true
                return false
            }
            return true
        }
        return matched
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

    /// Incrementally scans process socket descriptors; returns false on inspection failure (R2-P1-04).
    private func visitTCPSockets(pid: Int32, visitor: (socket_fdinfo) -> Bool) -> Bool {
        guard pid > 0 else { return false }
        let bufSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        // A live process has at least stdio descriptors; <= 0 indicates inspection failure/EPERM/ESRCH.
        guard bufSize > 0 else { return false }
        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let count = Int(bufSize) / fdStride + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(count * fdStride))
        guard filled > 0 else { return false }

        let actualCount = Int(filled) / fdStride
        let sockSize = Int32(MemoryLayout<socket_fdinfo>.stride)
        for idx in 0..<actualCount where fds[idx].proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            errno = 0
            let got = proc_pidfdinfo(pid, fds[idx].proc_fd, PROC_PIDFDSOCKETINFO, &info, sockSize)
            if got != sockSize {
                let err = errno
                if err == EBADF || err == ENOENT {
                    continue
                }
                return false
            }
            if info.psi.soi_kind == SOCKINFO_TCP {
                if !visitor(info) { return true }
            }
        }
        return true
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

    private func normalizeEndpointHost(_ rawHost: String) -> (family: Int32, address: String) {
        let clean = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        let resolved = clean == "localhost" ? "127.0.0.1" : clean
        var v4 = in_addr()
        if inet_pton(AF_INET, resolved, &v4) == 1 {
            return (AF_INET, extractAddress(family: AF_INET, v4: v4, v6: in6_addr()).address)
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, resolved, &v6) == 1 {
            return (AF_INET6, extractAddress(family: AF_INET6, v4: in_addr(), v6: v6).address)
        }
        return (AF_UNSPEC, resolved)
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
