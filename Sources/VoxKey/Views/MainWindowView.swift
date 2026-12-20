import SwiftUI

struct MainWindowView: View {
  @State private var selection: SettingsSection? = .overview
  @State private var searchText = ""

  private var visibleSections: [SettingsSection] {
    guard !searchText.isEmpty else { return SettingsSection.allCases }
    return SettingsSection.allCases.filter {
      $0.rawValue.localizedCaseInsensitiveContains(searchText)
    }
  }

  var body: some View {
    NavigationSplitView {
      List(selection: $selection) {
        ForEach(visibleSections) { section in
          Label {
            Text(section.rawValue)
          } icon: {
            Image(systemName: section.symbol)
              .foregroundStyle(section.tint)
              .symbolVariant(.circle.fill)
          }
          .tag(section)
        }
      }
      .listStyle(.sidebar)
      .safeAreaInset(edge: .top, spacing: 12) {
        HStack(spacing: 10) {
          Image(systemName: "waveform")
            .font(.title2.weight(.semibold))
            .foregroundStyle(.tint)
          VStack(alignment: .leading, spacing: 1) {
            Text("VoxKey").font(.headline)
            Text("让声音变成文字")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
      }
      .safeAreaInset(edge: .bottom, spacing: 10) {
        TextField("搜索", text: $searchText)
          .textFieldStyle(.plain).padding(8).glassEffect(in: .capsule)
          .padding(.horizontal, 12)
          .padding(.bottom, 10)
      }
      .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 280)
    } detail: {
      Group {
        switch selection ?? .overview {
        case .overview: OverviewView()
        case .history: HistoryView()
        case .speech: SpeechSettingsView()
        case .ai: AISettingsView()
        case .skills: SkillsView()
        case .dictionary: DictionaryView()
        case .shortcuts: ShortcutsView()
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(.background)
    }
    .navigationSplitViewStyle(.balanced)
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        Button {
          Voice.shared.trigger(.dictation)
        } label: {
          Image(systemName: Voice.shared.recording ? "stop.fill" : "mic.fill")
        }
        .help("开始语音输入")
        .buttonStyle(.glassProminent)

        Button {
          selection = .ai
        } label: {
          Image(systemName: "gearshape")
        }
        .help("设置")
        .buttonStyle(.glass)
      }
    }
  }
}
