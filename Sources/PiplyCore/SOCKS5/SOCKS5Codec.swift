import Darwin
import Foundation

public enum SOCKS5Codec {
    public static func encodeGreeting(methods: [SOCKS5Method]) -> Data {
        var bytes: [UInt8] = [0x05, UInt8(methods.count)]
        bytes.append(contentsOf: methods.map(\.rawValue))
        return Data(bytes)
    }

    public static func decodeGreetingReply(_ data: Data) throws -> SOCKS5Method {
        guard data.count == 2 else {
            throw PiplyError(code: .runtimeError, message: "SOCKS5 greeting reply must be 2 bytes.")
        }
        guard data[data.startIndex] == 0x05 else {
            throw PiplyError(code: .runtimeError, message: "Invalid SOCKS5 version byte \(data[data.startIndex]).")
        }
        let methodByte = data[data.index(after: data.startIndex)]
        guard let method = SOCKS5Method(rawValue: methodByte) else {
            let hex = String(methodByte, radix: 16)
            throw PiplyError(code: .runtimeError, message: "Unsupported SOCKS5 method 0x\(hex).")
        }
        return method
    }

    public static func encodeUserPassAuth(username: String, password: String) throws -> Data {
        let userBytes = Array(username.utf8)
        let passBytes = Array(password.utf8)
        guard !userBytes.isEmpty, userBytes.count <= 255 else {
            throw PiplyError(code: .invalidArgs, message: "RFC 1929 username length must be 1...255 bytes.")
        }
        guard !passBytes.isEmpty, passBytes.count <= 255 else {
            throw PiplyError(code: .invalidArgs, message: "RFC 1929 password length must be 1...255 bytes.")
        }
        var out: [UInt8] = [0x01, UInt8(userBytes.count)]
        out.append(contentsOf: userBytes)
        out.append(UInt8(passBytes.count))
        out.append(contentsOf: passBytes)
        return Data(out)
    }

    public static func decodeUserPassReply(_ data: Data) throws -> Bool {
        guard data.count == 2 else {
            throw PiplyError(code: .runtimeError, message: "RFC 1929 reply must be 2 bytes.")
        }
        guard data[data.startIndex] == 0x01 else {
            throw PiplyError(code: .runtimeError, message: "Invalid RFC 1929 auth version \(data[data.startIndex]).")
        }
        return data[data.index(after: data.startIndex)] == 0x00
    }

    public static func encodeConnectRequest(host: String, port: Int) throws -> Data {
        guard !host.isEmpty, (1...65535).contains(port) else {
            throw PiplyError(code: .invalidArgs, message: "Invalid CONNECT destination '\(host):\(port)'.")
        }
        let cleanHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var out: [UInt8] = [0x05, 0x01, 0x00]

        var v4 = in_addr()
        if inet_pton(AF_INET, cleanHost, &v4) == 1 {
            out.append(SOCKS5AddressType.ipv4.rawValue)
            withUnsafeBytes(of: &v4) { out.append(contentsOf: $0) }
        } else {
            var v6 = in6_addr()
            if inet_pton(AF_INET6, cleanHost, &v6) == 1 {
                out.append(SOCKS5AddressType.ipv6.rawValue)
                withUnsafeBytes(of: &v6) { out.append(contentsOf: $0) }
            } else {
                let domainBytes = Array(cleanHost.utf8)
                guard domainBytes.count <= 255 else {
                    throw PiplyError(code: .invalidArgs, message: "Domain name exceeds 255 bytes.")
                }
                out.append(SOCKS5AddressType.domain.rawValue)
                out.append(UInt8(domainBytes.count))
                out.append(contentsOf: domainBytes)
            }
        }
        out.append(UInt8((port >> 8) & 0xFF))
        out.append(UInt8(port & 0xFF))
        return Data(out)
    }

    public static func decodeConnectHeader(_ data: Data) throws -> SOCKS5ConnectHeader {
        guard data.count == 4 else {
            throw PiplyError(code: .runtimeError, message: "SOCKS5 CONNECT header must be 4 bytes.")
        }
        let bytes = Array(data)
        guard bytes[0] == 0x05 else {
            throw PiplyError(code: .runtimeError, message: "Invalid SOCKS5 reply version \(bytes[0]).")
        }
        guard bytes[2] == 0x00 else {
            throw PiplyError(code: .runtimeError, message: "Non-zero SOCKS5 RSV byte \(bytes[2]).")
        }
        guard let reply = SOCKS5ReplyCode(rawValue: bytes[1]) else {
            throw PiplyError(code: .runtimeError, message: "Unknown SOCKS5 reply code \(bytes[1]).")
        }
        guard let atyp = SOCKS5AddressType(rawValue: bytes[3]) else {
            throw PiplyError(code: .runtimeError, message: "Unknown SOCKS5 address type \(bytes[3]).")
        }
        return SOCKS5ConnectHeader(reply: reply, addressType: atyp)
    }

    public static func decodeBoundAddress(type: SOCKS5AddressType, body: Data) throws -> String {
        let bytes = Array(body)
        switch type {
        case .ipv4:
            guard bytes.count == 6 else {
                throw PiplyError(code: .runtimeError, message: "IPv4 bound address body must be 6 bytes.")
            }
            let port = (Int(bytes[4]) << 8) | Int(bytes[5])
            return "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3]):\(port)"
        case .domain:
            guard !bytes.isEmpty else {
                throw PiplyError(code: .runtimeError, message: "Missing domain length byte.")
            }
            let domainLen = Int(bytes[0])
            guard bytes.count == 1 + domainLen + 2 else {
                throw PiplyError(code: .runtimeError, message: "Domain bound address body length mismatch.")
            }
            let host = String(bytes: bytes[1..<(1 + domainLen)], encoding: .utf8) ?? "<invalid>"
            let port = (Int(bytes[1 + domainLen]) << 8) | Int(bytes[2 + domainLen])
            return "\(host):\(port)"
        case .ipv6:
            guard bytes.count == 18 else {
                throw PiplyError(code: .runtimeError, message: "IPv6 bound address body must be 18 bytes.")
            }
            var addr = in6_addr()
            withUnsafeMutableBytes(of: &addr) { dst in
                dst.copyBytes(from: bytes[0..<16])
            }
            var strBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let formatted: String
            if inet_ntop(AF_INET6, &addr, &strBuf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                formatted = strBuf.withUnsafeBufferPointer { ptr in
                    ptr.baseAddress.map { String(cString: $0) } ?? "::"
                }
            } else {
                formatted = "::"
            }
            let port = (Int(bytes[16]) << 8) | Int(bytes[17])
            return "[\(formatted)]:\(port)"
        }
    }
}
