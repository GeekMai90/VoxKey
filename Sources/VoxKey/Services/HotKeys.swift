import Carbon.HIToolbox
import SwiftUI
import VoxKeyKit

@MainActor @Observable final class HotKeys {
  static let shared = HotKeys()
  var keys: [VoiceAction: String] = [:]
  var modes: [VoiceAction: TriggerMode] = [:]
  var secondaryDictations: [SecondaryShortcut] = []
  var modeShortcuts: [UUID: String] = [:]
  var modeTriggerModes: [UUID: TriggerMode] = [:]
  var modeNames: [UUID: String] = [:]
  var reinsertLastKey: String?
  var editing: ShortcutSlot?
  var warning = ""

  private struct FnComboBinding: Equatable {
    /// `nil` 表示 Fn + 修饰键组合（如 Fn⇧）；非 `nil` 表示 Fn + 指定按键组合。
    let keyCode: Int64?
    let extraModifiers: CGEventFlags
  }

  private enum TapMode: Equatable {
    case listenOnlyModifiers
    case activeFnCombo
  }

  private static let signature: OSType = 0x564f_584b
  private static let escapeHotKeyID: UInt32 = UInt32.max
  private static let confirmReturnHotKeyID: UInt32 = UInt32.max - 1
  private static let confirmEnterHotKeyID: UInt32 = UInt32.max - 2
  private static let globeKeyCode: Int64 = 179
  private static let holdMinDuration: TimeInterval = 0.20
  private static let doubleTapWindow: TimeInterval = 0.35
  private static let doubleTapMaxHold: TimeInterval = 0.40

  private var refs: [ShortcutSlot: EventHotKeyRef] = [:]
  private var hotKeyIDBySlot: [ShortcutSlot: UInt32] = [:]
  private var slotByHotKeyID: [UInt32: ShortcutSlot] = [:]
  private var nextHotKeyID: UInt32 = 1

  private var escapeHotKeyRef: EventHotKeyRef?
  private var escapeHandler: (() -> Void)?
  private var confirmReturnHotKeyRef: EventHotKeyRef?
  private var confirmEnterHotKeyRef: EventHotKeyRef?
  private var confirmHandler: (() -> Void)?

  private var singleModifierBindings: [ShortcutSlot: SingleModifierKey] = [:]
  private var fnComboBindings: [ShortcutSlot: FnComboBinding] = [:]
  private var activeFnComboSlots: Set<ShortcutSlot> = []
  private var pressedSingleModifiers: Set<SingleModifierKey> = []
  private var chordedSingleModifiers: Set<SingleModifierKey> = []

  private var eventTap: CFMachPort?
  private var eventTapMode: TapMode?
  private var tapRunLoopSource: CFRunLoopSource?
  private var tapWatchdog: Timer?
  private var tapFailures = 0
  private var tapRetryAfter: Date?
  private var fallbackGlobalMonitor: Any?
  private var fallbackLocalMonitor: Any?
  private var fallbackPollTimer: Timer?
  private var chordGlobalMonitor: Any?
  private var chordLocalMonitor: Any?

  private var isFnPhysicallyDown = false
  private var recordPendingModifier: SingleModifierKey?
  private var recordModifierChorded = false
  private var fnRecordPendingMods: CGEventFlags = []
  private var pendingSoloFnSlot: ShortcutSlot?
  private var pendingSoloFnTask: Task<Void, Never>?
  private var localFlagsMonitor: Any?

  private var downSlots: Set<ShortcutSlot> = []
  private var activeSlot: ShortcutSlot?
  private var activePressStartTime: TimeInterval?
  private var isHandsFree = false
  private let hybridPressThreshold: TimeInterval = 0.5
  private var doubleTapLastRelease: [ShortcutSlot: TimeInterval] = [:]
  private var doubleTapSecondPressSlots: Set<ShortcutSlot> = []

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
          id.signature == HotKeys.signature
        else { return OSStatus(eventNotHandledErr) }
        let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
        let hotKeyID = id.id
        MainActor.assumeIsolated {
          if hotKeyID == HotKeys.escapeHotKeyID {
            if pressed {
              HotKeys.shared.escapeHandler?()
            }
            return
          }
          if hotKeyID == HotKeys.confirmReturnHotKeyID || hotKeyID == HotKeys.confirmEnterHotKeyID {
            if pressed {
              HotKeys.shared.confirmHandler?()
            }
            return
          }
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
        registerHotKey(for: slot, key: key, updateStorage: false)
        keys[action] = key
      }
    }

    if let savedReinsert = defaults.string(forKey: "shortcut.reinsertLast"), !savedReinsert.isEmpty
    {
      registerHotKey(for: .reinsertLast, key: savedReinsert, updateStorage: false)
      reinsertLastKey = savedReinsert
    }

    if let data = defaults.data(forKey: Self.secondaryStorageKey),
      let saved = try? JSONDecoder().decode([SecondaryShortcut].self, from: data)
    {
      secondaryDictations = saved
      for item in saved where !item.key.isEmpty {
        registerHotKey(for: .secondaryDictation(item.id), key: item.key, updateStorage: false)
      }
    }

    // 先完整加载全部已有绑定（主键、辅助听写键、模式专用键、动作键和重贴键），再执行一次性迁移。
    syncModeShortcuts()
    applyVoiceCommandShortcutMigration(defaults: defaults)

    NotificationCenter.default.addObserver(
      forName: ModeStoreModel.didChangeNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        HotKeys.shared.syncModeShortcuts()
      }
    }

    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        HotKeys.shared.ensureModifierMonitoringIfNeeded()
      }
    }
  }

  /// 会话期间临时用 Carbon 注册 Esc，真正吞掉按键不穿透给前台应用；结束后立刻注销。
  func setEscapeInterceptActive(_ active: Bool, onEscape: (() -> Void)? = nil) {
    if active {
      escapeHandler = onEscape
      guard escapeHotKeyRef == nil else { return }
      let id = EventHotKeyID(signature: Self.signature, id: Self.escapeHotKeyID)
      RegisterEventHotKey(
        UInt32(kVK_Escape),
        0,
        id,
        GetApplicationEventTarget(),
        0,
        &escapeHotKeyRef
      )
    } else {
      escapeHandler = nil
      if let ref = escapeHotKeyRef {
        UnregisterEventHotKey(ref)
        escapeHotKeyRef = nil
      }
    }
  }

  /// 语音指令等待确认期间临时拦截回车键，在不抢占前台应用焦点的前提下支持按回车确认执行。
  func setConfirmReturnInterceptActive(_ active: Bool, onConfirm: (() -> Void)? = nil) {
    if active {
      confirmHandler = onConfirm
      if confirmReturnHotKeyRef == nil {
        let id = EventHotKeyID(signature: Self.signature, id: Self.confirmReturnHotKeyID)
        RegisterEventHotKey(
          UInt32(kVK_Return),
          0,
          id,
          GetApplicationEventTarget(),
          0,
          &confirmReturnHotKeyRef
        )
      }
      if confirmEnterHotKeyRef == nil {
        let id = EventHotKeyID(signature: Self.signature, id: Self.confirmEnterHotKeyID)
        RegisterEventHotKey(
          UInt32(kVK_ANSI_KeypadEnter),
          0,
          id,
          GetApplicationEventTarget(),
          0,
          &confirmEnterHotKeyRef
        )
      }
    } else {
      confirmHandler = nil
      if let ref = confirmReturnHotKeyRef {
        UnregisterEventHotKey(ref)
        confirmReturnHotKeyRef = nil
      }
      if let ref = confirmEnterHotKeyRef {
        UnregisterEventHotKey(ref)
        confirmEnterHotKeyRef = nil
      }
    }
  }

  /// 返回当前 VoxKey 已注册的所有快捷键字符串集合，供「模拟快捷键」动作防循环递归检测使用。
  var allRegisteredShortcutStrings: Set<String> {
    var result: Set<String> = []
    for value in keys.values where !value.isEmpty { result.insert(value) }
    for item in secondaryDictations where !item.key.isEmpty { result.insert(item.key) }
    for value in modeShortcuts.values where !value.isEmpty { result.insert(value) }
    if let reinsertLastKey, !reinsertLastKey.isEmpty { result.insert(reinsertLastKey) }
    return result
  }

  private func applyVoiceCommandShortcutMigration(defaults: UserDefaults) {
    let migrationDone = defaults.bool(forKey: VoiceCommandShortcutMigration.migrationFlagKey)
    guard !migrationDone else { return }

    let editStorageKey = "shortcut." + VoiceAction.editSelection.rawValue
    let cmdStorageKey = "shortcut." + VoiceAction.voiceCommand.rawValue
    let storedEdit = defaults.object(forKey: editStorageKey) as? String
    let storedCmd = defaults.object(forKey: cmdStorageKey) as? String

    var otherOccupied: Set<String> = []
    for (action, key) in keys
    where action != .editSelection && action != .voiceCommand && !key.isEmpty {
      otherOccupied.insert(key)
    }
    for item in secondaryDictations where !item.key.isEmpty {
      otherOccupied.insert(item.key)
    }
    for key in modeShortcuts.values where !key.isEmpty {
      otherOccupied.insert(key)
    }
    if let reinsertLastKey, !reinsertLastKey.isEmpty {
      otherOccupied.insert(reinsertLastKey)
    }

    let plan = VoiceCommandShortcutMigration.evaluate(
      VoiceCommandShortcutMigration.State(
        editSelectionKey: storedEdit,
        voiceCommandKey: storedCmd,
        otherOccupiedKeys: otherOccupied,
        migrationCompleted: false
      )
    )

    var allSucceeded = true
    if let newEdit = plan.newEditSelectionKey {
      if !registerHotKey(for: .action(.editSelection), key: newEdit, updateStorage: true) {
        allSucceeded = false
      }
    }
    if let newCmd = plan.newVoiceCommandKey {
      if !registerHotKey(for: .action(.voiceCommand), key: newCmd, updateStorage: true) {
        allSucceeded = false
      }
    }
    if let conflict = plan.conflictWarning, !conflict.isEmpty {
      warning = conflict
    }
    if plan.shouldMarkCompleted && allSucceeded {
      defaults.set(true, forKey: VoiceCommandShortcutMigration.migrationFlagKey)
    }
  }

  func syncModeShortcuts(from store: ModeStoreModel = ModeStoreModel.load()) {
    let validIDs = Set(store.modes.map(\.id))
    let existingModeIDs = Set(modeShortcuts.keys).union(modeTriggerModes.keys).union(modeNames.keys)
    for removedID in existingModeIDs where !validIDs.contains(removedID) {
      let slot = ShortcutSlot.mode(removedID)
      if editing == slot { cancel() }
      unregisterHotKey(for: slot)
      downSlots.remove(slot)
      if activeSlot == slot { resetGestureState() }
      modeShortcuts.removeValue(forKey: removedID)
      modeTriggerModes.removeValue(forKey: removedID)
      modeNames.removeValue(forKey: removedID)
    }

    for mode in store.modes {
      modeNames[mode.id] = mode.name.isEmpty ? "未命名模式" : mode.name
      modeTriggerModes[mode.id] = mode.shortcutTriggerMode
      let trimmed = mode.shortcut.trimmingCharacters(in: .whitespacesAndNewlines)
      let current = modeShortcuts[mode.id] ?? ""
      if trimmed != current {
        modeShortcuts[mode.id] = trimmed.isEmpty ? nil : trimmed
        registerHotKey(for: .mode(mode.id), key: trimmed, updateStorage: false)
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
    case .mode(let id):
      let value = modeShortcuts[id] ?? ""
      return value.isEmpty ? nil : value
    case .action(let action):
      return keys[action]
    case .reinsertLast:
      return reinsertLastKey
    }
  }

  func mode(for slot: ShortcutSlot) -> TriggerMode {
    switch slot {
    case .primaryDictation:
      return modes[.dictation] ?? .hybrid
    case .secondaryDictation(let id):
      return secondaryDictations.first(where: { $0.id == id })?.mode ?? .hybrid
    case .mode(let id):
      return modeTriggerModes[id] ?? .hybrid
    case .action(let action):
      return modes[action] ?? .hybrid
    case .reinsertLast:
      return .toggle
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
    case .mode(let id):
      modeTriggerModes[id] = mode
      var store = ModeStoreModel.load()
      if let index = store.modes.firstIndex(where: { $0.id == id }) {
        store.modes[index].shortcutTriggerMode = mode
        store.save()
      }
    case .action(let action):
      modes[action] = mode
      UserDefaults.standard.set(mode.rawValue, forKey: modeStorageKey(for: action))
    case .reinsertLast:
      break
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
    unregisterHotKey(for: slot)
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
    case .mode(let id):
      return "模式“\(modeNames[id] ?? "未命名模式")”"
    case .action(let action):
      return action.title
    case .reinsertLast:
      return "重贴上次结果"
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

  private func isSingleModifierSlot(_ slot: ShortcutSlot) -> Bool {
    singleModifierBindings[slot] != nil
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

      if slot == .reinsertLast {
        if !isSingleModifierSlot(slot) {
          voice.reinsertLastResult()
        }
        return
      }

      if !voice.isCapturingOrProcessing {
        resetGestureState()
      }

      let isCapturingFollowUp =
        voice.isAskFollowUpRecording
        && (slot == .action(.ask) || slot == .primaryDictation
          || (action == .dictation && slot.forcedModeID == nil))
      let isCapturingCurrentAction =
        (voice.active == action && (voice.recording || voice.phase == .preparingMicrophone))
        || isCapturingFollowUp
      // 免提录音期间（如 Fn+空格 启动快速问答、Fn+Shift 启动翻译、或快速问答追问），轻按主听写键（如 Fn）也可直接结束并开始处理。
      let canPrimaryStopHandsFree =
        slot == .primaryDictation && isHandsFree
        && ((voice.active != nil && (voice.recording || voice.phase == .preparingMicrophone))
          || voice.isAskFollowUpRecording)

      switch triggerMode {
      case .toggle:
        // 单修饰键在切换模式下改由松开时触发，避免按 ⌥A 组合键时误启录音。
        if isSingleModifierSlot(slot) {
          activeSlot = slot
          activePressStartTime = now
        } else if !voice.isCapturingOrProcessing {
          activeSlot = slot
          activePressStartTime = nil
          isHandsFree = true
          voice.trigger(action, held: false, forcedModeID: slot.forcedModeID)
        } else if isCapturingCurrentAction || canPrimaryStopHandsFree {
          resetGestureState()
          voice.stop()
        } else {
          NSSound.beep()
        }

      case .hold:
        if canPrimaryStopHandsFree {
          resetGestureState()
          voice.stop()
        } else if !voice.isCapturingOrProcessing {
          activeSlot = slot
          activePressStartTime = now
          isHandsFree = false
          voice.trigger(action, held: true, forcedModeID: slot.forcedModeID)
        } else {
          NSSound.beep()
        }

      case .hybrid:
        if (isCapturingCurrentAction && isHandsFree) || canPrimaryStopHandsFree {
          resetGestureState()
          voice.stop()
        } else if !voice.isCapturingOrProcessing {
          activeSlot = slot
          activePressStartTime = now
          isHandsFree = false
          voice.trigger(action, held: false, forcedModeID: slot.forcedModeID)
        } else if !isCapturingCurrentAction {
          NSSound.beep()
        }

      case .doubleTap:
        if isCapturingCurrentAction || canPrimaryStopHandsFree {
          doubleTapLastRelease.removeValue(forKey: slot)
          doubleTapSecondPressSlots.remove(slot)
          resetGestureState()
          voice.stop()
        } else if !voice.isCapturingOrProcessing {
          activeSlot = slot
          activePressStartTime = now
          if let lastRelease = doubleTapLastRelease[slot],
            now - lastRelease <= Self.doubleTapWindow
          {
            doubleTapSecondPressSlots.insert(slot)
          } else {
            doubleTapSecondPressSlots.remove(slot)
          }
        } else {
          NSSound.beep()
        }
      }
    } else {
      downSlots.remove(slot)
      if slot == .reinsertLast {
        if isSingleModifierSlot(slot) {
          voice.reinsertLastResult()
        }
        return
      }
      guard activeSlot == slot else { return }

      let isCapturingFollowUp =
        voice.isAskFollowUpRecording
        && (slot == .action(.ask) || slot == .primaryDictation
          || (action == .dictation && slot.forcedModeID == nil))
      let isCapturingCurrentAction =
        (voice.active == action && (voice.recording || voice.phase == .preparingMicrophone))
        || isCapturingFollowUp
      let canPrimaryStopHandsFree =
        slot == .primaryDictation && isHandsFree
        && ((voice.active != nil && (voice.recording || voice.phase == .preparingMicrophone))
          || voice.isAskFollowUpRecording)

      switch triggerMode {
      case .toggle:
        activeSlot = nil
        activePressStartTime = nil
        if isSingleModifierSlot(slot) {
          if !voice.isCapturingOrProcessing {
            isHandsFree = true
            voice.trigger(action, held: false, forcedModeID: slot.forcedModeID)
          } else if isCapturingCurrentAction || canPrimaryStopHandsFree {
            resetGestureState()
            voice.stop()
          } else {
            NSSound.beep()
          }
        }

      case .hold:
        let held = activePressStartTime.map { now - $0 } ?? Self.holdMinDuration
        resetGestureState()
        if isCapturingCurrentAction {
          if held < Self.holdMinDuration {
            // 按住模式短于 200ms 视为误触，仅丢弃仍在录音的会话。
            voice.discardIfListening()
          } else {
            voice.stop()
          }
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

      case .doubleTap:
        let held = activePressStartTime.map { now - $0 } ?? 0
        activePressStartTime = nil
        activeSlot = nil
        guard !voice.isCapturingOrProcessing else {
          doubleTapSecondPressSlots.remove(slot)
          return
        }
        let isSecond = doubleTapSecondPressSlots.remove(slot) != nil
        if isSecond && held <= Self.doubleTapMaxHold {
          doubleTapLastRelease.removeValue(forKey: slot)
          isHandsFree = true
          voice.trigger(action, held: false, forcedModeID: slot.forcedModeID)
        } else if held <= Self.doubleTapMaxHold {
          doubleTapLastRelease[slot] = now
        } else {
          doubleTapLastRelease.removeValue(forKey: slot)
        }
      }
    }
  }

  func set(_ slot: ShortcutSlot, _ key: String) {
    cancel()
    warning = ""
    if self.key(for: slot) == (key.isEmpty ? nil : key) { return }
    registerHotKey(for: slot, key: key, updateStorage: true)
  }

  private enum ParsedShortcut {
    case singleModifier(SingleModifierKey)
    case fnCombo(keyCode: Int64?, extraModifiers: CGEventFlags)
    case carbonCombo(keyCode: Int, carbonMask: UInt32, suffix: String)
  }

  private func parseKeyString(_ key: String) -> ParsedShortcut? {
    if let single = SingleModifierKey(rawValue: key) {
      return .singleModifier(single)
    }
    var suffix = key
    var hasFn = false
    if suffix.hasPrefix("Fn") {
      hasFn = true
      suffix.removeFirst(2)
    }
    var mask: UInt32 = 0
    var cgMods: CGEventFlags = []
    for (symbol, flag, nsFlag) in mods where suffix.hasPrefix(symbol) {
      mask |= UInt32(flag)
      if nsFlag == .control { cgMods.insert(.maskControl) }
      if nsFlag == .option { cgMods.insert(.maskAlternate) }
      if nsFlag == .shift { cgMods.insert(.maskShift) }
      if nsFlag == .command { cgMods.insert(.maskCommand) }
      suffix.removeFirst()
    }
    if hasFn {
      if suffix.isEmpty {
        return cgMods.isEmpty ? .singleModifier(.fn) : .fnCombo(keyCode: nil, extraModifiers: cgMods)
      }
      guard let code = names.first(where: { $0.value == suffix })?.key else { return nil }
      return .fnCombo(keyCode: Int64(code), extraModifiers: cgMods)
    }
    guard let code = names.first(where: { $0.value == suffix })?.key else { return nil }
    return .carbonCombo(keyCode: code, carbonMask: mask, suffix: suffix)
  }

  @discardableResult
  private func registerHotKey(for slot: ShortcutSlot, key: String, updateStorage: Bool) -> Bool {
    var ref: EventHotKeyRef?
    var assignedID: UInt32?
    var newSingleModifier: SingleModifierKey?
    var newFnCombo: FnComboBinding?

    if !key.isEmpty {
      if let conflictingSlot = existingSlot(using: key, excluding: slot) {
        warning = "该组合已用于" + title(for: conflictingSlot)
        return false
      }

      guard let parsed = parseKeyString(key) else {
        warning = title(for: slot) + "的快捷键不可用或已被占用，请换一个组合"
        return false
      }

      switch parsed {
      case .singleModifier(let modifier):
        newSingleModifier = modifier
      case .fnCombo(let keyCode, let extraModifiers):
        newFnCombo = FnComboBinding(keyCode: keyCode, extraModifiers: extraModifiers)
      case .carbonCombo(let code, let carbonMask, let suffix):
        let hotKeyID = hotKeyIDBySlot[slot] ?? {
          let id = nextHotKeyID
          nextHotKeyID += 1
          return id
        }()
        guard
          carbonMask & UInt32(controlKey | optionKey | cmdKey) != 0
            || (suffix.hasPrefix("F") && suffix.count > 1),
          RegisterEventHotKey(
            UInt32(code), carbonMask,
            EventHotKeyID(signature: Self.signature, id: hotKeyID),
            GetApplicationEventTarget(), 0, &ref) == noErr
        else {
          warning = title(for: slot) + "的快捷键不可用或已被占用，请换一个组合"
          return false
        }
        assignedID = hotKeyID
      }
    }

    unregisterHotKey(for: slot)
    if let newSingleModifier {
      singleModifierBindings[slot] = newSingleModifier
      ensureModifierMonitoringIfNeeded()
    } else if let newFnCombo {
      fnComboBindings[slot] = newFnCombo
      ensureModifierMonitoringIfNeeded()
    } else if let ref, let assignedID {
      refs[slot] = ref
      hotKeyIDBySlot[slot] = assignedID
      slotByHotKeyID[assignedID] = slot
    }
    downSlots.remove(slot)
    doubleTapLastRelease.removeValue(forKey: slot)
    doubleTapSecondPressSlots.remove(slot)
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
      case .mode(let id):
        modeShortcuts[id] = key.isEmpty ? nil : key
        var store = ModeStoreModel.load()
        if let index = store.modes.firstIndex(where: { $0.id == id }) {
          store.modes[index].shortcut = key
          store.save()
        }
      case .action(let action):
        keys[action] = key.isEmpty ? nil : key
        UserDefaults.standard.set(key, forKey: "shortcut." + action.rawValue)
      case .reinsertLast:
        reinsertLastKey = key.isEmpty ? nil : key
        UserDefaults.standard.set(key, forKey: "shortcut.reinsertLast")
      }
    }
    return true
  }

  private func unregisterHotKey(for slot: ShortcutSlot) {
    if let old = refs.removeValue(forKey: slot) {
      UnregisterEventHotKey(old)
    }
    if let oldID = hotKeyIDBySlot.removeValue(forKey: slot) {
      slotByHotKeyID.removeValue(forKey: oldID)
    }
    singleModifierBindings.removeValue(forKey: slot)
    fnComboBindings.removeValue(forKey: slot)
    activeFnComboSlots.remove(slot)
    ensureModifierMonitoringIfNeeded()
  }

  // MARK: - Modifier & Fn Monitoring (CGEventTap + NSEvent Fallback)

  private var needsModifierMonitoring: Bool {
    !singleModifierBindings.isEmpty || !fnComboBindings.isEmpty || editing != nil
  }

  private var desiredTapMode: TapMode {
    (!fnComboBindings.isEmpty || editing != nil) ? .activeFnCombo : .listenOnlyModifiers
  }

  private func ensureModifierMonitoringIfNeeded() {
    guard needsModifierMonitoring else {
      stopAllModifierMonitoring()
      return
    }

    let wantedMode = desiredTapMode
    if let tap = eventTap {
      if eventTapMode == wantedMode {
        CGEvent.tapEnable(tap: tap, enable: true)
        return
      }
      destroyEventTap()
      stopChordMonitors()
    }

    // 仅在辅助功能已授权且未处于 Tap 失败退避期时创建 CGEventTap；
    // macOS 26 在未授权时可能返回非空但永远收不到事件的 listenOnly Tap，因此必须先判断权限。
    if AXIsProcessTrusted(), tapRetryAfter.map({ Date() >= $0 }) ?? true {
      if startEventTap(mode: wantedMode) {
        stopFallbackMonitors()
        if wantedMode == .listenOnlyModifiers {
          startChordMonitors()
        } else {
          stopChordMonitors()
        }
        return
      }
    }

    // 降级到 NSEvent 全局/本地监听（仅需辅助功能，不与 Tap 同时运行避免乱序重复）。
    destroyEventTap()
    stopChordMonitors()
    startFallbackMonitors()
  }

  private func stopAllModifierMonitoring() {
    destroyEventTap()
    stopChordMonitors()
    stopFallbackMonitors()
    activeFnComboSlots.removeAll()
    pressedSingleModifiers.removeAll()
    chordedSingleModifiers.removeAll()
    cancelPendingSoloFn()
    isFnPhysicallyDown = false
    tapFailures = 0
    tapRetryAfter = nil
  }

  @discardableResult
  private func startEventTap(mode: TapMode) -> Bool {
    let mask: CGEventMask
    let options: CGEventTapOptions
    let location: CGEventTapLocation
    switch mode {
    case .listenOnlyModifiers:
      mask = 1 << CGEventType.flagsChanged.rawValue
      options = .listenOnly
      location = .cgSessionEventTap
    case .activeFnCombo:
      mask =
        (1 << CGEventType.keyDown.rawValue)
        | (1 << CGEventType.keyUp.rawValue)
        | (1 << CGEventType.flagsChanged.rawValue)
      options = .defaultTap
      location = .cghidEventTap
    }

    let callback: CGEventTapCallBack = { _, type, event, _ in
      if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated {
          HotKeys.shared.handleTapDisabled()
        }
        return Unmanaged.passUnretained(event)
      }
      let handled = MainActor.assumeIsolated {
        HotKeys.shared.handleTapEvent(type: type, event: event)
      }
      return handled ? nil : Unmanaged.passUnretained(event)
    }

    let createdTap =
      CGEvent.tapCreate(
        tap: location,
        place: .headInsertEventTap,
        options: options,
        eventsOfInterest: mask,
        callback: callback,
        userInfo: nil
      )
      ?? (location == .cghidEventTap
        ? CGEvent.tapCreate(
          tap: .cgSessionEventTap,
          place: .headInsertEventTap,
          options: options,
          eventsOfInterest: mask,
          callback: callback,
          userInfo: nil
        )
        : nil)

    guard let tap = createdTap else {
      if !fnComboBindings.isEmpty || !singleModifierBindings.isEmpty {
        warning = "使用单修饰键或 Fn 组合快捷键需要在系统设置中允许 VoxKey 辅助功能权限"
      }
      return false
    }

    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    eventTap = tap
    eventTapMode = mode
    tapRunLoopSource = source
    startTapWatchdog()
    return true
  }

  private func handleTapDisabled() {
    pressedSingleModifiers.removeAll()
    chordedSingleModifiers.removeAll()
    downSlots.removeAll()
    activeFnComboSlots.removeAll()
    isFnPhysicallyDown = false
    if let tap = eventTap {
      CGEvent.tapEnable(tap: tap, enable: true)
    }
  }

  private func destroyEventTap() {
    tapWatchdog?.invalidate()
    tapWatchdog = nil
    if let tap = eventTap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
    }
    if let source = tapRunLoopSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
      tapRunLoopSource = nil
    }
    eventTap = nil
    eventTapMode = nil
  }

  private func startTapWatchdog() {
    tapWatchdog?.invalidate()
    tapWatchdog = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.checkTapHealth()
      }
    }
  }

  private func checkTapHealth() {
    guard let tap = eventTap else { return }
    if CGEvent.tapIsEnabled(tap: tap) {
      tapFailures = 0
      return
    }
    // macOS 在安全输入（密码框 / 终端安全键盘输入）期间会静默禁用键盘 Tap，离开后不会主动通知恢复。
    guard !IsSecureEventInputEnabled() else { return }
    pressedSingleModifiers.removeAll()
    chordedSingleModifiers.removeAll()
    downSlots.removeAll()
    activeFnComboSlots.removeAll()
    isFnPhysicallyDown = false

    CGEvent.tapEnable(tap: tap, enable: true)
    if CGEvent.tapIsEnabled(tap: tap) {
      tapFailures = 0
      return
    }

    tapFailures += 1
    let currentMode = eventTapMode ?? desiredTapMode
    if tapFailures < 3 {
      destroyEventTap()
      _ = startEventTap(mode: currentMode)
      return
    }

    // 连续 3 次拉起失败（常见于旧签名残留的 Input Monitoring 冲突），降级到 NSEvent 监听并在 60 秒后重试。
    tapFailures = 0
    tapRetryAfter = Date().addingTimeInterval(60)
    destroyEventTap()
    stopChordMonitors()
    startFallbackMonitors()
  }

  private func startChordMonitors() {
    stopChordMonitors()
    chordGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
      MainActor.assumeIsolated {
        self?.handleChordKeyDown(keyCode: Int64(event.keyCode))
      }
    }
    chordLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      MainActor.assumeIsolated {
        self?.handleChordKeyDown(keyCode: Int64(event.keyCode))
      }
      return event
    }
  }

  private func stopChordMonitors() {
    if let g = chordGlobalMonitor {
      NSEvent.removeMonitor(g)
      chordGlobalMonitor = nil
    }
    if let l = chordLocalMonitor {
      NSEvent.removeMonitor(l)
      chordLocalMonitor = nil
    }
  }

  private func startFallbackMonitors() {
    if fallbackGlobalMonitor == nil && fallbackLocalMonitor == nil {
      let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
      fallbackGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) {
        [weak self] event in
        MainActor.assumeIsolated {
          self?.handleFallbackNSEvent(event)
        }
      }
      fallbackLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) {
        [weak self] event in
        MainActor.assumeIsolated {
          self?.handleFallbackNSEvent(event)
        }
        return event
      }
    }
    if fallbackPollTimer == nil {
      fallbackPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) {
        [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, self.needsModifierMonitoring else {
            self?.stopFallbackMonitors()
            return
          }
          guard AXIsProcessTrusted() else { return }
          if let until = self.tapRetryAfter, Date() < until { return }
          self.ensureModifierMonitoringIfNeeded()
        }
      }
    }
  }

  private func stopFallbackMonitors() {
    fallbackPollTimer?.invalidate()
    fallbackPollTimer = nil
    if let g = fallbackGlobalMonitor {
      NSEvent.removeMonitor(g)
      fallbackGlobalMonitor = nil
    }
    if let l = fallbackLocalMonitor {
      NSEvent.removeMonitor(l)
      fallbackLocalMonitor = nil
    }
  }

  private func handleFallbackNSEvent(_ event: NSEvent) {
    guard editing == nil else { return }
    if event.type == .keyDown {
      handleChordKeyDown(keyCode: Int64(event.keyCode))
      return
    }
    guard event.type == .flagsChanged else { return }
    let keyCode = Int64(event.keyCode)
    let rawFlags = UInt64(event.modifierFlags.rawValue)
    let cgFlags = nsModifierFlagsToCG(event.modifierFlags)
    handleModifierFlagsChanged(keyCode: keyCode, rawFlags: rawFlags, cgFlags: cgFlags)
  }

  private func handleChordKeyDown(keyCode: Int64) {
    guard keyCode != Self.globeKeyCode else { return }
    cancelPendingSoloFn()
    let nonMatchingPressed = pressedSingleModifiers.filter { $0.keyCode != keyCode }
    guard !nonMatchingPressed.isEmpty else { return }
    for modifier in nonMatchingPressed {
      chordedSingleModifiers.insert(modifier)
      if let slot = singleModifierBindings.first(where: { $0.value == modifier })?.key {
        downSlots.remove(slot)
        doubleTapSecondPressSlots.remove(slot)
        if activeSlot == slot {
          resetGestureState()
          Voice.shared.discardIfListening()
        }
      }
    }
  }

  private func cancelPendingSoloFn() {
    pendingSoloFnTask?.cancel()
    pendingSoloFnTask = nil
    pendingSoloFnSlot = nil
  }

  private func cgModifierPrefix(_ flags: CGEventFlags) -> String {
    var result = ""
    if flags.contains(.maskControl) { result += "⌃" }
    if flags.contains(.maskAlternate) { result += "⌥" }
    if flags.contains(.maskShift) { result += "⇧" }
    if flags.contains(.maskCommand) { result += "⌘" }
    return result
  }

  private func nsModifierFlagsToCG(_ flags: NSEvent.ModifierFlags) -> CGEventFlags {
    var result: CGEventFlags = []
    if flags.contains(.control) { result.insert(.maskControl) }
    if flags.contains(.option) { result.insert(.maskAlternate) }
    if flags.contains(.shift) { result.insert(.maskShift) }
    if flags.contains(.command) { result.insert(.maskCommand) }
    if flags.contains(.function) { result.insert(.maskSecondaryFn) }
    return result
  }

  private func handleRecordFlagsChanged(
    editingSlot: ShortcutSlot, keyCode: Int64, rawFlags: UInt64, cgFlags: CGEventFlags
  ) {
    let relevantMods: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    let extra = cgFlags.intersection(relevantMods)
    let mod = SingleModifierKey(keyCode: keyCode)
    let isDown = mod?.isDown(rawFlags: rawFlags) ?? false

    if keyCode == 63 || keyCode == 179 {
      isFnPhysicallyDown = cgFlags.contains(.maskSecondaryFn)
    } else if !cgFlags.contains(.maskSecondaryFn) {
      isFnPhysicallyDown = false
    }

    // 1. Fn 组合录制（如 Fn⇧）
    if isFnPhysicallyDown {
      if !extra.isEmpty {
        recordPendingModifier = nil
        recordModifierChorded = true
        fnRecordPendingMods.formUnion(extra)
        return
      } else if !fnRecordPendingMods.isEmpty {
        let committed = fnRecordPendingMods
        fnRecordPendingMods = []
        recordPendingModifier = nil
        set(editingSlot, "Fn" + cgModifierPrefix(committed))
        return
      }
    } else if !fnRecordPendingMods.isEmpty {
      let committed = fnRecordPendingMods
      fnRecordPendingMods = []
      recordPendingModifier = nil
      set(editingSlot, "Fn" + cgModifierPrefix(committed))
      return
    }

    // 2. 单修饰键录制（按下作为候选，若未按其他键并直接松开则提交）
    guard let mod else { return }
    if isDown {
      let anyOtherDown = SingleModifierKey.allCases.contains {
        $0 != mod && $0.isDown(rawFlags: rawFlags)
      }
      if anyOtherDown {
        recordPendingModifier = nil
        recordModifierChorded = true
      } else {
        recordPendingModifier = mod
        recordModifierChorded = false
      }
    } else {
      if recordPendingModifier == mod && !recordModifierChorded {
        recordPendingModifier = nil
        set(editingSlot, mod.displayName)
      } else if extra.isEmpty && !isFnPhysicallyDown {
        recordPendingModifier = nil
        recordModifierChorded = false
      }
    }
  }

  private func handleModifierFlagsChanged(keyCode: Int64, rawFlags: UInt64, cgFlags: CGEventFlags) {
    let relevantMods: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    let extra = cgFlags.intersection(relevantMods)
    let wasFnDown = isFnPhysicallyDown

    if keyCode == 63 || keyCode == 179 {
      isFnPhysicallyDown = cgFlags.contains(.maskSecondaryFn)
    } else if !cgFlags.contains(.maskSecondaryFn) {
      isFnPhysicallyDown = false
    }

    // 1. Fn + 纯修饰键组合（如 Fn⇧）
    if !extra.isEmpty {
      cancelPendingSoloFn()
      if isFnPhysicallyDown,
        let modSlot = fnComboBindings.first(where: {
          $0.value.keyCode == nil && $0.value.extraModifiers == extra
        })?.key,
        !activeFnComboSlots.contains(modSlot)
      {
        activeFnComboSlots.insert(modSlot)
        handle(modSlot, true)
      }
    }

    if !cgFlags.contains(.maskSecondaryFn) {
      if let pending = pendingSoloFnSlot {
        cancelPendingSoloFn()
        handle(pending, true)
        handle(pending, false)
      }
      if !activeFnComboSlots.isEmpty {
        let released = activeFnComboSlots
        activeFnComboSlots.removeAll()
        for slot in released {
          handle(slot, false)
        }
      }
    } else {
      let releasedModSlots = activeFnComboSlots.filter { slot in
        guard let binding = fnComboBindings[slot],
          binding.keyCode == nil, !binding.extraModifiers.isEmpty
        else { return false }
        return !cgFlags.contains(binding.extraModifiers)
      }
      for slot in releasedModSlots {
        activeFnComboSlots.remove(slot)
        handle(slot, false)
      }
    }

    // 2. 单修饰键精确左右判定 + 修饰键间 Chord 防误触
    guard let changedMod = SingleModifierKey(keyCode: keyCode) else { return }
    let down = changedMod.isDown(rawFlags: rawFlags)

    if down {
      // 按住某个单修饰键期间又按了另一个修饰键（如 ⌘ + ⇧），视为组合键误触。
      let otherPressed = pressedSingleModifiers.filter { $0 != changedMod }
      for other in otherPressed {
        chordedSingleModifiers.insert(other)
        if let otherSlot = singleModifierBindings.first(where: { $0.value == other })?.key {
          downSlots.remove(otherSlot)
          doubleTapSecondPressSlots.remove(otherSlot)
          if activeSlot == otherSlot {
            resetGestureState()
            Voice.shared.discardIfListening()
          }
        }
      }

      guard let slot = singleModifierBindings.first(where: { $0.value == changedMod })?.key else {
        return
      }
      // 已经有其他修饰键按着，说明当前是在按组合键，不触发单修饰键。
      let anyOtherModDown = SingleModifierKey.allCases.contains {
        $0 != changedMod && $0.isDown(rawFlags: rawFlags)
      }
      guard !anyOtherModDown else { return }
      guard pressedSingleModifiers.insert(changedMod).inserted else { return }
      chordedSingleModifiers.remove(changedMod)

      if changedMod == .fn && !wasFnDown && !fnComboBindings.isEmpty
        && !Voice.shared.isCapturingOrProcessing
      {
        // 同时绑定了单键 Fn 与 Fn+组合键时，提前预热音频并等待 110ms 消歧，避免按 Fn+⇧/Fn+空格 误触单键 Fn
        Capture.warmUp()
        cancelPendingSoloFn()
        pendingSoloFnSlot = slot
        pendingSoloFnTask = Task { @MainActor [weak self] in
          try? await Task.sleep(for: .milliseconds(110))
          guard let self, !Task.isCancelled, self.pendingSoloFnSlot == slot else { return }
          self.pendingSoloFnSlot = nil
          self.pendingSoloFnTask = nil
          self.handle(slot, true)
        }
      } else {
        handle(slot, true)
      }
    } else {
      let wasPressed = pressedSingleModifiers.remove(changedMod) != nil
      let wasChorded = chordedSingleModifiers.remove(changedMod) != nil
      guard wasPressed, !wasChorded,
        let slot = singleModifierBindings.first(where: { $0.value == changedMod })?.key
      else { return }
      handle(slot, false)
    }
  }

  private func handleTapEvent(type: CGEventType, event: CGEvent) -> Bool {
    // 放行 VoxKey 自身合成的按键（如选区采集 ⌘A / ⌘C），避免误判为组合键冲突并取消录音。
    if event.getIntegerValueField(.eventSourceUserData) == ContextCapture.syntheticEventUserData {
      return false
    }
    let relevantMods: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    let flags = event.flags

    // 录制模式：直接从最底层 CGEvent 捕获任意单修饰键、Fn + 修饰键或 Fn + 任意键
    if let editingSlot = editing {
      if type == .flagsChanged {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        handleRecordFlagsChanged(
          editingSlot: editingSlot, keyCode: keyCode, rawFlags: flags.rawValue, cgFlags: flags)
        return false
      }
      guard type == .keyDown else { return false }
      let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
      if isRepeat { return true }
      let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
      if code == 63 || code == 179 {
        return true
      }
      recordPendingModifier = nil
      recordModifierChorded = true
      fnRecordPendingMods = []
      if code == 53 {
        cancel()
        return true
      }
      guard let name = names[code] else {
        warning = "暂不支持该按键，请换一个组合"
        return true
      }
      let isFunctionKey = name.hasPrefix("F") && name.count > 1
      let isNavigationKey = code >= 115 && code <= 126
      let hasFn =
        (flags.contains(.maskSecondaryFn) || isFnPhysicallyDown)
        && !isFunctionKey && !isNavigationKey
      let modPrefix = cgModifierPrefix(flags)
      let prefix = (hasFn ? "Fn" : "") + modPrefix
      guard
        hasFn
          || !flags.intersection([.maskControl, .maskAlternate, .maskCommand]).isEmpty
          || isFunctionKey
      else {
        warning = "请按单个修饰键（如右⌥、右⌘、Fn），或 ⌘/⌥/⌃/Fn 组合键"
        return true
      }
      set(editingSlot, prefix + name)
      return true
    }

    switch type {
    case .keyDown:
      let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
      if keyCode == 63 || keyCode == 179 { return false }
      handleChordKeyDown(keyCode: keyCode)
      let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
      guard flags.contains(.maskSecondaryFn) || isFnPhysicallyDown else { return false }
      let extra = flags.intersection(relevantMods)
      guard
        let match = fnComboBindings.first(where: {
          $0.value.keyCode == keyCode && $0.value.extraModifiers == extra
        })
      else {
        // 按住 Fn+修饰键（如 Fn⌃）期间又按了未绑定的第三键（如 macOS 窗口平铺 Fn+Control+方向键/F/C），
        // 立即静默放弃刚启动的录音并放行按键，避免与系统三键冲突。
        let pureModFnSlots = activeFnComboSlots.filter { fnComboBindings[$0]?.keyCode == nil }
        if !pureModFnSlots.isEmpty {
          for slot in pureModFnSlots {
            activeFnComboSlots.remove(slot)
            downSlots.remove(slot)
            if activeSlot == slot {
              resetGestureState()
              Voice.shared.discardIfListening()
            }
          }
        }
        return false
      }
      if !isRepeat {
        activeFnComboSlots.insert(match.key)
        handle(match.key, true)
      }
      return true

    case .keyUp:
      let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
      let matchingActive = activeFnComboSlots.filter { fnComboBindings[$0]?.keyCode == keyCode }
      guard !matchingActive.isEmpty else { return false }
      for slot in matchingActive {
        activeFnComboSlots.remove(slot)
        handle(slot, false)
      }
      return true

    case .flagsChanged:
      let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
      handleModifierFlagsChanged(keyCode: keyCode, rawFlags: flags.rawValue, cgFlags: flags)
      return false

    default:
      return false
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
    for (modeID, shortcut) in modeShortcuts where shortcut == key {
      let slot = ShortcutSlot.mode(modeID)
      if slot != current { return slot }
    }
    for action in VoiceAction.allCases where action != .dictation {
      let slot = ShortcutSlot.action(action)
      if slot != current, keys[action] == key {
        return slot
      }
    }
    if current != .reinsertLast, reinsertLastKey == key {
      return .reinsertLast
    }
    return nil
  }

  func record(_ slot: ShortcutSlot) {
    cancel()
    warning = ""
    editing = slot
    isFnPhysicallyDown = NSEvent.modifierFlags.contains(.function)
    recordPendingModifier = nil
    recordModifierChorded = false
    fnRecordPendingMods = []
    ensureModifierMonitoringIfNeeded()

    localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
      [weak self] event in
      guard let self, let editingSlot = self.editing else { return event }
      // 当底层 activeFnCombo CGEventTap 已启用时，flagsChanged 已由 handleTapEvent 处理，避免重复触发
      if self.eventTap != nil && self.eventTapMode == .activeFnCombo { return event }
      let cgFlags = self.nsModifierFlagsToCG(event.modifierFlags)
      self.handleRecordFlagsChanged(
        editingSlot: editingSlot,
        keyCode: Int64(event.keyCode),
        rawFlags: UInt64(event.modifierFlags.rawValue),
        cgFlags: cgFlags
      )
      return event
    }

    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, !event.isARepeat else { return nil }
      let code = Int(event.keyCode)
      if code == 63 || code == 179 { return nil }
      self.recordPendingModifier = nil
      self.recordModifierChorded = true
      self.fnRecordPendingMods = []
      if code == 53 {
        cancel()
        return nil
      }
      guard let name = names[code] else {
        warning = "暂不支持该按键，请换一个组合"
        return nil
      }
      let isFunctionKey = name.hasPrefix("F") && name.count > 1
      let isNavigationKey = code >= 115 && code <= 126
      // macOS 会为方向键和功能键自动附带 .function 标志，仅在常规键上将其识别为 Fn 修饰键。
      let hasFn =
        (event.modifierFlags.contains(.function) || isFnPhysicallyDown)
        && !isFunctionKey && !isNavigationKey
      let modPrefix = mods.filter { event.modifierFlags.contains($0.2) }.map(\.0).joined()
      let prefix = (hasFn ? "Fn" : "") + modPrefix
      guard
        hasFn
          || event.modifierFlags.intersection([.control, .option, .command]) != []
          || isFunctionKey
      else {
        warning = "请按单个修饰键（如右⌥、右⌘、Fn），或 ⌘/⌥/⌃/Fn 组合键"
        return nil
      }
      set(slot, prefix + name)
      return nil
    }
  }

  func cancel() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    if let localFlagsMonitor { NSEvent.removeMonitor(localFlagsMonitor) }
    monitor = nil
    localFlagsMonitor = nil
    editing = nil
    recordPendingModifier = nil
    recordModifierChorded = false
    fnRecordPendingMods = []
    ensureModifierMonitoringIfNeeded()
  }
}
