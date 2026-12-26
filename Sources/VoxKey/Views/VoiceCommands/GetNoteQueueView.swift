import AppKit
import SwiftUI

struct GetNoteQueueView: View {
  @Environment(\.dismiss) private var dismiss
  private let queue = GetNoteQueue.shared
  @State private var selected: GetNoteQueue.Item?
  @State private var copiedID: UUID?
  @State private var deleting = false
  @State private var errorText: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("得到大脑待保存笔记").font(.title2.bold())
      Text("本机保留未完成的正文。收到有效保存回执后自动移除。")
        .foregroundStyle(.secondary)
      if let message = errorText ?? queue.warning {
        Text(message).foregroundStyle(.orange)
      }
      if queue.items.isEmpty {
        ContentUnavailableView("暂无待保存笔记", systemImage: "tray")
      } else {
        List(queue.items) { item in
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text(queue.activeID == item.id && item.state == .queued ? "正在生成标题" : item.status)
                .font(.headline)
              Spacer()
              Text(item.created.formatted()).foregroundStyle(.secondary)
            }
            if let title = item.title, !title.isEmpty { Text(title).font(.subheadline.bold()) }
            if item.attempts > 0 { Text("已提交 \(item.attempts) 次").font(.caption).foregroundStyle(.secondary) }
            Text(item.content).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let reason = item.reason { Text(reason).foregroundStyle(.orange) }
            HStack {
              Button(copiedID == item.id ? "已复制" : "复制正文") {
                NSPasteboard.general.clearContents()
                if NSPasteboard.general.setString(item.content, forType: .string) {
                  copiedID = item.id
                  errorText = nil
                } else {
                  copiedID = nil
                  errorText = "复制失败，请直接选中正文复制。"
                }
              }
              if queue.activeID != item.id {
                Button("重新提交") {
                  deleting = false
                  selected = item
                }
                Spacer()
                Button("删除本地记录", role: .destructive) {
                  deleting = true
                  selected = item
                }
              }
            }
            .buttonStyle(.bordered)
          }
          .padding(.vertical, 8)
        }
      }
      HStack {
        Spacer()
        Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
      }
    }
    .padding(20)
    .frame(width: 560, height: 450)
    .alert(deleting ? "删除这条本地笔记？" : "确认重新提交？",
      isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
      presenting: selected
    ) { item in
      Button("取消", role: .cancel) {}
      Button(deleting ? "删除" : "重新提交", role: deleting ? .destructive : nil) {
        do {
          if deleting { try queue.remove(item.id) } else { try queue.retry(item.id) }
          errorText = nil
        } catch { errorText = error.localizedDescription }
      }
    } message: { _ in
      Text(deleting ? "删除后无法恢复本机正文，云端笔记不受影响。" : "请先确认得到大脑中没有这条笔记，以免重复创建。")
    }
  }
}
