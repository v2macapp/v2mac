import Darwin
import Foundation

/// The privileged side of V2Mac: a shell script that runs as root for one app session. It keeps
/// the TUN forwarder up, points the system proxy at the local port (spec 9.9) and holds the kill
/// switch's firewall rules (spec 9.8) while the app asks for them.
///
/// The app talks to it only through files in its own run directory: empty flags, the proxy's
/// port and the kill switch's addresses, each checked before use. The script, the forwarder
/// config and the firewall rules travel inside the root command itself, and the helper copies the
/// core into a root-owned directory and checks its SHA-256 against the one in the command, so no
/// file a process without root can change between the prompt and the copy is ever run as root.
///
/// While the forwarder runs, the helper also points the primary network service's DNS at
/// `dnsServers` (spec 9.5): a resolver on the local network is reached without the TUN, so its
/// lookups would never reach the core.
public enum TunHelper {
    /// Present while the app wants the helper alive.
    public static let sessionFlag = "tun.session"
    /// Present while the TUN should be up.
    public static let onFlag = "tun.on"

    /// `name` is the app's data folder name, so a development build never shares the folder.
    public static func rootDirectory(name: String = "v2mac", uid: uid_t = getuid()) -> URL {
        URL(fileURLWithPath: "/var/run/\(name)-tun-\(uid)", isDirectory: true)
    }

    /// Arguments: app pid, state directory, core binary, its SHA-256, forwarder config (the JSON
    /// itself), root directory, the kill switch's pf rules, its anchor, its marker file and the
    /// core's `tun-in` port. The body is one `{ }` group, so the shell has read all of it before
    /// running any of it.
    public static let script = #"""
    # V2Mac root helper. Runs as root for one app session.
    {
    APP_PID="$1"; STATE_DIR="$2"; XRAY_SRC="$3"; XRAY_SHA="$4"; CONFIG="$5"; ROOT_DIR="$6"
    KS_RULES="$7"; KS_ANCHOR="$8"; KS_MARKER="$9"; CORE_PORT="${10}"
    [ -n "$ROOT_DIR" ] && [ -n "$KS_MARKER" ] || exit 64
    case "$CORE_PORT" in ''|*[!0-9]*) exit 64 ;; esac
    PATH=/usr/bin:/bin:/usr/sbin:/sbin
    umask 022

    rm -rf "$ROOT_DIR"
    mkdir -m 755 "$ROOT_DIR" || exit 1
    if ! cp "$XRAY_SRC" "$ROOT_DIR/xray" \
      || [ "$(shasum -a 256 "$ROOT_DIR/xray" | cut -d ' ' -f 1)" != "$XRAY_SHA" ] \
      || ! printf '%s\n' "$CONFIG" > "$ROOT_DIR/config.json"; then
      rm -rf "$ROOT_DIR"
      exit 1
    fi
    chmod 755 "$ROOT_DIR/xray"
    chmod 644 "$ROOT_DIR/config.json"

    \#(dnsFunctions)
    \#(proxyFunctions)
    \#(killSwitchFunctions)
    \#(appsFunctions)
    child=""
    start_tun() {
      apps_sync
      "$ROOT_DIR/xray" run -c "$ROOT_DIR/config.json" -c "$ROOT_DIR/apps.json" > "$ROOT_DIR/xray.log" 2>&1 &
      child=$!
      tick=0
    }
    stop_tun() {
      dns_restore
      kill_tun
    }
    kill_tun() {
      [ -n "$child" ] || return 0
      kill "$child" 2>/dev/null
      n=0
      while kill -0 "$child" 2>/dev/null && [ "$n" -lt 30 ]; do sleep 0.1; n=$((n + 1)); done
      kill -9 "$child" 2>/dev/null
      wait "$child" 2>/dev/null
      child=""
    }
    # The block stays when the app is gone without having asked to lift it (a crash).
    finish() { stop_tun; proxy_clear; [ -e "$STATE_DIR/killswitch.on" ] || ks_disarm; rm -rf "$ROOT_DIR"; exit 0; }
    trap finish TERM INT
    trap '' HUP

    echo $$ > "$ROOT_DIR/pid"
    tick=0
    while kill -0 "$APP_PID" 2>/dev/null && [ -e "$STATE_DIR/tun.session" ]; do
      if [ -e "$STATE_DIR/killswitch.on" ]; then
        ks_tick=$((ks_tick + 1))
        if [ "$ks_armed" = 1 ]; then
          ks_allow
          [ $((ks_tick % 10)) -eq 0 ] && ks_check
        elif [ "$ks_armed" = broken ]; then
          # The block was armed and then changed under it: put it back every few seconds, and
          # keep the request, so a failing retry never lifts what is left of it.
          [ $((ks_tick % 10)) -eq 0 ] && ks_arm
        else
          ks_arm || rm -f "$STATE_DIR/killswitch.on"
        fi
      elif [ -n "$ks_armed" ]; then
        ks_disarm
      fi
      proxy_sync
      if [ ! -e "$STATE_DIR/tun.on" ]; then
        stop_tun
      elif [ -z "$child" ]; then
        start_tun
      elif apps_changed; then
        # The rules name other apps: a new forwarder at once, the DNS left as it is.
        kill_tun
        start_tun
      elif ! kill -0 "$child" 2>/dev/null; then
        # It died on its own. Wait before the next try so a broken start does not spin.
        wait "$child" 2>/dev/null
        child=""
        dns_restore
        sleep 2
      else
        # Soon after the start, then every few seconds: a network change or a settings
        # change can replace the DNS servers, or the service they belong to.
        [ $((tick % 10)) -eq 1 ] && dns_apply
        tick=$((tick + 1))
      fi
      sleep 0.3
    done
    finish
    }

    """#

    /// Public resolvers: lookups sent to them enter the TUN, and if the helper is killed before it
    /// can undo the change they still answer.
    public static let dnsServers = "1.1.1.1 8.8.8.8"

    /// The DNS part of the helper. The change is made in the dynamic store only (`Setup:` keys,
    /// which win over what DHCP sets), never in the saved network settings, so a reboot or a
    /// change in System Settings drops it, and putting it back means copying the saved
    /// settings over it again. That also undoes a change a killed helper left behind.
    static let dnsFunctions = #"""
    DNS_SERVERS='\#(dnsServers)'
    dns_svc=""
    dns_list() { awk '/ServerAddresses/ {on=1; next} on && /}/ {exit} on {print $3}' | tr '\n' ' ' | sed 's/ $//'; }
    dns_set() {
      if [ -n "$2" ]; then
        printf 'd.init\nget %s\nd.add ServerAddresses * %s\nset %s\n' "$1" "$2" "$1" | scutil > /dev/null
      else
        printf 'd.init\nget %s\nd.remove ServerAddresses\nset %s\n' "$1" "$1" | scutil > /dev/null
      fi
    }
    dns_flush() { dscacheutil -flushcache 2>/dev/null; killall -HUP mDNSResponder 2>/dev/null; }
    dns_apply() {
      svc=$(printf 'show State:/Network/Global/IPv4\n' | scutil | sed -n 's/^ *PrimaryService : //p')
      [ -n "$svc" ] || return 0
      [ "$svc" = "$dns_svc" ] || dns_restore
      current=$(printf 'show Setup:/Network/Service/%s/DNS\n' "$svc" | scutil | dns_list)
      [ "$svc" = "$dns_svc" ] && [ "$current" = "$DNS_SERVERS" ] && return 0
      dns_set "Setup:/Network/Service/$svc/DNS" "$DNS_SERVERS"
      dns_svc=$svc
      dns_flush
    }
    dns_restore() {
      [ -n "$dns_svc" ] || return 0
      saved=$(printf 'get /NetworkServices/%s/DNS\nd.show\n' "$dns_svc" | scutil --prefs)
      case "$saved" in
        *"No such key"*) printf 'remove Setup:/Network/Service/%s/DNS\n' "$dns_svc" | scutil > /dev/null ;;
        *) dns_set "Setup:/Network/Service/$dns_svc/DNS" "$(printf '%s\n' "$saved" | dns_list)" ;;
      esac
      dns_svc=""
      dns_flush
    }
    """#

    /// Both the user agent and root helper save per-service settings before the first write.
    /// The snapshot is private to the process. Never read restoration commands from app flags.
    static let proxyFunctions = #"""
    proxy_port=""
    proxy_dir=""
    agent_snapshot=""
    proxy_kinds="webproxy securewebproxy socksfirewallproxy"
    proxy_services() {
      services=$(networksetup -listnetworkserviceorder) || return 1
      printf '%s\n' "$services" | awk '/^\(\*\) / { name = ""; next } /^\([0-9]+\) / { sub(/^\([0-9]+\) /, ""); name = $0; next } /Device: [^)]/ { if (name != "") print name; name = "" }'
    }
    proxy_ours() {
      current=$(networksetup "-get$1" "$2") || return 2
      printf '%s\n' "$current" | awk -v port="$proxy_port" '
        /^Enabled: Yes$/ { on = 1 } /^Server: 127\.0\.0\.1$/ { host = 1 } $1 == "Port:" && $2 == port { same = 1 }
        /Authenticated Proxy Enabled: (1|Yes)/ { auth = 1 }
        END { exit !(on && host && same && !auth) }'
    }
    proxy_snapshot() {
      # networksetup cannot return a password. Leave authenticated configurations intact.
      proxy_services > "$proxy_dir/services" || return 1
      i=0
      while IFS= read -r svc; do
        i=$((i + 1))
        for kind in $proxy_kinds; do
          saved="$proxy_dir/$i.$kind"
          networksetup "-get$kind" "$svc" > "$saved" || return 1
          grep -Eq '^Enabled: (Yes|No)$' "$saved" || return 1
          if grep -q '^Enabled: Yes$' "$saved"; then
            grep -q '^Server: .' "$saved" && grep -Eq '^Port: [1-9][0-9]*$' "$saved" || return 2
          fi
          if grep -Eq 'Authenticated Proxy Enabled: (1|Yes)' "$saved"; then return 2; fi
        done
        networksetup -getproxybypassdomains "$svc" > "$proxy_dir/$i.bypass" || return 1
      done < "$proxy_dir/services"
    }
    proxy_apply() {
      i=0
      while IFS= read -r svc; do
        i=$((i + 1))
        for kind in $proxy_kinds; do
          networksetup "-set$kind" "$svc" 127.0.0.1 "$proxy_port" off && proxy_ours "$kind" "$svc" || return 1
        done
        networksetup -setproxybypassdomains "$svc" localhost 127.0.0.1 ::1 '*.local' 169.254/16 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 || return 1
        networksetup -getproxybypassdomains "$svc" > "$proxy_dir/$i.applied" || return 1
      done < "$proxy_dir/services"
    }
    proxy_restore() {
      proxy_restore_failed=0
      i=0
      while IFS= read -r svc; do
        i=$((i + 1))
        for kind in $proxy_kinds; do
          saved="$proxy_dir/$i.$kind"
          if proxy_ours "$kind" "$svc"; then
            host=$(sed -n 's/^Server: //p' "$saved")
            port=$(sed -n 's/^Port: //p' "$saved")
            if [ -n "$host" ] && [ "$port" -gt 0 ]; then
              networksetup "-set$kind" "$svc" "$host" "$port" off || { proxy_restore_failed=1; continue; }
              grep -q '^Enabled: Yes$' "$saved" && continue
            fi
          elif [ "$?" = 2 ]; then
            proxy_restore_failed=1
            continue
          else
            # Writing a saved address enables it. Retry only our exact intermediate state.
            [ -f "$saved.disabling" ] && printf '%s\n' "$current" | cmp -s - "$saved.disabling" || continue
          fi
          if ! networksetup "-set${kind}state" "$svc" off; then
            proxy_restore_failed=1
            sed 's/^Enabled: No$/Enabled: Yes/' "$saved" > "$saved.disabling"
          elif [ -f "$saved.disabling" ]; then
            rm -f "$saved.disabling"
          fi
        done
        [ -f "$proxy_dir/$i.applied" ] || continue
        networksetup -getproxybypassdomains "$svc" > "$proxy_dir/current" || { proxy_restore_failed=1; continue; }
        cmp -s "$proxy_dir/current" "$proxy_dir/$i.applied" || continue
        set --
        while IFS= read -r domain; do
          case "$domain" in ""|"There aren't any bypass domains"*) continue ;; esac
          set -- "$@" "$domain"
        done < "$proxy_dir/$i.bypass"
        [ "$#" -gt 0 ] || set -- Empty
        networksetup -setproxybypassdomains "$svc" "$@" || proxy_restore_failed=1
      done < "$proxy_dir/services"
      return "$proxy_restore_failed"
    }
    proxy_clear() {
      [ -n "$proxy_dir" ] || return 0
      if [ -n "$proxy_port" ]; then
        proxy_restore > /dev/null 2>&1 || proxy_restore > /dev/null 2>&1 || return 1
      fi
      rm -rf "$proxy_dir"
      proxy_dir=""
      proxy_port=""
      proxy_restore_failed=0
    }
    proxy_set() {
      proxy_clear || return 3
      if [ -n "$agent_snapshot" ]; then
        mkdir -m 700 "$agent_snapshot" || return 1
        proxy_dir="$agent_snapshot"
      else
        proxy_dir=$(mktemp -d /private/tmp/v2mac-proxy.XXXXXXXX) || return 1
      fi
      proxy_snapshot || { result=$?; proxy_clear; return "$result"; }
      printf '%s\n' "$1" > "$proxy_dir/port" || { proxy_clear; return 1; }
      proxy_port=$1
      proxy_apply > /dev/null 2>&1 || { proxy_clear || return 3; return 1; }
    }
    proxy_retry=0
    # Shell builtins only: it runs on every turn of the loop.
    proxy_sync() {
      want=""
      if [ -f "$STATE_DIR/proxy.on" ] && [ ! -L "$STATE_DIR/proxy.on" ]; then
        IFS= read -r want < "$STATE_DIR/proxy.on" 2>/dev/null
        case "$want" in
          [1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]) [ "$want" -ge 1024 ] && [ "$want" -le 65535 ] || want="" ;;
          *) want="" ;;
        esac
      fi
      if [ -z "$want" ]; then
        proxy_retry=0
        proxy_clear
      elif [ "$proxy_retry" -gt 0 ]; then
        proxy_retry=$((proxy_retry - 1))
      elif [ "$want" != "$proxy_port" ] || [ "$proxy_restore_failed" = 1 ]; then
        proxy_set "$want" || proxy_retry=10
      fi
    }
    """#

    /// Kill switch (spec 9.8): while `killswitch.on` is there, the rules from the command are
    /// loaded into their anchor and pf is enabled with a token of its own, kept in the marker.
    /// `killswitch.allow` fills the table of servers and `killswitch.dns` the resolvers'; only
    /// lines that look like an address count, and the root copies are readable by root alone.
    /// The local network table holds `KillSwitch.lanRanges` unless `killswitch.blocklan` is there.
    ///
    /// What the app shows comes from `ks_check`, which reads pf back: enabled, Apple's anchors
    /// in the main rules, and our anchor's rules as pf printed them right after loading. Its
    /// verdict, `armed` or the reason, is `killswitch.status` in the root directory. A failed
    /// check re-arms every few seconds until it passes.
    static let killSwitchFunctions = #"""
    KS_LAN='\#(KillSwitch.lanRanges)'
    ks_armed=""
    [ -e "$KS_MARKER" ] && ks_armed=stale
    ks_sum=""
    ks_digest=""
    ks_tick=0
    ks_status() {
      printf '%s\n' "$1" > "$ROOT_DIR/killswitch.status.new" && mv -f "$ROOT_DIR/killswitch.status.new" "$ROOT_DIR/\#(KillSwitch.statusFile)"
    }
    ks_arm() {
      if ! pfctl -s rules 2>/dev/null | grep -q 'anchor "com.apple/\*"'; then
        echo "The firewall's main rules do not include Apple's anchors (see /etc/pf.conf)." > "$ROOT_DIR/killswitch.error"
        return 1
      fi
      printf '%s\n' "$KS_RULES" > "$ROOT_DIR/pf.rules"
      pfctl -a "$KS_ANCHOR" -f "$ROOT_DIR/pf.rules" 2> "$ROOT_DIR/killswitch.error" || return 1
      old=$(cat "$KS_MARKER" 2>/dev/null)
      token=$(pfctl -E 2>&1 | sed -n 's/^Token : //p')
      if [ -z "$token" ]; then
        echo "The firewall could not be turned on." > "$ROOT_DIR/killswitch.error"
        pfctl -a "$KS_ANCHOR" -F rules > /dev/null 2>&1
        return 1
      fi
      [ -n "$old" ] && [ "$old" != "$token" ] && pfctl -X "$old" > /dev/null 2>&1
      printf '%s\n' "$token" > "$KS_MARKER"
      rm -f "$ROOT_DIR/killswitch.error"
      ks_digest=$(pfctl -a "$KS_ANCHOR" -s rules 2>/dev/null | shasum)
      ks_armed=1
      ks_sum=""
      ks_allow
      ks_kill_states
      ks_check
    }
    ks_check() {
      why=""
      if ! pfctl -s info 2>/dev/null | grep -q '^Status: Enabled'; then
        why="The firewall was turned off."
      elif ! pfctl -s rules 2>/dev/null | grep -q 'anchor "com.apple/\*"'; then
        why="The firewall's main rules no longer include Apple's anchors."
      elif [ "$(pfctl -a "$KS_ANCHOR" -s rules 2>/dev/null | shasum)" != "$ks_digest" ]; then
        why="The kill switch's firewall rules were changed or removed."
      fi
      if [ -z "$why" ]; then ks_status armed; return 0; fi
      ks_status "$why"
      ks_armed=broken
      return 1
    }
    ks_table() {
      if [ -f "$2" ] && [ ! -L "$2" ]; then
        ( umask 077; grep -E '^[0-9A-Fa-f:.]{2,45}$' < "$2" > "$ROOT_DIR/$3" )
      else
        ( umask 077; : > "$ROOT_DIR/$3" )
      fi
      pfctl -a "$KS_ANCHOR" -t "$1" -T replace -f "$ROOT_DIR/$3" > /dev/null 2>&1
    }
    ks_allow() {
      a="$STATE_DIR/\#(KillSwitch.allowFile)"; d="$STATE_DIR/\#(KillSwitch.resolverFile)"
      lan=yes
      [ -e "$STATE_DIR/\#(KillSwitch.blockLANFlag)" ] && lan=no
      # Builtins only: it runs on every turn of the loop, and the lists are a few lines.
      sum="$lan|"
      for f in "$a" "$d"; do
        [ -f "$f" ] && [ ! -L "$f" ] && while IFS= read -r line || [ -n "$line" ]; do sum="$sum$line;"; done < "$f"
        sum="$sum|"
      done
      [ "$sum" = "$ks_sum" ] && return 0
      ks_table \#(KillSwitch.table) "$a" allow
      ks_table \#(KillSwitch.resolverTable) "$d" dns
      if [ "$lan" = yes ]; then
        printf '%s\n' $KS_LAN | pfctl -a "$KS_ANCHOR" -t \#(KillSwitch.lanTable) -T replace -f - > /dev/null 2>&1
      else
        pfctl -a "$KS_ANCHOR" -t \#(KillSwitch.lanTable) -T flush > /dev/null 2>&1
      fi
      ks_sum=$sum
    }
    # The address part of a host as `pfctl -s states` prints it: `1.2.3.4:443`, `2001:db8::1[443]`.
    ks_host() {
      h=${1#(}; h=${h%)}
      case "$h" in *\[*) h=${h%%\[*} ;; *.*:*) h=${h%:*} ;; esac
      printf '%s\n' "$h"
    }
    # Spec 9.8: a flow pf already tracks would pass without meeting the rules, so states whose
    # far end the block refuses are killed, by that pair of hosts only, never `-F states`. Flows
    # of the TUN and of loopback stay, found by this Mac's own address on `utun*` and `lo*`.
    # shortcut: three pfctl calls per tracked flow, once per arm; batch them if a busy pf is slow.
    ks_kill_states() {
      own=" $(ifconfig -a 2>/dev/null | awk '/^[^ \t]/ {i = $1} /^[ \t]+inet6? / && i ~ /^(lo|utun)[0-9]*:$/ {a = $2; sub(/%.*/, "", a); print a}' | tr '\n' ' ') "
      pfctl -s states 2>/dev/null | awk '{for (i = 3; i < NF; i++) if ($i == "->" || $i == "<-") {print $(i - 1), $(i + 1); break}}' |
      while read -r here there; do
        here=$(ks_host "$here"); there=$(ks_host "$there")
        case "$own" in *" $here "*) continue ;; esac
        for t in \#(KillSwitch.table) \#(KillSwitch.resolverTable) \#(KillSwitch.lanTable); do
          pfctl -a "$KS_ANCHOR" -t "$t" -T test "$there" > /dev/null 2>&1 && continue 2
        done
        pfctl -k "$here" -k "$there" > /dev/null 2>&1
      done
    }
    ks_disarm() {
      [ -n "$ks_armed" ] || [ -e "$KS_MARKER" ] || return 0
      pfctl -a "$KS_ANCHOR" -F rules > /dev/null 2>&1
      pfctl -a "$KS_ANCHOR" -F Tables > /dev/null 2>&1
      token=$(cat "$KS_MARKER" 2>/dev/null)
      [ -n "$token" ] && pfctl -X "$token" > /dev/null 2>&1
      rm -f "$KS_MARKER" "$ROOT_DIR/allow" "$ROOT_DIR/dns" "$ROOT_DIR/\#(KillSwitch.statusFile)"
      ks_armed=""
      ks_sum=""
      ks_digest=""
    }
    """#

    /// The TUN app rules (spec 9.5): the app leaves the list as `tun.apps` in the request
    /// directory; the helper moves it into its own folder (a rename moves a link, not what it
    /// points to), where no one else can swap it, and uses it only as a plain file of at most
    /// 256 KB with one link and the request directory's owner, else as an empty list. It becomes
    /// `apps.json`, the forwarder's second config file, through `TunApps.awkProgram`, which skips
    /// any line that is not a plain entry, readable by root alone.
    static let appsFunctions = #"""
    apps_sum=""
    apps_now=""
    apps_take() {
      f="$STATE_DIR/\#(TunApps.file)"; g="$ROOT_DIR/apps.in"
      [ -e "$f" ] || [ -L "$f" ] || return 1
      rm -f "$g"
      mv -f "$f" "$g" 2>/dev/null || return 1
      if [ -L "$g" ] || [ ! -f "$g" ] || [ "$(stat -f '%u %l' "$g")" != "$(stat -f %u "$STATE_DIR") 1" ] \
        || [ "$(stat -f %z "$g")" -gt 262144 ]; then
        rm -rf "$g"; : > "$g"
      fi
      # Root's from here on, so it can't be written through its new name either.
      chown 0:0 "$g" 2>/dev/null; chmod 600 "$g"
      apps_now=$(head -c 262144 "$g")
    }
    apps_changed() { apps_take && [ "$apps_now" != "$apps_sum" ]; }
    apps_sync() {
      apps_take
      [ -f "$ROOT_DIR/apps.in" ] || : > "$ROOT_DIR/apps.in"
      ( umask 077; head -c 262144 "$ROOT_DIR/apps.in" | LC_ALL=C awk -v port="$CORE_PORT" '\#(TunApps.awkProgram.replacingOccurrences(of: "'", with: "'\\''"))' > "$ROOT_DIR/apps.json" )
      apps_sum=$apps_now
    }
    """#

    /// The shell command that starts the helper in the background and returns at once.
    /// `coreSHA256` must be taken before the prompt; `config` is the forwarder config's JSON.
    public static func launchCommand(
        appPID: Int32, stateDirectory: URL, core: URL, coreSHA256: String, config: String, rootDirectory: URL,
        killSwitchRules: String, killSwitchAnchor: String, killSwitchMarker: URL, corePort: Int
    ) -> String {
        let arguments = [script, "v2mac-tun-helper", "\(appPID)", stateDirectory.path, core.path, coreSHA256, config, rootDirectory.path,
                         killSwitchRules, killSwitchAnchor, killSwitchMarker.path, "\(corePort)"]
        return "/bin/sh -c " + arguments.map(shellQuoted).joined(separator: " ") + " > /dev/null 2>&1 &"
    }

    /// SHA-256 of a file, hex, as `shasum -a 256` prints it.
    public static func sha256(of file: URL) async throws -> String {
        try await Task.detached { RegionPackInstaller.sha256(try Data(contentsOf: file)) }.value
    }

    /// Runs `command` through the system's administrator dialog without handling credentials.
    public static func appleScript(command: String, prompt: String) -> String {
        return "do shell script \(appleScriptQuoted(command)) with prompt \(appleScriptQuoted(prompt)) with administrator privileges"
    }

    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptQuoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// True while the helper that wrote `rootDirectory/pid` is running.
    public static func isAlive(rootDirectory: URL) -> Bool {
        let file = rootDirectory.appendingPathComponent("pid")
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return false }
        // A root process answers EPERM to an unprivileged signal 0: it exists.
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// The most useful line of the forwarder's output, for an error message.
    public static func failureDetail(rootDirectory: URL) -> String? {
        let file = rootDirectory.appendingPathComponent("xray.log")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return CoreOutputParser.failureDetail(from: text.split(separator: "\n").suffix(100).map(String.init))
    }
}
