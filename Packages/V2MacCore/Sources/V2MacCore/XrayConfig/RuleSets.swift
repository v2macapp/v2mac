import Foundation

/// Spec 8.6, Rule sets: a rule's host item that is an `https://` URL stands for the list at that
/// address, in any form `RuleMatchers` reads (Clash, Surge `RULE-SET`/`DOMAIN-SET`, plain lists,
/// hosts files, Adblock). Lists are kept in `rulesets/` and fetched again when a day old; a failed
/// fetch keeps the last copy. An older V2Mac reads such an item as one it does not understand and skips it.
public enum RuleSets {
    public static let maxBytes = 10 * 1024 * 1024
    public static let maxAge: TimeInterval = 24 * 3600

    public static func isURL(_ text: String) -> Bool {
        guard text.lowercased().hasPrefix("https://"), !text.contains(where: \.isWhitespace),
              let host = URL(string: text)?.host, !host.isEmpty else { return false }
        return true
    }

    /// The list URLs enabled rules use, each once.
    public static func urls(in rules: [Rule]) -> [String] {
        var out: [String] = []
        for rule in rules where rule.enabled {
            for case .host(let text) in rule.items where isURL(text) && !out.contains(text) { out.append(text) }
        }
        return out
    }

    public static func file(for url: String, in directory: URL) -> URL {
        directory.appendingPathComponent(RegionPackInstaller.sha256(Data(url.utf8)) + ".txt")
    }

    /// Each URL's list: a copy younger than `maxAge`, else a new download, else the old copy.
    /// A list that was never fetched is missing from the result.
    public static func load(_ urls: [String], directory: URL, downloader: FileDownloader, now: Date = Date()) async -> [String: String] {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var out: [String: String] = [:]
        for url in urls {
            let file = file(for: url, in: directory)
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if modified.map({ now.timeIntervalSince($0) > maxAge }) ?? true, let remote = URL(string: url),
               let data = try? await downloader.download(remote), String(data: data, encoding: .utf8) != nil {
                try? data.write(to: file, options: .atomic)
            }
            if let text = try? String(contentsOf: file, encoding: .utf8) { out[url] = text }
        }
        return out
    }

    /// The rules with each list URL replaced by its list. A list not fetched matches nothing; the
    /// item stays, so a rule whose only item it is does not turn into one that matches everything.
    public static func expanding(_ rules: [Rule], lists: [String: String]) -> [Rule] {
        rules.map { rule in
            var rule = rule
            rule.items = rule.items.map { item in
                guard case .host(let text) = item, isURL(text) else { return item }
                return .host(lists[text].map(safeEntries) ?? "")
            }
            return rule
        }
    }

    /// A list's entries that cannot stop the core or take over all traffic: domains, keywords and
    /// addresses only. Geo and `ext:` tags the Mac may not have and regular expressions (which the
    /// core refuses when malformed) are left out, and so are wide ranges: IPv4 shorter than /8,
    /// IPv6 shorter than /16, and IPv6 whose first 80 bits are zero (IPv4-mapped and -compatible).
    static func safeEntries(_ text: String) -> String {
        let m = RuleMatchers(parsing: text)
        let domains = m.domains.filter { d in ["domain:", "full:", "keyword:"].contains { d.hasPrefix($0) } }
        let ips = m.ips.filter { ip in
            guard RuleMatchers.isIP(ip) else { return false }
            let v6 = ip.contains(":")
            if v6 {
                var addr = in6_addr()
                guard inet_pton(AF_INET6, String(ip.split(separator: "/")[0]), &addr) == 1 else { return false }
                let leading = withUnsafeBytes(of: &addr) { Array($0.prefix(10)) }
                if leading.allSatisfy({ $0 == 0 }) { return false }
            }
            return ip.split(separator: "/").dropFirst().first.flatMap { Int($0) }.map { $0 >= (v6 ? 16 : 8) } ?? true
        }
        return (domains + ips).joined(separator: "\n")
    }
}
