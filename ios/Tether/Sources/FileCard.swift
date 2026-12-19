import SwiftUI
import QuickLook

/// Claude 发来的文件（docx / pdf / xlsx…）：气泡下方一张卡片，点开用系统预览，
/// 预览页右上角的分享按钮可转发邮件、存到「文件」
struct FileCard: View {
    let file: SharedFile
    @State private var loading = false
    @State private var preview: URL?
    @State private var failed = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: AppSpace.md) {
                Image(systemName: file.icon)
                    .font(.title2)
                    .foregroundStyle(AppColors.accent)
                    .frame(width: AppSize.fileIcon, height: AppSize.fileIcon)
                VStack(alignment: .leading, spacing: AppSpace.xxs) {
                    Text(file.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(failed ? "下载失败，点按重试" : file.detail)
                        .font(.caption)
                        .foregroundStyle(failed ? AppColors.danger : .secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if loading { ProgressView() }
            }
            .padding(AppSpace.md)
            .frame(width: AppSize.fileCard)
            .background(AppColors.assistantBubble, in: RoundedRectangle(cornerRadius: AppRadius.md))
        }
        .buttonStyle(.plain)
        .disabled(loading)
        .accessibilityLabel("文件 \(file.name)")
        // 系统 Quick Look 全屏预览：自带「完成」与分享按钮。
        // 不能把 QLPreviewController 自己塞进 sheet：那样没有关闭按钮，下拉又被表格滚动吃掉，打开就关不掉。
        .quickLookPreview($preview)
    }

    private func open() {
        if let url = FileStore.local(file) {
            preview = url
            return
        }
        loading = true
        failed = false
        Task {
            defer { loading = false }
            do {
                preview = try FileStore.save(file, data: try await API.shared.file(file.id))
            } catch {
                failed = true
            }
        }
    }
}

/// 下载过的文件留在 Caches/files/<id>/<原文件名>，再次打开不重复下载
enum FileStore {
    private static let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("files", isDirectory: true)

    private static func url(_ file: SharedFile) -> URL {
        dir.appendingPathComponent(file.id, isDirectory: true).appendingPathComponent(file.name)
    }

    static func local(_ file: SharedFile) -> URL? {
        let u = url(file)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    static func save(_ file: SharedFile, data: Data) throws -> URL {
        let u = url(file)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: u, options: .atomic)
        return u
    }
}

extension SharedFile {
    var icon: String {
        switch (name as NSString).pathExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "doc", "docx", "pages", "txt", "md", "rtf": return "doc.text"
        case "xls", "xlsx", "csv", "numbers": return "tablecells"
        case "ppt", "pptx", "key": return "rectangle.on.rectangle"
        case "zip", "gz", "tar", "7z", "rar": return "doc.zipper"
        case "mp4", "mov", "m4v": return "film"
        case "mp3", "m4a", "wav": return "waveform"
        default: return "doc"
        }
    }

    var detail: String {
        let ext = (name as NSString).pathExtension.uppercased()
        let size = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        return ext.isEmpty ? size : "\(ext) · \(size)"
    }
}
