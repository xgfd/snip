import Darwin
import Foundation

public struct HubDiscovery: Decodable, Sendable {
    public let pid: Int?
    public let httpPort: Int?
    public let httpsPort: Int?
    public let localHttpPort: Int?
    public let csrfToken: String
    public let lsVersion: String?

    public var effectiveHTTPPort: Int? {
        if let localHttpPort, localHttpPort > 0 { return localHttpPort }
        if let httpPort, httpPort > 0 { return httpPort }
        return nil
    }
}

public struct CascadeConnection: Sendable {
    public let port: Int
    public let csrfToken: String
    public let generation: UInt64
    public let conversationService: String

    public init(port: Int, csrfToken: String, generation: UInt64, conversationService: String) {
        self.port = port
        self.csrfToken = csrfToken
        self.generation = generation
        self.conversationService = conversationService
    }
}

public func isLocalPortOpen(_ port: Int, timeoutMs: Int32 = 150) -> Bool {
    guard port > 0 && port <= 65535 else { return false }
    let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard sock >= 0 else { return false }
    defer { Darwin.close(sock) }

    let flags = Darwin.fcntl(sock, F_GETFL, 0)
    if flags >= 0 {
        _ = Darwin.fcntl(sock, F_SETFL, flags | O_NONBLOCK)
    }

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
            Darwin.connect(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if rc == 0 { return true }
    guard Darwin.errno == EINPROGRESS else { return false }

    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
    guard Darwin.poll(&pfd, 1, timeoutMs) > 0 else { return false }

    var soError: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    guard Darwin.getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else { return false }
    return soError == 0
}
