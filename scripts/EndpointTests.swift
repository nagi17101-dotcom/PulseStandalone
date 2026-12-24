import Foundation
import Darwin

@main
enum EndpointTests {
    static func main() throws {
        for ip in ["10.7.0.1", "127.0.0.1", "192.168.1.17", "::1", "fd00::1"] {
            for port in ["49152", " 49152\r\n", "49.152", "49\u{202F}152", "\u{FEFF}49\u{200B}152\u{200E}"] {
                let target = try DeviceEndpoint(address: " \u{200E}\(ip)\u{200B}\n", portText: port)
                precondition(target.host == ip && target.port == 49152)
                precondition(target.label == (ip.contains(":") ? "[\(ip)]:49152" : "\(ip):49152"))
            }
        }
        let first = try DeviceEndpoint(address: "[::1]", portText: "1")
        let last = try DeviceEndpoint(address: "127.0.0.1", portText: "65535")
        precondition(first.label == "[::1]:1" && last.label == "127.0.0.1:65535")
        for port in ["", "0", "-1", "+80", "65536", "65.536", "1.2", "49152x", "62,5", "4 9 1 5 2"] {
            precondition((try? DeviceEndpoint(address: "10.7.0.1", portText: port)) == nil)
        }
        for ip in ["", "host.local", "10.7.0.1:49152", "1.2.3.4\0foo", "127.0.0.999", "10.7. 0.1"] {
            precondition((try? DeviceEndpoint(address: ip, portText: "49152")) == nil)
        }
        for blank in ["", "  ", "\u{200B}\n"] { precondition(DeviceEndpoint.isAutomatic(blank)) }
        precondition(!DeviceEndpoint.isAutomatic("49152") && !DeviceEndpoint.isAutomatic("x"))
        for (number, name) in [(EPERM, "EPERM"), (ECONNREFUSED, "ECONNREFUSED"),
                               (EHOSTUNREACH, "EHOSTUNREACH"), (ETIMEDOUT, "ETIMEDOUT")] {
            precondition(DeviceEndpoint.errnoLabel(number) == "errno \(number) (\(name))")
        }
        print("Endpoint tests passed", Locale.current.identifier)
    }
}
