import SwiftUI

/// iPad: the library full screen, with a floating Liquid Glass menu at the bottom.
struct GlassTabContainer: View {
    enum Section: String, CaseIterable, Identifiable {
        case home, movies, shows, sources, search
        var id: String { rawValue }

        var title: String {
            switch self {
            case .home: String(localized: "Home")
            case .movies: String(localized: "Movies")
            case .shows: String(localized: "TV Shows")
            case .sources: String(localized: "Sources")
            case .search: String(localized: "Search")
            }
        }

        var symbol: String {
            switch self {
            case .home: "house.fill"
            case .movies: "film"
            case .shows: "tv"
            case .sources: "externaldrive.connected.to.line.below"
            case .search: "magnifyingglass"
            }
        }
    }

    @State private var selection: Section = .home
    /// Sections opened so far: kept alive so each keeps its place, built on first visit.
    @State private var opened: Set<Section> = [.home]

    var body: some View {
        ZStack(alignment: .bottom) {
            ForEach(Section.allCases) { section in
                if opened.contains(section) {
                    content(section)
                        // Room to scroll the last row clear of the menu.
                        .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 76) }
                        .opacity(selection == section ? 1 : 0)
                        .allowsHitTesting(selection == section)
                        .accessibilityHidden(selection != section)
                }
            }
            GlassTabBar(selection: $selection)
                .padding(.bottom, 10)
                .ignoresSafeArea(.keyboard)
        }
        .onChange(of: selection) { _, section in opened.insert(section) }
    }

    @ViewBuilder
    private func content(_ section: Section) -> some View {
        switch section {
        case .home: HomeView()
        case .movies: MoviesView()
        case .shows: ShowsView()
        case .sources: SourcesView()
        case .search: SearchView()
        }
    }
}

struct GlassTabBar: View {
    @Binding var selection: GlassTabContainer.Section
    @Namespace private var highlight

    var body: some View {
        HStack(spacing: 4) {
            ForEach(GlassTabContainer.Section.allCases) { section in
                let selected = section == selection
                Button {
                    withAnimation(.spring(duration: 0.35, bounce: 0.25)) { selection = section }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: section.symbol)
                            .font(.system(size: 19, weight: .semibold))
                            .frame(height: 22)
                        Text(section.title)
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(selected ? Color.orange : Color.primary.opacity(0.85))
                    .frame(width: 86, height: 54)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.white.opacity(0.14))
                                .matchedGeometryEffect(id: "selected", in: highlight)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(section.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(6)
        .modifier(GlassCapsule())
        .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

/// Liquid Glass on iPadOS 26 and later, frosted material before that.
private struct GlassCapsule: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.15)))
    }
}
