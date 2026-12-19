import SwiftUI

// 设计变量：页面里不写魔数，间距 / 圆角 / 颜色一律从这里取（全局规范）。

enum AppSpace {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 24
}

/// 正文排版（对齐 Claude App）：行高约为字号的 1.55 倍，段与段之间留出明显空白
enum AppText {
    static let lineSpacing: CGFloat = 6
    static let paragraphSpacing: CGFloat = 14
}

enum AppRadius {
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let bubble: CGFloat = 18
    static let userBubble: CGFloat = 20   // 我的消息气泡（Claude App 式，四角相同）
    static let composer: CGFloat = 22   // 底部输入框（Claude App 式整块圆角框）
    static let tail: CGFloat = 6
    static let avatar: CGFloat = 6      // 列表头像（微信式圆角方形）
    static let attachThumb: CGFloat = 16 // 输入框内待发送图片的缩略图
    static let photoStrip: CGFloat = 20   // 「添加内容」面板最近照片长条的两端圆角
    static let photoTile: CGFloat = 4     // 长条里每张照片的圆角
    static let groupCard: CGFloat = 26    // 「添加内容」面板里「拍照 / 添加文件」分组卡片
    static let sheet: CGFloat = 36      // 底部面板外圆角
    static let promptCard: CGFloat = 28 // 选择题卡片（Claude App 式）
}

enum AppSize {
    static let avatar: CGFloat = 48
    static let heroIcon: CGFloat = 56       // 配对页顶部图标
    static let scanFrame: CGFloat = 240     // 扫码取景框
    static let avatarBadge: CGFloat = 10    // 头像右上角红点
    static let unreadBadge: CGFloat = 18    // 头像右上角未读数字的高度
    static let sendButton: CGFloat = 36
    static let bubbleGutter: CGFloat = 44   // 气泡对侧至少留出的空白，看得出是谁说的
    static let optionIndex: CGFloat = 24    // 确认框选项前的编号圆
    static let promptNext: CGFloat = 52      // 选择题右下角「下一题 / 提交」胶囊按钮高度
    static let promptMaxHeight: CGFloat = 0.66  // 确认框最多占屏幕高度的比例，超出在卡片内滚动
    static let composerLines = 5            // 输入框最多长到几行，再多就在框内滚动
    static let attachThumb: CGFloat = 76    // 输入框内待发送图片的缩略图（Claude App 式）
    static let attachFile: CGFloat = 150    // 输入框内待发送文件（非图片）的卡片宽度
    static let attachFileMaxMB = 95         // 单个文件上限（与服务端一致；Cloudflare 单次请求上限 100 MB）
    static let attachRemove: CGFloat = 24   // 缩略图右上角的移除按钮（白底圆 + 黑色叉）
    static let composerIcon: CGFloat = 32   // 输入框底行的「+」与发送 / 停止按钮
    static let sentImage: CGFloat = 160     // 对话里单张已发图片的边长
    static let sentImageGrid: CGFloat = 80  // 多张时每张的边长
    static let sharedImage: CGFloat = 260   // Claude 发来的单张图片宽度
    static let sharedImageRatio: ClosedRange<CGFloat> = 0.4...1.6  // 其高宽比的显示范围，超出部分裁切
    static let viewerMaxZoom: CGFloat = 4   // 看大图时最多放大几倍
    static let viewerDragMin: CGFloat = 10      // 看大图时拖动超过这个距离才算拖动（避免吞掉点按）
    static let viewerPullClose: CGFloat = 120   // 下拉超过这个距离松手即关闭
    static let viewerPullFling: CGFloat = 400   // 或快速下滑、按惯性预计会超过这个距离
    static let viewerPullFade: CGFloat = 300    // 下拉这么远时背景完全透明
    static let viewerPageTurn: CGFloat = 40     // 横向拖动超过这个距离松手即翻页
    static let viewerPageFlick: CGFloat = 200   // 或松手时横向速度超过这个值（点/秒）
    static let pageDot: CGFloat = 7             // 看大图底部的页码圆点
    static let recentPhotoWidth: CGFloat = 86   // 「添加内容」面板最近照片（竖向长方形，Claude App 式）
    static let recentPhotoHeight: CGFloat = 100
    static let contextSheet: CGFloat = 340 // 「添加内容」面板高度
    static let sheetClose: CGFloat = 44    // 面板左上角关闭按钮
    static let swipeMin: CGFloat = 24      // 选择题卡片横滑：开始识别的最小位移
    static let swipeTrigger: CGFloat = 60  // 选择题卡片横滑：松手时超过该位移才切题
    static let sheetRow: CGFloat = 54      // 面板整行按钮高度
    static let photoCheck: CGFloat = 32    // 面板里选中照片右上角的对勾圈
    static let recentPhotos = 30           // 面板里显示最近几张照片
    static let attachMax = 6                // 一次最多附几张图（与服务端上限一致）
    static let imageMaxSide: CGFloat = 2048 // 上传前把长边缩到这个像素，省流量，Claude 也用不上更高的分辨率
    static let lockIcon: CGFloat = 44       // 锁定页的锁图标
    static let fileCard: CGFloat = 260      // Claude 发来的文件卡片宽度（与单张图片同宽）
    static let fileIcon: CGFloat = 36       // 文件卡片左侧的类型图标
    static let fab: CGFloat = 56            // 列表页右下角「新建项目」悬浮按钮
    static let screenMaxZoom: CGFloat = 8   // Mac 屏幕页最多放大几倍（4K 屏缩到手机宽度，看清小字要放很大）
    static let screenShotWidth = 1920       // 向 Mac 请求的截图宽度（像素）
    static let screenMarker: CGFloat = 28   // 点按位置的提示圈（屏幕点数，不随缩放变大）
    static let screenKey: CGFloat = 36      // 底部快捷键按钮高度
    static let toolButton: CGFloat = 36     // Tether Screen 远程屏幕顶部工具条按钮
}

enum AppColors {
    static let accent = Color.accentColor
    static let wait = Color(red: 0.922, green: 0.408, blue: 0.204)
    static let badge = Color(red: 0.980, green: 0.318, blue: 0.318)   // 未读红点 / 数字 / [草稿] 前缀
    static let pinnedRow = Color(uiColor: .secondarySystemBackground) // 置顶行底色
    static let danger = Color(red: 0.816, green: 0.231, blue: 0.231)
    static let page = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    static let line = Color(uiColor: .separator)
    // 我的消息气泡底色（Claude App 式浅灰）：浅色模式比页面底色深一档，深色模式比页面亮一档
    static let userBubble = Color(uiColor: .systemGray5)
    static let assistantBubble = Color(uiColor: .secondarySystemGroupedBackground)
    static let fabShadow = Color.black.opacity(0.25)
    // 实心主按钮（Claude App 式黑色胶囊）：浅色模式黑底白字，深色模式白底黑字，不透明
    static let solidButton = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .white : .black })
    static let solidButtonText = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .white })

    /// 项目头像底色：按标题固定取色，列表里一眼能认出是哪个项目
    static let avatars: [Color] = [
        Color(red: 0.165, green: 0.471, blue: 0.839),
        Color(red: 0.478, green: 0.353, blue: 0.961),
        Color(red: 0.059, green: 0.616, blue: 0.463),
        Color(red: 0.820, green: 0.267, blue: 0.478),
        Color(red: 0.780, green: 0.475, blue: 0.169),
        Color(red: 0.239, green: 0.561, blue: 0.659),
        Color(red: 0.420, green: 0.490, blue: 0.184),
        Color(red: 0.541, green: 0.353, blue: 0.267),
    ]

    static func avatar(for title: String) -> Color {
        var h: UInt32 = 0
        for u in title.unicodeScalars { h = h &* 31 &+ u.value }
        return avatars[Int(h % UInt32(avatars.count))]
    }
}
