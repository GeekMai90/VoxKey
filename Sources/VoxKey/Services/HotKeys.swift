import Carbon.HIToolbox
import SwiftUI

@MainActor @Observable final class HotKeys {
  static let shared = HotKeys()
  var keys: [VoiceAction: String] = [:]
  var editing: VoiceAction?
  var warning = ""
  private var refs: [VoiceAction: EventHotKeyRef] = [:]
  private var down: Set<VoiceAction> = []
  private var monitor: Any?
  private var handler: EventHandlerRef?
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
          id.signature == 0x564f_584b, id.id < VoiceAction.allCases.count
        else { return OSStatus(eventNotHandledErr) }
        let action = VoiceAction.allCases[Int(id.id)]
        let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
        MainActor.assumeIsolated { HotKeys.shared.handle(action, pressed) }
        return noErr
      }, 2, &events, nil, &handler)
    guard status == noErr else {
      warning = "无法启动快捷键服务"
      return
    }
    for action in VoiceAction.allCases {
      if let key = UserDefaults.standard.string(forKey: "shortcut." + action.rawValue), !key.isEmpty
      {
        set(action, key)
      }
    }
  }
  private func handle(_ action: VoiceAction, _ pressed: Bool) {
    if pressed {
      guard down.insert(action).inserted else { return }
      if let editing {
        if editing != action { warning = "该组合已用于" + action.title }
        cancel()
        return
      }
      Voice.shared.trigger(action, held: UserDefaults.standard.bool(forKey: "hold"))
    } else {
      down.remove(action)
      Voice.shared.release(action)
    }
  }
  func set(_ action: VoiceAction, _ key: String) {
    cancel()
    if keys[action] == key { return }
    var ref: EventHotKeyRef?
    if !key.isEmpty {
      var suffix = key
      var mask: UInt32 = 0
      for (symbol, flag, _) in mods where suffix.hasPrefix(symbol) {
        mask |= UInt32(flag)
        suffix.removeFirst()
      }
      guard let code = names.first(where: { $0.value == suffix })?.key,
        mask & UInt32(controlKey | optionKey | cmdKey) != 0
          || (suffix.hasPrefix("F") && suffix.count > 1),
        RegisterEventHotKey(
          UInt32(code), mask,
          EventHotKeyID(
            signature: 0x564f_584b, id: UInt32(VoiceAction.allCases.firstIndex(of: action)!)),
          GetApplicationEventTarget(), 0, &ref) == noErr
      else {
        warning = action.title + "的快捷键不可用或已被占用，请换一个组合"
        return
      }
    }
    if let old = refs[action] { UnregisterEventHotKey(old) }
    refs[action] = ref
    keys[action] = key.isEmpty ? nil : key
    down.remove(action)
    UserDefaults.standard.set(key, forKey: "shortcut." + action.rawValue)
  }
  func record(_ action: VoiceAction) {
    cancel()
    warning = ""
    editing = action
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
      set(action, prefix + name)
      return nil
    }
  }
  func cancel() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    editing = nil
  }
}

struct ShortcutsView: View {
  let hot = HotKeys.shared
  @AppStorage("hold") var hold = true
  var body: some View {
    Form {
      Section("触发方式") {
        Picker("录音", selection: $hold) {
          Text("按一次开始，再按一次结束").tag(false)
          Text("按住说话，松开结束").tag(true)
        }
      }
      Section {
        ForEach(VoiceAction.allCases) { action in
          LabeledContent(action.title) {
            Button(hot.editing == action ? "按下组合键…" : hot.keys[action] ?? "设置快捷键") {
              hot.record(action)
            }
            if hot.keys[action] != nil { Button("清除") { hot.set(action, "") } }
          }
        }
        if !hot.warning.isEmpty { Text(hot.warning).foregroundStyle(.orange) }
      } header: {
        Text("全局快捷键")
      } footer: {
        Text("按 Esc 取消设置。关闭窗口后，快捷键仍然有效。")
      }
    }
    .formStyle(.grouped).navigationTitle("快捷键")
    .onDisappear { hot.cancel() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))
    { _ in hot.cancel() }
  }
}
