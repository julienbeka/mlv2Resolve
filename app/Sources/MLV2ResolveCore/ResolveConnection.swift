// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

enum ResolveConnection {
    /// Only addresses assigned to this Mac, never discovered peers on the LAN.
    static func localIPv4Addresses() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(first) }
        var result: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let info = entry.pointee
            guard info.ifa_flags & UInt32(IFF_UP) != 0,
                  info.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let address = info.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let value = String(cString: host)
            if !result.contains(value) { result.append(value) }
        }
        return result
    }

    /// Some Resolve instances advertise the Mac's interface address but reject loopback.
    /// Keep the normal connection first, then retry only this Mac's own interfaces.
    static func scriptPrefix(addresses: [String]) -> String {
        guard !addresses.isEmpty else { return "" }
        let hosts = addresses.map(ResolveDesqueeze.luaString).joined(separator: ",")
        return """
        do
          local original = Resolve
          if type(original) == 'function' then
            local connected
            Resolve = function(ip, timeout, uuid, subtype)
              if ip ~= nil then return original(ip, timeout, uuid, subtype) end
              if connected then return connected end
              local ok, value = pcall(original, ip, timeout, uuid, subtype)
              if ok and value then connected = value; return value end
              for _, host in ipairs({\(hosts)}) do
                local found, app = pcall(original, host, 0.3, uuid, subtype)
                if found and app then connected = app; return app end
              end
              if not ok then error(value) end
              return nil
            end
          end
        end

        """
    }
}
