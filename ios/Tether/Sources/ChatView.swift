import SwiftUI
import PhotosUI
import Photos
import UniformTypeIdentifiers
import AVFoundation

/// 对话页：上面是对话气泡（或终端画面），底部 Claude App 式输入框
struct ChatView: View {
    let ref: String

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var chat: Chat?
    @State private var screen: String?
    @State private var terminal = false        // false = 对话，true = 终端画面
    @State private var autoTerminal = false    // 因暂无会话记录自动退回的终端画面（新建项目刚启动时）：记录出现后自动切回对话
    @State private var loading = true
    @State private var choosing = false
    @State private var outbox: [Outgoing] = []          // 本地气泡：排队 / 发送中 / 已发出待落盘 / 失败
    @State private var pumping = false
    @State private var aliases: [String: String] = [:]  // 会话记录里的消息 → 对应本地气泡的标识，替换时不闪
    @State private var burstUntil = Date.distantPast    // 刚发完的一小段时间加快刷新
    @State private var expanded: Set<String> = []       // 按消息标识记，新消息进来不会错位
    @State private var older: [ChatMessage] = []        // 往上翻加载的更早消息
    @State private var olderHasMore: Bool?
    @State private var loadingOlder = false
    @State private var anchorKey: String?               // 加载更早消息后保持在原来那条
    @State private var confirmClose = false
    @State private var renaming: Project?
    @State private var jumpToBottom = 0                 // 打开页面、拿到最新数据时各跳一次到底部
    @State private var freshLoaded = false
    @State private var switchingModel: String?          // 正在切换到的模型

    private var project: Project? { store.project(ref) }
    private var busy: Bool { chat?.status == "busy" || outbox.contains { $0.state != .failed } }
    private var prompt: Prompt? { terminal ? nil : chat?.prompt }
    private var rows: [ChatRow] {
        let recent = chat?.messages ?? []
        let first = recent.first?.at ?? .infinity
        let server = (older.filter { $0.at < first } + recent).map { ChatRow(key: aliases[$0.key] ?? $0.key, message: $0) }
        return server + outbox.map { ChatRow(key: $0.key, message: $0.message, state: $0.state) }
    }
    private var messages: [ChatMessage] { rows.map(\.message) }
    private var canLoadOlder: Bool { (older.isEmpty ? chat?.hasMore : olderHasMore) == true }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if terminal { terminalBody } else { chatBody }
                Color.clear.frame(height: 1).id("bottom")
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .background(AppColors.page)
            // 只在末尾来了新消息时滚到底；往上翻加载更早消息时不动
            .onChange(of: rows.last?.key) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            // 内容高度在首屏渲染后还会变（富文本排版、图片占位），分几次补跳，保证落在最新一条
            .onChange(of: jumpToBottom) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
                Task {
                    for delay in [0.1, 0.3, 0.6] {
                        try? await Task.sleep(for: .seconds(delay))
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .onChange(of: older.count) { _, _ in
                if let k = anchorKey { proxy.scrollTo(k, anchor: .top) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // 输入栏自己持有输入文字：打字只重绘输入栏，不牵动整个对话列表
                Composer(draftKey: project?.title, prompt: prompt, busy: busy, choosing: choosing,
                         onSend: { text, images in enqueue(text, images: images) },
                         onStop: sendEsc,
                         onChoose: choose,
                         onCancel: cancelPrompt,
                         onNav: navigatePrompt,
                         onFocus: { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } })
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { dirBar }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: AppSpace.xxs) {
                    Text(project?.title ?? "").font(.headline).lineLimit(1)
                    statusLine.font(.caption2)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    terminal.toggle()
                    autoTerminal = false
                    Task { await load() }
                } label: {
                    Image(systemName: terminal ? "bubble.left.and.bubble.right" : "apple.terminal")
                }
                .accessibilityLabel(terminal ? "对话" : "终端画面")
                if store.isOwner {
                    Menu {
                        if let p = project, !p.isSplit {
                            Button { renaming = p } label: { Label("重命名", systemImage: "pencil") }
                        }
                        Button(role: .destructive) { confirmClose = true } label: {
                            Label("关闭项目", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多操作")
                }
            }
        }
        .renameAlert($renaming)
        .alert("关闭「\(project?.title ?? "")」？", isPresented: $confirmClose) {
            Button("取消", role: .cancel) {}
            Button("关闭项目", role: .destructive) { closeProject() }
        } message: {
            Text("将结束该项目在 Mac 上的会话。")
        }
        .onAppear {
            store.viewingRef = ref
            store.markRead(ref)
            // 先显示上次缓存的对话，网络回来再换成最新的
            if chat == nil, let t = project?.title, let c = Cache.chat(title: t) {
                chat = c
                loading = false
            }
            jumpToBottom += 1
        }
        .onDisappear { if store.viewingRef == ref { store.viewingRef = nil } }
        // 轮询：终端画面 3 秒一次（看的就是实时输出）；对话在干活时 4 秒，空闲 10 秒。
        // 内容没变时服务端回 304，不重传。离开页面自动取消
        .task(id: ref) {
            await load()
            while !Task.isCancelled {
                let fast = Date() < burstUntil
                try? await Task.sleep(for: .seconds(fast ? 1 : terminal ? 3 : busy || prompt != nil ? 4 : 10))
                if Task.isCancelled { break }
                await load()
            }
        }
    }

    // MARK: 状态行

    private var statusLine: some View {
        Group {
            if prompt != nil {
                Text("等待确认").foregroundStyle(AppColors.wait)
            } else if busy {
                Text("正在处理").foregroundStyle(AppColors.accent)
            } else if project?.isWaiting == true {
                Text("等待回复").foregroundStyle(AppColors.wait)
            } else if let t = project?.activeAt, t > 0 {
                Text("最后活动 \(Format.ago(t))前").foregroundStyle(.secondary)
            } else {
                Text(" ")
            }
        }
    }

    // MARK: 项目目录

    /// 导航栏下方一行：项目所在目录，点按复制完整路径
    @ViewBuilder private var dirBar: some View {
        if let cwd = project?.cwd, !cwd.isEmpty {
            HStack(spacing: AppSpace.md) {
                Button {
                    UIPasteboard.general.string = cwd
                    store.show("已复制路径")
                } label: {
                    HStack(spacing: AppSpace.xs) {
                        Image(systemName: "folder")
                        Text(Format.shortPath(cwd))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("项目目录 \(cwd)，点按复制")
                modelMenu
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, AppSpace.lg)
            .padding(.vertical, AppSpace.xs + AppSpace.xxs)
            .background(.bar)
        }
    }

    /// 目录栏右侧：当前模型，点开可切换（只对本会话生效）
    @ViewBuilder private var modelMenu: some View {
        if let current = chat?.model, let models = chat?.models, !models.isEmpty {
            Menu {
                ForEach(models, id: \.self) { m in
                    Button { switchModel(m) } label: {
                        if m == current { Label(m, systemImage: "checkmark") } else { Text(m) }
                    }
                    .disabled(m == current)
                }
            } label: {
                HStack(spacing: AppSpace.xxs) {
                    if switchingModel != nil { ProgressView().controlSize(.mini) } else { Image(systemName: "cpu") }
                    Text(switchingModel ?? current).lineLimit(1)
                    Image(systemName: "chevron.down").imageScale(.small)
                }
                .fixedSize()
            }
            .disabled(switchingModel != nil || busy || prompt != nil)
            .accessibilityLabel("当前模型 \(current)，点按切换")
        }
    }

    private func switchModel(_ m: String) {
        switchingModel = m
        Task {
            defer { switchingModel = nil }
            do {
                try await API.shared.setModel(ref: ref, model: m)
                await load()
                store.show("已切换到 \(m)")
            } catch {
                store.show(error.localizedDescription, error: true)
            }
        }
    }

    // MARK: 对话

    // 不用 LazyVStack：配合「默认停在底部」，缓存内容换成最新内容、高度一变，视口会落到内容外面，
    // 打开对话一片空白，要手动滑一下才出来。每页 30 条，普通 VStack 的开销可以接受
    private var chatBody: some View {
        VStack(spacing: AppSpace.md) {
            if loading && chat == nil {
                ProgressView().padding(.top, AppSpace.xxl * 3)
            } else if messages.isEmpty {
                Text("暂无对话")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, AppSpace.xxl * 3)
            }
            if canLoadOlder {
                Button { loadOlder() } label: {
                    if loadingOlder { ProgressView().controlSize(.small) } else { Text("加载更早的消息") }
                }
                .font(.footnote)
                .disabled(loadingOlder)
                .padding(.vertical, AppSpace.xs)
            }
            let rs = rows
            // 最近两条 Claude 回复完整显示，更早的长回复折叠
            let keep = Set(rs.filter { !$0.message.isUser }.suffix(2).map(\.key))
            ForEach(Array(rs.enumerated()), id: \.element.key) { i, row in
                let m = row.message
                if m.at > 0 && (i == 0 || !Format.sameDay(rs[i - 1].message.at, m.at)) {
                    Text(Format.clock(m.at))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, AppSpace.xs)
                }
                let foldable = !m.isUser && !keep.contains(row.key) && m.text.count > 120
                Bubble(message: m, collapsed: foldable && !expanded.contains(row.key),
                       images: SentImages.of(row.key) ?? SentImages.of(m.key) ?? [],
                       dimmed: row.state == .queued || row.state == .sending,
                       mark: row.state.map { AnyView(outgoingMark($0, key: row.key)) })
                    .id(row.key)
                if foldable {
                    Button(expanded.contains(row.key) ? "收起" : "展开") {
                        if expanded.contains(row.key) { expanded.remove(row.key) } else { expanded.insert(row.key) }
                    }
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, AppSpace.xs)
                    .padding(.top, -AppSpace.sm)
                }
            }
            if busy && !messages.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: AppSpace.sm) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: AppSpace.xxs) {
                        Text("正在处理").font(.footnote).foregroundStyle(.secondary)
                        if let a = chat?.activity, !a.isEmpty {
                            Text(a)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, AppSpace.lg)
        .padding(.vertical, AppSpace.md)
    }

    // MARK: 终端画面

    private var terminalBody: some View {
        Group {
            if let screen {
                Text(screen.isEmpty ? "(空)" : screen)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(AppSpace.md)
                    .background(AppColors.card, in: RoundedRectangle(cornerRadius: AppRadius.md))
            } else {
                ProgressView().padding(.top, AppSpace.xxl * 3)
            }
        }
        .padding(AppSpace.lg)
    }

    // MARK: 发送状态

    /// 本地气泡左侧的状态：排队/发送中转圈，失败显示红色叹号，点开可重发或删除
    @ViewBuilder private func outgoingMark(_ st: Outgoing.State, key: String) -> some View {
        switch st {
        case .queued, .sending:
            ProgressView().controlSize(.mini)
        case .sent:
            EmptyView()
        case .failed:
            Menu {
                Button { retry(key) } label: { Label("重新发送", systemImage: "arrow.clockwise") }
                Button(role: .destructive) { outbox.removeAll { $0.key == key } } label: { Label("删除", systemImage: "trash") }
            } label: {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(AppColors.danger)
            }
            .accessibilityLabel("发送失败")
        }
    }

    // MARK: 动作

    private func choose(_ o: Prompt.Option) {
        guard !choosing else { return }
        choosing = true
        Task {
            do {
                try await API.shared.choose(ref: ref, option: o.n)
                store.show("已选择：" + o.label)
                try? await Task.sleep(for: .seconds(1))
                await load()
            } catch {
                store.show(error.localizedDescription, error: true)
                await load()
            }
            choosing = false
        }
    }

    private func load() async {
        // 发出一分钟还没出现在会话记录里的气泡（多半没进到 Claude）撤掉，免得一直挂着
        let now = Date().timeIntervalSince1970 * 1000
        outbox.removeAll { $0.state == .sent && now - $0.sentAt > 60_000 }
        do {
            if terminal && autoTerminal, let c = try await API.shared.chat(ref: ref) {
                terminal = false
                autoTerminal = false
                reconcile(c)
                chat = c
                jumpToBottom += 1
            } else if terminal {
                screen = try await API.shared.screen(ref: ref).excerpt
            } else {
                let c = try await API.shared.chat(ref: ref)
                guard let c else {
                    // 没有对应的 Claude 会话（普通 shell 等）：退回终端画面
                    terminal = true
                    autoTerminal = true
                    screen = try await API.shared.screen(ref: ref).excerpt
                    loading = false
                    return
                }
                // 与赋值放在同一轮里：本地气泡换成正式记录只渲染一次，不闪
                reconcile(c)
                if c != chat {
                    chat = c
                    store.markRead(ref)
                    if let t = project?.title { Cache.save(chat: c, title: t) }
                }
                if !freshLoaded {
                    freshLoaded = true
                    jumpToBottom += 1
                }
            }
        } catch APIError.unauthorized {
            await store.refresh()
        } catch {
            if chat == nil && screen == nil { store.show(error.localizedDescription, error: true) }
        }
        loading = false
    }

    /// 会话记录里出现了刚发出的话：按发送顺序认领，记下别名，列表里沿用本地气泡的标识
    private func reconcile(_ c: Chat) {
        var users = c.messages.filter { $0.isUser && aliases[$0.key] == nil }
        for p in outbox where p.state == .sent {
            guard let i = users.firstIndex(where: { $0.at >= p.sentAt - 5000 }) else { break }
            aliases[users[i].key] = p.key
            SentImages.link(users[i].key, to: p.key)
            users.remove(at: i)
            outbox.removeAll { $0.id == p.id }
        }
    }

    /// 往上翻：取当前最早一条之前的 30 条
    private func loadOlder() {
        guard !loadingOlder, let first = messages.first(where: { $0.at > 0 }) else { return }
        loadingOlder = true
        Task {
            do {
                if let c = try await API.shared.chat(ref: ref, before: first.at) {
                    anchorKey = first.key
                    older = c.messages + older
                    olderHasMore = c.hasMore ?? false
                } else {
                    olderHasMore = false
                }
            } catch {
                store.show(error.localizedDescription, error: true)
            }
            loadingOlder = false
        }
    }

    /// 发送：气泡立刻上屏，请求进队列按顺序在后台发，不挡输入
    private func enqueue(_ raw: String, images: [Attachment]) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty else { return }
        let item = Outgoing(text: text, images: images)
        let thumbs = images.filter(\.isImage).compactMap(\.thumb)
        if !thumbs.isEmpty { SentImages.save(thumbs, for: item.key) }
        outbox.append(item)
        pump()
    }

    private func retry(_ key: String) {
        guard let i = outbox.firstIndex(where: { $0.key == key }) else { return }
        outbox[i].state = .queued
        pump()
    }

    private func pump() {
        guard !pumping, let i = outbox.firstIndex(where: { $0.state == .queued }) else { return }
        pumping = true
        outbox[i].state = .sending
        let item = outbox[i]
        Task {
            do {
                var paths: [String] = [], files: [String] = []
                for a in item.images {
                    if let jpeg = a.jpeg {
                        paths.append(try await withNetworkRetry { try await API.shared.upload(jpeg: jpeg) })
                    } else if let data = a.fileData, let name = a.fileName {
                        files.append(try await withNetworkRetry { try await API.shared.upload(file: data, name: name) })
                    }
                }
                let start = Date().timeIntervalSince1970 * 1000
                let rid = item.id.uuidString
                try await withNetworkRetry { try await API.shared.reply(ref: ref, text: item.text, images: paths, files: files, requestId: rid) }
                if let j = outbox.firstIndex(where: { $0.id == item.id }) {
                    outbox[j].state = .sent
                    outbox[j].sentAt = start
                }
                if terminal { store.show("已发送：" + item.shown) }
                burstUntil = Date().addingTimeInterval(10)
                pumping = false
                pump()
                try? await Task.sleep(for: .milliseconds(300))
                await load()
            } catch APIError.unauthorized {
                pumping = false
                await store.refresh()
            } catch {
                // 后面排队的也停下标失败，免得顺序错乱；由用户逐条重发或删除
                for j in outbox.indices where outbox[j].state == .sending || outbox[j].state == .queued {
                    outbox[j].state = .failed
                }
                pumping = false
                store.show(error.localizedDescription, error: true)
            }
        }
    }

    /// 网络错误自动重试（共 3 次）。发送带 requestId，服务端去重，重试是安全的
    private func withNetworkRetry<T>(_ op: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do { return try await op() } catch APIError.network where attempt < 2 {
                attempt += 1
                try? await Task.sleep(for: .milliseconds(1200 * attempt))
            }
        }
    }

    /// 多题切换：等同终端里按左右方向键切换标签
    private func navigatePrompt(_ key: String) {
        guard !choosing else { return }
        choosing = true
        Task {
            do {
                try await API.shared.key(ref: ref, key: key)
                try? await Task.sleep(for: .milliseconds(600))
            } catch {
                store.show(error.localizedDescription, error: true)
            }
            await load()
            choosing = false
        }
    }

    /// 选择题右上角的关闭：等同终端里按 Esc 取消选择
    private func cancelPrompt() {
        guard !choosing else { return }
        choosing = true
        Task {
            do {
                try await API.shared.reject(ref: ref)
                store.show("已取消选择")
            } catch {
                store.show(error.localizedDescription, error: true)
            }
            await load()
            choosing = false
        }
    }

    private func sendEsc() {
        Task {
            do {
                try await API.shared.key(ref: ref, key: "Escape")
                store.show("已停止")
                burstUntil = Date().addingTimeInterval(5)
                await load()
            } catch {
                store.show(error.localizedDescription, error: true)
            }
        }
    }

    private func closeProject() {
        Task {
            do {
                try await API.shared.close(ref: ref)
                store.show("已关闭")
                dismiss()
                await store.refresh()
            } catch {
                store.show(error.localizedDescription, error: true)
            }
        }
    }
}

/// 对话气泡：我的话靠右蓝底，Claude 的话靠左卡片底
struct Bubble: View {
    let message: ChatMessage
    var collapsed = false
    var images: [UIImage] = []  // 本机发出的图片缩略图：还没进会话记录时显示，进了之后作为取图期间的占位
    var dimmed = false          // 还没发出去
    var mark: AnyView? = nil    // 气泡左侧的发送状态
    @State private var viewing: ViewerTarget?
    @Environment(AppStore.self) private var store

    /// 发送人：只标别人发的。管理员看协作者的消息、协作者看管理员和其他协作者的消息
    private var sender: String? {
        guard message.isUser, let me = store.me else { return nil }
        let who = message.from ?? me.ownerName
        if me.owner { return message.from }
        return who == me.name && message.from != nil ? nil : who
    }

    /// 会话记录里有图就用记录里的（随时可看），否则用本机缩略图
    private var items: [ChatImage] {
        if let names = message.images, !names.isEmpty { return names.map { .remote($0) } }
        return images.map { .local($0) }
    }

    var body: some View {
        HStack(alignment: .center, spacing: AppSpace.xs) {
            if let mark { mark }
            VStack(alignment: message.isUser ? .trailing : .leading, spacing: AppSpace.xs) {
                if let sender {
                    Text(sender).font(.caption).foregroundStyle(.secondary)
                }
                if !items.isEmpty { imageGrid }
                ForEach(message.files ?? [], id: \.id) { FileCard(file: $0) }
                if !shownText.isEmpty { bubble }
            }
            .opacity(dimmed ? 0.7 : 1)
        }
        .frame(maxWidth: .infinity, alignment: message.isUser ? .trailing : .leading)
        .padding(.leading, message.isUser ? AppSize.bubbleGutter : 0)
        .fullScreenCover(item: $viewing) { t in ImageViewer(items: items, index: t.id) }
    }

    private var shownText: String {
        items.isEmpty ? message.text
            : message.text.replacingOccurrences(of: "[图片]", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 图片：单张大图，多张每行三张的小方块。Claude 发来的单张图多是效果图、截图，按原比例显示不裁切
    private var imageGrid: some View {
        let all = items
        let single = all.count == 1
        let fit = single && !message.isUser
        let side = fit ? AppSize.sharedImage : single ? AppSize.sentImage : AppSize.sentImageGrid
        let cols = Array(repeating: GridItem(.fixed(side), spacing: AppSpace.xs), count: min(all.count, 3))
        return LazyVGrid(columns: cols, alignment: message.isUser ? .trailing : .leading, spacing: AppSpace.xs) {
            ForEach(all.indices, id: \.self) { i in
                ChatThumb(item: all[i], placeholder: images.count == all.count ? images[i] : nil, side: side, fit: fit)
                    .contentShape(Rectangle())
                    .onTapGesture { viewing = ViewerTarget(id: i) }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("图片 \(i + 1)")
            }
        }
        .fixedSize()
    }

    @ViewBuilder private var bubble: some View {
        if message.isUser { userBubble } else {
            // Claude 的回复与 Claude App 一致：不加气泡，正文直接铺在页面上
            content
                .font(.body)
                .foregroundStyle(Color.primary)
                .tint(AppColors.accent)
                .padding(.horizontal, AppSpace.xxs)
        }
    }

    /// 我的消息（Claude App 式）：浅灰圆角气泡、深色文字，四角同一圆角、不带尾巴
    private var userBubble: some View {
        content
            .font(.body)
            .foregroundStyle(Color.primary)
            .tint(AppColors.accent)   // 链接颜色；点击由系统用 Safari 打开
            .padding(.horizontal, AppSpace.lg)
            .padding(.vertical, AppSpace.sm + AppSpace.xxs)
            .background(AppColors.userBubble, in: RoundedRectangle(cornerRadius: AppRadius.userBubble, style: .continuous))
    }

    /// Claude 的回复按 ``` 切段：正文走 markdown，代码块等宽字体 + 底色、可横向滚动；折叠时只显示前几行正文
    @ViewBuilder private var content: some View {
        if message.isUser {
            SelectableLabel(text: Format.linked(shownText), color: .label, link: UIColor(AppColors.accent), document: true)
        } else if collapsed {
            Text(Format.markdown(Format.stripFences(message.text)))
                .lineSpacing(AppText.lineSpacing)
                .lineLimit(5)
        } else {
            let segs = Format.segments(message.text)
            VStack(alignment: .leading, spacing: AppText.paragraphSpacing) {
                ForEach(segs.indices, id: \.self) { i in
                    switch segs[i] {
                    case .text(let t):
                        SelectableLabel(text: Format.markdown(t), color: .label, link: UIColor(AppColors.accent), document: true)
                    case .code(let c):
                        CodeBlock(code: c)
                    }
                }
            }
        }
    }
}

/// 确认框：要确认的内容 + 每个选项一个按钮。按钮发的是选项编号，服务端核对确认框仍在才会按下
struct PromptCard: View {
    let prompt: Prompt
    var disabled = false
    let onChoose: (Prompt.Option) -> Void
    var onClose: () -> Void = {}
    var onOther: () -> Void = {}
    var onNav: (String) -> Void = { _ in }   // "Left" 上一题 / "Right" 下一题

    @State private var contentHeight: CGFloat = 0

    var body: some View {
        // 题目和说明全文显示；内容高过屏幕一定比例时在卡片内滚动，不把输入框挤出屏幕
        ScrollView {
            content
                .padding(AppSpace.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(contentHeight, UIScreen.main.bounds.height * AppSize.promptMaxHeight))
        // 多题时左右滑动切换：右滑上一题、左滑下一题；以横向为主才算，不干扰卡片内上下滚动
        .simultaneousGesture(DragGesture(minimumDistance: AppSize.swipeMin).onEnded { v in
            guard let nav = prompt.nav, !disabled else { return }
            let w = v.translation.width, h = v.translation.height
            guard abs(w) > AppSize.swipeTrigger, abs(w) > abs(h) * 1.5 else { return }
            if w > 0, nav.canPrev { onNav("Left") } else if w < 0, nav.canNext { onNav("Right") }
        })
        .background(AppColors.card, in: RoundedRectangle(cornerRadius: radius))
        .overlay(RoundedRectangle(cornerRadius: radius).stroke(AppColors.line, lineWidth: 0.5))
    }

    private var radius: CGFloat { prompt.isQuestion ? AppRadius.promptCard : AppRadius.md }

    @ViewBuilder private var content: some View {
        if prompt.isQuestion {
            questionCard
                .padding(.horizontal, AppSpace.sm)
                .padding(.vertical, AppSpace.xs)
        } else {
            screenPrompt
        }
    }

    // MARK: 选择题（Claude App 式）：题号 + 关闭、大标题、选项列表、「其他」、右下角下一题 / 提交

    private var questionCard: some View {
        let full = prompt.full
        let title = full?.question ?? prompt.question
        let choices = prompt.options.filter { $0.n != 0 }
        let submit = prompt.options.first { $0.n == 0 }
        return VStack(alignment: .leading, spacing: AppSpace.lg) {
            HStack(spacing: AppSpace.sm) {
                if let nav = prompt.nav {
                    navButton("chevron.left", label: "上一题", key: "Left", enabled: nav.canPrev)
                    if let t = nav.label {
                        Text(t)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    navButton("chevron.right", label: "下一题", key: "Right", enabled: nav.canNext)
                } else if let full, full.total > 1 {
                    Text("\(full.index) / \(full.total)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let h = full?.header, !h.isEmpty {
                    Text(h)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, AppSpace.sm)
                        .padding(.vertical, AppSpace.xxs)
                        .background(AppColors.page, in: Capsule())
                }
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: AppSize.sheetClose, height: AppSize.sheetClose)
                        .background(AppColors.card, in: Circle())
                        .overlay(Circle().stroke(AppColors.line, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .accessibilityLabel("取消选择")
            }
            Text(title)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            VStack(spacing: 0) {
                ForEach(Array(choices.enumerated()), id: \.element.id) { i, o in
                    if i > 0 { Divider() }
                    Button { onChoose(o) } label: { choiceRow(o) }
                        .buttonStyle(.plain)
                        .disabled(disabled)
                }
                if prompt.freeText != nil {
                    Divider()
                    Button(action: onOther) {
                        Text("其他")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, AppSpace.lg)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                }
            }
            if let submit {
                HStack {
                    Spacer(minLength: 0)
                    Button { onChoose(submit) } label: {
                        HStack(spacing: AppSpace.sm) {
                            Text(submit.label)
                            Image(systemName: "arrow.right")
                        }
                        .font(.body.weight(.medium))
                        .foregroundStyle(AppColors.solidButtonText)
                        .padding(.horizontal, AppSpace.xxl)
                        .frame(height: AppSize.promptNext)
                        .background(AppColors.solidButton.opacity(disabled ? 0.4 : 1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                }
            }
        }
    }

    private func navButton(_ icon: String, label: String, key: String, enabled: Bool) -> some View {
        Button { onNav(key) } label: {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: AppSize.sheetClose, height: AppSize.sheetClose)
                .background(AppColors.card, in: Circle())
                .overlay(Circle().stroke(AppColors.line, lineWidth: 0.5))
                .opacity(enabled ? 1 : 0.3)
        }
        .buttonStyle(.plain)
        .disabled(disabled || !enabled)
        .accessibilityLabel(label)
    }

    /// 一个选项：标题 + 完整说明；多选题右侧是勾选圈
    private func choiceRow(_ o: Prompt.Option) -> some View {
        let src = prompt.full?.options.first { $0.n == o.n }
        let checked: Bool? = o.label.hasPrefix("☑") ? true : o.label.hasPrefix("☐") ? false : nil
        let label = src?.label ?? (checked == nil ? o.label : String(o.label.dropFirst(2)))
        let desc = src?.description ?? o.detail ?? ""
        return HStack(alignment: .top, spacing: AppSpace.md) {
            VStack(alignment: .leading, spacing: AppSpace.xs) {
                Text(label)
                    .font(.body.weight(.semibold))
                    .multilineTextAlignment(.leading)
                if !desc.isEmpty {
                    Text(desc)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if let checked {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(checked ? AppColors.accent : Color.secondary)
            }
        }
        .padding(.vertical, AppSpace.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    // MARK: 读屏结果：权限确认，或取不到原文的选择题

    private var screenPrompt: some View {
        VStack(alignment: .leading, spacing: AppSpace.sm) {
            HStack(spacing: AppSpace.sm) {
                Image(systemName: prompt.isQuestion ? "questionmark.circle.fill" : "exclamationmark.shield.fill")
                    .foregroundStyle(AppColors.wait)
                Text(prompt.isQuestion ? "需要选择" : (prompt.context.first ?? "需要确认"))
                    .font(.subheadline.weight(.semibold))
            }
            let details = prompt.isQuestion ? prompt.context : Array(prompt.context.dropFirst())
            if !details.isEmpty {
                Text(details.joined(separator: "\n"))
                    .font(prompt.isQuestion ? .footnote : .system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if !prompt.question.isEmpty {
                Text(prompt.question).font(.subheadline)
            }
            VStack(spacing: AppSpace.xs) {
                ForEach(prompt.options) { o in
                    Button { onChoose(o) } label: { row(o) }
                        .buttonStyle(.plain)
                        .disabled(disabled)
                }
            }
        }
    }

    private func row(_ o: Prompt.Option) -> some View {
        let deny = !prompt.isQuestion && o.label.hasPrefix("No")
        let tint = deny ? AppColors.danger : AppColors.accent
        return HStack(alignment: .firstTextBaseline, spacing: AppSpace.sm) {
            Text("\(o.n)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: AppSize.optionIndex, height: AppSize.optionIndex)
                .background(tint, in: Circle())
            VStack(alignment: .leading, spacing: AppSpace.xxs) {
                Text(o.label)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(deny ? AppColors.danger : Color.primary)
                    .multilineTextAlignment(.leading)
                if let d = o.detail {
                    Text(d).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, AppSpace.md)
        .padding(.vertical, AppSpace.sm)
        .background(AppColors.page, in: RoundedRectangle(cornerRadius: AppRadius.sm))
        .contentShape(Rectangle())
    }
}

/// 待发送的附件：图片选中时就压缩好（长边 ≤ 2048、JPEG）；其它文件（PDF / Word / 表格 / 压缩包…）原样上传
struct Attachment: Identifiable {
    let id = UUID()
    let jpeg: Data?
    let thumb: UIImage?
    let fileName: String?
    let fileData: Data?

    var isImage: Bool { jpeg != nil }

    /// thumb：视频的首帧，输入框里显示用（发送时仍按文件上传）
    init(fileName: String, data: Data, thumb: UIImage? = nil) {
        jpeg = nil
        self.thumb = thumb
        self.fileName = fileName
        fileData = data
    }

    init?(data: Data) {
        guard let src = UIImage(data: data) else { return nil }
        self.init(image: src)
    }

    init?(image src: UIImage) {
        let side = max(src.size.width, src.size.height)
        let scale = min(1, AppSize.imageMaxSide / max(side, 1))
        let size = CGSize(width: (src.size.width * scale).rounded(), height: (src.size.height * scale).rounded())
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in src.draw(in: CGRect(origin: .zero, size: size)) }
        guard let jpeg = img.jpegData(compressionQuality: 0.8) else { return nil }
        self.jpeg = jpeg
        self.thumb = img
        fileName = nil
        fileData = nil
    }
}

extension Attachment {
    /// 相册里的视频：没有原文件名时按时间命名
    static func video(data: Data, ext: String, name: String? = nil) -> Attachment {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let fileName = name ?? "视频-\(f.string(from: Date())).\(ext)"
        return Attachment(fileName: fileName, data: data, thumb: videoThumb(data: data, ext: ext))
    }

    /// 视频首帧：写到临时文件再取帧
    static func videoThumb(data: Data, ext: String) -> UIImage? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + (ext.isEmpty ? "mov" : ext))
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? data.write(to: url)) != nil else { return nil }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: AppSize.attachThumb * 3, height: AppSize.attachThumb * 3)
        guard let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// 一条本地待发的话
struct Outgoing: Identifiable {
    enum State { case queued, sending, sent, failed }
    let id = UUID()
    let text: String
    let images: [Attachment]
    let createdAt = Date().timeIntervalSince1970 * 1000
    var sentAt: Double = 0
    var state: State = .queued

    var key: String { "local-\(id.uuidString)" }
    var shown: String {
        (images.map { $0.isImage ? "[图片]" : "[文件] " + ($0.fileName ?? "") } + (text.isEmpty ? [] : [text])).joined(separator: " ")
    }
    var message: ChatMessage { ChatMessage(role: "user", text: shown, at: createdAt) }
}

/// 列表里的一行：key 是显示用的稳定标识（正式记录会沿用本地气泡的标识）
struct ChatRow {
    let key: String
    let message: ChatMessage
    var state: Outgoing.State?
}

/// 本机发出的图片缩略图，按消息标识记；正式记录接替本地气泡时一并挂到正式记录的标识上，
/// 在正式记录的图片取回之前当占位用。只在本次运行内有效
@MainActor enum SentImages {
    private static var byKey: [String: [UIImage]] = [:]
    static func of(_ key: String) -> [UIImage]? { byKey[key] }
    static func save(_ images: [UIImage], for key: String) { byKey[key] = images }
    static func link(_ key: String, to local: String) { if let v = byKey[local] { byKey[key] = v } }
}

/// 底部输入栏（Claude App 式）：圆角框内上面是待发图片和输入文字，下面一行左「+」右发送。
/// Claude 正在处理且框内为空时，发送键变成停止键（发 Esc）。输入文字只在这里，打字不重绘对话列表
struct Composer: View {
    let draftKey: String?   // 项目名：未发送的文字存成草稿，离开对话后列表里显示「[草稿]」
    let prompt: Prompt?
    let busy: Bool
    let choosing: Bool
    let onSend: (String, [Attachment]) -> Void
    let onStop: () -> Void
    let onChoose: (Prompt.Option) -> Void
    let onCancel: () -> Void
    let onNav: (String) -> Void
    let onFocus: () -> Void

    @Environment(AppStore.self) private var store
    @State private var input = ""
    @State private var restored = false
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool
    @State private var fieldID = 0   // 发送后换新输入框：第三方输入法组字中时清空会被写回，界面与内容不同步
    @State private var picked: [PhotosPickerItem] = []
    @State private var attachments: [Attachment] = []   // 待发送的图片（已压缩好的 JPEG）
    @State private var showPhotos = false
    @State private var showCamera = false
    @State private var showFiles = false
    @State private var showAdd = false
    @State private var answeringOther = false   // 选择题时输入框收起，点「其他」才展开
    @State private var pendingAdd: AddContextSheet.Action?   // 面板关闭后再弹相机 / 相册 / 文件，避免两个弹层抢同一帧

    var body: some View {
        VStack(spacing: AppSpace.sm) {
            if let prompt {
                PromptCard(prompt: prompt, disabled: choosing, onChoose: onChoose, onClose: onCancel,
                           onOther: { answeringOther = true; focused = true }, onNav: onNav)
            }
            if !hideInput {
            VStack(alignment: .leading, spacing: AppSpace.sm) {
                if !attachments.isEmpty { attachmentStrip }
                // 多行：回车换行，发送只走右下角按钮（服务端用括号粘贴送进终端，换行不会提前提交）
                TextField(placeholder, text: $input, axis: .vertical)
                    .lineLimit(1...AppSize.composerLines)
                    .focused($focused)
                    .id(fieldID)
                    .padding(.horizontal, AppSpace.xs)
                HStack {
                    addMenu
                    Spacer(minLength: 0)
                    actionButton
                }
            }
            .padding(.horizontal, AppSpace.sm + AppSpace.xxs)
            .padding(.top, AppSpace.md)
            .padding(.bottom, AppSpace.sm)
            .background(AppColors.card, in: RoundedRectangle(cornerRadius: AppRadius.composer))
            .overlay(RoundedRectangle(cornerRadius: AppRadius.composer).stroke(AppColors.line, lineWidth: 0.5))
            }
        }
        .padding(.horizontal, AppSpace.md)
        .onChange(of: prompt) { _, _ in answeringOther = false }
        .padding(.top, AppSpace.sm)
        .padding(.bottom, AppSpace.sm)
        .background(.bar)
        .onChange(of: focused) { _, f in if f { onFocus() } }
        // 草稿：进来时放回输入框，离开对话或切到后台时存下（不在每次按键时写，打字不牵动列表）
        .task(id: draftKey) {
            guard !restored, let k = draftKey else { return }
            restored = true
            if input.isEmpty, let d = store.draft(for: k) { input = d }
        }
        .onDisappear { saveDraft() }
        .onChange(of: scenePhase) { _, p in if p != .active { saveDraft() } }
        .photosPicker(isPresented: $showPhotos, selection: $picked,
                      maxSelectionCount: max(1, AppSize.attachMax - attachments.count), matching: .any(of: [.images, .videos]))
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { await addImages(items) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { img in
                if let a = Attachment(image: img) { attachments.append(a) } else { store.show("照片无法读取", error: true) }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
            addFiles(r)
        }
        #if DEBUG
        // 模拟器截图：MR_ADD=1 时进入对话即打开「添加内容」面板
        .task { if ProcessInfo.processInfo.environment["MR_ADD"] != nil { showAdd = true } }
        #endif
        .sheet(isPresented: $showAdd, onDismiss: runPendingAdd) {
            AddContextSheet(remaining: AppSize.attachMax - attachments.count) { picked in
                attachments.append(contentsOf: picked.prefix(AppSize.attachMax - attachments.count))
            } onAction: { pendingAdd = $0 }
        }
    }

    private func runPendingAdd() {
        guard let a = pendingAdd else { return }
        pendingAdd = nil
        switch a {
        case .camera: showCamera = true
        case .photos: showPhotos = true
        case .files: showFiles = true
        }
    }

    private var addMenu: some View {
        Button { focused = false; showAdd = true } label: {
            Image(systemName: "plus")
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: AppSize.composerIcon, height: AppSize.composerIcon)
                .overlay(Circle().stroke(AppColors.line, lineWidth: 1))
        }
        .tint(.primary)
        .disabled(attachments.count >= AppSize.attachMax)
        .accessibilityLabel("添加图片")
    }

    @ViewBuilder private var actionButton: some View {
        if !canSend && busy && prompt == nil {
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(width: AppSize.composerIcon, height: AppSize.composerIcon)
                    .background(Color.primary, in: Circle())
            }
            .accessibilityLabel("停止")
        } else {
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.callout.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: AppSize.composerIcon, height: AppSize.composerIcon)
                    .background(canSend ? AppColors.accent : AppColors.line, in: Circle())
            }
            .disabled(!canSend)
            .accessibilityLabel("发送")
        }
    }

    /// 选择题（Claude App 式）占满输入区：没在答「其他」、框内也没有文字和图片时收起输入框
    private var hideInput: Bool {
        guard let prompt, prompt.isQuestion else { return false }
        return !answeringOther && input.isEmpty && attachments.isEmpty
    }

    private var canSend: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var placeholder: String {
        guard let prompt else { return "回复 Claude" }
        return prompt.isQuestion && prompt.freeText != nil ? "输入其他答案" : "拒绝并输入新指令"
    }

    /// 先清空再交给上层：输入框立刻空出来，键盘保持弹出，可以接着打下一句
    private func submit() {
        guard canSend else { return }
        let text = input, images = attachments
        input = ""
        attachments = []
        let refocus = focused
        fieldID += 1
        if refocus { DispatchQueue.main.async { focused = true } }
        saveDraft()
        onSend(text, images)
    }

    private func saveDraft() {
        guard restored, let k = draftKey else { return }
        store.setDraft(input, for: k)
    }

    /// 待发送图片：框内横向一排缩略图，右上角可移除
    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: AppSpace.sm) {
                ForEach(attachments) { a in
                    attachmentTile(a)
                        .clipShape(RoundedRectangle(cornerRadius: AppRadius.attachThumb))
                        .overlay(
                            RoundedRectangle(cornerRadius: AppRadius.attachThumb)
                                .stroke(AppColors.line, lineWidth: 0.5)
                        )
                        // Claude App 式：白底圆形 + 黑色叉，压在缩略图右上角内侧
                        .overlay(alignment: .topTrailing) {
                            Button { attachments.removeAll { $0.id == a.id } } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.black)
                                    .frame(width: AppSize.attachRemove, height: AppSize.attachRemove)
                                    .background(.white, in: Circle())
                                    .overlay(Circle().stroke(AppColors.line, lineWidth: 0.5))
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .padding(AppSpace.xs + AppSpace.xxs)
                            .accessibilityLabel(a.isImage ? "移除图片" : "移除文件")
                        }
                }
            }
            .padding(.horizontal, AppSpace.xs)
        }
    }

    /// 图片显示缩略图；其它文件显示类型图标 + 文件名
    @ViewBuilder private func attachmentTile(_ a: Attachment) -> some View {
        if let thumb = a.thumb {
            Image(uiImage: thumb)
                .resizable()
                .scaledToFill()
                .frame(width: AppSize.attachThumb, height: AppSize.attachThumb)
                .overlay {
                    if !a.isImage {
                        Image(systemName: "play.fill")
                            .font(.title3)
                            .foregroundStyle(.white)
                            .shadow(color: AppColors.fabShadow, radius: AppSpace.xs)
                    }
                }
        } else {
            let name = a.fileName ?? ""
            VStack(alignment: .leading, spacing: AppSpace.xs) {
                Image(systemName: SharedFile(id: "", name: name, size: 0).icon)
                    .font(.title3)
                    .foregroundStyle(AppColors.accent)
                Spacer(minLength: 0)
                Text(name)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            .padding(AppSpace.sm)
            .padding(.trailing, AppSize.attachRemove)
            .frame(width: AppSize.attachFile, height: AppSize.attachThumb, alignment: .leading)
            .background(AppColors.page)
        }
    }

    private func addImages(_ items: [PhotosPickerItem]) async {
        var failed = 0, tooLarge = 0
        for item in items {
            guard attachments.count < AppSize.attachMax else { break }
            let movie = item.supportedContentTypes.first { $0.conforms(to: .movie) }
            guard let data = try? await item.loadTransferable(type: Data.self) else { failed += 1; continue }
            if let movie {
                guard data.count <= AppSize.attachFileMaxMB << 20 else { tooLarge += 1; continue }
                attachments.append(Attachment.video(data: data, ext: movie.preferredFilenameExtension ?? "mov"))
            } else if let a = Attachment(data: data) {
                attachments.append(a)
            } else {
                failed += 1
            }
        }
        if failed > 0 { store.show("\(failed) 项无法读取", error: true) }
        if tooLarge > 0 { store.show("\(tooLarge) 个视频超过 \(AppSize.attachFileMaxMB) MB，未添加", error: true) }
    }

    private func addFiles(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        var failed = 0, tooLarge = 0
        for url in urls {
            guard attachments.count < AppSize.attachMax else { break }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { failed += 1; continue }
            let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
            let isVideo = UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
            if isImage, let a = Attachment(data: data) {
                attachments.append(a)
            } else if data.count > AppSize.attachFileMaxMB << 20 {
                tooLarge += 1
            } else {
                attachments.append(Attachment(fileName: url.lastPathComponent, data: data,
                                              thumb: isVideo ? Attachment.videoThumb(data: data, ext: url.pathExtension) : nil))
            }
        }
        if failed > 0 { store.show("\(failed) 个文件无法读取", error: true) }
        if tooLarge > 0 { store.show("\(tooLarge) 个文件超过 \(AppSize.attachFileMaxMB) MB，未添加", error: true) }
    }
}

/// 系统相机：拍一张交回
struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = .camera
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage { parent.onImage(img) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

// MARK: 对话图片

enum ChatImage {
    case local(UIImage)   // 本机刚发出、还没进会话记录
    case remote(String)   // 会话记录里的图片文件名
}

private struct ViewerTarget: Identifiable { let id: Int }

/// 对话图片的缓存：原图存磁盘（文件名按内容取，内容不会变，不用失效），缩略图存内存
enum ChatImages {
    private static let thumbs = NSCache<NSString, UIImage>()
    private static let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("chat-images", isDirectory: true)

    static func cachedThumb(_ name: String) -> UIImage? { thumbs.object(forKey: name as NSString) }

    static func data(_ name: String) async throws -> Data {
        let file = dir.appendingPathComponent(name)
        if let d = try? Data(contentsOf: file) { return d }
        let d = try await API.shared.image(name)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? d.write(to: file, options: .atomic)
        return d
    }

    /// 缩到短边约为单张显示边长的 3 倍（@3x 屏），对话列表里不解码整张原图
    static func thumb(_ name: String) async -> UIImage? {
        if let t = cachedThumb(name) { return t }
        guard let d = try? await data(name), let img = UIImage(data: d) else { return nil }
        let scale = min(1, AppSize.sentImage * 3 / max(1, min(img.size.width, img.size.height)))
        let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
        let t = await img.byPreparingThumbnail(ofSize: size) ?? img
        thumbs.setObject(t, forKey: name as NSString)
        return t
    }
}

/// 对话里的一张图片缩略图：默认方形裁切；fit 时宽度固定、高度按原图比例
struct ChatThumb: View {
    let item: ChatImage
    let placeholder: UIImage?
    let side: CGFloat
    let fit: Bool
    @State private var image: UIImage?
    @State private var failed = false

    init(item: ChatImage, placeholder: UIImage?, side: CGFloat, fit: Bool = false) {
        self.item = item
        self.placeholder = placeholder
        self.side = side
        self.fit = fit
        switch item {
        case .local(let i): _image = State(initialValue: i)
        case .remote(let n): _image = State(initialValue: ChatImages.cachedThumb(n))
        }
    }

    var body: some View {
        ZStack {
            if let shown = image ?? placeholder {
                Image(uiImage: shown).resizable().scaledToFill()
            } else {
                AppColors.card
                if failed {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
        }
        .frame(width: side, height: height)
        .clipShape(RoundedRectangle(cornerRadius: AppRadius.md))
        .task {
            guard image == nil, case .remote(let n) = item else { return }
            image = await ChatImages.thumb(n)
            failed = image == nil
        }
    }
}

extension ChatThumb {
    private var height: CGFloat {
        guard fit else { return side }
        guard let shown = image ?? placeholder, shown.size.width > 0 else { return side * AppSize.sharedImageRatio.lowerBound }
        let ratio = min(max(shown.size.height / shown.size.width, AppSize.sharedImageRatio.lowerBound), AppSize.sharedImageRatio.upperBound)
        return side * ratio
    }
}

/// 看大图：左右滑切换，双指缩放、双击放大，放大后可拖动
struct ImageViewer: View {
    let items: [ChatImage]
    @State var index: Int
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var toast: String?
    @State private var showMenu = false
    /// 下拉关闭的拖动位移：图片跟手移动、缩小，背景随之变透明
    @State private var pull: CGSize = .zero
    /// 左右翻页的拖动位移
    @State private var shift: CGFloat = 0
    /// 当前这张图里识别出的二维码文本

    private func turn(_ step: Int) {
        withAnimation(.snappy(duration: 0.3)) {
            index = min(max(index + step, 0), items.count - 1)
            shift = 0
        }
    }

    private var fade: Double { 1 - min(max(pull.height, 0) / AppSize.viewerPullFade, 1) }

    var body: some View {
        // 自绘翻页：图片上的拖动手势会吃掉 TabView 的横向滑动，翻页改由同一个拖动手势处理
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(items.indices, id: \.self) { i in
                    ZoomableImage(item: items[i],
                                  pull: i == index ? $pull : .constant(.zero),
                                  shift: $shift,
                                  hasPrev: i > 0, hasNext: i < items.count - 1,
                                  onPage: { turn($0) },
                                  onClose: { dismiss() },
                                  onMenu: { showMenu = true })
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .offset(x: -CGFloat(index) * geo.size.width + shift)
        }
        .ignoresSafeArea()
        .overlay(alignment: .bottom) {
            if items.count > 1 && pull == .zero {
                HStack(spacing: AppSpace.sm) {
                    ForEach(items.indices, id: \.self) { i in
                        Circle().fill(.white.opacity(i == index ? 1 : 0.4))
                            .frame(width: AppSize.pageDot, height: AppSize.pageDot)
                    }
                }
                .padding(.bottom, AppSpace.lg)
            }
        }
        .background(Color.black.opacity(fade).ignoresSafeArea())
        .presentationBackground(.clear)
        .onChange(of: index) { pull = .zero }
        // 长按后从底部弹出的操作抽屉（微信式）：点遮罩或「取消」收起
        .overlay {
            if showMenu {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()
                    .onTapGesture { showMenu = false }
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if showMenu {
                ImageActionDrawer(
                    onSave: { showMenu = false; Task { await save() } },
                    onCancel: { showMenu = false })
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.snappy(duration: 0.25), value: showMenu)
        .overlay {
            if saving { ProgressView().tint(.white) }
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, AppSpace.lg)
                    .padding(.vertical, AppSpace.sm)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, AppSpace.xl * 2)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut, value: toast)
        .statusBarHidden()
    }

    private func currentImage() async -> UIImage? {
        guard items.indices.contains(index) else { return nil }
        switch items[index] {
        case .local(let i): return i
        case .remote(let n): return (try? await ChatImages.data(n)).flatMap(UIImage.init(data:))
        }
    }

    private func flash(_ msg: String) async {
        toast = msg
        try? await Task.sleep(for: .seconds(2))
        if toast == msg { toast = nil }
    }

    /// 保存当前这张：会话记录里的图片存原始文件（不重新编码），本机刚发的存 JPEG
    private func save() async {
        guard items.indices.contains(index) else { return }
        saving = true
        defer { saving = false }
        let result: String
        do {
            let data: Data
            switch items[index] {
            case .remote(let n): data = try await ChatImages.data(n)
            case .local(let i):
                guard let d = i.jpegData(compressionQuality: 0.95) else { throw PhotoSaveError.encode }
                data = d
            }
            try await PhotoSaver.save(data)
            result = "已保存到相册"
        } catch PhotoSaveError.denied {
            result = "无相册写入权限，请在设置中开启"
        } catch {
            result = "保存失败"
        }
        toast = result
        try? await Task.sleep(for: .seconds(2))
        if toast == result { toast = nil }
    }
}

/// 看大图长按后的底部抽屉：操作项在上，隔一条粗分隔后是「取消」
private struct ImageActionDrawer: View {
    var onSave: () -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            row("保存到相册", action: onSave)
            Color(.secondarySystemBackground).frame(height: AppSpace.sm)
            row("取消", action: onCancel)
        }
        // 底色延伸到底部安全区，与屏幕下沿连成一体
        .background(UnevenRoundedRectangle(topLeadingRadius: AppRadius.md, topTrailingRadius: AppRadius.md)
            .fill(Color(.systemBackground))
            .ignoresSafeArea(edges: .bottom))
    }

    private func row(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: AppSize.sheetRow)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

enum PhotoSaveError: Error { case denied, encode }

/// 写入相册只申请「仅添加」权限，不读取用户的照片
enum PhotoSaver {
    static func save(_ data: Data) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw PhotoSaveError.denied }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }
}

private struct ZoomableImage: View {
    let item: ChatImage
    @Binding var pull: CGSize
    @Binding var shift: CGFloat
    var hasPrev: Bool
    var hasNext: Bool
    var onPage: (Int) -> Void
    var onClose: () -> Void
    var onMenu: () -> Void
    @State private var image: UIImage?
    @State private var failed = false
    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var drag: CGSize = .zero
    /// 本次拖动的方向：未放大时只有向下拖才算下拉关闭，横向留给外层左右翻页
    @State private var axis: Axis?
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale * pinch * pullScale(geo.size.height))
                        .offset(x: offset.width + drag.width + pull.width,
                                y: offset.height + drag.height + pull.height)
                        .gesture(MagnifyGesture()
                            .updating($pinch) { v, s, _ in s = v.magnification }
                            .onEnded { v in
                                scale = min(max(scale * v.magnification, 1), AppSize.viewerMaxZoom)
                                if scale == 1 { offset = .zero }
                            })
                        .onTapGesture(count: 2) {
                            withAnimation(.snappy) {
                                if scale > 1 { scale = 1; offset = .zero } else { scale = 2 }
                            }
                        }
                        .onTapGesture { onClose() }
                        .onLongPressGesture(minimumDuration: 0.4) {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onMenu()
                        }
                } else if failed {
                    Label("图片加载失败", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.white.opacity(0.7))
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task {
            switch item {
            case .local(let i):
                image = i
            case .remote(let n):
                if let d = try? await ChatImages.data(n) { image = UIImage(data: d) }
                failed = image == nil
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if image == nil { onClose() } }
        // 拖动手势挂在整页上，图片上下的黑边处同样可以翻页、下拉关闭
        .simultaneousGesture(DragGesture(minimumDistance: AppSize.viewerDragMin)
            .onChanged(dragChanged)
            .onEnded(dragEnded))
    }

    /// 下拉时图片随距离缩小，最小到一半
    private func pullScale(_ height: CGFloat) -> CGFloat {
        guard height > 0 else { return 1 }
        return max(1 - max(pull.height, 0) / height, 0.5)
    }

    private func dragChanged(_ v: DragGesture.Value) {
        if scale > 1 { drag = v.translation; return }
        if axis == nil {
            let t = v.translation
            axis = t.height > 0 && abs(t.height) > abs(t.width) ? .vertical : .horizontal
        }
        if axis == .vertical {
            pull = v.translation
        } else {
            // 首尾页继续拖时加阻尼，提示已到头
            let dx = v.translation.width
            shift = (dx > 0 && !hasPrev) || (dx < 0 && !hasNext) ? dx / 3 : dx
        }
    }

    private func dragEnded(_ v: DragGesture.Value) {
        defer { axis = nil }
        if scale > 1 {
            offset.width += v.translation.width
            offset.height += v.translation.height
            drag = .zero
            return
        }
        if axis == .horizontal {
            // 微信式：拖过一小段，或者轻轻一划（按松手时的速度判断）即翻页
            let dx = v.translation.width, speed = v.velocity.width
            if (dx < -AppSize.viewerPageTurn || speed < -AppSize.viewerPageFlick) && dx < 0 && hasNext {
                onPage(1)
            } else if (dx > AppSize.viewerPageTurn || speed > AppSize.viewerPageFlick) && dx > 0 && hasPrev {
                onPage(-1)
            } else {
                onPage(0)
            }
            return
        }
        guard axis == .vertical else { return }
        if v.translation.height > AppSize.viewerPullClose || v.predictedEndTranslation.height > AppSize.viewerPullFling {
            onClose()
        } else {
            withAnimation(.snappy) { pull = .zero }
        }
    }
}

/// 代码块：等宽字体、可横向滚动，右上角复制整段
struct CodeBlock: View {
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, AppSpace.sm)
            .padding(.top, AppSpace.xs)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(AppSpace.sm)
            }
        }
        .background(AppColors.page, in: RoundedRectangle(cornerRadius: AppRadius.sm))
    }
}

/// 消息正文：长按直接出现选区手柄，可拖动选择任意一段复制（SwiftUI Text 只能整段复制）
struct SelectableLabel: UIViewRepresentable {
    let text: AttributedString
    let color: UIColor
    let link: UIColor
    var document = false    // Claude 回复：段落间距、行高、列表圆点悬挂缩进

    func makeUIView(context: Context) -> UITextView {
        let v = UITextView()
        v.isEditable = false
        v.isSelectable = true
        v.isScrollEnabled = false
        v.backgroundColor = .clear
        v.textContainerInset = .zero
        v.textContainer.lineFragmentPadding = 0
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    func updateUIView(_ v: UITextView, context: Context) {
        let a = rich
        if v.attributedText != a { v.attributedText = a }
        v.linkTextAttributes = [.foregroundColor: link, .underlineStyle: NSUnderlineStyle.single.rawValue]
    }

    private var rich: NSAttributedString {
        document ? RichText.document(text, color: color) : RichText.ns(text, color: color)
    }

    /// 短消息气泡收窄到文字宽度，长消息占满可用宽度后换行
    func sizeThatFits(_ proposal: ProposedViewSize, uiView v: UITextView, context: Context) -> CGSize? {
        let maxW = proposal.width ?? .greatestFiniteMagnitude
        let a = rich
        let w = min(maxW, ceil(a.boundingRect(with: CGSize(width: maxW, height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).width))
        let h = v.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height
        return CGSize(width: w, height: ceil(h))
    }
}

/// markdown 解析结果（AttributedString）→ UIKit 富文本：粗体、斜体、行内代码、删除线、链接
enum RichText {
    private static let listMarker = try! NSRegularExpression(pattern: #"^(\s*)([-*•+]|\d{1,3}[.)])\s+"#)

    /// Claude 回复的块级排版（对齐 Claude App）：每行一段、段间留白、空行不再额外占高，
    /// 列表项「- / * / 1.」换成圆点或序号，折行后与首行文字对齐
    static func document(_ a: AttributedString, color: UIColor) -> NSAttributedString {
        let src = ns(a, color: color)
        let base = UIFont.preferredFont(forTextStyle: .body)
        let marker = base.pointSize * 1.25           // 圆点 / 序号所占宽度
        let out = NSMutableAttributedString()
        let text = src.string as NSString
        var lines: [NSRange] = []
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: [.byLines, .substringNotRequired]) { _, r, _, _ in
            lines.append(r)
        }
        for r in lines {
            let raw = text.substring(with: r)
            if raw.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let p = NSMutableParagraphStyle()
            p.lineSpacing = AppText.lineSpacing
            p.paragraphSpacing = AppText.paragraphSpacing
            var body = src.attributedSubstring(from: r)
            if let m = listMarker.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) {
                let lead = (raw as NSString).substring(with: m.range(at: 1)).count
                let sym = (raw as NSString).substring(with: m.range(at: 2))
                let level = CGFloat(min(lead / 2, 3))
                let indent = level * marker + marker + AppSpace.xs
                p.firstLineHeadIndent = level * marker
                p.headIndent = indent
                p.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                p.defaultTabInterval = indent
                let rest = src.attributedSubstring(from: NSRange(location: r.location + m.range.length, length: r.length - m.range.length))
                let line = NSMutableAttributedString(string: (sym.first?.isNumber == true ? sym : "•") + "\t",
                                                     attributes: [.font: base, .foregroundColor: color])
                line.append(rest)
                body = line
            }
            let line = NSMutableAttributedString(attributedString: body)
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            line.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: line.length))
            out.append(line)
        }
        return out
    }

    static func ns(_ a: AttributedString, color: UIColor) -> NSAttributedString {
        let base = UIFont.preferredFont(forTextStyle: .body)
        let out = NSMutableAttributedString()
        for run in a.runs {
            var font = base
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: color]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    font = .monospacedSystemFont(ofSize: base.pointSize * 0.9, weight: .regular)
                    attrs[.backgroundColor] = UIColor.tertiarySystemFill
                }
                var traits: UIFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                if !traits.isEmpty, let d = font.fontDescriptor.withSymbolicTraits(traits) { font = UIFont(descriptor: d, size: 0) }
                if intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            attrs[.font] = font
            if let url = run.link { attrs[.link] = url }
            out.append(NSAttributedString(string: String(a[run.range].characters), attributes: attrs))
        }
        return out
    }
}
