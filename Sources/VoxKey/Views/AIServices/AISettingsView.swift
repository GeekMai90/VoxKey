import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI

struct AISettingsView: View {
  private enum EditingTarget: Identifiable {
    case speech(UUID)
    case text(UUID)
    case quickAsk(UUID)

    var id: UUID {
      switch self {
      case .speech(let id), .text(let id), .quickAsk(let id): id
      }
    }
  }

  @State private var settings: AIServiceSettings
  @State private var storageWarning: String?
  @State private var editingTarget: EditingTarget?
  @State private var hoveredID: UUID?

  init() {
    do {
      _settings = State(initialValue: try AIServiceStore.load())
      _storageWarning = State(initialValue: AIServiceStore.migrationWarning)
    } catch {
      _settings = State(initialValue: .defaults)
      _storageWarning = State(initialValue: "无法读取本地模型服务配置：\(error.localizedDescription)")
    }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 26) {
        if let storageWarning {
          HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
            Text(storageWarning)
              .font(.callout)
              .foregroundStyle(.primary)
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
          .background(
            Color.orange.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
          )
          .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.75)
          )
        }

        // 第一块：语音转写
        VStack(alignment: .leading, spacing: 10) {
          sectionHeader(title: "语音转写", count: settings.speechServices.count) {
            Menu {
              ForEach(SpeechServiceProvider.allCases) { provider in
                Button {
                  let added = settings.addSpeechService(provider)
                  editingTarget = .speech(added.id)
                } label: {
                  Text(provider.title)
                }
              }
            } label: {
              Label("添加", systemImage: "plus")
                .font(.subheadline.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
          }

          serviceListCard {
            ForEach(Array(settings.speechServices.enumerated()), id: \.element.id) { index, service in
              let isSelected = settings.selectedSpeechServiceID == service.id
              let isConfigured =
                !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

              ServiceListRow(
                iconAssetName: service.provider.iconAssetName,
                title: service.name.isEmpty ? service.provider.title : service.name,
                subtitle: speechSubtitle(for: service),
                statusBadge: isConfigured ? nil : "未配置",
                isSelected: isSelected,
                isConfigured: isConfigured,
                isHovered: hoveredID == service.id,
                onSelect: {
                  settings.selectedSpeechServiceID = service.id
                },
                onConfigure: {
                  editingTarget = .speech(service.id)
                }
              )
              .onHover { hovering in
                if hovering {
                  hoveredID = service.id
                } else if hoveredID == service.id {
                  hoveredID = nil
                }
              }
              .contextMenu {
                Button("设为当前服务") {
                  settings.selectedSpeechServiceID = service.id
                }
                Button("配置服务…") {
                  editingTarget = .speech(service.id)
                }
                if settings.speechServices.count > 1 {
                  Divider()
                  Button("移除服务", role: .destructive) {
                    settings.removeSpeechService(id: service.id)
                  }
                }
              }

              if index + 1 < settings.speechServices.count {
                Divider()
                  .padding(.leading, 64)
              }
            }
          }

          Text("单击切换当前使用的转写服务，双击列表项或点击“配置”设置 API Key 与资源 ID。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }

        // 第二块：文本润色
        VStack(alignment: .leading, spacing: 10) {
          sectionHeader(title: "文本润色", count: settings.textServices.count) {
            Menu {
              ForEach(TextModelProvider.allCases) { provider in
                Button {
                  let added = settings.addTextService(provider)
                  editingTarget = .text(added.id)
                } label: {
                  Text(provider.title)
                }
              }
            } label: {
              Label("添加", systemImage: "plus")
                .font(.subheadline.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
          }

          serviceListCard {
            ForEach(Array(settings.textServices.enumerated()), id: \.element.id) { index, service in
              let isSelected = settings.selectedTextServiceID == service.id
              let isConfigured = service.isConfigured

              ServiceListRow(
                iconAssetName: service.provider.iconAssetName,
                title: service.name.isEmpty ? service.provider.title : service.name,
                subtitle: textSubtitle(for: service),
                statusBadge: isConfigured ? nil : "未配置",
                isSelected: isSelected,
                isConfigured: isConfigured,
                isHovered: hoveredID == service.id,
                onSelect: {
                  settings.selectedTextServiceID = service.id
                },
                onConfigure: {
                  editingTarget = .text(service.id)
                }
              )
              .onHover { hovering in
                if hovering {
                  hoveredID = service.id
                } else if hoveredID == service.id {
                  hoveredID = nil
                }
              }
              .contextMenu {
                Button("设为当前服务") {
                  settings.selectedTextServiceID = service.id
                }
                Button("配置服务…") {
                  editingTarget = .text(service.id)
                }
                Button("复制服务") {
                  if let copy = settings.duplicateTextService(id: service.id) {
                    editingTarget = .text(copy.id)
                  }
                }
                if settings.textServices.count > 1 {
                  Divider()
                  Button("移除服务", role: .destructive) {
                    settings.removeTextService(id: service.id)
                  }
                }
              }

              if index + 1 < settings.textServices.count {
                Divider()
                  .padding(.leading, 64)
              }
            }
          }

          Text("听写模式和翻译默认使用当前启用的文本润色服务，也可在各模式中单独指定。双击列表项可修改 API Key 与模型名称。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }

        // 第三块：快速问答
        VStack(alignment: .leading, spacing: 10) {
          sectionHeader(title: "快速问答", count: settings.quickAskServices.count) {
            Menu {
              ForEach(QuickAskProvider.allCases) { provider in
                Button {
                  let added = settings.addQuickAskService(provider)
                  editingTarget = .quickAsk(added.id)
                } label: {
                  Text(provider.title)
                }
              }
            } label: {
              Label("添加", systemImage: "plus")
                .font(.subheadline.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
          }

          serviceListCard {
            ForEach(Array(settings.quickAskServices.enumerated()), id: \.element.id) {
              index, service in
              let isSelected = settings.selectedQuickAskServiceID == service.id
              let isConfigured = service.isConfigured

              ServiceListRow(
                iconAssetName: service.provider.iconAssetName,
                title: service.displayTitle,
                subtitle: quickAskSubtitle(for: service),
                statusBadge: isConfigured
                  ? nil
                  : (service.provider == .chatGPT
                    ? (service.chatGPTAuth?.isValid == true ? "未选模型" : "未登录")
                    : "未配置"),
                isSelected: isSelected,
                isConfigured: isConfigured,
                isHovered: hoveredID == service.id,
                onSelect: {
                  settings.selectedQuickAskServiceID = service.id
                },
                onConfigure: {
                  editingTarget = .quickAsk(service.id)
                }
              )
              .onHover { hovering in
                if hovering {
                  hoveredID = service.id
                } else if hoveredID == service.id {
                  hoveredID = nil
                }
              }
              .contextMenu {
                Button("设为当前服务") {
                  settings.selectedQuickAskServiceID = service.id
                }
                Button("配置服务…") {
                  editingTarget = .quickAsk(service.id)
                }
                if settings.quickAskServices.count > 1 {
                  Divider()
                  Button("移除服务", role: .destructive) {
                    settings.removeQuickAskService(id: service.id)
                  }
                }
              }

              if index + 1 < settings.quickAskServices.count {
                Divider()
                  .padding(.leading, 64)
              }
            }
          }

          Text("快速问答功能使用此处选定的模型，支持 ChatGPT 订阅登录与 DeepSeek 联网问答。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }

        // 第四块：语音指令模型
        VStack(alignment: .leading, spacing: 10) {
          sectionHeader(title: "语音指令模型", count: 1) {
            EmptyView()
          }

          serviceListCard {
            let followLabel: String = {
              if let active = settings.activeQuickAskService {
                return "跟随快速问答模型（当前：\(active.displayTitle)）"
              }
              return "跟随快速问答模型（默认）"
            }()

            HStack(spacing: 14) {
              ProviderIconBadge(assetName: "sf:command", size: 36)

              VStack(alignment: .leading, spacing: 3) {
                Text("意图理解与问答模型")
                  .font(.system(size: 14, weight: .semibold))
                  .foregroundStyle(.primary)
                Text("用于智能匹配、按需参数提取及未匹配时自动进入的快速问答。")
                  .font(.system(size: 12))
                  .foregroundStyle(.secondary)
                  .lineLimit(2)
              }

              Spacer(minLength: 12)

              Picker("", selection: $settings.voiceCommandModelSelection) {
                Text(followLabel)
                  .tag(VoiceCommandModelSelection.followQuickAsk)
                if !settings.quickAskServices.isEmpty {
                  Section("快速问答模型") {
                    ForEach(settings.quickAskServices) { service in
                      Text("\(service.displayTitle) · \(service.displayModelName)")
                        .tag(VoiceCommandModelSelection.quickAsk(service.id))
                    }
                  }
                }
                if !settings.textServices.isEmpty {
                  Section("文本处理模型") {
                    ForEach(settings.textServices) { service in
                      let model = service.model.trimmingCharacters(in: .whitespacesAndNewlines)
                      let label = model.isEmpty ? service.name : "\(service.name) · \(model)"
                      Text(label)
                        .tag(VoiceCommandModelSelection.text(service.id))
                    }
                  }
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .frame(maxWidth: 300, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if case .unavailable(let reason) = settings.resolvedVoiceCommandModel() {
              Divider().padding(.leading, 16)
              HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                  .font(.system(size: 12))
                  .foregroundStyle(.orange)
                Text(reason)
                  .font(.caption)
                  .foregroundStyle(.orange)
                Spacer(minLength: 0)
                if settings.voiceCommandModelSelection != .followQuickAsk {
                  Button("切回跟随") {
                    settings.voiceCommandModelSelection = .followQuickAsk
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.mini)
                }
              }
              .padding(.horizontal, 16)
              .padding(.vertical, 10)
            }
          }

          Text("默认跟随「快速问答」当前选定的模型；也可独立指定其他模型，不影响独立快速问答入口。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }
      }
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 20)
      .padding(.bottom, 36)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
    .largeToolbarTitle("模型服务")
    .onChange(of: settings) { saveSettings() }
    .onReceive(NotificationCenter.default.publisher(for: AIServiceStore.didChangeNotification)) {
      _ in
      if let loaded = try? AIServiceStore.load(), loaded != settings {
        settings = loaded
      }
    }
    .sheet(item: $editingTarget) { target in
      switch target {
      case .speech(let id):
        if let binding = speechServiceBinding(for: id) {
          SpeechServiceConfigSheet(
            service: binding,
            canRemove: settings.speechServices.count > 1,
            onRemove: {
              editingTarget = nil
              settings.removeSpeechService(id: id)
            }
          )
        }
      case .text(let id):
        if let binding = textServiceBinding(for: id) {
          TextServiceConfigSheet(
            service: binding,
            canRemove: settings.textServices.count > 1,
            onRemove: {
              editingTarget = nil
              settings.removeTextService(id: id)
            }
          )
        }
      case .quickAsk(let id):
        if let binding = quickAskServiceBinding(for: id) {
          QuickAskServiceConfigSheet(
            service: binding,
            canRemove: settings.quickAskServices.count > 1,
            onRemove: {
              editingTarget = nil
              settings.removeQuickAskService(id: id)
            }
          )
        }
      }
    }
  }

  private func sectionHeader<Accessory: View>(
    title: String,
    count: Int,
    @ViewBuilder accessory: () -> Accessory
  ) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(title)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
      Text("\(count)")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.tertiary)
      Spacer(minLength: 0)
      accessory()
    }
    .padding(.horizontal, 4)
  }

  private func serviceListCard<Content: View>(
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(spacing: 0) {
      content()
    }
    .background(
      Color(nsColor: .controlBackgroundColor),
      in: RoundedRectangle(cornerRadius: 12, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
    )
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .shadow(color: .black.opacity(0.03), radius: 3, y: 1)
  }

  private func speechSubtitle(for service: SpeechService) -> String {
    let resource = service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines)
    if resource.isEmpty {
      return "\(service.provider.title) · 未填模型资源 ID"
    }
    return "\(service.provider.title) · \(resource)"
  }

  private func textSubtitle(for service: TextModelService) -> String {
    let model = service.model.trimmingCharacters(in: .whitespacesAndNewlines)
    if model.isEmpty {
      return "\(service.provider.title) · 未填模型名称"
    }
    return "\(service.provider.title) · \(model)"
  }

  private func quickAskSubtitle(for service: QuickAskService) -> String {
    let modelText = service.displayModelName
    switch service.provider {
    case .chatGPT:
      if let auth = service.chatGPTAuth, auth.isValid {
        let searchText = service.enableWebSearch ? "联网搜索已开启" : "联网搜索已关闭"
        return "\(modelText) · \(auth.accountSummary) · \(searchText)"
      }
      return "需登录 ChatGPT 订阅账号"
    case .deepSeek:
      let searchText = service.enableWebSearch ? "联网搜索已开启" : "联网搜索已关闭"
      return "\(service.provider.title) · \(modelText) · \(searchText)"
    }
  }

  private func speechServiceBinding(for id: UUID) -> Binding<SpeechService>? {
    guard settings.speechServices.contains(where: { $0.id == id }) else { return nil }
    return Binding(
      get: {
        settings.speechServices.first { $0.id == id } ?? SpeechService(id: id)
      },
      set: { updated in
        if let index = settings.speechServices.firstIndex(where: { $0.id == id }) {
          settings.speechServices[index] = updated
        }
      }
    )
  }

  private func textServiceBinding(for id: UUID) -> Binding<TextModelService>? {
    guard settings.textServices.contains(where: { $0.id == id }) else { return nil }
    return Binding(
      get: {
        settings.textServices.first { $0.id == id } ?? TextModelService(id: id)
      },
      set: { updated in
        if let index = settings.textServices.firstIndex(where: { $0.id == id }) {
          settings.textServices[index] = updated
        }
      }
    )
  }

  private func quickAskServiceBinding(for id: UUID) -> Binding<QuickAskService>? {
    guard settings.quickAskServices.contains(where: { $0.id == id }) else { return nil }
    return Binding(
      get: {
        settings.quickAskServices.first { $0.id == id } ?? QuickAskService(id: id)
      },
      set: { updated in
        if let index = settings.quickAskServices.firstIndex(where: { $0.id == id }) {
          settings.quickAskServices[index] = updated
        }
      }
    )
  }

  private func saveSettings() {
    do {
      try AIServiceStore.save(settings)
      storageWarning = nil
    } catch {
      storageWarning = "本地配置保存失败：\(error.localizedDescription)"
    }
  }
}

struct ProviderIconBadge: View {
  let assetName: String
  var size: CGFloat = 36

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        .fill(Color(nsColor: .textBackgroundColor))
      if assetName.hasPrefix("sf:") {
        Image(systemName: String(assetName.dropFirst(3)))
          .font(.system(size: size * 0.44, weight: .medium))
          .foregroundStyle(.secondary)
      } else {
        Image(assetName)
          .resizable()
          .interpolation(.high)
          .scaledToFit()
          .padding(size * 0.17)
      }
    }
    .frame(width: size, height: size)
    .overlay(
      RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
    )
  }
}

struct ServiceListRow: View {
  let iconAssetName: String
  let title: String
  let subtitle: String
  let statusBadge: String?
  let isSelected: Bool
  let isConfigured: Bool
  let isHovered: Bool
  let onSelect: () -> Void
  let onConfigure: () -> Void

  var body: some View {
    HStack(spacing: 14) {
      ProviderIconBadge(assetName: iconAssetName, size: 36)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if isSelected && isConfigured {
            Text("当前使用")
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(Color.accentColor)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                Color.accentColor.opacity(0.12),
                in: Capsule()
              )
          } else if let statusBadge {
            Text(statusBadge)
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.orange)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                Color.orange.opacity(0.12),
                in: Capsule()
              )
          }
        }

        Text(subtitle)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 12)

      HStack(spacing: 10) {
        if !isConfigured {
          Button("配置") {
            onConfigure()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .buttonBorderShape(.capsule)
        } else if isHovered {
          Button {
            onConfigure()
          } label: {
            Label("设置", systemImage: "slider.horizontal.3")
              .font(.system(size: 12, weight: .medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .buttonBorderShape(.capsule)
          .transition(.opacity)
        }

        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 18, weight: .medium))
          .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.35))
          .help(isSelected ? "当前已启用" : "单击设为当前服务")
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(isHovered ? Color.primary.opacity(0.04) : Color.clear)
    .contentShape(Rectangle())
    .onTapGesture(count: 2) {
      onConfigure()
    }
    .onTapGesture(count: 1) {
      onSelect()
    }
    .animation(.easeOut(duration: 0.14), value: isHovered)
  }
}


