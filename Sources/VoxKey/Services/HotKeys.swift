import Carbon.HIToolbox
import SwiftUI

enum TriggerMode: String, CaseIterable, Identifiable, Codable, Sendable {
  case hybrid
  case hold
  case toggle

  var id: String { rawValue }

  var title: String {
    switch self {
    case .hybrid: "混合"
    case .hold: "按住"
    case .toggle: "切换"
    }
  }

  var summary: String {
    switch self {
    case .hybrid: "短按一次开始、再按一次结束；按住说话、松手即结束"
    case .hold: "按住快捷键开始录音，松开快捷键立即结束"
    case .toggle: "按一次开始录音，说完后再按一次结束"
    }
  }
}

struct SecondaryShortcut: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var key: String
  var mode: TriggerMode

  init(id: UUID = UUID(), key: String = "", mode: TriggerMode = .hybrid) {
    self.id = id
    self.key = key
    self.mode = mode
  }
}

enum ShortcutSlot: Hashable, Sendable {
  case primaryDictation
  case secondaryDictation(UUID)
  case action(VoiceAction)

  var voiceAction: VoiceAction {
    switch self {
    case .primaryDictation, .secondaryDictation: .dictation
    case .action(let action): action
    }
  }
}

@MainActor @Observable final class HotKeys {
  static let shared = HotKeys()
  var keys: [VoiceAction: String] = [:]
  var modes: [VoiceAction: TriggerMode] = [:]
  var secondaryDictations: [SecondaryShortcut] = []
  var editing: ShortcutSlot?
  var warning = ""

  private var refs: [ShortcutSlot: EventHotKeyRef] = [:]
  private var hotKeyIDBySlot: [ShortcutSlot: UInt32] = [:]
  private var slotByHotKeyID: [UInt32: ShortcutSlot] = [:]
  private var nextHotKeyID: UInt32 = 1

  private var downSlots: Set<ShortcutSlot> = []
  private var activeSlot: ShortcutSlot?
  private var activePressStartTime: TimeInterval?
  private var isHandsFree = false
  private let hybridPressThreshold: TimeInterval = 0.5

  private var monitor: Any?
  private var handler: EventHandlerRef?

  private static let secondaryStorageKey = "shortcut.dictation.secondary"

  private let mods: [(String, Int, NSEvent.ModifierFlags)] = [
    ("⌃", controlKey, .control), ("⌥", optionKey, .option), ("⇧", shiftKey, .shift),
    ("⌘", cmdKey, .command),
  ]
  private let names: [Int: String] = {
    var table = [
      36: "↩", 48: "⇥", 49: "空格", 51: "⌫", 115: "↖", 119: "↘", 123: "←", 124: "→", 125: "↓",
      126: "↑",
    ]
    for (n, key) in [
      122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
    ].enumerated() { table[key] = "F\(n+1)" }
    for (n, c) in Array("ASDFHGZXCV§BQWERYT123465=97-80]OU[IP LJ'K;").enumerated() where c != " " {
      table[n] = String(c)
    }
    table[50] = "`"
    table[42] = "\\"
    table[43] = ","
    table[44] = "/"
    table[45] = "N"
    table[46] = "M"
    table[47] = "."
    return table
  }()

  private init() {
    var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
    }
    let status = InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, _ in
        var id = EventHotKeyID()
        guard
          GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
            MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
          id.signature == 0x564f_584b
        else { return OSStatus(eventNotHandledErr) }
        let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
        let hotKeyID = id.id
        MainActor.assumeIsolated {
          if let slot = HotKeys.shared.slotByHotKeyID[hotKeyID] {
            HotKeys.shared.handle(slot, pressed)
          }
        }
        return noErr
      }, 2, &events, nil, &handler)
    guard status == noErr else {
      warning = "无法启动快捷键服务"
      return
    }

    let defaults = UserDefaults.standard
    for action in VoiceAction.allCases {
      if let raw = defaults.string(forKey: modeStorageKey(for: action)),
        let mode = TriggerMode(rawValue: raw)
      {
        modes[action] = mode
      } else {
        modes[action] = .hybrid
      }
      if let key = defaults.string(forKey: "shortcut." + action.rawValue), !key.isEmpty {
        let slot: ShortcutSlot = action == .dictation ? .primaryDictation : .action(action)
        set(slot, key)
      }
    }

    if let data = defaults.data(forKey: Self.secondaryStorageKey),
      let saved = try? JSONDecoder().decode([SecondaryShortcut].self, from: data)
    {
      secondaryDictations = saved
      for item in saved where !item.key.isEmpty {
        registerCarbonHotKey(for: .secondaryDictation(item.id), key: item.key, updateStorage: false)
      }
    }
  }

  private func modeStorageKey(for action: VoiceAction) -> String {
    "shortcutMode." + action.rawValue
  }

  func key(for slot: ShortcutSlot) -> String? {
    switch slot {
    case .primaryDictation:
      return keys[.dictation]
    case .secondaryDictation(let id):
      let value = secondaryDictations.first(where: { $0.id == id })?.key ?? ""
      return value.isEmpty ? nil : value
    case .action(let action):
      return keys[action]
    }
  }

  func mode(for slot: ShortcutSlot) -> TriggerMode {
    switch slot {
    case .primaryDictation:
      return modes[.dictation] ?? .hybrid
    case .secondaryDictation(let id):
      return secondaryDictations.first(where: { $0.id == id })?.mode ?? .hybrid
    case .action(let action):
      return modes[action] ?? .hybrid
    }
  }

  func setMode(_ mode: TriggerMode, for slot: ShortcutSlot) {
    resetGestureState()
    switch slot {
    case .primaryDictation:
      modes[.dictation] = mode
      UserDefaults.standard.set(mode.rawValue, forKey: modeStorageKey(for: .dictation))
    case .secondaryDictation(let id):
      guard let index = secondaryDictations.firstIndex(where: { $0.id == id }) else { return }
      secondaryDictations[index].mode = mode
      persistSecondaryDictations()
    case .action(let action):
      modes[action] = mode
      UserDefaults.standard.set(mode.rawValue, forKey: modeStorageKey(for: action))
    }
  }

  @discardableResult
  func addSecondaryDictation() -> UUID {
    let item = SecondaryShortcut(mode: .hybrid)
    secondaryDictations.append(item)
    persistSecondaryDictations()
    return item.id
  }

  func removeSecondaryDictation(_ id: UUID) {
    let slot = ShortcutSlot.secondaryDictation(id)
    if editing == slot { cancel() }
    unregisterCarbonHotKey(for: slot)
    downSlots.remove(slot)
    if activeSlot == slot { resetGestureState() }
    secondaryDictations.removeAll { $0.id == id }
    persistSecondaryDictations()
  }

  func title(for slot: ShortcutSlot) -> String {
    switch slot {
    case .primaryDictation:
      return "主快捷键"
    case .secondaryDictation(let id):
      if secondaryDictations.count > 1,
        let index = secondaryDictations.firstIndex(where: { $0.id == id })
      {
        return "辅助快捷键 \(index + 1)"
      }
      return "辅助快捷键"
    case .action(let action):
      return action.title
    }
  }

  private func persistSecondaryDictations() {
    if let data = try? JSONEncoder().encode(secondaryDictations) {
      UserDefaults.standard.set(data, forKey: Self.secondaryStorageKey)
    }
  }

  private func resetGestureState() {
    activeSlot = nil
    activePressStartTime = nil
    isHandsFree = false
  }

  private func handle(_ slot: ShortcutSlot, _ pressed: Bool) {
    let voice = Voice.shared
    let action = slot.voiceAction
    let triggerMode = mode(for: slot)
    let now = CACurrentMediaTime()

    if pressed {
      guard downSlots.insert(slot).inserted else { return }
      if let editing {
        if editing != slot { warning = "该组合已用于" + title(for: slot) }
        cancel()
        return
      }

      if voice.active == nil {
        resetGestureState()
      }

      let isCapturingCurrentAction =
        voice.active == action && (voice.recording || voice.phase == .preparingMicrophone)

      switch triggerMode {
      case .toggle:
        if voice.active == nil {
          activeSlot = slot
          activePressStartTime = nil
          isHandsFree = true
          voice.trigger(action, held: false)
        } else if isCapturingCurrentAction {
          resetGestureState()
          voice.stop()
        } else {
          NSSound.beep()
        }

      case .hold:
        if voice.active == nil {
          activeSlot = slot
          activePressStartTime = now
          isHandsFree = false
          voice.trigger(action, held: true)
        } else {
          NSSound.beep()
        }

      case .hybrid:
        if isCapturingCurrentAction && isHandsFree {
          resetGestureState()
          voice.stop()
        } else if voice.active == nil {
          activeSlot = slot
          activePressStartTime = now
          isHandsFree = false
          voice.trigger(action, held: false)
        } else if voice.active != action {
          NSSound.beep()
        }
      }
    } else {
      downSlots.remove(slot)
      guard activeSlot == slot else { return }

      let isCapturingCurrentAction =
        voice.active == action && (voice.recording || voice.phase == .preparingMicrophone)

      switch triggerMode {
      case .toggle:
        activeSlot = nil

      case .hold:
        resetGestureState()
        if isCapturingCurrentAction {
          voice.stop()
        }

      case .hybrid:
        guard let startedAt = activePressStartTime else {
          activeSlot = nil
          return
        }
        let duration = now - startedAt
        activePressStartTime = nil
        activeSlot = nil

        if isCapturingCurrentAction {
          if duration >= hybridPressThreshold {
            isHandsFree = false
            voice.stop()
          } else {
            isHandsFree = true
          }
        } else {
          isHandsFree = false
        }
      }
    }
  }

  func set(_ slot: ShortcutSlot, _ key: String) {
    cancel()
    warning = ""
    if self.key(for: slot) == (key.isEmpty ? nil : key) { return }
    registerCarbonHotKey(for: slot, key: key, updateStorage: true)
  }

  @discardableResult
  private func registerCarbonHotKey(for slot: ShortcutSlot, key: String, updateStorage: Bool) -> Bool
  {
    var ref: EventHotKeyRef?
    var assignedID: UInt32?

    if !key.isEmpty {
      if let conflictingSlot = existingSlot(using: key, excluding: slot) {
        warning = "该组合已用于" + title(for: conflictingSlot)
        return false
      }

      var suffix = key
      var mask: UInt32 = 0
      for (symbol, flag, _) in mods where suffix.hasPrefix(symbol) {
        mask |= UInt32(flag)
        suffix.removeFirst()
      }
      let hotKeyID = hotKeyIDBySlot[slot] ?? {
        let id = nextHotKeyID
        nextHotKeyID += 1
        return id
      }()
      guard let code = names.first(where: { $0.value == suffix })?.key,
        mask & UInt32(controlKey | optionKey | cmdKey) != 0
          || (suffix.hasPrefix("F") && suffix.count > 1),
        RegisterEventHotKey(
          UInt32(code), mask,
          EventHotKeyID(signature: 0x564f_584b, id: hotKeyID),
          GetApplicationEventTarget(), 0, &ref) == noErr
      else {
        warning = title(for: slot) + "的快捷键不可用或已被占用，请换一个组合"
        return false
      }
      assignedID = hotKeyID
    }

    unregisterCarbonHotKey(for: slot)
    if let ref, let assignedID {
      refs[slot] = ref
      hotKeyIDBySlot[slot] = assignedID
      slotByHotKeyID[assignedID] = slot
    }
    downSlots.remove(slot)
    if activeSlot == slot { resetGestureState() }

    if updateStorage {
      switch slot {
      case .primaryDictation:
        keys[.dictation] = key.isEmpty ? nil : key
        UserDefaults.standard.set(key, forKey: "shortcut." + VoiceAction.dictation.rawValue)
      case .secondaryDictation(let id):
        if let index = secondaryDictations.firstIndex(where: { $0.id == id }) {
          secondaryDictations[index].key = key
          persistSecondaryDictations()
        }
      case .action(let action):
        keys[action] = key.isEmpty ? nil : key
        UserDefaults.standard.set(key, forKey: "shortcut." + action.rawValue)
      }
    }
    return true
  }

  private func unregisterCarbonHotKey(for slot: ShortcutSlot) {
    if let old = refs.removeValue(forKey: slot) {
      UnregisterEventHotKey(old)
    }
    if let oldID = hotKeyIDBySlot.removeValue(forKey: slot) {
      slotByHotKeyID.removeValue(forKey: oldID)
    }
  }

  private func existingSlot(using key: String, excluding current: ShortcutSlot) -> ShortcutSlot? {
    if current != .primaryDictation, keys[.dictation] == key {
      return .primaryDictation
    }
    for item in secondaryDictations where item.key == key {
      let slot = ShortcutSlot.secondaryDictation(item.id)
      if slot != current { return slot }
    }
    for action in VoiceAction.allCases where action != .dictation {
      let slot = ShortcutSlot.action(action)
      if slot != current, keys[action] == key {
        return slot
      }
    }
    return nil
  }

  func record(_ slot: ShortcutSlot) {
    cancel()
    warning = ""
    editing = slot
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, !event.isARepeat else { return nil }
      if event.keyCode == 53 {
        cancel()
        return nil
      }
      let code = Int(event.keyCode)
      let prefix = mods.filter { event.modifierFlags.contains($0.2) }.map(\.0).joined()
      guard let name = names[code],
        event.modifierFlags.intersection([.control, .option, .command]) != []
          || (name.hasPrefix("F") && name.count > 1)
      else {
        warning = "请同时按下 ⌘、⌥ 或 ⌃，也可使用功能键"
        return nil
      }
      set(slot, prefix + name)
      return nil
    }
  }

  func cancel() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    editing = nil
  }
}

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
  private func shortcutControls(for slot: ShortcutSlot, onRemove: (() -> Void)? = nil) -> some View
  {
    let isEditing = hot.editing == slot
    let currentKey = hot.key(for: slot)

    HStack(spacing: 8) {
      Picker("", selection: modeBinding(for: slot)) {
        ForEach(TriggerMode.allCases) { mode in
          Text(mode.title).tag(mode)
        }
      }
      .labelsHidden()
      .pickerStyle(.menu)
      .fixedSize()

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
    Group {
      Section {
        LabeledContent("主快捷键") {
          shortcutControls(for: .primaryDictation)
        }

        ForEach(Array(hot.secondaryDictations.enumerated()), id: \.element.id) { index, item in
          let label =
            hot.secondaryDictations.count > 1 ? "辅助快捷键 \(index + 1)" : "辅助快捷键"
          LabeledContent(label) {
            shortcutControls(for: .secondaryDictation(item.id)) {
              hot.removeSecondaryDictation(item.id)
            }
          }
        }

        LabeledContent(hot.secondaryDictations.isEmpty ? "辅助快捷键" : "") {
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
          Text(hot.warning)
            .font(.footnote)
            .foregroundStyle(.orange)
        }
      } header: {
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
            }
            .padding(12)
            .frame(width: 260)
          }
        }
      } footer: {
        Text("混合模式支持短按开关与按住说话自动切换。按 Esc 取消录制，关闭窗口后快捷键仍然有效。")
      }

      Section("其他快捷键") {
        ForEach(otherActions) { action in
          LabeledContent(action.title) {
            shortcutControls(for: .action(action))
          }
        }
      }
    }
    .onDisappear { hot.cancel() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))
    { _ in hot.cancel() }
  }
}
