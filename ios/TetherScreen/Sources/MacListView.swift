import SwiftUI

/// 首页：已配对的 Mac 列表，点按进入远程屏幕
struct MacListView: View {
    @Environment(ScreenStore.self) private var store
    @State private var adding = false
    @State private var viewing: MacLink?
    @State private var confirmUnpair: MacLink?

    var body: some View {
        NavigationStack {
            Group {
                if store.links.isEmpty {
                    ScreenPairView()
                } else {
                    list
                }
            }
            .navigationTitle(store.links.isEmpty ? "" : "Tether Screen")
            .toolbar {
                if !store.links.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button { adding = true } label: { Image(systemName: "plus") }
                            .accessibilityLabel("添加 Mac")
                    }
                }
            }
        }
        .sheet(isPresented: $adding) {
            NavigationStack { ScreenPairView(asSheet: true) }
        }
        .fullScreenCover(item: $viewing) { link in
            ViewerView(link: link)
        }
        .confirmationDialog("解除配对", isPresented: Binding(get: { confirmUnpair != nil }, set: { if !$0 { confirmUnpair = nil } }),
                            presenting: confirmUnpair) { link in
            Button("解除配对", role: .destructive) { Task { await store.unpair(link) } }
        } message: { link in
            Text("\(link.macName) 将同时从 Tether 中移除")
        }
        .overlay(alignment: .bottom) {
            if let t = store.toast {
                Text(t).font(.subheadline)
                    .padding(.horizontal, AppSpace.lg).padding(.vertical, AppSpace.sm)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, AppSpace.xxl)
                    .transition(.opacity)
            }
        }
        .task {
            await store.refresh()
            #if DEBUG
            // 仅调试包：模拟器联调用。SIMCTL_CHILD_TETHER_PAIR=<配对链接>、SIMCTL_CHILD_TETHER_OPEN=1
            let env = ProcessInfo.processInfo.environment
            var target: String?
            if let v = env["TETHER_PAIR"], let p = ScreenAPI.parsePairing(v) {
                target = p.agentId
                if !store.links.contains(where: { $0.agentId == p.agentId }), let l = try? await ScreenAPI.shared.pair(p) { store.added(l) }
            }
            if env["TETHER_OPEN"] != nil, let l = store.links.first(where: { $0.agentId == target }) ?? store.links.first { viewing = l }
            #endif
        }
    }

    private var list: some View {
        List {
            Section {
                ForEach(store.links) { link in
                    Button { open(link) } label: { row(link) }
                        .swipeActions {
                            Button("解除配对", role: .destructive) { confirmUnpair = link }
                        }
                }
            }
            Section {
                HStack(spacing: AppSpace.lg) {
                    Link("隐私政策", destination: URL(string: "https://relay.example.com/privacy")!)
                    Link("技术支持", destination: URL(string: "https://relay.example.com/support")!)
                    Spacer()
                    Text("版本 \(ScreenUpdateChecker.current)").foregroundStyle(.secondary)
                }
                .font(.footnote)
                .listRowBackground(Color.clear)
            }
        }
        .refreshable { await store.refresh() }
    }

    private func open(_ link: MacLink) {
        let s = store.states[link.agentId]
        if s?.online == false { store.show("\(link.macName) 未连接"); return }
        viewing = link
    }

    private func row(_ link: MacLink) -> some View {
        let s = store.states[link.agentId]
        return HStack(spacing: AppSpace.md) {
            Image(systemName: "desktopcomputer")
                .font(.title2)
                .foregroundStyle(.white)
                .frame(width: AppSize.avatar, height: AppSize.avatar)
                .background(AppColors.avatar(for: link.macName), in: RoundedRectangle(cornerRadius: AppRadius.sm))
            VStack(alignment: .leading, spacing: AppSpace.xxs) {
                Text(link.macName).font(.headline).foregroundStyle(.primary)
                status(s).font(.subheadline)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.vertical, AppSpace.xs)
    }

    @ViewBuilder private func status(_ s: ScreenStore.MacState?) -> some View {
        if s == nil || (s?.loading == true && s?.online == nil) {
            Text("正在检查").foregroundStyle(.secondary)
        } else if s?.online == false {
            Label("未连接", systemImage: "circle.fill").labelStyle(Dot(color: .secondary)).foregroundStyle(.secondary)
        } else if let d = s?.desktop {
            if !d.installed {
                Text("未安装 Tether Screen").foregroundStyle(AppColors.wait)
            } else if !d.running {
                Text("Tether Screen 未运行").foregroundStyle(AppColors.wait)
            } else if d.screenRecording != true {
                Text("未授予屏幕录制权限").foregroundStyle(AppColors.wait)
            } else {
                Label((d.active ?? 0) > 0 ? "可用 · 有设备正在查看" : "可用", systemImage: "circle.fill")
                    .labelStyle(Dot(color: .green)).foregroundStyle(.secondary)
            }
        } else if let e = s?.error {
            Text(e).foregroundStyle(AppColors.wait).lineLimit(1)
        } else {
            Label("在线", systemImage: "circle.fill").labelStyle(Dot(color: .green)).foregroundStyle(.secondary)
        }
    }
}

private struct Dot: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: AppSpace.xs) {
            Circle().fill(color).frame(width: AppSize.pageDot, height: AppSize.pageDot)
            configuration.title
        }
    }
}
