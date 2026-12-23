import SwiftUI

struct CanvasNotebookView: View {
    @ObservedObject var host: Host
    let device: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var notes = [CanvasNote]()
    @State private var current: CanvasNote?
    @State private var text = ""
    @State private var newID = UUID()
    @State private var archived = false
    @State private var enabled = false
    @State private var saving = false
    @State private var error = ""
    @State private var refreshID = UUID()
    @FocusState private var focused: Bool

    private var dirty: Bool { text != (current?.text ?? "") }
    private var conflict: Bool {
        guard let current else { return false }
        return notes.first { $0.id == current.id }?.revision != current.revision
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("笔记本").font(.headline)
                Spacer()
                Toggle("允许配对手机读写全部笔记", isOn: Binding(get: { enabled }, set: {
                    enabled = $0
                    host.shareNotes($0, device: device)
                })).toggleStyle(.switch)
                Button("完成") { dismiss() }.disabled(dirty || saving)
            }
            HStack(spacing: 14) {
                VStack {
                    Picker("查看", selection: $archived) {
                        Text("笔记").tag(false)
                        Text("归档").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).onChange(of: archived) { _, _ in select(nil) }
                    List(notes.filter { $0.archived == archived }) { item in
                        Button { select(item) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.text).lineLimit(1)
                                Text(Date(timeIntervalSince1970: item.modified), style: .relative)
                                    .font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).listRowBackground(current?.id == item.id ? Color.primary.opacity(0.07) : Color.clear)
                    }.listStyle(.sidebar)
                    Button("新建笔记") { archived = false; select(nil); focused = true }
                }.frame(width: 182).disabled(dirty || saving)
                VStack(alignment: .leading) {
                    TextEditor(text: $text).font(.body).focused($focused)
                        .disabled(saving || archived).padding(8).background(.background, in: RoundedRectangle(cornerRadius: 12))
                    if conflict { Text("手机已修改该笔记。可重新读取或将正文另存为新笔记。").foregroundStyle(.secondary) }
                    if !error.isEmpty { Text(error).foregroundStyle(.red) }
                    HStack {
                        if dirty || conflict {
                            Button(conflict ? "重新读取" : "放弃修改") { select(notes.first { $0.id == current?.id }) }
                        } else if current != nil {
                            Button(archived ? "恢复" : "归档") { save(archive: !archived) }
                        }
                        Spacer()
                        Text("\(text.utf8.count) / 8000 字节").font(.caption).foregroundStyle(.secondary)
                        Button(conflict ? "另存为新笔记" : "保存") { save(copy: conflict) }
                            .disabled(!dirty || text.utf8.count > 8000 || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .keyboardShortcut("s")
                    }.disabled(saving)
                }
            }
        }.padding(20).frame(width: 660, height: 430)
        .interactiveDismissDisabled(dirty || saving)
        .task { enabled = host.sharesNotes(device); await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: CanvasNotebook.changed)) { event in
            if event.object as? UUID == device { Task { await refresh() } }
        }
    }

    private func select(_ item: CanvasNote?) {
        current = item
        newID = UUID()
        text = item?.text ?? ""
        error = ""
    }
    private func refresh() async {
        let ticket = UUID()
        refreshID = ticket
        do {
            let list = try await CanvasNotebook.shared.access(device)
            guard refreshID == ticket else { return }
            notes = list
            if let old = current, !dirty && !saving {
                select(list.first { $0.id == old.id && $0.archived == archived })
            }
        } catch { self.error = "读取失败，已保留原文件。" }
    }
    private func save(archive: Bool = false, copy: Bool = false) {
        let base = copy ? nil : current
        let change = CanvasNoteChange(id: base?.id ?? newID, revision: base?.revision, text: text, archived: archive)
        saving = true
        Task {
            defer { saving = false }
            do {
                let list = try await CanvasNotebook.shared.access(device, change: change)
                refreshID = UUID()
                notes = list
                select(list.first { $0.id == change.id && $0.archived == archived })
            } catch let issue as CanvasNotebook.Problem {
                await refresh()
                error = issue.localizedDescription
            } catch { self.error = "无法保存，草稿已保留。" }
        }
    }
}
