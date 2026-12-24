import Foundation
import Darwin

@main
enum EndpointTests {
    static func main() throws {
        for ip in ["10.7.0.1", "127.0.0.1", "192.168.1.17", "::1", "fd00::1"] {
            for port in ["62078", " 62078\r\n", "62.078", "62\u{202F}078", "\u{FEFF}62\u{200B}078\u{200E}"] {
                let target = try LockdownEndpoint(address: " \u{200E}\(ip)\u{200B}\n", portText: port)
                precondition(target.host == ip && target.port == 62078)
                precondition(target.label == (ip.contains(":") ? "[\(ip)]:62078" : "\(ip):62078"))
            }
        }
        let first = try LockdownEndpoint(address: "[::1]", portText: "1")
        let last = try LockdownEndpoint(address: "127.0.0.1", portText: "65535")
        precondition(first.label == "[::1]:1" && last.label == "127.0.0.1:65535")
        for port in ["", "0", "-1", "+80", "65536", "65.536", "1.2", "62078x", "62,5", "6 2 0 7 8"] {
            precondition((try? LockdownEndpoint(address: "10.7.0.1", portText: port)) == nil)
        }
        for ip in ["", "host.local", "10.7.0.1:62078", "1.2.3.4\0foo", "127.0.0.999", "10.7. 0.1"] {
            precondition((try? LockdownEndpoint(address: ip, portText: "62078")) == nil)
        }
        for (number, name) in [(EPERM, "EPERM"), (ECONNREFUSED, "ECONNREFUSED"),
                               (EHOSTUNREACH, "EHOSTUNREACH"), (ETIMEDOUT, "ETIMEDOUT")] {
            precondition(LockdownEndpoint.errnoLabel(number) == "errno \(number) (\(name))")
        }
        print("Endpoint tests passed", Locale.current.identifier)
    }
}
