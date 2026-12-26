import AppKit
import SwiftUI
import VoxKeyKit

struct VoiceCommandsView: View {
  private let store = VoiceCommandStore.shared
  private let queue = GetNoteQueue.shared
  @State private var showingActivity = false
  @State private var showingQueue = false
  private let hotKeys = HotKeys.shared

  @State private var searchText = ""
  @State private var hoveredID: UUID?
  @State private var drawerDraft: VoiceCommand?
  @State private var isCreatingNew = false
  @State private var draftExample: (id: UUID, text: String)?
  @State private var installedApps: [InstalledAppInfo] = []
  @State private var deletingCommand: VoiceCommand?
  @State private var testTargetCommand: VoiceCommand?
  @State private var showingGlobalTestSheet = false
  @State private var showingStoreSheet = false

  private var filteredCommands: [VoiceCommand] {
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return store.commands }
    return store.commands.filter { cmd in
      cmd.name.localizedCaseInsensitiveContains(q)
        || cmd.actionType.title.localizedCaseInsensitiveContains(q)
        || cmd.aiDescription.localizedCaseInsensitiveContains(q)
        || cmd.cleanedTriggers.contains { $0.localizedCaseInsensitiveContains(q) }
    }
  }

  private var groupedCommands: [(actionType: VoiceCommandActionType, items: [VoiceCommand])] {
    VoiceCommandActionType.allCases.compactMap { actionType in
      let items = filteredCommands.filter { $0.actionType == actionType }
      return items.isEmpty ? nil : (actionType, items)
    }
  }

  @AppStorage(VoiceCommandRouting.matchingKey) private var matching = VoiceCommandRouting.current().matching
  @AppStorage(VoiceCommandRouting.answerKey) private var answer = VoiceCommandRouting.current().answer
  private var unmatchedFooterDescription: String {
    VoiceCommandRouting(matching: matching, answer: answer).summary
  }

  private var currentShortcutLabel: String {
    let key = hotKeys.key(for: .action(.voiceCommand))
    return (key?.isEmpty == false) ? key! : "未设置（可在设置 → 快捷键配置）"
  }

  private func openNewCommand(presetAction: VoiceCommandActionType = .openURL) {
    let draft = VoiceCommand(
      name: "",
      actionType: presetAction
    )
    isCreatingNew = true
    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
      drawerDraft = draft
    }
  }

  private func openExampleTemplate(_ template: VoiceCommand) {
    var draft = template
    draft.id = UUID()
    isCreatingNew = true
    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
      drawerDraft = draft
    }
  }

  private func openEditCommand(_ command: VoiceCommand) {
    isCreatingNew = false
    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
      drawerDraft = command
    }
  }

  private func changeEnabled(_ enabled: Bool, for command: VoiceCommand) {
    var draft = command
    draft.enabled = enabled
    if !VoiceCommandConfigValidator.triggerConflicts(draft, against: store.commands).isEmpty {
      openEditCommand(draft)
      return
    }
    store.setEnabled(enabled, for: command.id)
  }

  private func closeDrawer() {
    withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
      drawerDraft = nil
    }
  }

  var body: some View {
    ZStack(alignment: .trailing) {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if let warning = store.storageWarning {
            HStack(spacing: 8) {
              Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
              Text(warning)
                .font(.callout)
              Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
              RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.75)
            )
          }

          // 顶部状态条与操作栏
          HStack(alignment: .center, spacing: 8) {
            Text("语音指令")
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(.secondary)
            Text("\(store.commands.count)")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.tertiary)
              .monospacedDigit()
            InfoPopoverButton(
              "按下语音指令快捷键（当前：\(currentShortcutLabel)），说出你想执行的任务。VoxKey 先在本地匹配触发词。\(unmatchedFooterDescription)普通语音输入不会触发指令。",
              title: "语音指令说明"
            )
            Spacer(minLength: 0)

            Button("执行记录", systemImage: "clock.arrow.circlepath") { showingActivity = true }
              .buttonStyle(.bordered)
              .controlSize(.regular)

            Button {
              showingStoreSheet = true
            } label: {
              Label("指令商店", systemImage: "square.grid.2x2")
                .font(.system(size: 12.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)

            Button {
              showingGlobalTestSheet = true
            } label: {
              Label("测试匹配", systemImage: "play.circle")
                .font(.system(size: 12.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(store.commands.isEmpty)

            Button {
              openNewCommand()
            } label: {
              Label("新建指令", systemImage: "plus")
                .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
          }
          .padding(.horizontal, 4)

          if !queue.items.isEmpty || queue.warning != nil {
            Button { showingQueue = true } label: {
              HStack {
                Image(systemName: "tray.full")
                Text("得到大脑待保存笔记（\(queue.items.count)）")
                Spacer()
                if let warning = queue.warning {
                  Text(warning).foregroundStyle(.orange)
                } else if queue.items.contains(where: { $0.state == .failed || $0.state == .uncertain }) {
                  Text("有笔记需要处理").foregroundStyle(.orange)
                }
                Image(systemName: "chevron.right")
              }
              .padding(12)
              .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
          }
          if store.commands.isEmpty {
            emptyStateView
          } else if filteredCommands.isEmpty {
            ContentUnavailableView(
              "没有匹配的语音指令",
              systemImage: "magnifyingglass",
              description: Text("试试其他指令名称、触发词或动作类型。")
            )
            .padding(.vertical, 40)
          } else {
            VStack(alignment: .leading, spacing: 18) {
              ForEach(groupedCommands, id: \.actionType) { group in
                VStack(alignment: .leading, spacing: 8) {
                  HStack(spacing: 6) {
                    Image(systemName: group.actionType.symbol)
                      .font(.system(size: 11.5, weight: .semibold))
                      .foregroundStyle(.secondary)
                    Text(group.actionType.title)
                      .font(.system(size: 12.5, weight: .semibold))
                      .foregroundStyle(.secondary)
                    Text("\(group.items.count)")
                      .font(.system(size: 11.5, weight: .medium))
                      .foregroundStyle(.tertiary)
                      .monospacedDigit()
                    Spacer(minLength: 0)
                  }
                  .padding(.horizontal, 4)

                  VStack(spacing: 0) {
                    ForEach(Array(group.items.enumerated()), id: \.element.id) { index, command in
                      VoiceCommandListRow(
                        command: command,
                        isSelected: drawerDraft?.id == command.id,
                        isHovered: hoveredID == command.id,
                        enabledBinding: Binding(
                          get: { store.command(id: command.id)?.enabled ?? command.enabled },
                          set: { changeEnabled($0, for: command) }
                        ),
                        onOpen: { openEditCommand(command) }
                      )
                      .onHover { hovering in
                        if hovering {
                          hoveredID = command.id
                        } else if hoveredID == command.id {
                          hoveredID = nil
                        }
                      }
                      .contextMenu {
                        Button("编辑指令…") { openEditCommand(command) }
                        Button("测试此指令…") { testTargetCommand = command }
                        Button("复制指令") {
                          if let copy = store.duplicate(id: command.id) {
                            openEditCommand(copy)
                          }
                        }
                        Button(command.enabled ? "停用指令" : "启用指令") {
                          changeEnabled(!command.enabled, for: command)
                        }
                        Divider()
                        Button("删除指令", role: .destructive) {
                          deletingCommand = command
                        }
                      }

                      if index + 1 < group.items.count {
                        Divider().padding(.leading, 64)
                      }
                    }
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
              }
            }

            HStack(spacing: 6) {
              Image(systemName: "command")
                .font(.system(size: 11.5))
              Text("独立入口快捷键：\(currentShortcutLabel) · \(unmatchedFooterDescription)")
                .font(.caption)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .padding(.top, 2)
          }
        }
        .padding(.horizontal, PageLayout.horizontalPadding)
        .padding(.top, 20)
        .padding(.bottom, 36)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(.background)

      if let draft = drawerDraft {
        Color.black.opacity(0.06)
          .ignoresSafeArea()
          .onTapGesture { closeDrawer() }
          .transition(.opacity)

        VoiceCommandInspectorDrawer(
          initialDraft: draft,
          isNew: isCreatingNew,
          existingCommands: store.commands,
          installedApps: installedApps,
          onSave: { saved in
            if store.upsert(saved) { closeDrawer() }
          },
          onTest: { currentDraft in
            testTargetCommand = currentDraft
          },
          onDelete: isCreatingNew
            ? nil
            : {
              deletingCommand = draft
            },
          onClose: { closeDrawer() }
        )
        .id(draft.id)
        .transition(.move(edge: .trailing).combined(with: .opacity))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .largeToolbarTitle("语音指令")
    .searchable(text: $searchText, placement: .toolbar, prompt: "搜索指令或触发词")
    .task {
      if installedApps.isEmpty {
        installedApps = await InstalledAppScanner.scan()
      }
    }
    .sheet(isPresented: $showingActivity) { VoiceCommandActivityView() }
    .sheet(isPresented: $showingQueue) { GetNoteQueueView() }
    .sheet(isPresented: $showingGlobalTestSheet) {
      VoiceCommandTestSheet(commands: store.commands, focusCommand: nil)
    }
    .sheet(isPresented: $showingStoreSheet) {
      VoiceCommandStoreSheet { draft, example in
        draftExample = example.map { (draft.id, $0) }
        isCreatingNew = store.command(id: draft.id) == nil
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
          drawerDraft = draft
        }
      }
    }
    .sheet(item: $testTargetCommand) { cmd in
      VoiceCommandTestSheet(commands: store.commands, focusCommand: cmd,
        initialExample: draftExample?.id == cmd.id ? draftExample?.text : nil)
    }
    .alert(
      "删除语音指令？",
      isPresented: Binding(
        get: { deletingCommand != nil },
        set: { if !$0 { deletingCommand = nil } }
      )
    ) {
      Button("取消", role: .cancel) { deletingCommand = nil }
      Button("删除", role: .destructive) {
        if let target = deletingCommand {
          if store.remove(id: target.id), drawerDraft?.id == target.id { closeDrawer() }
        }
        deletingCommand = nil
      }
    } message: {
      if let target = deletingCommand {
        Text("确定要删除「\(target.name.isEmpty ? target.actionType.title : target.name)」吗？删除后无法撤销。")
      }
    }
  }

  private var emptyStateView: some View {
    VStack(alignment: .leading, spacing: 18) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          Image(systemName: "command.circle.fill")
            .font(.system(size: 22))
            .foregroundStyle(.orange)
          Text("用一句话触发 Mac 自动化")
            .font(.system(size: 16, weight: .bold))
          Spacer(minLength: 8)
          Button {
            showingStoreSheet = true
          } label: {
            Label(
              "逛逛指令商店（\(VoiceCommandStoreCatalog.allPresets.count) 预设）",
              systemImage: "square.grid.2x2.fill"
            )
            .font(.system(size: 12.5, weight: .semibold))
          }
          .buttonStyle(.borderedProminent)
          .tint(.orange)
          .controlSize(.regular)
        }
        Text(
          "按下 \(currentShortcutLabel) 说出指令，VoxKey 优先匹配本地触发词。\(unmatchedFooterDescription)你可以从「指令商店」一键添加常用搜索和系统命令，或点击下方示例开始："
        )
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        Color(nsColor: .controlBackgroundColor),
        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
      )

      VStack(alignment: .leading, spacing: 10) {
        Text("快速上手示例（点击编辑后保存启用）")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 4)

        let examples = VoiceCommand.starterExamples()
        LazyVGrid(
          columns: [GridItem(.adaptive(minimum: 220), spacing: 12)],
          spacing: 12
        ) {
          ForEach(examples) { example in
            Button {
              openExampleTemplate(example)
            } label: {
              VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                  ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                      .fill(Color.orange.opacity(0.14))
                      .frame(width: 32, height: 32)
                    Image(systemName: example.symbol)
                      .font(.system(size: 14, weight: .semibold))
                      .foregroundStyle(.orange)
                  }
                  VStack(alignment: .leading, spacing: 2) {
                    Text(example.name)
                      .font(.system(size: 13.5, weight: .semibold))
                      .foregroundStyle(.primary)
                    Text(example.actionType.title)
                      .font(.system(size: 11))
                      .foregroundStyle(.secondary)
                  }
                  Spacer(minLength: 0)
                  Image(systemName: "plus.circle")
                    .foregroundStyle(.secondary)
                }

                Text(example.aiDescription)
                  .font(.system(size: 11.5))
                  .foregroundStyle(.secondary)
                  .lineLimit(2)
                  .frame(maxWidth: .infinity, alignment: .leading)

                Spacer(minLength: 0)

                if !example.cleanedTriggers.isEmpty {
                  Text("触发词：" + example.cleanedTriggers.prefix(3).joined(separator: "、"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                }
              }
              .padding(14)
              .frame(maxWidth: .infinity, minHeight: 122, maxHeight: .infinity, alignment: .topLeading)
              .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                  .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
              )
              .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
          }
        }
      }
    }
  }
}

private struct VoiceCommandListRow: View {
  let command: VoiceCommand
  let isSelected: Bool
  let isHovered: Bool
  let enabledBinding: Binding<Bool>
  let onOpen: () -> Void

  var body: some View {
    HStack(spacing: 14) {
      ZStack {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .fill(
            isSelected
              ? Color.orange
              : Color(nsColor: .textBackgroundColor)
          )
        Image(systemName: command.symbol)
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(isSelected ? .white : Color.primary.opacity(0.85))
      }
      .frame(width: 36, height: 36)
      .overlay(
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .strokeBorder(
            isSelected ? Color.orange.opacity(0.5) : Color.primary.opacity(0.08),
            lineWidth: 0.75
          )
      )

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Text(command.name.isEmpty ? "未命名指令" : command.name)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(command.enabled ? .primary : .secondary)
            .lineLimit(1)

          Text(command.actionType.shortTitle)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.orange)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.orange.opacity(0.12), in: Capsule())

          if command.aiMatchingEnabled {
            Text("AI 匹配")
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.purple)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.purple.opacity(0.12), in: Capsule())
          }

          if command.hasUnknownAction {
            Text("不支持的动作")
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.red)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.red.opacity(0.12), in: Capsule())
          }
        }

        HStack(spacing: 10) {
          if !command.cleanedTriggers.isEmpty {
            Label(
              command.cleanedTriggers.prefix(4).joined(separator: "、"),
              systemImage: "text.bubble"
            )
            .lineLimit(1)
            .truncationMode(.tail)
          } else {
            Label("仅 AI 意图匹配", systemImage: "sparkles")
              .lineLimit(1)
          }

          Label(command.confirmationPolicy.shortTitle, systemImage: "checkmark.shield")
            .lineLimit(1)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
      }

      Spacer(minLength: 12)

      Toggle("启用" + command.name, isOn: enabledBinding)
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(command.hasUnknownAction)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(
      isSelected
        ? Color.orange.opacity(0.08)
        : (isHovered ? Color.primary.opacity(0.03) : Color.clear)
    )
    .contentShape(Rectangle())
    .onTapGesture {
      onOpen()
    }
  }
}

private struct VoiceCommandActivityView: View {
  @Environment(\.dismiss) private var dismiss
  private let activity = VoiceCommandActivity.shared
  private let queue = GetNoteQueue.shared
  @State private var showingQueue = false
  @State private var clearing = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("指令执行记录").font(.title2.bold())
        Spacer()
        Button("待保存笔记（\(queue.items.count)）", systemImage: "tray") { showingQueue = true }
      }
      Text("仅在本机保留最近 100 次执行的时间、指令名称、来源和状态。预览不计入记录。")
        .font(.callout).foregroundStyle(.secondary)
      if let warning = activity.warning { Text(warning).foregroundStyle(.orange) }
      if activity.entries.isEmpty {
        ContentUnavailableView("暂无执行记录", systemImage: "clock")
      } else {
        List(activity.entries) { entry in
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text(entry.name).font(.headline).lineLimit(1)
              Text(entry.date.formatted(date: .numeric, time: .standard) + " · " + entry.source)
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(entry.status).font(.callout.weight(.medium))
              .foregroundStyle(entry.status.contains("失败") ? Color.red : Color.primary)
          }.padding(.vertical, 4)
        }
      }
      HStack {
        Button("清空记录", role: .destructive) { clearing = true }
          .disabled(activity.entries.isEmpty && activity.warning == nil)
        Spacer()
        Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
      }
    }
    .padding(20)
    .frame(width: 570, height: 460)
    .sheet(isPresented: $showingQueue) { GetNoteQueueView() }
    .alert("清空本机指令执行记录？", isPresented: $clearing) {
      Button("取消", role: .cancel) {}
      Button("清空", role: .destructive) { activity.clear() }
    } message: {
      Text("记录清空后无法恢复。待保存笔记和听写历史会保留。")
    }
  }
}
