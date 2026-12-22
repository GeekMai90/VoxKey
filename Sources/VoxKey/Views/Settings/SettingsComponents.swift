import SwiftUI

struct InfoPopoverButton: View {
  let title: String?
  let message: String
  @State private var isPresented = false

  init(_ message: String, title: String? = nil) {
    self.title = title
    self.message = message
  }

  var body: some View {
    Button {
      isPresented.toggle()
    } label: {
      Image(systemName: "info.circle")
        .foregroundStyle(.secondary)
    }
    .buttonStyle(.plain)
    .popover(isPresented: $isPresented, arrowEdge: .trailing) {
      VStack(alignment: .leading, spacing: 6) {
        if let title {
          Text(title)
            .font(.headline)
        }
        Text(message)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(12)
      .frame(width: 260, alignment: .leading)
    }
  }
}

struct SettingsCard<Header: View, Content: View>: View {
  let header: Header
  let content: Content

  init(
    @ViewBuilder header: () -> Header,
    @ViewBuilder content: () -> Content
  ) {
    self.header = header()
    self.content = content()
  }

  init(
    _ title: String,
    @ViewBuilder content: () -> Content
  ) where Header == Text {
    self.header = Text(title)
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      header
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)

      VStack(spacing: 0) {
        content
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

struct SettingsRow<Label: View, Control: View>: View {
  let label: Label
  let control: Control

  init(
    @ViewBuilder label: () -> Label,
    @ViewBuilder control: () -> Control
  ) {
    self.label = label()
    self.control = control()
  }

  init(
    _ title: String,
    @ViewBuilder control: () -> Control
  ) where Label == Text {
    self.label = Text(title)
    self.control = control()
  }

  var body: some View {
    HStack(spacing: 12) {
      label
        .font(.system(size: 13))
        .foregroundStyle(.primary)
      Spacer(minLength: 12)
      control
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 11)
  }
}

