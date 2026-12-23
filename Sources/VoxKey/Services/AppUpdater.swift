import AppKit
import SwiftUI

enum UpdateCheckFrequency: String, CaseIterable, Identifiable {
  case daily
  case every3Days
  case weekly
  case manual

  var id: String { rawValue }

  var title: String {
    switch self {
    case .daily: "每天"
    case .every3Days: "每 3 天"
    case .weekly: "每周"
    case .manual: "仅手动检查"
    }
  }

  var interval: TimeInterval? {
    switch self {
    case .daily: 24 * 60 * 60
    case .every3Days: 3 * 24 * 60 * 60
    case .weekly: 7 * 24 * 60 * 60
    case .manual: nil
    }
  }
}

@MainActor @Observable final class AppUpdater {
  static let shared = AppUpdater()
  static let checkFrequencyKey = "updater.checkFrequency"

  enum State: Equatable {
    case idle, checking, upToDate
    case available(UpdateRelease)
    case installing(String)
    case failed(String)
  }

  private(set) var state: State = .idle
  private(set) var activeRelease: UpdateRelease?
  private(set) var downloadProgress: Double?
  private(set) var lastCheckDate: Date?
  private(set) var canCancelInstall = false

  var checkFrequency: UpdateCheckFrequency {
    didSet {
      UserDefaults.standard.set(checkFrequency.rawValue, forKey: Self.checkFrequencyKey)
      restartAutoCheckSchedule()
    }
  }

  private var autoCheckTask: Task<Void, Never>?
  private var activeDownloadTask: URLSessionDownloadTask?

  private init() {
    if let raw = UserDefaults.standard.string(forKey: Self.checkFrequencyKey),
      let saved = UpdateCheckFrequency(rawValue: raw)
    {
      self.checkFrequency = saved
    } else {
      self.checkFrequency = .daily
    }

    let lastTimestamp = UserDefaults.standard.double(forKey: Updater.lastCheckKey)
    if lastTimestamp > 0 {
      self.lastCheckDate = Date(timeIntervalSince1970: lastTimestamp)
    }

    if let cached = Updater.cachedRelease {
      self.activeRelease = cached
      self.state = .available(cached)
    }

    restartAutoCheckSchedule()
  }

  var displayVersion: String {
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    return "V\(AppVersion.current.raw) (\(build))"
  }

  var shortVersion: String {
    "v\(AppVersion.current.raw)"
  }

  var availableRelease: UpdateRelease? {
    switch state {
    case .available(let release):
      return release
    case .installing:
      return activeRelease
    default:
      return nil
    }
  }

  var isInstalling: Bool {
    if case .installing = state { return true }
    return false
  }

  var lastCheckSummary: String {
    guard let lastCheckDate else { return "尚未检查" }
    let elapsed = Date().timeIntervalSince(lastCheckDate)
    if elapsed < 60 { return "刚刚" }
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.unitsStyle = .short
    return formatter.localizedString(for: lastCheckDate, relativeTo: Date())
  }

  func restartAutoCheckSchedule() {
    autoCheckTask?.cancel()
    autoCheckTask = nil

    guard checkFrequency.interval != nil else { return }

    autoCheckTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(4))
      while !Task.isCancelled {
        await self?.checkIfDue()
        try? await Task.sleep(for: .seconds(3600))
      }
    }
  }

  func checkIfDue() async {
    guard let interval = checkFrequency.interval else { return }
    switch state {
    case .checking, .installing: return
    default: break
    }
    if let lastCheckDate, Date().timeIntervalSince(lastCheckDate) < interval {
      return
    }
    checkForUpdates(userInitiated: false)
  }

  func checkForUpdates(userInitiated: Bool = true) {
    switch state {
    case .checking, .installing: return
    default: break
    }
    if userInitiated {
      state = .checking
    }
    Task {
      do {
        let outcome = try await Updater.checkForUpdates()
        lastCheckDate = Date()
        switch outcome {
        case .upToDate:
          activeRelease = nil
          if userInitiated {
            state = .upToDate
          } else if case .available = state {
            state = .idle
          }
        case .available(let release):
          activeRelease = release
          state = .available(release)
        }
      } catch UpdateError.httpStatus(404) {
        if userInitiated {
          state = .failed("暂未找到可用的正式版本，请稍后再试。")
        }
      } catch {
        if userInitiated {
          state = .failed(error.localizedDescription)
        }
      }
    }
  }

  func install(_ release: UpdateRelease) {
    guard !isInstalling, Voice.shared.active == nil else { return }
    activeRelease = release
    downloadProgress = 0
    canCancelInstall = false
    state = .installing("正在准备更新…")
    Task {
      do {
        // VoxKey 的设置和菜单栏在同一进程中，助手直接验证并等待本进程退出。
        let result = try await Updater.downloadAndInstall(
          release, parentPID: 0, requiresVerifiedParent: false,
          onStatus: { text in
            if case .installing = self.state { self.state = .installing(text) }
          },
          onProgress: { progress in
            if case .installing = self.state { self.downloadProgress = progress }
          },
          onTask: { task in
            self.activeDownloadTask = task
            self.canCancelInstall = task != nil
          },
          onHelperExitedEarly: { code, detail in
            self.downloadProgress = nil
            self.activeDownloadTask = nil
            self.canCancelInstall = false
            self.state = .failed(detail ?? "更新助手退出（\(code)），请重试。")
          },
          canRestart: { Voice.shared.active == nil }
        )
        switch result {
        case .restarting:
          break
        case .savedDMG(let url, _), .savedVerifiedApp(let url):
          downloadProgress = nil
          activeDownloadTask = nil
          canCancelInstall = false
          state = .available(release)
          NSWorkspace.shared.activateFileViewerSelecting([url])
          let alert = NSAlert()
          alert.messageText = "已验证更新，请手动安装"
          alert.informativeText = "当前位置无法自动替换。请退出 VoxKey，再从访达中安装 \(url.lastPathComponent)。"
          alert.runModal()
        }
      } catch UpdateError.cancelled {
        downloadProgress = nil
        activeDownloadTask = nil
        canCancelInstall = false
        state = .available(release)
      } catch {
        downloadProgress = nil
        activeDownloadTask = nil
        canCancelInstall = false
        state = .failed(error.localizedDescription)
      }
    }
  }

  func cancelInstall() {
    activeDownloadTask?.cancel()
    activeDownloadTask = nil
    canCancelInstall = false
  }
}
