import AVFoundation
import SwiftUI

struct HistoryView: View {
  @State private var store = HistoryStore.shared
  @State private var searchText = ""

  @State private var selected: UUID?
  private var filtered: [HistoryEntry] {
    guard !searchText.isEmpty else { return store.entries }
    return store.entries.filter {
      $0.output.localizedCaseInsensitiveContains(searchText)
        || $0.original.localizedCaseInsensitiveContains(searchText)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      if let warning = store.warning {
        Text(warning)
          .foregroundStyle(.red)
          .padding(.horizontal, PageLayout.horizontalPadding)
          .padding(.top, 12)
      }
      if filtered.isEmpty {
        ContentUnavailableView(
          searchText.isEmpty ? "还没有历史记录" : "没有匹配的记录",
          systemImage: searchText.isEmpty ? "clock" : "magnifyingglass",
          description: Text(searchText.isEmpty ? "完成语音输入后，记录会显示在这里。" : "试试其他关键词。"))
        Spacer(minLength: 0)
      } else {
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(filtered) { entry in
              HistoryRow(entry: entry)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { selected = entry.id }
                .accessibilityAction { selected = entry.id }
                .contextMenu {
                  Button("查看详情") { selected = entry.id }
                  if !entry.output.isEmpty {
                    Button("复制结果") {
                      NSPasteboard.general.clearContents()
                      NSPasteboard.general.setString(entry.output, forType: .string)
                    }
                  }
                  if !entry.original.isEmpty {
                    Button("复制原文") {
                      NSPasteboard.general.clearContents()
                      NSPasteboard.general.setString(entry.original, forType: .string)
                    }
                  }
                }
              Divider().padding(.leading, 52)
            }
          }
          .padding(.horizontal, PageLayout.horizontalPadding)
          .padding(.top, 12)
          .padding(.bottom, 24)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .background(.background)
    .largeToolbarTitle("历史记录")
    .searchable(text: $searchText, placement: .toolbar, prompt: "搜索历史记录")
    .sheet(isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
      if let selected, let entry = store.entry(selected) {
        HistoryDetail(entry: entry, ids: filtered.map(\.id), selection: $selected)
          .id(entry.id)
      }
    }
  }
}

private struct HistoryRow: View {
  let entry: HistoryEntry

  var body: some View {
    HStack(alignment: .top, spacing: 14) {
      Image(
        systemName: entry.action == .dictation
          ? "waveform" : (entry.action == .editSelection ? "wand.and.stars" : "text.bubble")
      )
        .font(.body.weight(.semibold)).foregroundStyle(.tint)
        .frame(width: 38, height: 38)
        .background(.quaternary, in: Circle())
      VStack(alignment: .leading, spacing: 6) {
        if HistoryStore.shared.busy.contains(entry.id) {
          Text("处理中…").foregroundStyle(.secondary)
        } else if !entry.status.isEmpty {
          Text(entry.status).font(.caption.bold()).foregroundStyle(
            entry.needsRecovery ? Color.orange : Color.secondary)
        }
        if !entry.output.isEmpty { Text(entry.output).font(.body.weight(.medium)) }
        Text(entry.original.isEmpty ? (entry.failure ?? "双击查看录音") : entry.original)
          .font(.callout).foregroundStyle(.secondary)
      }
      Spacer(minLength: 12)
      Text(entry.date, format: .dateTime.hour().minute())
        .font(.callout).foregroundStyle(.tertiary).monospacedDigit()
    }
    .padding(.vertical, 16)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private func seconds(_ value: Double?) -> String {
  value.map { String(format: "%.2f 秒", $0) } ?? "未记录"
}

private func timestamp(_ time: Double) -> String {
  String(format: "%d:%02d", Int(time) / 60, Int(time) % 60)
}

private struct HistoryDetail: View {
  let entry: HistoryEntry
  let ids: [UUID]
  @Binding var selection: UUID?
  @Environment(\.dismiss) private var dismiss
  private let store = HistoryStore.shared
  @State private var info = false
  @State private var changes = false
  @State private var deleting = false
  @State private var pending: SpeechService?
  @State private var services = try? AIServiceStore.load()
  @State private var promptLibrary = PromptLibraryModel.load()
  @State private var copied = false
  private var busy: Bool { store.busy.contains(entry.id) }
  private var position: Int { ids.firstIndex(of: entry.id) ?? -1 }
  private var processTitle: String {
    switch entry.action {
    case .dictation: "润色"
    case .voiceCommand: "指令"
    case .ask: "回答"
    case .editSelection: "改写"
    case .translate: "翻译"
    }
  }
  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: "waveform").frame(width: 36, height: 36).background(
          .quaternary, in: Circle())
        VStack(alignment: .leading) {
          Text(entry.skill ?? entry.action.title).font(.headline)
          Text(entry.date.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).year().month().day().hour().minute())).foregroundStyle(
            .secondary)
        }
        Spacer()
        Button("处理信息", systemImage: "info.circle") { info.toggle() }
          .popover(isPresented: $info) { metrics }
        Button("上一条", systemImage: "chevron.left") { selection = ids[position - 1] }.disabled(
          position <= 0)
        Button("下一条", systemImage: "chevron.right") { selection = ids[position + 1] }.disabled(
          position < 0 || position + 1 >= ids.count)
        Button("关闭", systemImage: "xmark") { dismiss() }.keyboardShortcut(.cancelAction)
      }.labelStyle(.iconOnly).buttonStyle(.glass).padding(18)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 22) {
          if let failure = entry.failure {
            Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
              .textSelection(.enabled)
          }
          stage(.cyan, "原始录音", entry.duration.map(timestamp) ?? "未记录") {
            if entry.audioSaved == true {
              HStack {
                Button("在 Finder 中显示", systemImage: "folder") {
                  NSWorkspace.shared.activateFileViewerSelecting([entry.audioURL])
                }
                Spacer()
                Button("删除录音", systemImage: "trash", role: .destructive) { deleting = true }
              }.buttonStyle(.plain).foregroundStyle(.secondary)
              RecordingPlayer(url: entry.audioURL)
            } else {
              Text("没有可用的本地录音").foregroundStyle(.secondary)
            }
          }
          if let source = entry.selectedSource, !source.isEmpty,
            entry.action == .editSelection || entry.action == .ask
          {
            stage(
              entry.action == .editSelection ? .purple : .blue,
              entry.action == .editSelection ? "原选区文本" : "附带选区上下文",
              "\(source.count) 字"
            ) {
              Text(source).foregroundStyle(.secondary).textSelection(.enabled)
              HStack {
                Spacer()
                Button("复制选区文本") { copy(source) }
              }
            }
          }
          stage(
            .indigo, entry.original.isEmpty ? "转写" : (entry.action == .editSelection ? "语音指令" : "已转写"),
            "\(entry.speechModel ?? "模型未记录") · \(seconds(entry.speechTime))"
          ) {
            if !entry.original.isEmpty {
              Text(entry.original).foregroundStyle(.secondary).textSelection(.enabled)
            } else if let draft = entry.boundaryDraft {
              Text("待核对草稿（未上屏）").foregroundStyle(.orange)
              Text(draft).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack {
              Menu("重新转写", systemImage: "arrow.clockwise") {
                ForEach(services?.speechServices ?? []) { service in
                  Button(service.historyName) { pending = service }
                }
              }.fixedSize().disabled(entry.audioSaved != true || services == nil)
              Spacer()
              if let draft = entry.boundaryDraft {
                Button("复制草稿") { copy(draft) }
              } else {
                Button("复制原文") { copy(entry.original) }.disabled(entry.original.isEmpty)
              }
            }
          }
          stage(
            .mint, entry.skipped == true ? "未润色" : processTitle,
            entry.skipped == true
              ? "直接使用转写原文" : "\(entry.textModel ?? "模型未记录") · \(seconds(entry.textTime))"
          ) {
            if !entry.output.isEmpty {
              if entry.action == .ask {
                MarkdownContentView(
                  markdown: entry.output,
                  fontSize: 13.5,
                  lineSpacing: 4,
                  isDarkHUD: false
                )
              } else {
                Text(entry.output).font(.body.weight(.medium)).textSelection(.enabled)
              }
              let diffBefore =
                entry.action == .editSelection ? (entry.selectedSource ?? entry.original) : entry.original
              if diffBefore != entry.output {
                DisclosureGroup("显示更改", isExpanded: $changes) {
                  if changes { DifferenceView(before: diffBefore, after: entry.output) }
                }
              }
            }
            Menu("重新" + processTitle, systemImage: "wand.and.stars") {
              if entry.action == .ask {
                ForEach(services?.quickAskServices ?? []) { service in
                  Button("\(service.displayTitle) · \(service.model)") {
                    Task { await store.retry(entry, using: .quickAsk(service)) }
                  }
                }
              } else {
                ForEach(services?.textServices ?? []) { service in
                  Section(service.name + " · " + service.model) {
                    if entry.action == .dictation {
                      ForEach(promptLibrary.prompts.filter { !$0.trimmedContent.isEmpty }) { item in
                        retryButton(
                          service,
                          item.trimmedTitle.isEmpty ? "默认转写" : item.trimmedTitle,
                          item.trimmedContent
                        )
                      }
                    } else {
                      retryButton(service, entry.action.title, "")
                    }
                  }
                }
              }
            }.fixedSize().disabled(entry.original.isEmpty || services == nil)
          }
          if services == nil { Text("无法读取模型配置，请检查模型服务。").foregroundStyle(.orange) }
        }.disabled(busy).padding(24).frame(maxWidth: .infinity, alignment: .leading)
      }
      Divider()
      HStack {
        if busy {
          ProgressView().controlSize(.small)
          Text("处理中…")
        } else {
          Text(
            "\(entry.output.count) 字 · "
              + (entry.retryTime != nil
                ? "最近重试 " + seconds(entry.retryTime) : "停录后总耗时 " + seconds(entry.total))
          ).foregroundStyle(.secondary)
        }
        Spacer()
        Button(copied ? "已复制" : "复制结果", systemImage: "doc.on.doc") {
          copy(entry.output)
          copied = true
        }
        .buttonStyle(.glassProminent).disabled(entry.output.isEmpty)
      }.padding(16)
    }
    .frame(width: 680, height: 560)
    .onChange(of: entry.output) { copied = false }
    .alert("删除本地录音？", isPresented: $deleting) {
      Button("删除录音", role: .destructive) { store.removeAudio([entry]) }
      Button("取消", role: .cancel) {}
    } message: {
      Text("文字仍会保留，删除后无法再次转写。")
    }
    .alert(
      "重新转写？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
      presenting: pending
    ) { service in
      Button("重新转写") { Task { await store.retry(entry, using: .speech(service)) } }
      Button("取消", role: .cancel) {}
    } message: { _ in
      Text("成功后会替换原文和已有结果，可再手动选择文本模型处理。失败时保留原内容。")
    }
  }

  private func retryButton(_ service: TextModelService, _ name: String, _ prompt: String)
    -> some View
  {
    Button(name) { Task { await store.retry(entry, using: .text(service, name, prompt)) } }
  }

  private func stage<Content: View>(
    _ color: Color, _ title: String, _ detail: String, @ViewBuilder content: () -> Content
  ) -> some View {
    HStack(alignment: .top, spacing: 12) {
      VStack {
        Circle().fill(color).frame(width: 8, height: 8)
        Rectangle().fill(.quaternary).frame(width: 1)
      }.padding(.top, 5)
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text(title).bold()
          Text(detail).font(.callout).foregroundStyle(.secondary)
        }
        content()
      }.frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var metrics: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("处理信息").font(.headline)
      LabeledContent("目标应用", value: entry.target ?? "未记录")
      LabeledContent("操作", value: entry.action.title)
      LabeledContent("模式", value: entry.skill ?? "—")
      LabeledContent("录音时长", value: seconds(entry.duration))
      LabeledContent("转写等待", value: seconds(entry.speechTime))
      LabeledContent(processTitle, value: seconds(entry.textTime))
      LabeledContent("上屏方式或状态", value: entry.insertion ?? "—")
      LabeledContent("上屏确认", value: seconds(entry.insertTime))
      LabeledContent("停录后总耗时", value: seconds(entry.total))
      if let attempts = entry.attempts, let first = attempts.first, first.kind == .live, attempts.count > 1 {
        LabeledContent("首次处理", value: (first.produced ? "成功 · " : "失败 · ") + seconds(first.seconds))
        LabeledContent("累计处理等待", value: seconds(attempts.reduce(0) { $0 + $1.seconds }))
      }
      if let time = entry.retryTime { LabeledContent("最近重试", value: seconds(time)) }
    }.padding(20).frame(width: 340)
  }
}

private struct DifferenceView: View {
  let before: String
  let after: String
  @State private var result: AttributedString?
  var body: some View {
    VStack(alignment: .leading) {
      if let result {
        Text(result).textSelection(.enabled)
      } else {
        ProgressView().controlSize(.small)
      }
    }.task(id: [before, after]) {
      let diff = await Task.detached(priority: .utility) { [before, after] in
        let old = Array(before)
        let new = Array(after)
        var removed = Set<Int>()
        var added = Set<Int>()
        for change in new.difference(from: old) {
          switch change {
          case .remove(let i, _, _): removed.insert(i)
          case .insert(let i, _, _): added.insert(i)
          }
        }
        var parts = [(String, Int)]()
        var i = 0
        var j = 0
        while i < old.count || j < new.count {
          let kind: Int
          let ch: Character
          if removed.contains(i) {
            kind = -1
            ch = old[i]
            i += 1
          } else if added.contains(j) {
            kind = 1
            ch = new[j]
            j += 1
          } else {
            kind = 0
            ch = old[i]
            i += 1
            j += 1
          }
          if parts.last?.1 != kind { parts.append(("", kind)) }
          parts[parts.count - 1].0.append(ch)
        }
        return parts
      }.value
      guard !Task.isCancelled else { return }
      var text = AttributedString()
      for (part, kind) in diff {
        var run = AttributedString(part)
        if kind < 0 {
          run.foregroundColor = .red
          run.strikethroughStyle = .single
        }
        if kind > 0 {
          run.foregroundColor = .green
          run.underlineStyle = .single
        }
        text.append(run)
      }
      result = text
    }
  }
}

private struct RecordingPlayer: View {
  let url: URL
  @State private var isPlaying = false
  @State private var currentTime: TimeInterval = 0
  @State private var player: AVAudioPlayer?
  @State private var bars = [Double]()
  @State private var rate: Float = 1
  @State private var error: String?
  var body: some View {
    VStack(alignment: .leading) {
      if player == nil && error == nil { ProgressView().controlSize(.small) }
      if let player {
        let duration = player.duration
        let progress = duration > 0 ? currentTime / duration : 0
        HStack {
          Button(
            isPlaying ? "暂停" : "播放",
            systemImage: isPlaying ? "pause.fill" : "play.fill"
          ) {
            if player.isPlaying {
              player.pause()
            } else {
              player.rate = rate
              if !player.play() { error = "播放失败" }
            }
            currentTime = player.currentTime
            isPlaying = player.isPlaying
          }.labelStyle(.iconOnly).buttonStyle(.borderedProminent).buttonBorderShape(.circle)
          Text(timestamp(currentTime))
          GeometryReader { geo in
            Canvas { context, size in
              let step = size.width / CGFloat(max(1, bars.count))
              for (i, level) in bars.enumerated() {
                let h = max(2, size.height * level)
                let rect = CGRect(
                  x: CGFloat(i) * step, y: (size.height - h) / 2, width: max(1, step - 1),
                  height: h)
                context.fill(
                  Path(roundedRect: rect, cornerRadius: 1),
                  with: .color(
                    Double(i) / Double(bars.count) < progress
                      ? .accentColor : .secondary.opacity(0.45)))
              }
            }.contentShape(Rectangle()).gesture(
              DragGesture(minimumDistance: 0).onChanged { value in
                player.currentTime =
                  min(1, max(0, value.location.x / max(1, geo.size.width))) * duration
                currentTime = player.currentTime
              })
          }.frame(height: 30)
          Text(timestamp(duration))
          Picker("倍速", selection: $rate) {
            ForEach([Float(0.5), 1, 1.5, 2], id: \.self) { speed in
              Text(String(format: "%g×", speed)).tag(speed)
            }
          }.labelsHidden().frame(width: 72).onChange(of: rate) { player.rate = rate }
        }.monospacedDigit().padding(8).background(.quaternary, in: .capsule)
        .task(id: isPlaying) {
          guard isPlaying else { return }
          while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            currentTime = player.currentTime
            if !player.isPlaying {
              isPlaying = false
              return
            }
          }
        }
      }
      if let error { Text(error).foregroundStyle(.orange) }
    }
    .task {
      do {
        let pcm = try await RecordingFile.read(url)
        bars = await Task.detached {
          pcm.withUnsafeBytes { buffer -> [Double] in
            let samples = buffer.bindMemory(to: Int16.self)
            let step = max(1, samples.count / 110)
            return stride(from: 0, to: samples.count, by: step).map { i in
              var peak = 0
              for sample in samples[i..<min(i + step, samples.count)] {
                peak = max(peak, abs(Int(sample)))
              }
              return sqrt(Double(peak) / 32768)
            }
          }
        }.value
        let audio = try AVAudioPlayer(contentsOf: url)
        audio.enableRate = true
        player = audio
      } catch { self.error = "无法读取录音：" + error.localizedDescription }
    }.onDisappear {
      player?.stop()
      isPlaying = false
    }
  }
}

struct RecordingSettings: View {
  @AppStorage("saveRecordings") private var save = true
  @AppStorage("recordingDays") private var days = 7
  @State private var confirm = false
  @State private var clearAll = false
  @State private var size: Int64 = 0
  private let store = HistoryStore.shared
  var body: some View {
    SettingsCard {
      HStack(spacing: 5) {
        Text("历史记录与存储")
        InfoPopoverButton(
          "本地录音用于回放和重新转写。失败和未完成的录音不会自动清理。关闭保存后，新录音将无法从历史重新转写。",
          title: "历史记录与存储"
        )
      }
    } content: {
      SettingsRow("保存原始录音") {
        Toggle("", isOn: $save)
          .labelsHidden()
          .toggleStyle(.switch)
      }
      Divider().padding(.leading, 16)
      SettingsRow("录音保留时间") {
        Picker("", selection: $days) {
          ForEach([1, 7, 30, 0], id: \.self) { n in Text(n == 0 ? "永久" : "\(n) 天").tag(n) }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .onChange(of: days) { store.expire() }
      }
      Divider().padding(.leading, 16)
      SettingsRow("录音占用") {
        Text(size == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
      .task(id: store.entries.filter { $0.audioSaved == true }.map(\.id)) {
        let entries = store.entries
        size = await Task.detached {
          entries.reduce(Int64(0)) { sum, item in
            guard item.audioSaved == true else { return sum }
            return sum
              + Int64((try? item.audioURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
          }
        }.value
      }
      Divider().padding(.leading, 16)
      SettingsRow("存储管理") {
        HStack(spacing: 8) {
          Button("仅清理录音") {
            clearAll = false
            confirm = true
          }
          Button("清空全部历史", role: .destructive) {
            clearAll = true
            confirm = true
          }
        }
        .disabled(!store.busy.isEmpty)
        .alert(clearAll ? "清空全部历史？" : "清理全部录音？", isPresented: $confirm) {
          Button("删除", role: .destructive) { store.removeAudio(store.entries, clear: clearAll) }
          Button("取消", role: .cancel) {}
        } message: {
          Text(clearAll ? "将永久删除所有文字和录音，包括失败记录。" : "将永久删除包括失败记录在内的录音，保留文字。")
        }
      }
    }
  }
}
