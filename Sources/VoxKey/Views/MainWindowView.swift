import SwiftUI

struct MainWindowView: View {
  @State private var selection: SettingsSection? = .overview

  private var primarySections: [SettingsSection] {
    SettingsSection.allCases.filter { $0 != .settings }
  }

  private func sidebarRow(for section: SettingsSection) -> some View {
    HStack(spacing: 10) {
      ZStack {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(section.tint.gradient)
          .frame(width: 26, height: 26)
        Image(systemName: section.symbol)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.white)
      }
      .shadow(color: section.tint.opacity(0.22), radius: 2, y: 1)

      Text(section.rawValue)
        .lineLimit(1)
    }
    .padding(.vertical, 3)
  }

  var body: some View {
    NavigationSplitView(columnVisibility: .constant(.all)) {
      List(selection: $selection) {
        ForEach(primarySections) { section in
          sidebarRow(for: section)
            .tag(section)
        }
      }
      .listStyle(.sidebar)
      .safeAreaInset(edge: .top, spacing: 4) {
        HStack(spacing: 10) {
          Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: 48, height: 48)
          VStack(alignment: .leading, spacing: 2) {
            Text("VoxKey")
              .font(.system(size: 19, weight: .bold))
            Text("所言即所得")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
          }
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, -6)
        .padding(.bottom, 4)
      }
      .safeAreaInset(edge: .bottom, spacing: 8) {
        Button {
          selection = .settings
        } label: {
          HStack {
            sidebarRow(for: .settings)
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 3)
          .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .fill(selection == .settings ? Color.primary.opacity(0.1) : Color.clear)
          )
          .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
      }
      .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 280)
      .toolbar(removing: .sidebarToggle)
    } detail: {
      Group {
        switch selection ?? .overview {
        case .overview: OverviewView(onOpenHistory: { selection = .history })
        case .history: HistoryView()
        case .ai: AISettingsView()
        case .skills: SkillsView()
        case .dictionary: DictionaryView()
        case .settings: SettingsView()
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(.background)
    }
    .navigationSplitViewStyle(.balanced)
    .toolbar {
      if selection != .dictionary && selection != .history {
        ToolbarItem(placement: .primaryAction) {
          Color.clear
            .frame(width: 1, height: 1)
        }
        .sharedBackgroundVisibility(.hidden)
      }
    }
  }
}

enum PageLayout {
  static let horizontalPadding: CGFloat = 36
}

extension View {
  func largeToolbarTitle(_ title: String) -> some View {
    self
      .navigationTitle("")
      .toolbar {
        ToolbarItem(placement: .navigation) {
          Text(title)
            .font(.system(size: 22, weight: .bold))
            .foregroundStyle(.primary)
            .fixedSize()
            .padding(.leading, 20)
        }
        .sharedBackgroundVisibility(.hidden)
      }
  }
}
