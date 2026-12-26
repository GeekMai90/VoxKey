import Foundation

public enum VoiceCommandPresetCategory: String, CaseIterable, Identifiable, Sendable {
  case search
  case system
  case mediaPower
  case utilities
  case apps
  case folders
  case keystrokes
  case textTemplates
  case appleShortcuts

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .search: "搜索与查资料"
    case .system: "外观与桌面"
    case .mediaPower: "音量与电源"
    case .utilities: "效率小工具"
    case .apps: "常用应用"
    case .folders: "常用目录"
    case .keystrokes: "快捷操作"
    case .textTemplates: "文字模板"
    case .appleShortcuts: "苹果快捷指令"
    }
  }

  public var symbol: String {
    switch self {
    case .search: "magnifyingglass"
    case .system: "macwindow"
    case .mediaPower: "speaker.wave.2"
    case .utilities: "wrench.and.screwdriver"
    case .apps: "square.grid.2x2"
    case .folders: "folder"
    case .keystrokes: "keyboard"
    case .textTemplates: "text.cursor"
    case .appleShortcuts: "square.stack.3d.up"
    }
  }
}

public struct VoiceCommandPreset: Identifiable, Equatable, Sendable {
  public let id: String
  public var category: VoiceCommandPresetCategory
  public let name: String
  public let summary: String
  public let symbol: String
  public let actionType: VoiceCommandActionType
  public let triggers: [String]
  public let matchMode: VoiceCommandMatchMode
  public let aiDescription: String
  public let parameters: [VoiceCommandParameter]
  public let actionConfig: VoiceCommandActionConfig
  public let confirmationPolicy: VoiceCommandConfirmationPolicy
  /// 若为 true（如苹果快捷指令或自定义邮箱占位），添加后自动打开编辑抽屉引导用户补全个人配置。
  public let requiresPostAddConfiguration: Bool
  /// 若非空，表示该预设针对特定应用（用于商店自动检测本机是否已安装并解析真实路径）。
  public let requiredAppBundleID: String?
  /// 若非空，表示相对用户主目录的路径（如 `"Downloads"`），添加时展开为绝对路径。
  public let homeRelativeSubpath: String?

  public init(
    id: String,
    category: VoiceCommandPresetCategory = .search,
    name: String,
    summary: String,
    symbol: String? = nil,
    actionType: VoiceCommandActionType,
    triggers: [String],
    matchMode: VoiceCommandMatchMode? = nil,
    aiDescription: String,
    parameters: [VoiceCommandParameter] = [],
    actionConfig: VoiceCommandActionConfig,
    confirmationPolicy: VoiceCommandConfirmationPolicy? = nil,
    requiresPostAddConfiguration: Bool = false,
    requiredAppBundleID: String? = nil,
    homeRelativeSubpath: String? = nil
  ) {
    self.id = id
    self.category = category
    self.name = name
    self.summary = summary
    self.symbol = symbol ?? actionType.symbol
    self.actionType = actionType
    self.triggers = triggers
    self.matchMode = matchMode ?? actionType.defaultMatchMode
    self.aiDescription = aiDescription
    self.parameters = parameters
    self.actionConfig = actionConfig
    self.confirmationPolicy =
      confirmationPolicy
      ?? actionType.defaultConfirmationPolicy(
        isURLScheme: actionType == .openURL && actionConfig.openURL.isURLScheme
      )
    self.requiresPostAddConfiguration = requiresPostAddConfiguration
    self.requiredAppBundleID = requiredAppBundleID
    self.homeRelativeSubpath = homeRelativeSubpath
  }

  /// 将商店预设实例化为可保存的 `VoiceCommand`，自动展开主目录路径并填入本机应用真实路径。
  public func materialize(
    homeDirectoryPath: String = NSHomeDirectory(),
    resolvedAppPath: String? = nil,
    resolvedAppName: String? = nil
  ) -> VoiceCommand {
    var config = actionConfig
    if let subpath = homeRelativeSubpath, actionType == .openPath {
      let fullPath = URL(fileURLWithPath: homeDirectoryPath)
        .appendingPathComponent(subpath)
        .path
      config.openPath.path = fullPath
    }
    if actionType == .openApp {
      if let resolvedAppPath, !resolvedAppPath.isEmpty {
        config.openApp.appPath = resolvedAppPath
      }
      if let resolvedAppName, !resolvedAppName.isEmpty {
        config.openApp.appName = resolvedAppName
      }
    }
    return VoiceCommand(
      id: UUID(),
      sourcePresetID: id,
      name: name,
      symbol: symbol,
      enabled: !requiresPostAddConfiguration,
      triggers: triggers,
      matchMode: matchMode,
      aiMatchingEnabled: !id.hasPrefix("local-app."),
      aiDescription: aiDescription,
      parameters: parameters.map {
        var copy = $0
        copy.id = UUID()
        return copy
      },
      actionType: actionType,
      actionConfig: config,
      confirmationPolicy: confirmationPolicy,
      confirmationPolicyCustomized: false
    )
  }
}

public enum VoiceCommandStoreCatalog {
  private static func tagged(
    _ category: VoiceCommandPresetCategory,
    _ items: [VoiceCommandPreset]
  ) -> [VoiceCommandPreset] {
    items.map {
      var copy = $0
      copy.category = category
      return copy
    }
  }

  public static let allPresets: [VoiceCommandPreset] =
    tagged(.search, searchPresets)
    + tagged(.system, systemPresets)
    + tagged(.mediaPower, mediaPowerPresets)
    + tagged(.utilities, utilityPresets)
    + tagged(.apps, appPresets)
    + tagged(.folders, folderPresets)
    + tagged(.keystrokes, keystrokePresets)
    + tagged(.textTemplates, textTemplatePresets)
    + tagged(.appleShortcuts, appleShortcutPresets)

  public static func presets(in category: VoiceCommandPresetCategory?) -> [VoiceCommandPreset] {
    guard let category else { return allPresets }
    return allPresets.filter { $0.category == category }
  }

  // MARK: - 1. 搜索与查资料（A1 打开网址）

  private static func webSearchPreset(
    id: String,
    name: String,
    summary: String,
    symbol: String = "magnifyingglass",
    triggers: [String],
    aiDescription: String,
    urlTemplate: String,
    missingHint: String = "还缺少搜索内容"
  ) -> VoiceCommandPreset {
    VoiceCommandPreset(
      id: id,
      category: .search,
      name: name,
      summary: summary,
      symbol: symbol,
      actionType: .openURL,
      triggers: triggers,
      matchMode: .prefix,
      aiDescription: aiDescription,
      actionConfig: VoiceCommandActionConfig(
        openURL: OpenURLConfig(
          urlTemplate: urlTemplate,
          requireContent: true,
          missingContentHint: missingHint
        )
      ),
      confirmationPolicy: .never
    )
  }

  private static let searchPresets: [VoiceCommandPreset] = [
    webSearchPreset(
      id: "search.google",
      name: "谷歌搜索",
      summary: "在 Google 中搜索网页信息",
      triggers: ["谷歌", "Google", "谷歌搜索", "帮我谷歌一下"],
      aiDescription: "用户明确希望通过 Google 查找网页信息时使用",
      urlTemplate: "https://www.google.com/search?q={{content}}"
    ),
    webSearchPreset(
      id: "search.baidu",
      name: "百度搜索",
      summary: "在百度中搜索中文资料",
      triggers: ["百度", "百度一下", "百度搜索"],
      aiDescription: "用户希望通过百度搜索信息时使用",
      urlTemplate: "https://www.baidu.com/s?wd={{content}}"
    ),
    webSearchPreset(
      id: "search.bing",
      name: "必应搜索",
      summary: "在 Bing 中检索网页内容",
      triggers: ["必应", "Bing", "必应搜索"],
      aiDescription: "用户希望通过必应 Bing 搜索信息时使用",
      urlTemplate: "https://www.bing.com/search?q={{content}}"
    ),
    webSearchPreset(
      id: "search.bilibili",
      name: "哔哩哔哩搜索",
      summary: "在 B 站搜索视频、教程与 UP 主",
      symbol: "play.rectangle",
      triggers: ["B站", "哔哩哔哩", "B站搜索", "哔哩哔哩搜索"],
      aiDescription: "用户想在哔哩哔哩（B站）搜索视频或教程时使用",
      urlTemplate: "https://search.bilibili.com/all?keyword={{content}}"
    ),
    webSearchPreset(
      id: "search.youtube",
      name: "YouTube 搜索",
      summary: "在 YouTube 中搜索视频内容",
      symbol: "play.tv",
      triggers: ["YouTube", "油管", "油管搜索", "YouTube搜索"],
      aiDescription: "用户想在 YouTube 搜索视频时使用",
      urlTemplate: "https://www.youtube.com/results?search_query={{content}}"
    ),
    webSearchPreset(
      id: "search.xiaohongshu",
      name: "小红书搜索",
      summary: "在小红书搜索攻略、测评与种草笔记",
      symbol: "book.pages",
      triggers: ["小红书", "小红书搜索", "搜小红书"],
      aiDescription: "用户想在小红书查找攻略、笔记或测评时使用",
      urlTemplate: "https://www.xiaohongshu.com/search_result?keyword={{content}}"
    ),
    webSearchPreset(
      id: "search.zhihu",
      name: "知乎搜索",
      summary: "在知乎搜索问答与深度讨论",
      symbol: "text.bubble",
      triggers: ["知乎", "知乎搜索", "搜知乎"],
      aiDescription: "用户想在知乎搜索问答或经验分享时使用",
      urlTemplate: "https://www.zhihu.com/search?type=content&q={{content}}"
    ),
    webSearchPreset(
      id: "search.douban",
      name: "豆瓣搜索",
      summary: "在豆瓣查电影、书籍评分与短评",
      symbol: "film",
      triggers: ["豆瓣", "豆瓣搜索", "豆瓣查"],
      aiDescription: "用户想在豆瓣查询电影、书籍评分或评论时使用",
      urlTemplate: "https://www.douban.com/search?q={{content}}"
    ),
    webSearchPreset(
      id: "search.tianyancha",
      name: "天眼查搜索",
      summary: "在天眼查查询企业工商与股权信息",
      symbol: "building.2",
      triggers: ["天眼查", "天眼查搜索", "查公司"],
      aiDescription: "用户想通过天眼查查询某家公司的工商信息时使用",
      urlTemplate: "https://www.tianyancha.com/search?key={{content}}",
      missingHint: "还缺少要查询的公司名称"
    ),
    webSearchPreset(
      id: "search.qichacha",
      name: "企查查搜索",
      summary: "在企查查检索企业信用与资质",
      symbol: "building.2.crop.circle",
      triggers: ["企查查", "企查查搜索"],
      aiDescription: "用户想通过企查查检索企业信息时使用",
      urlTemplate: "https://www.qcc.com/web/search?key={{content}}",
      missingHint: "还缺少要查询的企业名称"
    ),
    webSearchPreset(
      id: "search.github",
      name: "GitHub 搜索",
      summary: "在 GitHub 搜索开源项目与代码",
      symbol: "chevron.left.forwardslash.chevron.right",
      triggers: ["GitHub", "搜仓库", "GitHub搜索"],
      aiDescription: "用户想在 GitHub 搜索开源项目或代码仓库时使用",
      urlTemplate: "https://github.com/search?q={{content}}"
    ),
    webSearchPreset(
      id: "search.wikipedia",
      name: "维基百科搜索",
      summary: "在中文维基百科查询词条与百科知识",
      symbol: "books.vertical",
      triggers: ["维基", "维基百科", "查维基"],
      aiDescription: "用户想在维基百科查询词条时使用",
      urlTemplate: "https://zh.wikipedia.org/w/index.php?search={{content}}"
    ),
    webSearchPreset(
      id: "search.taobao",
      name: "淘宝搜索",
      summary: "在淘宝搜索商品与价格",
      symbol: "bag",
      triggers: ["淘宝", "淘宝搜", "淘宝搜索"],
      aiDescription: "用户想在淘宝搜索商品时使用",
      urlTemplate: "https://s.taobao.com/search?q={{content}}",
      missingHint: "还缺少要搜索的商品名称"
    ),
    webSearchPreset(
      id: "search.jd",
      name: "京东搜索",
      summary: "在京东搜索数码、家电与日用品",
      symbol: "cart",
      triggers: ["京东", "京东搜", "京东搜索"],
      aiDescription: "用户想在京东搜索商品时使用",
      urlTemplate: "https://search.jd.com/Search?keyword={{content}}",
      missingHint: "还缺少要搜索的商品名称"
    ),
    webSearchPreset(
      id: "search.amap",
      name: "高德地图搜索",
      summary: "在高德地图搜索地点、路线与周边",
      symbol: "map",
      triggers: ["高德地图", "高德搜", "地图搜索"],
      aiDescription: "用户想在高德地图搜索地址或地点时使用",
      urlTemplate: "https://ditu.amap.com/search?query={{content}}",
      missingHint: "还缺少地点名称"
    ),
    webSearchPreset(
      id: "search.deepl",
      name: "DeepL 翻译",
      summary: "在 DeepL 中打开并翻译所说内容",
      symbol: "character.book.closed",
      triggers: ["DeepL", "用DeepL翻译", "DeepL翻译"],
      aiDescription: "用户想在 DeepL 网页中翻译一段文字时使用",
      urlTemplate: "https://www.deepl.com/translator#auto/zh/{{content}}",
      missingHint: "还缺少需要翻译的内容"
    ),
    webSearchPreset(
      id: "search.youdao",
      name: "有道词典查词",
      summary: "在有道词典查询英文单词释义与例句",
      symbol: "textformat.abc",
      triggers: ["查单词", "有道词典", "有道查词"],
      aiDescription: "用户想用有道词典查询单词释义时使用",
      urlTemplate: "https://dict.youdao.com/result?word={{content}}&lang=en",
      missingHint: "还缺少要查询的单词"
    ),
    webSearchPreset(
      id: "search.perplexity",
      name: "Perplexity 搜索",
      summary: "在 Perplexity 中进行 AI 联网检索",
      symbol: "sparkles",
      triggers: ["Perplexity", "AI搜索"],
      aiDescription: "用户想在 Perplexity 进行 AI 联网搜索时使用",
      urlTemplate: "https://www.perplexity.ai/search?q={{content}}"
    ),
    webSearchPreset(
      id: "search.sogou_wechat",
      name: "微信文章搜索",
      summary: "通过搜狗微信检索公众号文章",
      symbol: "doc.richtext",
      triggers: ["搜公众号", "微信文章", "公众号搜索"],
      aiDescription: "用户想搜索微信公众号文章时使用",
      urlTemplate: "https://weixin.sogou.com/weixin?type=2&query={{content}}"
    ),
  ]

  // MARK: - 2. 外观与桌面管理（A5 / A6）

  private static let systemPresets: [VoiceCommandPreset] = [
    VoiceCommandPreset(
      id: "system.dark_mode",
      name: "切换暗色模式",
      summary: "将 macOS 系统外观切换为深色模式",
      symbol: "moon.fill",
      actionType: .runAppleScript,
      triggers: ["暗色模式", "深色模式", "切换暗色模式", "开启深色模式"],
      matchMode: .exact,
      aiDescription: "用户想要把电脑系统外观切换为深色/暗色模式时使用",
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            tell application "System Events"
              tell appearance preferences
                set dark mode to true
              end tell
            end tell
            return "已切换为暗色模式"
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "system.light_mode",
      name: "切换亮色模式",
      summary: "将 macOS 系统外观切换为浅色模式",
      symbol: "sun.max.fill",
      actionType: .runAppleScript,
      triggers: ["亮色模式", "浅色模式", "切换亮色模式", "开启浅色模式"],
      matchMode: .exact,
      aiDescription: "用户想要把电脑系统外观切换为浅色/亮色模式时使用",
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            tell application "System Events"
              tell appearance preferences
                set dark mode to false
              end tell
            end tell
            return "已切换为亮色模式"
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "system.toggle_appearance",
      name: "切换深浅外观",
      summary: "在浅色与深色系统外观之间一键切换",
      symbol: "circle.lefthalf.filled",
      actionType: .runAppleScript,
      triggers: ["切换外观", "切换深浅模式", "切换主题"],
      matchMode: .exact,
      aiDescription: "用户想要在系统的深色与浅色外观之间切换时使用",
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            tell application "System Events"
              tell appearance preferences
                set dark mode to not dark mode
                if dark mode then
                  return "已切换为暗色模式"
                else
                  return "已切换为亮色模式"
                end if
              end tell
            end tell
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "system.hide_desktop_files",
      name: "隐藏桌面文件",
      summary: "隐藏桌面所有图标（录屏/演示前超实用）",
      symbol: "eye.slash",
      actionType: .runShellScript,
      triggers: ["隐藏桌面文件", "隐藏桌面图标", "隐藏桌面"],
      matchMode: .exact,
      aiDescription: "用户想要临时隐藏桌面上显示的所有文件和图标时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: """
            defaults write com.apple.finder CreateDesktop -bool false
            killall Finder
            echo "已隐藏桌面文件"
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "system.show_desktop_files",
      name: "显示桌面文件",
      summary: "恢复显示桌面上的所有文件与图标",
      symbol: "eye",
      actionType: .runShellScript,
      triggers: ["显示桌面文件", "恢复桌面图标", "显示桌面图标"],
      matchMode: .exact,
      aiDescription: "用户想要恢复显示桌面上的文件和图标时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: """
            defaults write com.apple.finder CreateDesktop -bool true
            killall Finder
            echo "已恢复显示桌面文件"
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "system.toggle_hidden_files",
      name: "切换显示隐藏文件",
      summary: "在访达中显示或隐藏以点开头的系统隐藏文件",
      symbol: "doc.viewfinder",
      actionType: .runShellScript,
      triggers: ["显示隐藏文件", "切换隐藏文件", "隐藏系统文件"],
      matchMode: .exact,
      aiDescription: "用户想在访达中切换是否显示系统隐藏文件时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: """
            current=$(defaults read com.apple.finder AppleShowAllFiles 2>/dev/null || echo "0")
            if [[ "$current" == "1" || "$current" == "TRUE" || "$current" == "true" ]]; then
              defaults write com.apple.finder AppleShowAllFiles -bool false
              killall Finder
              echo "已隐藏系统隐藏文件"
            else
              defaults write com.apple.finder AppleShowAllFiles -bool true
              killall Finder
              echo "已显示系统隐藏文件"
            fi
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "system.empty_trash",
      name: "清空废纸篓",
      summary: "永久清空 macOS 废纸篓（高危操作，建议保持每次确认）",
      symbol: "trash",
      actionType: .runAppleScript,
      triggers: ["清空废纸篓", "清空垃圾桶"],
      matchMode: .exact,
      aiDescription: "用户明确要求清空电脑废纸篓/垃圾桶时使用",
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            tell application "Finder"
              empty trash
            end tell
            return "已清空废纸篓"
            """,
          timeoutSeconds: 30,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "system.restart_finder",
      name: "重启访达",
      summary: "重新启动 Finder 解决卡顿或图标刷新异常",
      symbol: "arrow.clockwise.circle",
      actionType: .runShellScript,
      triggers: ["重启访达", "重启Finder"],
      matchMode: .exact,
      aiDescription: "用户想要重启 macOS 访达（Finder）时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: """
            killall Finder
            echo "已重启访达"
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
  ]

  // MARK: - 3. 音量与电源控制（A5 / A6）

  private static let mediaPowerPresets: [VoiceCommandPreset] = [
    VoiceCommandPreset(
      id: "media.set_volume",
      name: "调整音量",
      summary: "将系统输出音量精准调整到 0–100%",
      symbol: "speaker.wave.2",
      actionType: .runAppleScript,
      triggers: ["调整音量", "把音量调到", "音量调到"],
      matchMode: .prefix,
      aiDescription: "用户想要把电脑系统音量调节到指定百分比（0 到 100）时使用",
      parameters: [
        VoiceCommandParameter(
          name: "volume",
          label: "音量",
          description: "目标系统音量百分比，0 到 100 的整数",
          type: .integer,
          required: true,
          source: .aiExtract,
          minValue: 0,
          maxValue: 100
        )
      ],
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            on run argv
              if (count of argv) is 0 then error "缺少音量参数"
              set targetVolume to (item 1 of argv) as integer
              set volume output volume targetVolume
              return "已将音量调整为 " & targetVolume & "%"
            end run
            """,
          arguments: [
            VoiceCommandArgumentItem(label: "目标音量", kind: .parameter, value: "volume")
          ],
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "media.toggle_mute",
      name: "切换系统静音",
      summary: "一键静音或恢复电脑外放声音",
      symbol: "speaker.slash",
      actionType: .runAppleScript,
      triggers: ["静音", "取消静音", "切换静音"],
      matchMode: .exact,
      aiDescription: "用户想要把电脑静音或取消静音时使用",
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            set isMuted to output muted of (get volume settings)
            set volume output muted (not isMuted)
            if isMuted then
              return "已取消静音"
            else
              return "已静音"
            end if
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "power.lock_screen",
      name: "锁定屏幕",
      summary: "立即锁定当前 Mac 屏幕",
      symbol: "lock.fill",
      actionType: .runAppleScript,
      triggers: ["锁屏", "锁定屏幕"],
      matchMode: .exact,
      aiDescription: "用户想要立即锁定电脑屏幕时使用",
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            tell application "System Events"
              keystroke "q" using {command down, control down}
            end tell
            """,
          timeoutSeconds: 10,
          waitForOutput: false,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "power.display_sleep",
      name: "立即息屏",
      summary: "关闭显示器进入息屏状态（不中断后台任务）",
      symbol: "display",
      actionType: .runShellScript,
      triggers: ["息屏", "关闭屏幕", "屏幕休眠"],
      matchMode: .exact,
      aiDescription: "用户想立即关闭显示器息屏时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: "pmset displaysleepnow",
          timeoutSeconds: 10,
          waitForOutput: false,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "system.hide_other_windows",
      name: "隐藏其他窗口",
      summary: "仅保留当前应用窗口，隐藏其余所有后台窗口",
      symbol: "rectangle.dashed",
      actionType: .runAppleScript,
      triggers: ["隐藏其他窗口", "专注当前窗口"],
      matchMode: .exact,
      aiDescription: "用户想隐藏其他应用窗口、只保留当前窗口时使用",
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            tell application "System Events"
              set visible of every process whose visible is true and frontmost is false to false
            end tell
            return "已隐藏其他窗口"
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
  ]

  // MARK: - 4. 效率小工具（原生内置功能与脚本小工具）

  private static let utilityPresets: [VoiceCommandPreset] = [
    VoiceCommandPreset(
      id: "util.add_reminder",
      name: "添加提醒事项",
      summary: "内置原生 EventKit 写入：智能识别日期与时间，自动设置提醒闹钟并清理标题",
      symbol: "checklist",
      actionType: .builtIn,
      triggers: ["添加提醒", "添加待办", "记个待办", "提醒我", "新建提醒", "新建待办"],
      matchMode: .prefix,
      aiDescription: "用户想把一段内容记录到苹果提醒事项或添加带提醒时间的待办事项时使用",
      actionConfig: VoiceCommandActionConfig(
        builtIn: BuiltInActionConfig(kind: .addReminder)
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "util.add_calendar_event",
      name: "添加日历行程",
      summary: "内置原生 EventKit 写入：智能识别日期、时间与时长，自动设置起止时间与日程提醒",
      symbol: "calendar.badge.plus",
      actionType: .builtIn,
      triggers: ["添加日程", "添加行程", "安排行程", "安排日程", "新建日程", "新建行程"],
      matchMode: .prefix,
      aiDescription: "用户想在苹果日历中安排日程或添加新行程时使用",
      actionConfig: VoiceCommandActionConfig(
        builtIn: BuiltInActionConfig(
          kind: .addCalendarEvent,
          defaultDurationMinutes: 60,
          alertLeadMinutes: 15
        )
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "util.save_getnote",
      name: "记录到得到大脑",
      summary: "内置直连得到大脑 OpenAPI：说出想法或笔记内容，直接保存为得到大脑文字笔记",
      symbol: "note.text.badge.plus",
      actionType: .builtIn,
      triggers: [
        "记录到得到大脑", "记到得到大脑", "保存到得到大脑", "存到得到大脑",
        "写到得到大脑", "得到大脑记录", "记一条笔记", "保存笔记",
      ],
      matchMode: .prefix,
      aiDescription: "用户想把一段口述内容保存为得到大脑（Get 笔记）文字笔记时使用",
      actionConfig: VoiceCommandActionConfig(
        builtIn: BuiltInActionConfig(
          kind: .saveToGetNote,
          defaultTags: ["语音笔记"]
        )
      ),
      confirmationPolicy: .aiOnly,
      requiresPostAddConfiguration: true
    ),
    VoiceCommandPreset(
      id: "util.plain_clipboard",
      name: "剪贴板去格式",
      summary: "清除剪贴板富文本样式，仅保留纯文本",
      symbol: "doc.plaintext",
      actionType: .runShellScript,
      triggers: ["清除格式", "剪贴板去格式", "纯文本剪贴板"],
      matchMode: .exact,
      aiDescription: "用户想把当前剪贴板里的文字去除格式变为纯文本时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: """
            text="$(pbpaste)"
            printf '%s' "$text" | pbcopy
            echo "已转为纯文本"
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "util.word_count",
      name: "统计选中文字字数",
      summary: "统计当前选中文字的字符数与行数并在浮窗展示",
      symbol: "number",
      actionType: .runShellScript,
      triggers: ["统计字数", "多少字", "字数统计"],
      matchMode: .exact,
      aiDescription: "用户想统计当前选中文本有多少字或多少行时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: """
            text="$1"
            if [[ -z "$text" ]]; then
              echo "未检测到选中文字"
              exit 0
            fi
            chars=$(printf '%s' "$text" | wc -m | tr -d ' ')
            lines=$(printf '%s\n' "$text" | wc -l | tr -d ' ')
            echo "选中内容：共 ${chars} 个字符，${lines} 行"
            """,
          arguments: [
            VoiceCommandArgumentItem(label: "选中文字", kind: .variable, variable: .selectedText)
          ],
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .showInHUD
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "util.local_ip",
      name: "查看本机局域网 IP",
      summary: "获取当前 Wi-Fi/以太网局域网 IP 并在浮窗显示",
      symbol: "network",
      actionType: .runShellScript,
      triggers: ["查看IP", "本机IP", "查IP"],
      matchMode: .exact,
      aiDescription: "用户想查看当前 Mac 的局域网 IP 地址时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: """
            ip=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)
            if [[ -z "$ip" ]]; then
              echo "未获取到局域网 IP，请检查网络连接"
            else
              echo "本机局域网 IP：$ip"
            fi
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .showInHUD
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "util.random_password",
      name: "生成随机强密码",
      summary: "本地安全生成 16 位随机密码并直接复制到剪贴板",
      symbol: "key.fill",
      actionType: .runShellScript,
      triggers: ["生成密码", "随机密码", "生成强密码"],
      matchMode: .exact,
      aiDescription: "用户想生成一个随机强密码并复制到剪贴板时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: """
            LC_ALL=C tr -dc 'A-Za-z0-9!@#$%^&*_-' < /dev/urandom | head -c 16
            """,
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .copyToClipboard
        )
      ),
      confirmationPolicy: .always
    ),
    VoiceCommandPreset(
      id: "util.copy_md_link",
      name: "复制当前网页 Markdown 链接",
      summary: "将当前浏览器标题和网址拼为 [标题](网址) 并复制",
      symbol: "link",
      actionType: .runShellScript,
      triggers: ["复制网页链接", "Markdown链接", "复制MD链接"],
      matchMode: .exact,
      aiDescription: "用户想把当前打开的网页复制成 Markdown 链接格式时使用",
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: """
            title="$1"
            url="$2"
            if [[ -z "$url" ]]; then
              echo "当前窗口未检测到浏览器网址" >&2
              exit 1
            fi
            [[ -z "$title" ]] && title="$url"
            printf '[%s](%s)' "$title" "$url"
            """,
          arguments: [
            VoiceCommandArgumentItem(label: "窗口标题", kind: .variable, variable: .windowTitle),
            VoiceCommandArgumentItem(label: "当前网址", kind: .variable, variable: .browserURL),
          ],
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .copyToClipboard
        )
      ),
      confirmationPolicy: .always
    ),
  ]

  // MARK: - 5. 常用应用（A2 打开应用）

  private static func appPreset(
    id: String,
    name: String,
    bundleID: String,
    defaultPath: String,
    triggers: [String]
  ) -> VoiceCommandPreset {
    VoiceCommandPreset(
      id: id,
      category: .apps,
      name: "打开\(name)",
      summary: "快速启动或切换到 \(name)",
      symbol: "app.badge",
      actionType: .openApp,
      triggers: triggers,
      matchMode: .exact,
      aiDescription: "用户想要打开或切换到「\(name)」应用时使用",
      actionConfig: VoiceCommandActionConfig(
        openApp: OpenAppConfig(bundleID: bundleID, appName: name, appPath: defaultPath)
      ),
      confirmationPolicy: .never,
      requiredAppBundleID: bundleID
    )
  }

  /// 只为用户选中的应用实例化指令。沿用内置应用的别名，避免同一应用出现两张卡片。
  public static func installedAppPresets(
    _ apps: [(id: String, name: String, path: String)]
  ) -> [VoiceCommandPreset] {
    let known = Dictionary(uniqueKeysWithValues: appPresets.map { ($0.actionConfig.openApp.bundleID, $0) })
    var seen = Set<String>()
    return apps.compactMap { app in
      let name = app.name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty, !app.id.isEmpty, !app.path.isEmpty, seen.insert(app.id).inserted else { return nil }
      if let preset = known[app.id] {
        return appPreset(id: preset.id, name: preset.actionConfig.openApp.appName,
          bundleID: app.id, defaultPath: app.path, triggers: preset.triggers)
      }
      var triggers = ["打开\(name)", "切换到\(name)"]
      if app.id == "com.rrd.ideashell", name != "闪念贝壳" { triggers.append("打开闪念贝壳") }
      return appPreset(id: "local-app." + app.id, name: name, bundleID: app.id,
        defaultPath: app.path, triggers: triggers)
    }
  }

  private static let appPresets: [VoiceCommandPreset] = [
    appPreset(
      id: "app.wechat", name: "微信", bundleID: "com.tencent.xinWeChat",
      defaultPath: "/Applications/WeChat.app", triggers: ["打开微信", "微信"]),
    appPreset(
      id: "app.safari", name: "Safari", bundleID: "com.apple.Safari",
      defaultPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app",
      triggers: ["打开Safari", "Safari"]),
    appPreset(
      id: "app.chrome", name: "Chrome", bundleID: "com.google.Chrome",
      defaultPath: "/Applications/Google Chrome.app", triggers: ["打开Chrome", "打开谷歌浏览器"]),
    appPreset(
      id: "app.notes", name: "备忘录", bundleID: "com.apple.Notes",
      defaultPath: "/System/Applications/Notes.app", triggers: ["打开备忘录", "备忘录"]),
    appPreset(
      id: "app.reminders", name: "提醒事项", bundleID: "com.apple.reminders",
      defaultPath: "/System/Applications/Reminders.app", triggers: ["打开提醒事项", "提醒事项"]),
    appPreset(
      id: "app.calendar", name: "日历", bundleID: "com.apple.iCal",
      defaultPath: "/System/Applications/Calendar.app", triggers: ["打开日历", "日历"]),
    appPreset(
      id: "app.calculator", name: "计算器", bundleID: "com.apple.calculator",
      defaultPath: "/System/Applications/Calculator.app", triggers: ["打开计算器", "计算器"]),
    appPreset(
      id: "app.terminal", name: "终端", bundleID: "com.apple.Terminal",
      defaultPath: "/System/Applications/Utilities/Terminal.app", triggers: ["打开终端", "终端"]),
    appPreset(
      id: "app.settings", name: "系统设置", bundleID: "com.apple.systempreferences",
      defaultPath: "/System/Applications/System Settings.app", triggers: ["打开系统设置", "系统设置"]),
    appPreset(
      id: "app.activity_monitor", name: "活动监视器", bundleID: "com.apple.ActivityMonitor",
      defaultPath: "/System/Applications/Utilities/Activity Monitor.app", triggers: ["打开活动监视器", "活动监视器"]),
    appPreset(
      id: "app.obsidian", name: "Obsidian", bundleID: "md.obsidian",
      defaultPath: "/Applications/Obsidian.app", triggers: ["打开Obsidian", "打开黑曜石"]),
    appPreset(
      id: "app.vscode", name: "VS Code", bundleID: "com.microsoft.VSCode",
      defaultPath: "/Applications/Visual Studio Code.app", triggers: ["打开VSCode", "打开VS Code"]),
    appPreset(
      id: "app.notion", name: "Notion", bundleID: "notion.id",
      defaultPath: "/Applications/Notion.app", triggers: ["打开Notion", "Notion"]),
    appPreset(
      id: "app.arc", name: "Arc", bundleID: "company.thebrowser.Browser",
      defaultPath: "/Applications/Arc.app", triggers: ["打开Arc", "Arc浏览器"]),
  ]

  // MARK: - 6. 常用目录（A3 打开文件或文件夹）

  private static let folderPresets: [VoiceCommandPreset] = [
    VoiceCommandPreset(
      id: "folder.downloads",
      name: "打开下载文件夹",
      summary: "在访达中直接打开当前用户的「下载」目录",
      symbol: "arrow.down.circle",
      actionType: .openPath,
      triggers: ["打开下载", "下载文件夹", "打开下载目录"],
      matchMode: .exact,
      aiDescription: "用户想要在访达中打开下载（Downloads）文件夹时使用",
      actionConfig: VoiceCommandActionConfig(
        openPath: OpenPathConfig(path: "", displayName: "下载", isDirectory: true)
      ),
      confirmationPolicy: .never,
      homeRelativeSubpath: "Downloads"
    ),
    VoiceCommandPreset(
      id: "folder.desktop",
      name: "打开桌面文件夹",
      summary: "在访达中打开当前用户的「桌面」目录",
      symbol: "menubar.dock.rectangle",
      actionType: .openPath,
      triggers: ["打开桌面文件夹", "桌面目录"],
      matchMode: .exact,
      aiDescription: "用户想要在访达中打开桌面（Desktop）文件夹时使用",
      actionConfig: VoiceCommandActionConfig(
        openPath: OpenPathConfig(path: "", displayName: "桌面", isDirectory: true)
      ),
      confirmationPolicy: .never,
      homeRelativeSubpath: "Desktop"
    ),
    VoiceCommandPreset(
      id: "folder.documents",
      name: "打开文稿文件夹",
      summary: "在访达中打开当前用户的「文稿」目录",
      symbol: "doc.on.doc",
      actionType: .openPath,
      triggers: ["打开文稿", "文稿文件夹", "文档目录"],
      matchMode: .exact,
      aiDescription: "用户想要在访达中打开文稿（Documents）文件夹时使用",
      actionConfig: VoiceCommandActionConfig(
        openPath: OpenPathConfig(path: "", displayName: "文稿", isDirectory: true)
      ),
      confirmationPolicy: .never,
      homeRelativeSubpath: "Documents"
    ),
    VoiceCommandPreset(
      id: "folder.applications",
      name: "打开应用程序文件夹",
      summary: "在访达中打开系统 /Applications 目录",
      symbol: "square.grid.3x3",
      actionType: .openPath,
      triggers: ["打开应用程序", "应用程序文件夹"],
      matchMode: .exact,
      aiDescription: "用户想要在访达中打开应用程序文件夹时使用",
      actionConfig: VoiceCommandActionConfig(
        openPath: OpenPathConfig(path: "/Applications", displayName: "应用程序", isDirectory: true)
      ),
      confirmationPolicy: .never
    ),
  ]

  // MARK: - 7. 常用快捷操作（A7 模拟快捷键）

  private static let keystrokePresets: [VoiceCommandPreset] = [
    VoiceCommandPreset(
      id: "key.screenshot_area",
      name: "区域截图",
      summary: "触发系统区域截图（⌘⇧4）",
      symbol: "camera.viewfinder",
      actionType: .simulateKeystroke,
      triggers: ["区域截图", "截个图", "选区截图"],
      matchMode: .exact,
      aiDescription: "用户想要进行屏幕区域截图时使用",
      actionConfig: VoiceCommandActionConfig(
        simulateKeystroke: SimulateKeystrokeConfig(
          keyDisplay: "⇧⌘4", keyCode: 21, modifiers: [.shift, .command]
        )
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "key.screenshot_full",
      name: "全屏截图",
      summary: "触发系统全屏截图（⌘⇧3）",
      symbol: "camera",
      actionType: .simulateKeystroke,
      triggers: ["全屏截图", "截全屏"],
      matchMode: .exact,
      aiDescription: "用户想要截取整个屏幕时使用",
      actionConfig: VoiceCommandActionConfig(
        simulateKeystroke: SimulateKeystrokeConfig(
          keyDisplay: "⇧⌘3", keyCode: 20, modifiers: [.shift, .command]
        )
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "key.close_tab",
      name: "关闭当前标签页",
      summary: "向当前应用发送 ⌘W 关闭标签页或窗口",
      symbol: "xmark.square",
      actionType: .simulateKeystroke,
      triggers: ["关闭标签页", "关掉标签页"],
      matchMode: .exact,
      aiDescription: "用户想要关闭当前标签页时使用",
      actionConfig: VoiceCommandActionConfig(
        simulateKeystroke: SimulateKeystrokeConfig(
          keyDisplay: "⌘W", keyCode: 13, modifiers: [.command]
        )
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "key.reopen_tab",
      name: "恢复关闭的标签页",
      summary: "在浏览器中重新打开刚刚误关的标签页（⌘⇧T）",
      symbol: "arrow.uturn.backward.square",
      actionType: .simulateKeystroke,
      triggers: ["恢复标签页", "重新打开标签页"],
      matchMode: .exact,
      aiDescription: "用户想要恢复刚才关闭的浏览器标签页时使用",
      actionConfig: VoiceCommandActionConfig(
        simulateKeystroke: SimulateKeystrokeConfig(
          keyDisplay: "⇧⌘T", keyCode: 17, modifiers: [.shift, .command]
        )
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "key.new_tab",
      name: "新建标签页",
      summary: "在当前浏览器或应用中新建标签页（⌘T）",
      symbol: "plus.square",
      actionType: .simulateKeystroke,
      triggers: ["新建标签页", "开个新标签"],
      matchMode: .exact,
      aiDescription: "用户想要新建一个标签页时使用",
      actionConfig: VoiceCommandActionConfig(
        simulateKeystroke: SimulateKeystrokeConfig(
          keyDisplay: "⌘T", keyCode: 17, modifiers: [.command]
        )
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "key.select_all",
      name: "全选内容",
      summary: "在当前焦点区域执行全选（⌘A）",
      symbol: "selection.pin.in.out",
      actionType: .simulateKeystroke,
      triggers: ["全选内容", "全选"],
      matchMode: .exact,
      aiDescription: "用户想要全选当前文档或输入框内容时使用",
      actionConfig: VoiceCommandActionConfig(
        simulateKeystroke: SimulateKeystrokeConfig(
          keyDisplay: "⌘A", keyCode: 0, modifiers: [.command]
        )
      ),
      confirmationPolicy: .aiOnly
    ),
  ]

  // MARK: - 8. 常用文字模板（A8 输入文字）

  private static let textTemplatePresets: [VoiceCommandPreset] = [
    VoiceCommandPreset(
      id: "text.current_date",
      name: "插入今天日期",
      summary: "直接输入当前日期（如 2026-12-26）",
      symbol: "calendar.badge.clock",
      actionType: .insertText,
      triggers: ["插入日期", "今天日期", "输入日期"],
      matchMode: .exact,
      aiDescription: "用户想要在光标位置插入今天的日期时使用",
      actionConfig: VoiceCommandActionConfig(
        insertText: InsertTextConfig(textTemplate: "{{current_date}}")
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "text.current_datetime",
      name: "插入日期时间",
      summary: "直接输入当前日期与时间（如 2026-12-26 14:30）",
      symbol: "clock",
      actionType: .insertText,
      triggers: ["插入时间", "当前时间", "输入时间戳"],
      matchMode: .exact,
      aiDescription: "用户想要在光标位置插入当前日期和时间时使用",
      actionConfig: VoiceCommandActionConfig(
        insertText: InsertTextConfig(textTemplate: "{{current_date}} {{current_time}}")
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "text.markdown_todo",
      name: "插入待办条目",
      summary: "输入 Markdown 待办格式：- [ ] 内容（日期）",
      symbol: "checklist",
      actionType: .insertText,
      triggers: ["插入待办", "写个待办"],
      matchMode: .prefix,
      aiDescription: "用户想在当前光标位置输入一条 Markdown 待办项时使用",
      actionConfig: VoiceCommandActionConfig(
        insertText: InsertTextConfig(textTemplate: "- [ ] {{content}}（{{current_date}}）")
      ),
      confirmationPolicy: .aiOnly
    ),
    VoiceCommandPreset(
      id: "text.signature_template",
      name: "插入常用邮箱 / 签名",
      summary: "一键输入常用邮箱、地址或署名（添加后改成自己的内容）",
      symbol: "envelope",
      actionType: .insertText,
      triggers: ["插入邮箱", "我的邮箱", "插入签名"],
      matchMode: .exact,
      aiDescription: "用户想要输入自己预设的常用邮箱或签名文本时使用",
      actionConfig: VoiceCommandActionConfig(
        insertText: InsertTextConfig(textTemplate: "your-name@example.com")
      ),
      confirmationPolicy: .aiOnly,
      requiresPostAddConfiguration: true
    ),
  ]

  // MARK: - 9. 苹果快捷指令模板（A4 运行苹果快捷指令）

  private static let appleShortcutPresets: [VoiceCommandPreset] = [
    VoiceCommandPreset(
      id: "shortcut.save_inspiration",
      name: "保存灵感（快捷指令模板）",
      summary: "将语音想法与当前浏览器网址传给本机快捷指令（添加后选择目标）",
      symbol: "lightbulb",
      actionType: .runShortcut,
      triggers: ["记一下", "记录灵感", "保存灵感"],
      matchMode: .prefix,
      aiDescription: "用户希望把一个想法保存到灵感库或笔记快捷指令时使用",
      actionConfig: VoiceCommandActionConfig(
        runShortcut: RunShortcutConfig(
          shortcutIdentifier: "",
          shortcutName: "",
          inputMode: .template,
          inputTemplate: "{{content}}\n{{browser_url}}",
          omitEmptyLines: true,
          requireContent: true,
          timeoutSeconds: 30,
          waitForOutput: true,
          outputBehavior: .showInHUD
        )
      ),
      confirmationPolicy: .always,
      requiresPostAddConfiguration: true
    ),
    VoiceCommandPreset(
      id: "shortcut.reminder_json",
      name: "语音建提醒（多字段 JSON 模板）",
      summary: "AI 自动拆分「事项」与「时间」并打包为 JSON 传给快捷指令",
      symbol: "bell.badge",
      actionType: .runShortcut,
      triggers: ["提醒我", "新建提醒"],
      matchMode: .prefix,
      aiDescription: "用户想用自然语言创建一个带时间的提醒事项时使用",
      parameters: [
        VoiceCommandParameter(
          name: "task",
          label: "事项",
          description: "需要提醒的具体事情",
          type: .text,
          required: true,
          source: .aiExtract
        ),
        VoiceCommandParameter(
          name: "time",
          label: "时间",
          description: "提醒的时间描述，如明天下午三点",
          type: .text,
          required: false,
          source: .aiExtract
        ),
      ],
      actionConfig: VoiceCommandActionConfig(
        runShortcut: RunShortcutConfig(
          shortcutIdentifier: "",
          shortcutName: "",
          inputMode: .jsonParameters,
          timeoutSeconds: 30,
          waitForOutput: true,
          outputBehavior: .showInHUD
        )
      ),
      confirmationPolicy: .always,
      requiresPostAddConfiguration: true
    ),
    VoiceCommandPreset(
      id: "shortcut.one_click_workflow",
      name: "一键启动工作流（无输入模板）",
      summary: "直接触发无需参数的本机快捷指令（如“开始工作”“下班模式”）",
      symbol: "play.circle",
      actionType: .runShortcut,
      triggers: ["开始工作", "启动工作流"],
      matchMode: .exact,
      aiDescription: "用户想一键启动预设的快捷指令自动化流程时使用",
      actionConfig: VoiceCommandActionConfig(
        runShortcut: RunShortcutConfig(
          shortcutIdentifier: "",
          shortcutName: "",
          inputMode: .none,
          timeoutSeconds: 30,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      ),
      confirmationPolicy: .always,
      requiresPostAddConfiguration: true
    ),
  ]
}

/// 商店只测试预设自身的本地触发规则。即使尚未绑定账号或快捷指令，也能试说法。
public struct StorePresetPreview: Sendable {
  public enum Result: Equatable, Sendable {
    case hit(trigger: String, content: String, rule: String)
    case rejected(String)
  }

  public let draft: VoiceCommand
  public let example: String
  public let target: String

  public init(_ preset: VoiceCommandPreset, appPath: String? = nil) {
    var command = preset.materialize(resolvedAppPath: appPath)
    command.enabled = true
    draft = command
    let first = command.cleanedTriggers.first ?? ""
    switch preset.id {
    case "util.save_getnote": example = "明天开会，帮我保存到得到大脑"
    case "util.add_calendar_event": example = "明天下午两点到四点安排日程项目评审"
    case "util.add_reminder", "shortcut.reminder_json": example = first + "明天上午九点交报告"
    case "media.set_volume": example = "把音量调到30"
    default:
      if command.matchMode == .exact { example = first }
      else if command.actionType == .openURL { example = first + " 语音输入法" }
      else { example = first + " 明天整理会议纪要" }
    }
    let cfg = command.actionConfig
    switch command.actionType {
    case .openApp: target = cfg.openApp.appPath
    case .openPath: target = cfg.openPath.path
    case .openURL: target = cfg.openURL.urlTemplate
    case .builtIn: target = cfg.builtIn.kind.title
    case .runShortcut: target = cfg.runShortcut.shortcutName.isEmpty ? "添加时选择本机快捷指令" : cfg.runShortcut.shortcutName
    case .runAppleScript: target = cfg.runAppleScript.scriptBody
    case .runShellScript: target = cfg.runShellScript.scriptBody
    case .simulateKeystroke: target = cfg.simulateKeystroke.keyDisplay
    case .insertText: target = cfg.insertText.textTemplate
    }
  }

  public func match(_ input: String) -> Result {
    var rule = ""
    var blocked: String?
    let result = VoiceCommandMatcher.matchExplained(transcript: input, commands: [draft],
      onRule: { rule = $0 }, onBlocked: { blocked = $0.message })
    guard case .matched(let hit) = result else {
      return .rejected(blocked ?? "未命中此预设，请试试上面的触发词。")
    }
    if draft.savesGetNote && !VoiceCommandMatcher.hasNoteBody(hit.content) {
      return .rejected("已识别「\(hit.triggerWord)」，还需要说出笔记正文。")
    }
    let config = draft.actionConfig
    if hit.content.isEmpty {
      if draft.actionType == .openURL && config.openURL.requireContent {
        return .rejected(config.openURL.missingContentHint)
      }
      if draft.actionType == .builtIn || (draft.actionType == .runShortcut && config.runShortcut.requireContent)
        || draft.needsAIParameterExtraction || (draft.actionType == .insertText && config.insertText.textTemplate.contains("{{content}}")) {
        return .rejected("已识别「\(hit.triggerWord)」，请补充指令内容。")
      }
    }
    if let issue = schedule(for: hit.content)?.issue { return .rejected(issue) }
    let local = localValues(hit.content)
    if !local.isEmpty {
      do { _ = try validatedValues(hit.content, extracted: local) }
      catch { return .rejected(error.localizedDescription) }
    }
    return .hit(trigger: hit.triggerWord, content: hit.content, rule: rule)
  }
}

/// 商店只在本机按用途推荐，不分析转写、剪贴板或使用记录。
public enum StoreScene: String, CaseIterable, Sendable {
  case notes = "灵感与笔记"
  case planning = "日程与待办"
  case research = "搜索与调研"
  case writing = "写作与排版"
  case presentation = "会议与演示"
  case development = "编程与调试"
  case desktop = "桌面与文件"
  case switching = "启动与切换"

  public func includes(_ preset: VoiceCommandPreset) -> Bool {
    let id = preset.id
    switch self {
    case .notes:
      return ["util.save_getnote", "shortcut.save_inspiration", "util.copy_md_link", "text.markdown_todo",
              "app.notes", "app.obsidian", "app.notion", "key.screenshot_area",
              "local-app.com.iget.biji.app", "local-app.com.rrd.ideashell"].contains(id)
    case .planning:
      return ["util.add_reminder", "util.add_calendar_event", "app.calendar", "app.reminders",
              "text.markdown_todo", "shortcut.reminder_json", "shortcut.one_click_workflow"].contains(id)
    case .research:
      return preset.category == .search || ["util.copy_md_link", "key.new_tab", "key.reopen_tab", "key.close_tab",
              "app.safari", "app.chrome", "app.arc"].contains(id)
    case .writing:
      return preset.category == .textTemplates || ["util.plain_clipboard", "util.word_count",
              "util.copy_md_link", "key.select_all", "search.deepl", "search.youdao", "app.notes"].contains(id)
    case .presentation:
      return ["media.set_volume", "media.toggle_mute", "system.hide_desktop_files", "system.show_desktop_files",
              "system.hide_other_windows", "key.screenshot_area", "key.screenshot_full", "util.add_calendar_event"].contains(id)
    case .development:
      return ["app.terminal", "app.vscode", "app.activity_monitor", "search.github", "util.local_ip", "util.random_password",
              "system.toggle_hidden_files", "local-app.com.apple.dt.Xcode", "local-app.com.openai.codex",
              "local-app.com.googlecode.iterm2"].contains(id)
    case .desktop: return preset.category == .folders || preset.category == .system || preset.category == .mediaPower
    case .switching: return preset.actionType == .openApp
    }
  }
}

public enum StoreAdditionFilter: String, CaseIterable, Sendable {
  case all = "全部"
  case added = "已添加"
  case available = "未添加"

  public func includes(added: Bool) -> Bool {
    self == .all || (self == .added) == added
  }
}

extension VoiceCommandStoreCatalog {
  public static let recommended: [VoiceCommandPreset] = [
    "util.save_getnote", "util.add_reminder", "util.add_calendar_event", "search.google",
    "key.screenshot_area", "util.plain_clipboard", "util.copy_md_link", "text.current_date",
    "folder.downloads", "key.reopen_tab", "media.set_volume", "system.hide_other_windows",
  ].compactMap { id in allPresets.first { $0.id == id } }

  /// 停用仍属于已添加。旧版没有预设来源时，优先比较实际动作目标。
  public static func isAdded(_ preset: VoiceCommandPreset, commands: [VoiceCommand]) -> Bool {
    let target = preset.actionConfig
    return commands.contains { existing in
      guard existing.actionType == preset.actionType, !existing.hasUnknownAction else { return false }
      let config = existing.actionConfig
      switch preset.actionType {
      case .builtIn: return config.builtIn.kind == target.builtIn.kind
      case .openURL: return config.openURL.urlTemplate == target.openURL.urlTemplate
      case .openApp:
        return !target.openApp.bundleID.isEmpty && config.openApp.bundleID == target.openApp.bundleID
      case .openPath:
        let expected = preset.homeRelativeSubpath.map {
          URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent($0).path
        } ?? target.openPath.path
        return config.openPath.path == expected
      case .simulateKeystroke:
        let lhs = config.simulateKeystroke, rhs = target.simulateKeystroke
        return lhs.keyCode == rhs.keyCode && Set(lhs.modifiers) == Set(rhs.modifiers)
          && lhs.targetAppBundleID == rhs.targetAppBundleID
      case .runShortcut, .insertText, .runAppleScript, .runShellScript:
        if let source = existing.sourcePresetID { return source == preset.id }
        if existing.name == preset.name { return true }
        switch preset.actionType {
        case .runAppleScript: return config.runAppleScript.scriptBody == target.runAppleScript.scriptBody
        case .runShellScript: return config.runShellScript.scriptBody == target.runShellScript.scriptBody
        case .insertText: return config.insertText.textTemplate == target.insertText.textTemplate
        default: return false
        }
      }
    }
  }
}
