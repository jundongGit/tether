import SwiftUI

/// 设置：已配对的 Mac、通知范围、Face ID 锁、隐私与支持
struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var lockOn = Prefs.lockEnabled
    @State private var notify: String?
    @State private var unpairing: MacLink?
    @State private var showPair = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac") {
                    ForEach(store.links) { l in
                        Button { store.switchTo(l) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: AppSpace.xxs) {
                                    Text(l.macName).foregroundStyle(.primary)
                                    Text(l.demo ? "演示" : "配对于 " + l.pairedAt.formatted(date: .abbreviated, time: .omitted))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if l.agentId == store.current?.agentId {
                                    Image(systemName: "checkmark").foregroundStyle(AppColors.accent)
                                }
                            }
                        }
                        .swipeActions {
                            Button("解除配对", role: .destructive) { unpairing = l }
                        }
                    }
                    Button { showPair = true } label: { Label("添加 Mac", systemImage: "plus") }
                }

                if let cur = store.current {
                    Section("通知（\(cur.macName)）") {
                        Picker("推送", selection: Binding(get: { notify ?? "all" }, set: setNotify)) {
                            Text("全部").tag("all")
                            Text("仅手机发起的任务").tag("phone")
                            Text("关闭").tag("off")
                        }
                        .disabled(notify == nil)
                    }
                    Section {
                        Button("解除与「\(cur.macName)」的配对", role: .destructive) { unpairing = cur }
                    }
                }

                Section("安全") {
                    Toggle("Face ID 锁", isOn: Binding(get: { lockOn }, set: setLock))
                }

                Section {
                    Link("隐私政策", destination: URL(string: "https://relay.example.com/privacy")!)
                    Link("技术支持", destination: URL(string: "https://relay.example.com/support")!)
                    LabeledContent("版本", value: UpdateChecker.current)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
            .sheet(isPresented: $showPair) { NavigationStack { PairView(asSheet: true) } }
            .alert("解除与「\(unpairing?.macName ?? "")」的配对？", isPresented: Binding(get: { unpairing != nil }, set: { if !$0 { unpairing = nil } }),
                   presenting: unpairing) { l in
                Button("取消", role: .cancel) {}
                Button("解除配对", role: .destructive) {
                    Task {
                        await store.unpair(l)
                        store.show("已解除配对")
                        if store.links.isEmpty { dismiss() }
                    }
                }
            } message: { _ in
                Text("本机保存的密钥将被删除，Mac 上的会话不受影响。")
            }
            .task(id: store.current?.agentId) {
                notify = nil
                notify = (try? await API.shared.settings())?.notify
            }
        }
    }

    private func setNotify(_ v: String) {
        let old = notify
        notify = v
        Task {
            do { try await API.shared.setNotify(v) } catch {
                notify = old
                store.show(error.localizedDescription, error: true)
            }
        }
    }

    private func setLock(_ on: Bool) {
        guard on else { lockOn = false; Prefs.lockEnabled = false; return }
        Task {
            if await AppLock.verify() {
                lockOn = true
                Prefs.lockEnabled = true
            } else {
                store.show("无法验证 Face ID 或设备密码", error: true)
            }
        }
    }
}
