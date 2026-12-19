import SwiftUI

/// 会话列表（微信式）：不分组筛选，置顶在前、其余按最后一条消息排序；
/// 头像右上角红色数字 = 未读条数，红点 = 需要处理；左滑 / 长按可置顶、标为未读、关闭
struct ProjectListView: View {
    @Environment(AppStore.self) private var store
    @State private var query = ""
    @State private var showNew = false
    @State private var showSettings = false
    @State private var closing: Project?
    @State private var renaming: Project?
    @State private var showMacs = false

    private var shown: [Project] {
        let list = store.sorted
        let kw = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !kw.isEmpty else { return list }
        return list.filter { $0.title.lowercased().contains(kw) || ($0.preview?.text.lowercased().contains(kw) ?? false) }
    }

    private var title: String {
        let name = store.current?.macName ?? "Tether"
        let n = store.unreadTotal
        return n > 0 ? "\(name)(\(n > 99 ? "99+" : String(n)))" : name
    }

    var body: some View {
        List {
            ForEach(shown) { p in
                // 隐藏的 NavigationLink 负责跳转，行尾不出现系统箭头（微信列表没有）
                ZStack {
                    NavigationLink(value: p.ref) { EmptyView() }.opacity(0)
                    ProjectRow(project: p, draft: store.draft(for: p.title))
                }
                    .listRowBackground(p.isPinned ? AppColors.pinnedRow : nil)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if store.isOwner { Button("关闭", role: .destructive) { closing = p } }
                        Button(p.isPinned ? "取消置顶" : "置顶") { store.setPinned(p.ref, !p.isPinned) }
                            .tint(.orange)
                        readButton(p).tint(AppColors.accent)
                    }
                    .contextMenu {
                        Button { store.setPinned(p.ref, !p.isPinned) } label: {
                            Label(p.isPinned ? "取消置顶" : "置顶该聊天", systemImage: p.isPinned ? "pin.slash" : "pin")
                        }
                        readButton(p)
                        if store.isOwner {
                            if !p.isSplit {
                                Button { renaming = p } label: { Label("重命名", systemImage: "pencil") }
                            }
                            Button(role: .destructive) { closing = p } label: {
                                Label("关闭该项目", systemImage: "xmark.circle")
                            }
                        }
                    }
            }
        }
        .listStyle(.plain)
        .renameAlert($renaming)
        // 列表底部留出悬浮按钮的位置，最后一行能滚到按钮上方
        .contentMargins(.bottom, AppSize.fab + AppSpace.xl, for: .scrollContent)
        .overlay {
            if store.loaded && shown.isEmpty {
                if !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else if store.macOnline == false {
                    ContentUnavailableView("Mac 未连接", systemImage: "desktopcomputer.trianglebadge.exclamationmark",
                                           description: Text("Mac 处于睡眠、关机或未联网状态"))
                } else {
                    ContentUnavailableView {
                        Label("暂无项目", systemImage: "tray")
                    } description: {
                        Text("在 Mac 终端执行 tether new")
                    } actions: {
                        Button("新建项目") { showNew = true }.buttonStyle(.borderedProminent)
                    }
                }
            } else if !store.loaded {
                ProgressView()
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索")
        .refreshable { await store.refresh() }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                MacMenu(showPair: $showMacs)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("设置")
            }
        }
        .sheet(isPresented: $showMacs) { NavigationStack { PairView(asSheet: true) } }
        .safeAreaInset(edge: .top) {
            if store.macOnline == false && !store.projects.isEmpty {
                Label("Mac 未连接，显示的是上次的内容", systemImage: "wifi.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, AppSpace.sm)
                    .background(.bar)
            }
        }
        // 新建项目：右下角悬浮按钮
        .overlay(alignment: .bottomTrailing) {
            if store.isOwner { newButton }
        }
        .sheet(isPresented: $showNew) { NewProjectView() }
        .sheet(isPresented: $showSettings) { SettingsView() }
        // 用 alert 不用 confirmationDialog：iOS 26 上 confirmationDialog 会变成气泡，
        // 箭头指向挂载它的整个 List 中心，看起来像指着另一行
        .alert("关闭「\(closing?.title ?? "")」？", isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }),
               presenting: closing) { p in
            Button("取消", role: .cancel) {}
            Button("关闭项目", role: .destructive) {
                Task {
                    do {
                        try await API.shared.close(ref: p.ref)
                        store.show("已关闭")
                        await store.refresh()
                    } catch {
                        store.show(error.localizedDescription, error: true)
                    }
                }
            }
        } message: { _ in
            Text("将结束该项目在 Mac 上的会话。")
        }
        // 首次出现先加载一次（冷启动时 scenePhase 已是 active，onChange 不会触发），之后每 30 秒刷新
        .task {
            await store.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                if store.path.isEmpty { await store.refresh() }
            }
        }
    }

    @ViewBuilder
    /// 新建项目放右下角悬浮按钮：单手拇指够得着，一下就进新建页（仅管理员）
    private var newButton: some View {
        Button { showNew = true } label: {
                Image(systemName: "plus")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: AppSize.fab, height: AppSize.fab)
                    .background(AppColors.accent, in: Circle())
                    .shadow(color: AppColors.fabShadow, radius: AppSpace.sm, y: AppSpace.xs)
            }
            .padding(.trailing, AppSpace.xl)
            .padding(.bottom, AppSpace.xl)
            .accessibilityLabel("新建项目")
    }

    private func readButton(_ p: Project) -> some View {
        if p.hasBadge {
            Button { store.markRead(p.ref) } label: { Label("标为已读", systemImage: "envelope.open") }
        } else {
            Button { store.markUnread(p.ref) } label: { Label("标为未读", systemImage: "envelope.badge") }
        }
    }
}

struct ProjectRow: View {
    let project: Project
    var draft: String?

    var body: some View {
        HStack(spacing: AppSpace.md) {
            Avatar(title: project.title, count: project.unreadCount, dot: project.showsDot)
            VStack(alignment: .leading, spacing: AppSpace.xs) {
                HStack(alignment: .firstTextBaseline, spacing: AppSpace.sm) {
                    Text(project.title)
                        .font(.body)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(Format.listTime(project.sortTime))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                previewText
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, AppSpace.xs)
    }

    /// 摘要行：草稿优先（微信的「[草稿]」），其次是状态前缀 + 最后一条消息
    private var previewText: Text {
        if let draft, !draft.isEmpty {
            return Text("[草稿] ").foregroundColor(AppColors.badge) + Text(oneLine(draft))
        }
        let last = Text(project.preview.map { oneLine($0.text) } ?? "")
        if project.needsConfirm { return Text("[待确认] ").foregroundColor(AppColors.badge) + last }
        if project.isBusy { return Text("[处理中] ").foregroundColor(AppColors.accent) + last }
        return last
    }

    /// 压成一行，并去掉 markdown 标记（**粗体**、`代码`、# 标题），摘要里只留文字
    private func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: #"(\*\*|__|`+|^#{1,6}\s+)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

/// 项目头像：微信式圆角方形，底色按标题固定；右上角未读数字或红点
struct Avatar: View {
    let title: String
    var count = 0
    var dot = false

    var body: some View {
        RoundedRectangle(cornerRadius: AppRadius.avatar, style: .continuous)
            .fill(AppColors.avatar(for: title))
            .frame(width: AppSize.avatar, height: AppSize.avatar)
            .overlay {
                Text(String(title.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .overlay(alignment: .topTrailing) {
                if count > 0 {
                    Text(count > 99 ? "99+" : String(count))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, AppSpace.xs + AppSpace.xxs)
                        .frame(minWidth: AppSize.unreadBadge, minHeight: AppSize.unreadBadge)
                        .background(AppColors.badge, in: Capsule())
                        .fixedSize()
                        .alignmentGuide(.top) { $0.height / 2 }
                        .alignmentGuide(.trailing) { $0.width / 2 }
                } else if dot {
                    Circle()
                        .fill(AppColors.badge)
                        .frame(width: AppSize.avatarBadge, height: AppSize.avatarBadge)
                        .alignmentGuide(.top) { $0.height / 2 }
                        .alignmentGuide(.trailing) { $0.width / 2 }
                }
            }
    }
}

/// 项目改名弹窗：列表长按菜单与对话页「更多操作」共用
struct RenameAlert: ViewModifier {
    @Environment(AppStore.self) private var store
    @Binding var project: Project?
    @State private var name = ""

    func body(content: Content) -> some View {
        content
            .alert("重命名项目", isPresented: Binding(get: { project != nil }, set: { if !$0 { project = nil } }), presenting: project) { p in
                TextField("项目名称", text: $name)
                Button("取消", role: .cancel) {}
                Button("确定") { store.rename(p.ref, to: name) }
            }
            .onChange(of: project) { _, p in if let p { name = p.title } }
    }
}

extension View {
    func renameAlert(_ project: Binding<Project?>) -> some View { modifier(RenameAlert(project: project)) }
}

/// 左上角：切换 Mac、添加 Mac
struct MacMenu: View {
    @Environment(AppStore.self) private var store
    @Binding var showPair: Bool

    var body: some View {
        Menu {
            ForEach(store.links) { l in
                Button { store.switchTo(l) } label: {
                    if l.agentId == store.current?.agentId { Label(l.macName, systemImage: "checkmark") } else { Text(l.macName) }
                }
            }
            Divider()
            Button { showPair = true } label: { Label("添加 Mac", systemImage: "plus") }
        } label: {
            Image(systemName: store.macOnline == false ? "desktopcomputer.trianglebadge.exclamationmark" : "desktopcomputer")
        }
        .accessibilityLabel("切换 Mac")
    }
}
