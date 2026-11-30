import SwiftUI

/// Tools you've starred. They're listed in a Favorites section at the top of the sidebar and on Home,
/// in the order you starred them.
final class Favorites: ObservableObject {
    static let shared = Favorites()

    @Published private(set) var tools: [ToolID]

    private static let key = "favoriteTools"

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
        var seen = Set<ToolID>()
        tools = saved.compactMap { ToolID(rawValue: $0) }
            .filter { ToolID.visible.contains($0) && $0 != .home && seen.insert($0).inserted }
    }

    func contains(_ tool: ToolID) -> Bool { tools.contains(tool) }

    func toggle(_ tool: ToolID) {
        guard tool != .home else { return }
        if let i = tools.firstIndex(of: tool) { tools.remove(at: i) } else { tools.append(tool) }
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        tools.move(fromOffsets: source, toOffset: destination)
        save()
    }

    private func save() {
        UserDefaults.standard.set(tools.map(\.rawValue), forKey: Self.key)
    }
}

/// The star in each tool's header. Click it to add or remove the tool from Favorites.
struct FavoriteButton: View {
    let tool: ToolID
    @ObservedObject private var favorites = Favorites.shared

    var body: some View {
        let on = favorites.contains(tool)
        Button {
            favorites.toggle(tool)
        } label: {
            Image(systemName: on ? "star.fill" : "star")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(on ? Color.yellow : Color.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(on ? "Remove from Favorites" : "Add to Favorites")
        .accessibilityLabel(on ? "Remove from Favorites" : "Add to Favorites")
    }
}

/// "Add to Favorites" / "Remove from Favorites" for right-click menus.
struct FavoriteMenuItem: View {
    let tool: ToolID
    @ObservedObject private var favorites = Favorites.shared

    var body: some View {
        if tool != .home {
            if favorites.contains(tool) {
                Button { favorites.toggle(tool) } label: { Label("Remove from Favorites", systemImage: "star.slash") }
            } else {
                Button { favorites.toggle(tool) } label: { Label("Add to Favorites", systemImage: "star") }
            }
        }
    }
}
