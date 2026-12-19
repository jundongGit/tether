import SwiftUI
import Photos
import AVFoundation

/// 输入框「+」弹出的底部面板（Claude App 式）：
/// 顶部关闭 / 标题 / 相册，下面一条最近照片，再下面是「拍照 / 添加文件」分组卡片。
/// 点最近照片是勾选，勾了之后「添加 N 张照片」按钮从底部飞入、悬浮在面板上。
struct AddContextSheet: View {
    enum Action { case camera, photos, files }

    let remaining: Int                      // 还能再附几张
    let onPick: ([Attachment]) -> Void      // 勾选的最近照片
    let onAction: (Action) -> Void          // 关闭面板后再执行（相机 / 相册 / 文件）

    @Environment(\.dismiss) private var dismiss
    @State private var assets: [PHAsset] = []
    @State private var selected: [String] = []   // 按勾选顺序保存 localIdentifier
    @State private var loading = false

    /// 面板高度按内容实测，底部按钮紧跟在「添加文件」下方，不留固定高度造成的空白
    @State private var contentHeight: CGFloat = AppSize.contextSheet

    var body: some View {
        VStack(spacing: AppSpace.xl) {
            header
            if !assets.isEmpty { recentRow }
            actionCard
        }
        .padding(.top, AppSpace.xl)
        .padding(.bottom, AppSpace.sm)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        .frame(maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .bottom) {
            if !selected.isEmpty {
                attachButton
                    .padding(.bottom, AppSpace.sm)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: selected.isEmpty)
        .background(AppColors.page)
        .presentationDetents([.height(contentHeight + Self.bottomInset)])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(AppRadius.sheet)
        .task { await loadRecent() }
    }

    private var header: some View {
        ZStack {
            Text("添加内容").font(.headline)
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: AppSize.sheetClose, height: AppSize.sheetClose)
                        .background(AppColors.card, in: Circle())
                        .overlay(Circle().stroke(AppColors.line, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
                Spacer()
                Button("相册") { finish(.photos) }
                    .buttonStyle(.plain)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
            }
        }
        .padding(.horizontal, AppSpace.lg)
    }

    private var attachTitle: String {
        let videos = assets.filter { selected.contains($0.localIdentifier) && $0.mediaType == .video }.count
        if videos == 0 { return "添加 \(selected.count) 张照片" }
        if videos == selected.count { return "添加 \(videos) 个视频" }
        return "添加 \(selected.count) 项"
    }

    /// 勾选照片后底部出现的整行按钮（Claude App 式）
    private var attachButton: some View {
        Button { Task { await addSelected() } } label: {
            ZStack {
                if loading {
                    ProgressView().tint(Color(uiColor: .systemBackground))
                } else {
                    Text(attachTitle)
                }
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(AppColors.solidButtonText)
            .frame(maxWidth: .infinity)
            .frame(height: AppSize.sheetRow)
            .background(AppColors.solidButton, in: Capsule())
            .shadow(color: AppColors.fabShadow, radius: AppSpace.md, y: AppSpace.xs)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(loading)
        .padding(.horizontal, AppSpace.lg)
    }

    /// 底部 Home 指示条区域：面板高度包含它，内容实测高度不含
    private static var bottomInset: CGFloat {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.keyWindow?.safeAreaInsets.bottom ?? 0
    }

    /// 最近照片：一条横向滚动的长条，两端圆角，照片之间留细缝
    private var recentRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: AppSpace.xxs + 1) {
                ForEach(assets, id: \.localIdentifier) { a in
                    RecentPhoto(asset: a, order: selected.firstIndex(of: a.localIdentifier).map { $0 + 1 })
                        .onTapGesture { toggle(a) }
                }
            }
        }
        .frame(height: AppSize.recentPhotoHeight)
        .clipShape(RoundedRectangle(cornerRadius: AppRadius.photoStrip, style: .continuous))
        .padding(.horizontal, AppSpace.lg)
    }

    /// 「拍照 / 添加文件」合在一张圆角卡片里，中间细分隔线（从文字处开始）
    private var actionCard: some View {
        VStack(spacing: 0) {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                row(icon: "camera", title: "拍照") { finish(.camera) }
                Rectangle().fill(AppColors.line).frame(height: 0.5)
                    .padding(.leading, AppSpace.xl + AppSize.composerIcon + AppSpace.md)
                    .padding(.trailing, AppSpace.xl)
            }
            row(icon: "doc.badge.arrow.up", title: "添加文件") { finish(.files) }
        }
        .background(AppColors.card, in: RoundedRectangle(cornerRadius: AppRadius.groupCard, style: .continuous))
        .padding(.horizontal, AppSpace.lg)
    }

    private func row(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: AppSpace.md) {
                Image(systemName: icon).font(.title3).frame(width: AppSize.composerIcon)
                Text(title).font(.body)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, AppSpace.xl)
            .frame(height: AppSize.sheetRow)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggle(_ a: PHAsset) {
        if let i = selected.firstIndex(of: a.localIdentifier) {
            selected.remove(at: i)
        } else if selected.count < remaining {
            selected.append(a.localIdentifier)
        }
    }

    private func finish(_ action: Action) {
        onAction(action)
        dismiss()
    }

    /// 最近照片：没授权时先申请；拒绝或受限时只显示「拍照」，右上角「相册」仍可用（系统选择器不需要授权）
    private func loadRecent() async {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        guard status == .authorized || status == .limited else { return }
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.fetchLimit = AppSize.recentPhotos
        opts.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        let result = PHAsset.fetchAssets(with: opts)
        var list: [PHAsset] = []
        result.enumerateObjects { a, _, _ in list.append(a) }
        assets = list
    }

    private func addSelected() async {
        loading = true
        defer { loading = false }
        let byId = Dictionary(uniqueKeysWithValues: assets.map { ($0.localIdentifier, $0) })
        var out: [Attachment] = []
        for id in selected {
            guard let a = byId[id] else { continue }
            if a.mediaType == .video {
                guard let v = await Self.videoData(a), v.data.count <= AppSize.attachFileMaxMB << 20 else { continue }
                out.append(Attachment.video(data: v.data, ext: (v.name as NSString).pathExtension, name: v.name))
            } else if let data = await Self.fullData(a), let att = Attachment(data: data) {
                out.append(att)
            }
        }
        onPick(out)
        if out.count < selected.count {
            onAction(.photos)   // 读取失败（如 iCloud 原图下载失败）时退回系统相册
        }
        dismiss()
    }

    /// 取视频原文件与原文件名，iCloud 上的允许下载
    private static func videoData(_ asset: PHAsset) async -> (data: Data, name: String)? {
        let name = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? "视频.mov"
        return await withCheckedContinuation { cont in
            let o = PHVideoRequestOptions()
            o.isNetworkAccessAllowed = true
            o.version = .current
            o.deliveryMode = .highQualityFormat
            PHImageManager.default().requestAVAsset(forVideo: asset, options: o) { av, _, _ in
                guard let url = (av as? AVURLAsset)?.url, let data = try? Data(contentsOf: url) else { return cont.resume(returning: nil) }
                cont.resume(returning: (data, name))
            }
        }
    }

    /// 取原图数据，iCloud 上的照片允许下载
    private static func fullData(_ asset: PHAsset) async -> Data? {
        await withCheckedContinuation { cont in
            let o = PHImageRequestOptions()
            o.isNetworkAccessAllowed = true
            o.deliveryMode = .highQualityFormat
            o.version = .current
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: o) { data, _, _, _ in
                cont.resume(returning: data)
            }
        }
    }
}

/// 最近照片的一格：选中时右上角出现白底对勾
private struct RecentPhoto: View {
    static func duration(_ s: TimeInterval) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    let asset: PHAsset
    let order: Int?
    @State private var image: UIImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        ZStack {
            AppColors.card
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .frame(width: AppSize.recentPhotoWidth, height: AppSize.recentPhotoHeight)
        .clipShape(RoundedRectangle(cornerRadius: AppRadius.photoTile))
        .overlay(alignment: .topTrailing) {
            if order != nil {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.black)
                    .frame(width: AppSize.photoCheck, height: AppSize.photoCheck)
                    .background(.white, in: Circle())
                    .overlay(Circle().stroke(AppColors.line, lineWidth: 0.5))
                    .padding(AppSpace.xs)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if asset.mediaType == .video {
                Text(Self.duration(asset.duration))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .shadow(color: AppColors.fabShadow, radius: AppSpace.xxs)
                    .padding(AppSpace.xs + AppSpace.xxs)
            }
        }
        .contentShape(Rectangle())
        .accessibilityLabel((asset.mediaType == .video ? "视频" : "照片") + (order.map { "，已选第 \($0) 项" } ?? ""))
        .task(id: asset.localIdentifier) {
            let side = AppSize.recentPhotoHeight * scale
            let o = PHImageRequestOptions()
            o.isNetworkAccessAllowed = true
            o.deliveryMode = .opportunistic
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side, height: side),
                                                  contentMode: .aspectFill, options: o) { img, _ in
                if let img { image = img }
            }
        }
    }
}
