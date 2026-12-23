import AppKit
import SwiftUI

struct SoftwareUpdateWindowView: View {
  @Environment(\.dismiss) private var dismiss
  private let updater = AppUpdater.shared
  private var voice: Voice { Voice.shared }

  var body: some View {
    Group {
      if let release = updater.availableRelease {
        availableView(release)
      } else {
        switch updater.state {
        case .checking:
          checkingView
        case .upToDate, .idle:
          upToDateView
        case .failed(let message):
          failedView(message)
        case .available(let release):
          availableView(release)
        case .installing:
          checkingView
        }
      }
    }
    .frame(width: 480)
    .background(.background)
  }

  // MARK: - 发现新版本 / 正在安装

  private func availableView(_ release: UpdateRelease) -> some View {
    let cleanedNotes = ReleaseNotesFormatter.cleanForInAppDisplay(release.notes)

    return VStack(spacing: 0) {
      // 顶部英雄区
      HStack(alignment: .center, spacing: 14) {
        Image(nsImage: NSApp.applicationIconImage)
          .resizable()
          .interpolation(.high)
          .scaledToFit()
          .frame(width: 54, height: 54)
          .shadow(color: .black.opacity(0.12), radius: 5, y: 2)

        VStack(alignment: .leading, spacing: 6) {
          Text(updater.isInstalling ? "正在更新 VoxKey" : "发现新版本")
            .font(.system(size: 18, weight: .bold))

          HStack(spacing: 6) {
            Text(updater.shortVersion)
              .font(.system(size: 12, weight: .medium))
              .monospacedDigit()
              .foregroundStyle(.secondary)

            Image(systemName: "arrow.right")
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(.tertiary)

            Text("v\(release.version.raw)")
              .font(.system(size: 12, weight: .semibold))
              .monospacedDigit()
              .foregroundStyle(Color.accentColor)
              .padding(.horizontal, 7)
              .padding(.vertical, 2)
              .background(Color.accentColor.opacity(0.12), in: Capsule())

            if release.assetSize > 0 {
              Text("·")
                .foregroundStyle(.tertiary)
              Text(ByteCountFormatter.string(fromByteCount: release.assetSize, countStyle: .file))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }

            if let publishedAt = release.publishedAt {
              Text("·")
                .foregroundStyle(.tertiary)
              Text(Self.dateFormatter.string(from: publishedAt))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
          }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 22)
      .padding(.top, 20)
      .padding(.bottom, 16)
      .background(
        LinearGradient(
          colors: [Color.accentColor.opacity(0.08), Color.clear],
          startPoint: .top,
          endPoint: .bottom
        )
      )

      // 更新内容区域
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("更新内容")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
          Spacer()
          Link(destination: release.htmlURL) {
            HStack(spacing: 3) {
              Text("在 GitHub 查看")
              Image(systemName: "arrow.up.right")
                .font(.system(size: 10, weight: .semibold))
            }
            .font(.system(size: 12))
          }
        }
        .padding(.horizontal, 2)

        ScrollView {
          Group {
            if cleanedNotes.isEmpty {
              Text("本次更新包含体验优化与稳定性改进。")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
              MarkdownContentView(markdown: cleanedNotes, fontSize: 13, lineSpacing: 4.5)
            }
          }
          .padding(14)
        }
        .frame(minHeight: 170, maxHeight: 290)
        .background(
          Color(nsColor: .controlBackgroundColor),
          in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
      }
      .padding(.horizontal, 22)
      .padding(.bottom, 16)

      // 安装进度条或录音中提示
      if case .installing(let status) = updater.state {
        VStack(alignment: .leading, spacing: 6) {
          if let progress = updater.downloadProgress {
            ProgressView(value: progress, total: 1.0)
              .progressViewStyle(.linear)
          } else {
            ProgressView()
              .progressViewStyle(.linear)
          }
          HStack {
            Text(status)
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
            Spacer()
            if let progress = updater.downloadProgress {
              Text("\(Int(progress * 100))%")
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
          }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 14)
      } else if voice.active != nil {
        HStack(spacing: 6) {
          Image(systemName: "mic.fill")
            .font(.system(size: 11))
            .foregroundStyle(.orange)
          Text("当前正在语音输入，结束后即可安装更新")
            .font(.system(size: 12))
            .foregroundStyle(.orange)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 22)
        .padding(.bottom, 14)
      }

      Divider()

      // 底部操作栏
      HStack(spacing: 10) {
        if updater.isInstalling {
          Text("验证完成后将自动重启 VoxKey")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          Spacer()
          Button("取消") {
            updater.cancelInstall()
          }
          .disabled(!updater.canCancelInstall)
        } else {
          Button("稍后再说") {
            dismiss()
          }
          .keyboardShortcut(.cancelAction)

          Spacer()

          Button {
            updater.install(release)
          } label: {
            Label("下载并安装", systemImage: "arrow.down.circle.fill")
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.large)
          .disabled(voice.active != nil)
          .keyboardShortcut(.defaultAction)
        }
      }
      .padding(.horizontal, 22)
      .padding(.vertical, 14)
    }
  }

  // MARK: - 正在检查

  private var checkingView: some View {
    VStack(spacing: 14) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .interpolation(.high)
        .scaledToFit()
        .frame(width: 56, height: 56)
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)

      VStack(spacing: 6) {
        HStack(spacing: 8) {
          ProgressView()
            .controlSize(.small)
          Text("正在检查更新…")
            .font(.system(size: 16, weight: .semibold))
        }
        Text("当前版本 \(updater.displayVersion)")
          .font(.system(size: 12.5))
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.horizontal, 28)
    .padding(.vertical, 34)
  }

  // MARK: - 已是最新版本

  private var upToDateView: some View {
    VStack(spacing: 16) {
      appIconWithBadge(symbol: "checkmark.circle.fill", color: .green)

      VStack(spacing: 5) {
        Text("VoxKey 已是最新版本")
          .font(.system(size: 16, weight: .semibold))
        Text("当前版本 \(updater.displayVersion) · 上次检查：\(updater.lastCheckSummary)")
          .font(.system(size: 12.5))
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }

      HStack(spacing: 10) {
        Button("重新检查") {
          updater.checkForUpdates(userInitiated: true)
        }
        .buttonStyle(.bordered)

        Button("好") {
          dismiss()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
      .padding(.top, 4)
    }
    .frame(maxWidth: .infinity)
    .padding(.horizontal, 28)
    .padding(.vertical, 30)
  }

  // MARK: - 检查失败

  private func failedView(_ message: String) -> some View {
    VStack(spacing: 16) {
      appIconWithBadge(symbol: "exclamationmark.triangle.fill", color: .orange)

      VStack(spacing: 8) {
        Text("检查更新失败")
          .font(.system(size: 16, weight: .semibold))

        Text(message)
          .font(.system(size: 12.5))
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
          .frame(maxWidth: .infinity)
          .background(
            Color.orange.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
          )
      }

      HStack(spacing: 10) {
        Link("前往 GitHub 下载", destination: Updater.releasesPage)
          .buttonStyle(.bordered)

        Button("重试") {
          updater.checkForUpdates(userInitiated: true)
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
      .padding(.top, 2)
    }
    .frame(maxWidth: .infinity)
    .padding(.horizontal, 28)
    .padding(.vertical, 28)
  }

  private func appIconWithBadge(symbol: String, color: Color) -> some View {
    ZStack(alignment: .bottomTrailing) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .interpolation(.high)
        .scaledToFit()
        .frame(width: 58, height: 58)
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)

      Image(systemName: symbol)
        .font(.system(size: 20, weight: .semibold))
        .foregroundStyle(color)
        .background(
          Circle()
            .fill(Color(nsColor: .windowBackgroundColor))
            .frame(width: 22, height: 22)
        )
        .offset(x: 4, y: 4)
    }
  }

  private static let dateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "yyyy年M月d日"
    return formatter
  }()
}

// MARK: - 侧边栏更新通知卡片

struct SidebarUpdateCard: View {
  let release: UpdateRelease
  let onOpen: () -> Void

  private let updater = AppUpdater.shared
  @State private var isHovered = false

  private var previewText: String {
    let summary = ReleaseNotesFormatter.previewSummary(release.notes, maxHighlights: 1)
    return summary.isEmpty ? "点击查看更新内容并升级" : summary
  }

  var body: some View {
    Button(action: onOpen) {
      VStack(alignment: .leading, spacing: 7) {
        HStack(spacing: 7) {
          ZStack {
            Circle()
              .fill(Color.accentColor.gradient)
              .frame(width: 20, height: 20)
            Image(systemName: updater.isInstalling ? "arrow.down" : "sparkles")
              .font(.system(size: 10, weight: .bold))
              .foregroundStyle(.white)
          }

          Text(updater.isInstalling ? "正在更新" : "发现新版本")
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          Text("v\(release.version.raw)")
            .font(.system(size: 10.5, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Color.accentColor.opacity(0.14), in: Capsule())

          Spacer(minLength: 2)

          Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .offset(x: isHovered ? 1.5 : 0)
        }

        if case .installing(let status) = updater.state {
          VStack(alignment: .leading, spacing: 4) {
            Text(status)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
            if let progress = updater.downloadProgress {
              ProgressView(value: progress, total: 1.0)
                .progressViewStyle(.linear)
                .controlSize(.mini)
            } else {
              ProgressView()
                .progressViewStyle(.linear)
                .controlSize(.mini)
            }
          }
        } else {
          Text(previewText)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding(.horizontal, 11)
      .padding(.vertical, 10)
      .background(
        RoundedRectangle(cornerRadius: 11, style: .continuous)
          .fill(
            LinearGradient(
              colors: [
                Color.accentColor.opacity(isHovered ? 0.16 : 0.11),
                Color.accentColor.opacity(isHovered ? 0.08 : 0.05),
              ],
              startPoint: .topLeading,
              endPoint: .bottomTrailing
            )
          )
      )
      .overlay(
        RoundedRectangle(cornerRadius: 11, style: .continuous)
          .strokeBorder(
            Color.accentColor.opacity(isHovered ? 0.36 : 0.22),
            lineWidth: 0.75
          )
      )
      .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
    .buttonStyle(.plain)
    .onHover { hovering in
      withAnimation(.easeOut(duration: 0.16)) {
        isHovered = hovering
      }
    }
    .help("点击查看 v\(release.version.raw) 更新内容并下载升级")
  }
}
