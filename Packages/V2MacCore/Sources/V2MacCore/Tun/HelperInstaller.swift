import Foundation

/// Spec 9.5: the root commands that install and remove the managed helper, so macOS asks for the
/// administrator password once and not at every launch. Everything they write is owned by root.
public enum HelperInstaller {
    /// What an installed helper must match, kept in its launchd plist. The installed copy does not
    /// change with app updates, so raise this when anything it runs changes: `HelperDaemon`, its XPC
    /// protocol, `PrivilegedSessionState`, `TunHelper.script`, the forwarder's config or the
    /// firewall rules. Users are then asked for the password once more.
    public static let version = 2

    static let toolDirectory = "/Library/PrivilegedHelperTools"
    static let daemonDirectory = "/Library/LaunchDaemons"
    private static let path = "PATH=/usr/bin:/bin:/usr/sbin:/sbin"

    public static func tool(label: String) -> URL { URL(fileURLWithPath: toolDirectory).appendingPathComponent(label) }

    /// The version of the helper launchd has under this label; nil when there is none.
    public static func installedVersion(label: String) -> Int? { installedVersion(label: label, in: daemonDirectory) }

    static func installedVersion(label: String, in directory: String) -> Int? {
        let file = URL(fileURLWithPath: directory).appendingPathComponent(label + ".plist")
        guard let data = try? Data(contentsOf: file),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String], arguments.count == 3 else { return nil }
        return Int(arguments[2])
    }

    /// Arguments: the app's copy of the helper, its SHA-256 from before the prompt, the label, the
    /// signing requirement, the launchd plist, and the two folders. The copy is checked after it is
    /// root's, so nothing swapped in the app meanwhile is installed.
    static let installScript = #"""
    {
    SRC="$1"; SHA="$2"; LABEL="$3"; REQUIREMENT="$4"; PLIST="$5"; TOOLS="$6"; DAEMONS="$7"
    tool="${TOOLS:?}/${LABEL:?}"; plist="${DAEMONS:?}/${LABEL:?}.plist"
    umask 022
    clean() { rm -f "${TOOLS:?}/${LABEL:?}.new" "${TOOLS:?}/${LABEL:?}.plist.new"; }
    fail() { clean; echo "$1" >&2; exit 1; }
    mkdir -p "$TOOLS" "$DAEMONS"
    for folder in "$TOOLS" "$DAEMONS"; do
      [ ! -L "$folder" ] && [ "$(stat -f %u "$folder")" = "$(id -u)" ] || { echo "$folder does not belong to the system." >&2; exit 1; }
    done
    clean
    cp -X "$SRC" "$tool.new" && chown "$(id -u)" "$tool.new" && chmod 755 "$tool.new" || fail "The helper could not be copied."
    [ "$(shasum -a 256 "$tool.new" | cut -d ' ' -f 1)" = "$SHA" ] || fail "The helper changed while it was being installed."
    codesign --verify --strict -R="$REQUIREMENT" "$tool.new" 2> /dev/null || fail "The helper's signature is not valid."
    printf '%s\n' "$PLIST" > "$tool.plist.new" && chmod 644 "$tool.plist.new" || fail "The helper could not be registered."
    launchctl bootout "system/$LABEL" > /dev/null 2>&1
    # A helper that was running first puts the network settings back.
    n=0
    while launchctl print "system/$LABEL" > /dev/null 2>&1 && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
    mv -f "$tool.new" "$tool" && mv -f "$tool.plist.new" "$plist" || fail "The helper could not be installed."
    launchctl enable "system/$LABEL"
    if ! why=$(launchctl bootstrap system "$plist" 2>&1); then
      rm -f "${TOOLS:?}/${LABEL:?}" "${DAEMONS:?}/${LABEL:?}.plist"
      fail "macOS did not accept the helper. $why"
    fi
    exit 0
    }
    """#

    static let removeScript = #"""
    {
    LABEL="$1"; TOOLS="$2"; DAEMONS="$3"
    launchctl bootout "system/${LABEL:?}" > /dev/null 2>&1
    rm -f "${TOOLS:?}/${LABEL:?}" "${DAEMONS:?}/${LABEL:?}.plist"
    }
    """#

    static func plist(label: String, appIdentifier: String) throws -> String {
        let content: [String: Any] = [
            "Label": label,
            "ProgramArguments": [tool(label: label).path, "--installed", "\(version)"],
            "MachServices": [label: true],
            "AssociatedBundleIdentifiers": [appIdentifier],
            "ProcessType": "Interactive",
        ]
        return String(decoding: try PropertyListSerialization.data(fromPropertyList: content, format: .xml, options: 0), as: UTF8.self)
    }

    public static func installCommand(source: URL, sha256: String, label: String, appIdentifier: String, requirement: String) throws -> String {
        command(installScript, ["v2mac-helper-install", source.path, sha256, label, requirement,
                                try plist(label: label, appIdentifier: appIdentifier), toolDirectory, daemonDirectory])
    }

    public static func removeCommand(label: String) -> String {
        command(removeScript, ["v2mac-helper-remove", label, toolDirectory, daemonDirectory])
    }

    private static func command(_ script: String, _ arguments: [String]) -> String {
        path + " /bin/sh -c " + ([script] + arguments).map(TunHelper.shellQuoted).joined(separator: " ")
    }
}
