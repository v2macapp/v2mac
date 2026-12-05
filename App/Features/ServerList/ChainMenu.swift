import SwiftData
import SwiftUI
import V2MacCore

/// Spec 8.4, Proxy chain: "Connect Through ▸" for servers and subscriptions. Lists the share-link
/// servers of every subscription; full configs cannot be a hop.
struct ChainMenu: View {
    /// The hop in use now, nil for directly.
    let current: UUID?
    /// The selected servers disagree, so nothing is checked.
    var mixed = false
    /// The servers being set, which cannot be their own hop.
    let excluded: Set<UUID>
    let onPick: (UUID?) -> Void
    @Query(sort: \ServerGroup.sortIndex) private var groups: [ServerGroup]

    var body: some View {
        Menu("Connect Through") {
            item(String(localized: "Directly"), selected: !mixed && current == nil) { onPick(nil) }
            if !mixed, let current, !groups.contains(where: { $0.profiles.contains { $0.id == current && $0.kind == .outbound } }) {
                // Traffic is stopped (spec 8.4) until another choice is made.
                item(String(localized: "A server that was removed (traffic stopped)"), selected: true) {}.disabled(true)
            }
            Divider()
            ForEach(groups) { group in
                let hops = group.profiles.filter { $0.kind == .outbound && !$0.isStale && !excluded.contains($0.id) }
                    .sorted { $0.sortIndex < $1.sortIndex }
                if !hops.isEmpty {
                    Menu(group.displayName) {
                        ForEach(hops) { hop in item(hop.name, selected: !mixed && current == hop.id) { onPick(hop.id) } }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func item(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(title, systemImage: "checkmark") } else { Text(verbatim: title) }
        }
    }
}
