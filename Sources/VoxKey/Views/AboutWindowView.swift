import SwiftUI

struct AboutWindowView: View {
  @Environment(\.openWindow) private var openWindow
  private let updater = AppUpdater.shared
  private static let repositoryURL = URL(string: "https://github.com/\(Updater.repo)")!

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        wave
        Image(nsImage: NSApp.applicationIconImage)
          .resizable()
          .frame(width: 100, height: 100)
          .accessibilityHidden(true)
        wave.scaleEffect(x: -1, y: 1)
      }
      Text("VoxKey")
        .font(.system(size: 30, weight: .bold, design: .rounded))
        .padding(.top, 4)
      Text("所言即所得")
        .tracking(3)
        .foregroundStyle(.secondary)
        .padding(.top, 5)
      Text("版本 \(updater.displayVersion)")
        .font(.callout.monospacedDigit())
        .textSelection(.enabled)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: Capsule())
        .padding(.top, 16)

      Divider().padding(.vertical, 20)
      HStack(spacing: 14) {
        Text("作者 · 麦先生")
          .foregroundStyle(.secondary)
        Spacer()
        Link(destination: Self.repositoryURL) {
          HStack(spacing: 3) {
            Text("GitHub")
            Image(systemName: "arrow.up.right").font(.caption.bold())
          }
        }
        Button(updater.availableRelease == nil ? "检查更新" : "查看更新") {
          if updater.availableRelease == nil {
            updater.checkForUpdates(userInitiated: true)
          }
          openWindow(id: "updates")
        }
      }
    }
    .padding(.horizontal, 24)
    .padding(.vertical, 22)
    .frame(width: 372)
    .background {
      LinearGradient(colors: [.cyan.opacity(0.14), .indigo.opacity(0.12)],
                     startPoint: .leading, endPoint: .trailing)
        .mask(LinearGradient(colors: [.black, .clear], startPoint: .top,
                             endPoint: UnitPoint(x: 0.5, y: 0.7)))
        .ignoresSafeArea()
    }
  }

  private var wave: some View {
    let heights: [CGFloat] = [4, 7, 13, 8, 17, 28, 14, 10, 22, 40, 56, 32, 15, 24, 38, 18, 8]
    return HStack(spacing: 3) {
      ForEach(heights.indices, id: \.self) { index in
        Capsule().frame(width: 3, height: heights[index])
      }
    }
    .foregroundStyle(LinearGradient(colors: [.cyan.opacity(0.15), .blue.opacity(0.52),
                                             .indigo.opacity(0.24)],
                                     startPoint: .leading, endPoint: .trailing))
    .accessibilityHidden(true)
  }
}
