import Foundation
import SystemConfiguration

/// Spec 9.9. Where the system's proxy settings point, for the badge next to the switch.
public enum SystemProxyState: Sendable, Equatable {
    /// Set, and every enabled proxy is this app's local port.
    case ours
    /// Something else is set: another address or port, or automatic configuration.
    case other
    /// No proxy is set.
    case none
}

public enum SystemProxy {
    /// Present while the app wants the system proxy set; it holds the port.
    public static let flag = "proxy.on"

    /// Sets the proxies as the user (spec 9.9). Each line of input is a port or `off`, answered with
    /// `set` or `denied`; the end of the input, also after a crash of the app, turns them off.
    /// Argument: the port already set, or nothing.
    public static let agentScript = #"""
    # Only the end of the input stops it, so it always gets to clean up.
    trap '' HUP INT TERM
    \#(TunHelper.proxyFunctions)
    # True when a network service has the port, or when there is no service to set.
    proxy_ok() {
      proxy_services < /dev/null | {
        none=1
        while IFS= read -r svc; do
          none=""
          networksetup -getwebproxy "$svc" < /dev/null 2>/dev/null | awk -v port="$1" '
            /^Enabled: Yes/ { on = 1 } /^Server: 127\.0\.0\.1$/ { host = 1 } $1 == "Port:" && $2 == port { same = 1 }
            END { exit !(on && host && same) }' && exit 0
        done
        [ -n "$none" ]
      }
    }
    proxy_port="$1"
    while IFS= read -r want; do
      if [ "$want" = off ]; then
        proxy_clear
        echo set
        continue
      fi
      [ "$want" = "$proxy_port" ] && proxy_ok "$want" || proxy_set "$want"
      if proxy_ok "$want"; then echo set; else proxy_port=""; echo denied; fi
    done
    proxy_clear
    """#

    /// The settings in effect now (those of the primary network service).
    public static func state(port: Int) -> SystemProxyState {
        state(of: SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:], port: port)
    }

    public static func state(of proxies: [String: Any], port: Int) -> SystemProxyState {
        func on(_ key: String) -> Bool { (proxies[key] as? Int) == 1 }
        var other = on("ProxyAutoConfigEnable") || on("ProxyAutoDiscoveryEnable")
        var ours = false
        for kind in ["HTTP", "HTTPS", "SOCKS"] where on("\(kind)Enable") {
            let host = (proxies["\(kind)Proxy"] as? String ?? "").lowercased()
            if ["127.0.0.1", "localhost", "::1"].contains(host), (proxies["\(kind)Port"] as? Int) == port {
                ours = true
            } else {
                other = true
            }
        }
        return other ? .other : (ours ? .ours : .none)
    }
}
