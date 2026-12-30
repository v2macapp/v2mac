import Foundation
import SystemConfiguration

/// Spec 9.9. Where the system's proxy settings point, for the badge next to the switch.
public enum SystemProxyState: Sendable, Equatable {
    /// All three proxies are enabled at this app's local port.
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
    /// `set`, `changed`, `protected` or `denied`; the end of the input, also after a crash of the app, restores them.
    public static let agentScript = #"""
    # Only the end of the input stops it, so it always gets to clean up.
    trap '' HUP INT TERM
    \#(TunHelper.proxyFunctions)
    case "$1" in ""|*[!a-fA-F0-9-]*) exit 64 ;; esac
    agent_snapshot="/private/tmp/v2mac-proxy.$1"
    if [ -d "$agent_snapshot" ] && [ ! -L "$agent_snapshot" ]; then
      proxy_dir="$agent_snapshot"
      IFS= read -r proxy_port < "$proxy_dir/port" || proxy_port=""
      proxy_clear
    fi
    while IFS= read -r want; do
      if [ "$want" = off ]; then
        proxy_clear && echo set || echo changed
      elif [ "$want" = "$proxy_port" ] && [ "$proxy_restore_failed" != 1 ]; then
        ok=set
        while IFS= read -r svc; do
          for kind in $proxy_kinds; do proxy_ours "$kind" "$svc" || ok=changed; done
        done < "$proxy_dir/services"
        echo "$ok"
      elif proxy_set "$want" < /dev/null; then
        echo set
      else
        case "$?" in 2) echo protected ;; 3) echo changed ;; *) echo denied ;; esac
      fi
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
        var ours = 0
        for kind in ["HTTP", "HTTPS", "SOCKS"] where on("\(kind)Enable") {
            let host = (proxies["\(kind)Proxy"] as? String ?? "").lowercased()
            if ["127.0.0.1", "localhost", "::1"].contains(host), (proxies["\(kind)Port"] as? Int) == port {
                ours += 1
            } else {
                other = true
            }
        }
        return other || (1...2).contains(ours) ? .other : (ours == 3 ? .ours : .none)
    }
}
