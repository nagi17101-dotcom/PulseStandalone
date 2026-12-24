import Foundation
import Darwin

struct DeviceEndpoint {
    enum Invalid: Error { case address, port }
    // Used when Bonjour does not reveal the Remote Pairing port.
    static let usualPort: UInt16 = 49152
    let host: String
    let port: UInt16
    var label: String {
        (host.contains(":") ? "[\(host)]" : host) + ":" + String(port)
    }

    private static func clean(_ input: String) -> String {
        // Clipboard text can contain a BOM, zero-width spaces or bidi marks.
        String(input.unicodeScalars.filter { $0.properties.generalCategory != .format })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isAutomatic(_ portText: String) -> Bool { clean(portText).isEmpty }

    init(address: String, portText: String) throws {
        var ip = Self.clean(address)
        if ip.hasPrefix("["), ip.hasSuffix("]"), ip.contains(":") {
            ip = String(ip.dropFirst().dropLast())
        }
        var v4 = in_addr()
        var v6 = in6_addr()
        guard !ip.utf8.contains(0),
              inet_pton(AF_INET, ip, &v4) == 1 || inet_pton(AF_INET6, ip, &v6) == 1 else {
            throw Invalid.address
        }
        // Only accept an unambiguous thousands group, e.g. Turkish "49.152".
        // Never parse as a floating-point or locale-formatted number.
        var digits = Self.clean(portText)
        if digits.range(of: #"^[1-9][0-9]?[. \u00A0\u202F][0-9]{3}$"#,
                        options: .regularExpression) != nil {
            digits = digits.filter { $0.isASCII && $0.isNumber }
        }
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(digits), number > 0 else { throw Invalid.port }
        host = ip
        port = number
    }

    static func errnoLabel(_ code: Int32) -> String {
        let name: String
        switch code {
        case EPERM: name = "EPERM"
        case EACCES: name = "EACCES"
        case ECONNREFUSED: name = "ECONNREFUSED"
        case ECONNRESET: name = "ECONNRESET"
        case EHOSTUNREACH: name = "EHOSTUNREACH"
        case EHOSTDOWN: name = "EHOSTDOWN"
        case ENETDOWN: name = "ENETDOWN"
        case ENETUNREACH: name = "ENETUNREACH"
        case ETIMEDOUT: name = "ETIMEDOUT"
        case EADDRNOTAVAIL: name = "EADDRNOTAVAIL"
        default: name = String(cString: strerror(code))
        }
        return "errno \(code) (\(name))"
    }
}
