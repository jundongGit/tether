import SwiftUI

/// 新建项目：在 Mac 上新建会话并自动启动 Claude Code
struct NewProjectView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var folder = ""
    @State private var filter = ""
    @State private var dirs: [WorkDir] = []
    @State private var recent = 30
    @State private var picked = ""
    @State private var busy = false

    private var shownDirs: [WorkDir] {
        let kw = filter.trimmingCharacters(in: .whitespaces).lowercased()
        if !kw.isEmpty { return dirs.filter { $0.label.lowercased().contains(kw) } }
        var list = Array(dirs.prefix(recent))
        if let sel = dirs.first(where: { $0.path == picked }), !list.contains(sel) { list.insert(sel, at: 0) }
        return list
    }

    private var destination: String {
        let base = dirs.first { $0.path == picked }?.label ?? "未选择目录"
        let f = folder.trimmingCharacters(in: .whitespaces)
        return f.isEmpty ? base : base + " / " + f
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("项目名称") {
                    TextField("例如：website", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("工作目录") {
                    TextField("搜索全部目录", text: $filter)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if dirs.isEmpty {
                        ProgressView()
                    } else if shownDirs.isEmpty {
                        Text("无匹配目录").foregroundStyle(.secondary)
                    }
                    ForEach(shownDirs) { d in
                        Button { picked = d.path } label: {
                            HStack {
                                Text(d.label).foregroundStyle(d.path == picked ? AppColors.accent : .primary)
                                Spacer()
                                if d.path == picked {
                                    Image(systemName: "checkmark").foregroundStyle(AppColors.accent)
                                }
                            }
                        }
                    }
                }
                Section {
                    TextField("在所选目录下新建", text: $folder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("新建文件夹（可选）")
                } footer: {
                    Label(destination, systemImage: "folder")
                }
            }
            .navigationTitle("新建项目")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button("建立", action: create)
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || picked.isEmpty)
                    }
                }
            }
            .task {
                do {
                    let d = try await API.shared.dirs()
                    dirs = d.dirs
                    recent = d.recent ?? 30
                    if picked.isEmpty { picked = d.defaultDir }
                } catch {
                    store.show(error.localizedDescription, error: true)
                }
            }
            .interactiveDismissDisabled(busy)
        }
    }

    private func create() {
        let n = name.trimmingCharacters(in: .whitespaces)
        busy = true   // cmux 建 workspace 要几秒，按钮换成转圈，避免以为卡死
        Task {
            do {
                try await API.shared.createProject(name: n, dir: picked, folder: folder.trimmingCharacters(in: .whitespaces))
                store.show("已建立：" + n)
                await store.refresh()
                dismiss()
            } catch {
                store.show(error.localizedDescription, error: true)
            }
            busy = false
        }
    }
}
