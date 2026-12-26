import SwiftUI

struct ShortcutsSettingsSections: View {
  let hot = HotKeys.shared
  @State private var showModeInfo = false

  private var otherActions: [VoiceAction] {
    VoiceAction.allCases.filter { $0 != .dictation }
  }

  private func modeBinding(for slot: ShortcutSlot) -> Binding<TriggerMode> {
    Binding(
      get: { hot.mode(for: slot) },
      set: { hot.setMode($0, for: slot) }
    )
  }

  @ViewBuilder
  private func shortcutControls(
    for slot: ShortcutSlot,
    showModePicker: Bool = true,
    onRemove: (() -> Void)? = nil
  ) -> some View {
    let isEditing = hot.editing == slot
    let currentKey = hot.key(for: slot)

    HStack(spacing: 8) {
      if showModePicker {
        Picker("", selection: modeBinding(for: slot)) {
          ForEach(TriggerMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
      }

      Button {
        if isEditing {
          hot.cancel()
        } else {
          hot.record(slot)
        }
      } label: {
        Text(isEditing ? "按下组合键…" : currentKey ?? "设置快捷键")
          .font(.system(size: 12, weight: currentKey != nil && !isEditing ? .semibold : .regular))
          .padding(.horizontal, 10)
          .padding(.vertical, 4)
          .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .fill(
                isEditing
                  ? Color.accentColor.opacity(0.18)
                  : (currentKey != nil ? Color.primary.opacity(0.85) : Color.primary.opacity(0.08))
              )
          )
          .foregroundStyle(
            isEditing
              ? Color.accentColor
              : (currentKey != nil ? Color(nsColor: .windowBackgroundColor) : Color.primary)
          )
      }
      .buttonStyle(.plain)

      if let onRemove {
        Button {
          withAnimation { onRemove() }
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("删除辅助快捷键")
      } else if currentKey != nil {
        Button {
          hot.set(slot, "")
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("清除快捷键")
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 24) {
      SettingsCard {
        HStack(spacing: 5) {
          Text("快捷键")
          Button {
            showModeInfo.toggle()
          } label: {
            Image(systemName: "info.circle")
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .popover(isPresented: $showModeInfo, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 8) {
              ForEach(TriggerMode.allCases) { mode in
                VStack(alignment: .leading, spacing: 2) {
                  Text(mode.title)
                    .font(.headline)
                  Text(mode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              Divider()
              Text("按 Esc 取消录制，关闭窗口后快捷键仍然有效。")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(width: 260)
          }
        }
      } content: {
        SettingsRow("主快捷键") {
          shortcutControls(for: .primaryDictation)
        }

        ForEach(Array(hot.secondaryDictations.enumerated()), id: \.element.id) { index, item in
          let label =
            hot.secondaryDictations.count > 1 ? "辅助快捷键 \(index + 1)" : "辅助快捷键"
          Divider().padding(.leading, 16)
          SettingsRow(label) {
            shortcutControls(for: .secondaryDictation(item.id)) {
              hot.removeSecondaryDictation(item.id)
            }
          }
        }

        Divider().padding(.leading, 16)
        SettingsRow(hot.secondaryDictations.isEmpty ? "辅助快捷键" : "") {
          Button {
            withAnimation {
              let id = hot.addSecondaryDictation()
              hot.record(.secondaryDictation(id))
            }
          } label: {
            Label("添加", systemImage: "plus")
              .font(.system(size: 12, weight: .medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        if !hot.warning.isEmpty {
          Divider().padding(.leading, 16)
          Text(hot.warning)
            .font(.footnote)
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
      }

      SettingsCard("其他快捷键") {
        ForEach(Array(otherActions.enumerated()), id: \.element.id) { index, action in
          SettingsRow(action.title) {
            shortcutControls(for: .action(action))
          }
          Divider().padding(.leading, 16)
        }
        SettingsRow {
          HStack(spacing: 5) {
            Text("重贴上次结果")
            InfoPopoverButton(
              "将最近一次听写或改写的结果直接重新输入到当前光标处（不重新录音或调用模型）。",
              title: "重贴上次结果"
            )
          }
        } control: {
          shortcutControls(for: .reinsertLast, showModePicker: false)
        }
      }
    }
    .onDisappear { hot.cancel() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))
    { _ in hot.cancel() }
  }
}
