import AppKit
import SwiftUI

@MainActor @Observable final class AppUpdater {
  static let shared = AppUpdater()

  enum State: Equatable {
    case idle, checking, upToDate
    case available(UpdateRelease)
    case installing(String)
    case failed(String)
  }

  private(set) var state: State = .idle
  private init() {}

  var displayVersion: String {
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    return "V\(AppVersion.current.raw) (\(build))"
  }

  func checkForUpdates() {
    switch state {
    case .checking, .installing: return
    default: break
    }
    state = .checking
    Task {
      do {
        switch try await Updater.checkForUpdates() {
        case .upToDate: state = .upToDate
        case .available(let release): state = .available(release)
        }
      } catch UpdateError.httpStatus(404) {
        state = .failed("暂未找到可用的正式版本，请稍后再试。")
      } catch {
        state = .failed(error.localizedDescription)
      }
    }
  }

  func install(_ release: UpdateRelease) {
    guard state == .available(release), Voice.shared.active == nil else { return }
    state = .installing("正在准备更新…")
    Task {
      do {
        // VoxKey 的设置和菜单栏在同一进程中，助手直接验证并等待本进程退出。
        let result = try await Updater.downloadAndInstall(
          release, parentPID: 0, requiresVerifiedParent: false,
          onStatus: { text in
            if case .installing = self.state { self.state = .installing(text) }
          },
          onTask: { _ in },
          onHelperExitedEarly: { code, detail in
            self.state = .failed(detail ?? "更新助手退出（\(code)），请重试。")
          },
          canRestart: { Voice.shared.active == nil }
        )
        switch result {
        case .restarting: break
        case .savedDMG(let url, _), .savedVerifiedApp(let url):
          state = .available(release)
          NSWorkspace.shared.activateFileViewerSelecting([url])
          let alert = NSAlert()
          alert.messageText = "已验证更新，请手动安装"
          alert.informativeText = "当前位置无法自动替换。请退出 VoxKey，再从访达中安装 \(url.lastPathComponent)。"
          alert.runModal()
        }
      } catch {
        state = .failed(error.localizedDescription)
      }
    }
  }
}
