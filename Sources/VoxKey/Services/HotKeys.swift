import Carbon.HIToolbox
import SwiftUI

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
  case mode(UUID)
  case action(VoiceAction)

  var voiceAction: VoiceAction {
    switch self {
    case .primaryDictation, .secondaryDictation, .mode: .dictation
    case .action(let action): action
    }
  }

  var forcedModeID: UUID? {
    if case .mode(let id) = self { return id }
    return nil
  }
}

@MainActor @Observable final class HotKeys {
  static let shared = HotKeys()
  var keys: [VoiceAction: String] = [:]
  var modes: [VoiceAction: TriggerMode] = [:]
  var secondaryDictations: [SecondaryShortcut] = []
  var modeShortcuts: [UUID: String] = [:]
  var modeTriggerModes: [UUID: TriggerMode] = [:]
  var modeNames: [UUID: String] = [:]
  var editing: ShortcutSlot?
  var warning = ""

  private struct FnBinding: Equatable {
    /// `nil` 表示单独按下 Fn 键；非 `nil` 表示 Fn + 指定按键组合。
    let keyCode: Int64?
    let extraModifiers: CGEventFlags
  }

  private var refs: [ShortcutSlot: EventHotKeyRef] = [:]
  private var hotKeyIDBySlot: [ShortcutSlot: UInt32] = [:]
  private var slotByHotKeyID: [UInt32: ShortcutSlot] = [:]
  private var nextHotKeyID: UInt32 = 1

  private var fnBindings: [ShortcutSlot: FnBinding] = [:]
  private var activeFnSlots: Set<ShortcutSlot> = []
  private var fnEventTap: CFMachPort?
  private var fnRunLoopSource: CFRunLoopSource?
  private var fnTapWatchdog: Timer?
  private var isFnPhysicallyDown = false
  private var fnRecordPendingSolo = false
  private var fnRecordPendingMods: CGEventFlags = []
  private var pendingSoloFnSlot: ShortcutSlot?
  private var pendingSoloFnTask: Task<Void, Never>?
  private var localFlagsMonitor: Any?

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
        registerHotKey(for: .secondaryDictation(item.id), key: item.key, updateStorage: false)
      }
    }

    syncModeShortcuts()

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
        HotKeys.shared.ensureFnEventTapIfNeeded()
      }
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
          voice.trigger(action, held: false, forcedModeID: slot.forcedModeID)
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
          voice.trigger(action, held: true, forcedModeID: slot.forcedModeID)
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
          voice.trigger(action, held: false, forcedModeID: slot.forcedModeID)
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
    registerHotKey(for: slot, key: key, updateStorage: true)
  }

  private func parseKeyString(_ key: String) -> (hasFn: Bool, carbonMask: UInt32, cgExtraMods: CGEventFlags, code: Int?, suffix: String)? {
    if key == "Fn" {
      return (true, 0, [], nil, "")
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
    if hasFn && suffix.isEmpty {
      return (true, mask, cgMods, nil, "")
    }
    guard let code = names.first(where: { $0.value == suffix })?.key else { return nil }
    return (hasFn, mask, cgMods, code, suffix)
  }

  @discardableResult
  private func registerHotKey(for slot: ShortcutSlot, key: String, updateStorage: Bool) -> Bool {
    var ref: EventHotKeyRef?
    var assignedID: UInt32?
    var newFnBinding: FnBinding?

    if !key.isEmpty {
      if let conflictingSlot = existingSlot(using: key, excluding: slot) {
        warning = "该组合已用于" + title(for: conflictingSlot)
        return false
      }

      guard let parsed = parseKeyString(key) else {
        warning = title(for: slot) + "的快捷键不可用或已被占用，请换一个组合"
        return false
      }

      if parsed.hasFn {
        newFnBinding = FnBinding(
          keyCode: parsed.code.map(Int64.init), extraModifiers: parsed.cgExtraMods)
      } else if let code = parsed.code {
        let hotKeyID = hotKeyIDBySlot[slot] ?? {
          let id = nextHotKeyID
          nextHotKeyID += 1
          return id
        }()
        guard
          parsed.carbonMask & UInt32(controlKey | optionKey | cmdKey) != 0
            || (parsed.suffix.hasPrefix("F") && parsed.suffix.count > 1),
          RegisterEventHotKey(
            UInt32(code), parsed.carbonMask,
            EventHotKeyID(signature: 0x564f_584b, id: hotKeyID),
            GetApplicationEventTarget(), 0, &ref) == noErr
        else {
          warning = title(for: slot) + "的快捷键不可用或已被占用，请换一个组合"
          return false
        }
        assignedID = hotKeyID
      } else {
        warning = title(for: slot) + "的快捷键不可用或已被占用，请换一个组合"
        return false
      }
    }

    unregisterHotKey(for: slot)
    if let newFnBinding {
      fnBindings[slot] = newFnBinding
      ensureFnEventTapIfNeeded()
    } else if let ref, let assignedID {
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
    fnBindings.removeValue(forKey: slot)
    activeFnSlots.remove(slot)
    if fnBindings.isEmpty {
      stopFnEventTap()
    }
  }

  private func ensureFnEventTapIfNeeded() {
    guard !fnBindings.isEmpty || editing != nil else {
      stopFnEventTap()
      return
    }
    if let tap = fnEventTap {
      CGEvent.tapEnable(tap: tap, enable: true)
      return
    }
    let mask =
      (1 << CGEventType.keyDown.rawValue)
      | (1 << CGEventType.keyUp.rawValue)
      | (1 << CGEventType.flagsChanged.rawValue)
    let callback: CGEventTapCallBack = { _, type, event, _ in
      if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated {
          if let tap = HotKeys.shared.fnEventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
          }
        }
        return Unmanaged.passUnretained(event)
      }
      let handled = MainActor.assumeIsolated {
        HotKeys.shared.handleFnEvent(type: type, event: event)
      }
      return handled ? nil : Unmanaged.passUnretained(event)
    }
    let tap =
      CGEvent.tapCreate(
        tap: .cghidEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: CGEventMask(mask),
        callback: callback,
        userInfo: nil
      )
      ?? CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: CGEventMask(mask),
        callback: callback,
        userInfo: nil
      )
    guard let tap else {
      if !fnBindings.isEmpty {
        warning = "使用 Fn 组合快捷键需要在系统设置中允许 VoxKey 辅助功能权限"
      }
      return
    }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    fnEventTap = tap
    fnRunLoopSource = source
    startFnTapWatchdog()
  }

  private func startFnTapWatchdog() {
    fnTapWatchdog?.invalidate()
    fnTapWatchdog = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let tap = self.fnEventTap else { return }
        // macOS 在安全输入（密码框 / 终端安全键盘输入）期间会静默禁用键盘 Tap，离开后不会主动通知恢复。
        guard !IsSecureEventInputEnabled() else { return }
        if !CGEvent.tapIsEnabled(tap: tap) {
          CGEvent.tapEnable(tap: tap, enable: true)
          if !CGEvent.tapIsEnabled(tap: tap) {
            self.stopFnEventTap()
            self.ensureFnEventTapIfNeeded()
          }
        }
      }
    }
  }

  private func stopFnEventTap() {
    fnTapWatchdog?.invalidate()
    fnTapWatchdog = nil
    if let tap = fnEventTap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
    }
    if let source = fnRunLoopSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    }
    fnEventTap = nil
    fnRunLoopSource = nil
    activeFnSlots.removeAll()
    pendingSoloFnTask?.cancel()
    pendingSoloFnTask = nil
    pendingSoloFnSlot = nil
    isFnPhysicallyDown = false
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
    return result
  }

  private func handleFnEvent(type: CGEventType, event: CGEvent) -> Bool {
    let relevantMods: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    let flags = event.flags
    let wasFnDown = isFnPhysicallyDown

    if type == .flagsChanged {
      let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
      if keyCode == 63 || keyCode == 179 {
        isFnPhysicallyDown = flags.contains(.maskSecondaryFn)
      } else if !flags.contains(.maskSecondaryFn) {
        isFnPhysicallyDown = false
      }
    }

    // 录制模式：直接从最底层 CGEvent 捕获单独 Fn、Fn + 修饰键（如 Fn⇧）或 Fn + 任意键
    if let editingSlot = editing {
      if type == .flagsChanged {
        let extra = flags.intersection(relevantMods)
        if isFnPhysicallyDown {
          if extra.isEmpty {
            if !fnRecordPendingMods.isEmpty {
              // 按住 Fn 期间按过修饰键后松开了修饰键，提交 Fn + 修饰键组合
              let committed = fnRecordPendingMods
              fnRecordPendingMods = []
              fnRecordPendingSolo = false
              set(editingSlot, "Fn" + cgModifierPrefix(committed))
            } else {
              fnRecordPendingSolo = true
            }
          } else {
            fnRecordPendingSolo = false
            fnRecordPendingMods.formUnion(extra)
          }
        } else {
          if !fnRecordPendingMods.isEmpty {
            // 先松开了 Fn，提交 Fn + 修饰键组合
            let committed = fnRecordPendingMods
            fnRecordPendingMods = []
            fnRecordPendingSolo = false
            set(editingSlot, "Fn" + cgModifierPrefix(committed))
          } else if fnRecordPendingSolo {
            fnRecordPendingSolo = false
            set(editingSlot, "Fn")
          }
        }
        return false
      }
      guard type == .keyDown else { return false }
      let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
      if isRepeat { return true }
      let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
      if code == 63 || code == 179 {
        // 某些键盘/驱动会为 Fn 额外发一次 keyDown，忽略它交由 flagsChanged 处理
        return true
      }
      fnRecordPendingSolo = false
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
      var modPrefix = ""
      if flags.contains(.maskControl) { modPrefix += "⌃" }
      if flags.contains(.maskAlternate) { modPrefix += "⌥" }
      if flags.contains(.maskShift) { modPrefix += "⇧" }
      if flags.contains(.maskCommand) { modPrefix += "⌘" }
      let prefix = (hasFn ? "Fn" : "") + modPrefix
      guard
        hasFn
          || !flags.intersection([.maskControl, .maskAlternate, .maskCommand]).isEmpty
          || isFunctionKey
      else {
        warning = "请同时按下 ⌘、⌥、⌃ 或 Fn，也可单独按 Fn 或功能键"
        return true
      }
      set(editingSlot, prefix + name)
      return true
    }

    switch type {
    case .keyDown:
      let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
      if keyCode == 63 || keyCode == 179 { return false }
      // 只要在按住 Fn 期间按了任意其他键，就取消尚未触发的单键 Fn 候选
      cancelPendingSoloFn()
      let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
      guard flags.contains(.maskSecondaryFn) || isFnPhysicallyDown else { return false }
      let extra = flags.intersection(relevantMods)
      guard
        let match = fnBindings.first(where: {
          $0.value.keyCode == keyCode && $0.value.extraModifiers == extra
        })
      else { return false }
      if !isRepeat {
        activeFnSlots.insert(match.key)
        handle(match.key, true)
      }
      return true

    case .keyUp:
      let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
      let matchingActive = activeFnSlots.filter { fnBindings[$0]?.keyCode == keyCode }
      guard !matchingActive.isEmpty else { return false }
      for slot in matchingActive {
        activeFnSlots.remove(slot)
        handle(slot, false)
      }
      return true

    case .flagsChanged:
      let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
      let extra = flags.intersection(relevantMods)

      // 1. 单独 Fn 按下
      if (keyCode == 63 || keyCode == 179), !wasFnDown, isFnPhysicallyDown, extra.isEmpty,
        let soloSlot = fnBindings.first(where: {
          $0.value.keyCode == nil && $0.value.extraModifiers.isEmpty
        })?.key
      {
        let hasComboFn = fnBindings.values.contains {
          $0.keyCode != nil || !$0.extraModifiers.isEmpty
        }
        if !hasComboFn {
          activeFnSlots.insert(soloSlot)
          handle(soloSlot, true)
        } else {
          // 同时绑定了单键 Fn 与 Fn+组合键时，等待 160ms 消歧，避免按 Fn+⇧/Fn+空格 误触单键 Fn
          cancelPendingSoloFn()
          pendingSoloFnSlot = soloSlot
          pendingSoloFnTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard let self, !Task.isCancelled, self.pendingSoloFnSlot == soloSlot else { return }
            self.pendingSoloFnSlot = nil
            self.pendingSoloFnTask = nil
            self.activeFnSlots.insert(soloSlot)
            self.handle(soloSlot, true)
          }
        }
        return false
      }

      // 2. 按住 Fn 期间又按下了其他修饰键：取消单键 Fn 候选，并匹配 Fn + 纯修饰键组合（如 Fn⇧）
      if !extra.isEmpty {
        cancelPendingSoloFn()
        if isFnPhysicallyDown,
          let modSlot = fnBindings.first(where: {
            $0.value.keyCode == nil && $0.value.extraModifiers == extra
          })?.key,
          !activeFnSlots.contains(modSlot)
        {
          activeFnSlots.insert(modSlot)
          handle(modSlot, true)
        }
      }

      // 3. 松开 Fn 或松开 Fn+修饰键中的任意修饰键
      if !flags.contains(.maskSecondaryFn) {
        if let pending = pendingSoloFnSlot {
          // 在 160ms 消歧窗口内快速点按并松开了单键 Fn，补发一次完整短按
          cancelPendingSoloFn()
          handle(pending, true)
          handle(pending, false)
        }
        if !activeFnSlots.isEmpty {
          let released = activeFnSlots
          activeFnSlots.removeAll()
          for slot in released {
            handle(slot, false)
          }
        }
      } else {
        let releasedModSlots = activeFnSlots.filter { slot in
          guard let binding = fnBindings[slot],
            binding.keyCode == nil, !binding.extraModifiers.isEmpty
          else { return false }
          return !flags.contains(binding.extraModifiers)
        }
        for slot in releasedModSlots {
          activeFnSlots.remove(slot)
          handle(slot, false)
        }
      }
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
    return nil
  }

  func record(_ slot: ShortcutSlot) {
    cancel()
    warning = ""
    editing = slot
    isFnPhysicallyDown = NSEvent.modifierFlags.contains(.function)
    fnRecordPendingSolo = false
    fnRecordPendingMods = []
    ensureFnEventTapIfNeeded()

    localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
      [weak self] event in
      guard let self, let editingSlot = self.editing else { return event }
      // 当底层 CGEventTap 已启用时，flagsChanged 已由 handleFnEvent 处理，避免重复触发
      if self.fnEventTap != nil { return event }
      let extra = self.nsModifierFlagsToCG(event.modifierFlags)
      if event.keyCode == 63 || event.keyCode == 179 {
        self.isFnPhysicallyDown = event.modifierFlags.contains(.function)
      } else if !event.modifierFlags.contains(.function) {
        self.isFnPhysicallyDown = false
      }
      if self.isFnPhysicallyDown {
        if extra.isEmpty {
          if !self.fnRecordPendingMods.isEmpty {
            let committed = self.fnRecordPendingMods
            self.fnRecordPendingMods = []
            self.fnRecordPendingSolo = false
            self.set(editingSlot, "Fn" + self.cgModifierPrefix(committed))
          } else {
            self.fnRecordPendingSolo = true
          }
        } else {
          self.fnRecordPendingSolo = false
          self.fnRecordPendingMods.formUnion(extra)
        }
      } else {
        if !self.fnRecordPendingMods.isEmpty {
          let committed = self.fnRecordPendingMods
          self.fnRecordPendingMods = []
          self.fnRecordPendingSolo = false
          self.set(editingSlot, "Fn" + self.cgModifierPrefix(committed))
        } else if self.fnRecordPendingSolo {
          self.fnRecordPendingSolo = false
          self.set(editingSlot, "Fn")
        }
      }
      return event
    }

    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, !event.isARepeat else { return nil }
      let code = Int(event.keyCode)
      if code == 63 || code == 179 { return nil }
      self.fnRecordPendingSolo = false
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
        warning = "请同时按下 ⌘、⌥、⌃ 或 Fn，也可单独按 Fn 或功能键"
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
    fnRecordPendingSolo = false
    fnRecordPendingMods = []
    if fnBindings.isEmpty {
      stopFnEventTap()
    }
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
          if index + 1 < otherActions.count {
            Divider().padding(.leading, 16)
          }
        }
      }
    }
    .onDisappear { hot.cancel() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))
    { _ in hot.cancel() }
  }
}
