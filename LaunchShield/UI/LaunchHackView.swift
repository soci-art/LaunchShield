import SwiftUI
import ImageIO
import UIKit
import AVFoundation
import AVKit

private struct LaunchHackScanTarget: Hashable {
    let bundleID: String
    let appName: String
    let rootPath: String
    let groupID: String?
}

/// 素材墙里的一项：静态图、视频、动图，或成套出现的动画/网页
/// 包（第 69 条）。扫描时按路径证据排队、解码出预览，自带完整
/// 路径身份；用户点确认后按原路径生成候选、同步回主页处理
/// （Grace 2026-11-21 定：机器筛、人认图）。
/// 落盘时不存预览图（体积大），重开页面按路径重新解码补回。
private struct LaunchHackGalleryItem: Identifiable, Equatable {
    enum Kind: String {
        case image
        case video
        case animated
        case lottie
        case htmlBundle

        var badge: String {
            switch self {
            case .image: return ""
            case .video: return "视频"
            case .animated: return "动图"
            case .lottie: return "Lottie 动画"
            case .htmlBundle: return "网页包"
            }
        }
        var isBundle: Bool { self == .lottie || self == .htmlBundle }
    }

    let bundleID: String
    let groupID: String?
    let appName: String
    let rootPath: String
    let relativePath: String
    let size: UInt64
    let modifiedAt: Date
    let pixelWidth: Int
    let pixelHeight: Int
    let pathScore: Int
    var previewData: Data?
    /// 第 69 条：素材种类，旧落盘没有这个字段、解码默认静态图。
    var kind: Kind = .image
    /// 视频时长（秒），只有视频有。
    var durationSeconds: Double? = nil
    /// 成套素材的文件数与内容摘要（名字＋大小），只有成套有。
    var bundleFileCount: Int = 0
    var bundleContents: [String] = []
    /// 判断依据（Grace 2026-11-29 定，只有成套包做）：包里最大的
    /// 一张图的相对路径，它的解码预览存 previewData 当代表图，
    /// 用户先看个影子再决定标不标。落盘保存路径、预览重开补回。
    var bundlePreviewPath: String? = nil
    /// 动图的原始数据（不落盘，重开页面重新探补回），播放用。
    var animationData: Data? = nil
    /// 第 100 条：图片的差分哈希（dHash），探针解码时顺手算好，
    /// 用来把长得一样的图归组。跟落盘走，旧落盘没有就为空，
    /// 重开页面重新探测时自动补上。
    var imageHash: UInt64? = nil

    var id: String { (groupID ?? "app") + "|" + relativePath }

    /// 第 70 条排序键：像素面积（宽×高），成套素材没有尺寸记 0、排最后。
    var pixelArea: Int { pixelWidth * pixelHeight }

    static func sortedBySizeDescending(_ items: [LaunchHackGalleryItem]) -> [LaunchHackGalleryItem] {
        items.sorted {
            if $0.pixelArea != $1.pixelArea { return $0.pixelArea > $1.pixelArea }
            return $0.size > $1.size
        }
    }
    var folderPath: String { (relativePath as NSString).deletingLastPathComponent }
    var folderName: String {
        folderPath.isEmpty ? "（根目录）" : (folderPath as NSString).lastPathComponent
    }
    /// 格子下面的名字：成套素材显示文件夹自己的名字，其余显示
    /// 所在文件夹名。
    var tileCaption: String {
        kind.isBundle ? (relativePath as NSString).lastPathComponent : folderName
    }
    /// 标记按钮文案，按种类换词。
    var markButtonText: String {
        switch kind {
        case .image: return "就是这张，标记为广告图"
        case .video: return "就是这个，标记为广告视频"
        case .animated: return "就是这个，标记为广告动图"
        case .lottie, .htmlBundle: return "整个文件夹，标记为广告素材"
        }
    }
    /// 第 102 条：有同图组时合并按钮的文案——「这张／这个」换成
    /// 「这组」，点下去整组一起标记（成套素材不归组，照旧）。
    var clusterMarkButtonText: String {
        switch kind {
        case .image: return "就是这组，标记为广告图"
        case .video: return "就是这组，标记为广告视频"
        case .animated: return "就是这组，标记为广告动图"
        case .lottie, .htmlBundle: return markButtonText
        }
    }
}

extension LaunchHackGalleryItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case bundleID, groupID, appName, rootPath, relativePath
        case size, modifiedAt, pixelWidth, pixelHeight, pathScore
        case kind, durationSeconds, bundleFileCount, bundleContents
        case bundlePreviewPath
        case imageHash
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try box.decode(String.self, forKey: .bundleID)
        groupID = try box.decodeIfPresent(String.self, forKey: .groupID)
        appName = try box.decode(String.self, forKey: .appName)
        rootPath = try box.decode(String.self, forKey: .rootPath)
        relativePath = try box.decode(String.self, forKey: .relativePath)
        size = try box.decode(UInt64.self, forKey: .size)
        modifiedAt = try box.decode(Date.self, forKey: .modifiedAt)
        pixelWidth = try box.decode(Int.self, forKey: .pixelWidth)
        pixelHeight = try box.decode(Int.self, forKey: .pixelHeight)
        pathScore = try box.decode(Int.self, forKey: .pathScore)
        // 第 69 条新增字段：旧落盘没有，一律给默认值（第 53 条
        // 教训：给持久化结构加字段必须走 decodeIfPresent）。
        kind = Kind(rawValue: try box.decodeIfPresent(String.self, forKey: .kind) ?? "") ?? .image
        durationSeconds = try box.decodeIfPresent(Double.self, forKey: .durationSeconds)
        bundleFileCount = try box.decodeIfPresent(Int.self, forKey: .bundleFileCount) ?? 0
        bundleContents = try box.decodeIfPresent([String].self, forKey: .bundleContents) ?? []
        // 判断依据新增字段：旧落盘没有，给空（第 53 条规矩）。
        bundlePreviewPath = try box.decodeIfPresent(String.self, forKey: .bundlePreviewPath)
        // 第 100 条新增字段：旧落盘没有，给空（第 53 条规矩）。
        imageHash = try box.decodeIfPresent(UInt64.self, forKey: .imageHash)
        previewData = nil
        animationData = nil
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(bundleID, forKey: .bundleID)
        try box.encodeIfPresent(groupID, forKey: .groupID)
        try box.encode(appName, forKey: .appName)
        try box.encode(rootPath, forKey: .rootPath)
        try box.encode(relativePath, forKey: .relativePath)
        try box.encode(size, forKey: .size)
        try box.encode(modifiedAt, forKey: .modifiedAt)
        try box.encode(pixelWidth, forKey: .pixelWidth)
        try box.encode(pixelHeight, forKey: .pixelHeight)
        try box.encode(pathScore, forKey: .pathScore)
        try box.encode(kind.rawValue, forKey: .kind)
        try box.encodeIfPresent(durationSeconds, forKey: .durationSeconds)
        try box.encode(bundleFileCount, forKey: .bundleFileCount)
        try box.encode(bundleContents, forKey: .bundleContents)
        try box.encodeIfPresent(bundlePreviewPath, forKey: .bundlePreviewPath)
        try box.encodeIfPresent(imageHash, forKey: .imageHash)
    }
}

/// 疑似广告配置文件候选：扫描时按信号挑出的小 json/plist，
/// 卡片上给人看文件名、信号和键名结构（值打码），认准了标记。
/// 落盘跟图片墙同一个会话文件。
private struct LaunchHackConfigItem: Identifiable, Equatable, Codable {
    let bundleID: String
    let groupID: String?
    let appName: String
    let rootPath: String
    let relativePath: String
    let size: UInt64
    let modifiedAt: Date
    let score: Int
    let signals: [String]
    let keyStructure: String

    var id: String { (groupID ?? "app") + "|" + relativePath }
    /// 与 LaunchHackCandidate.id 同口径，拿它对标记收集。
    var markID: String {
        bundleID + "|" + (groupID.map { "group:" + $0 } ?? "app") + "|" + relativePath
    }
    var fileName: String { (relativePath as NSString).lastPathComponent }
    var isJSON: Bool { (relativePath as NSString).pathExtension.lowercased() == "json" }
}

/// 信号小标签：一行放不下自动换行。
private struct FlowBadges: View {
    let signals: [String]

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(signals, id: \.self) { signal in
                Text(signal)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentCyan)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Color.accentWash.opacity(0.12), in: Capsule())
            }
        }
    }
}

/// 最小流式布局：从左到右排，超宽换行。
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth,
                      height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// 图片墙与标记的落盘形状：关页面、重开还在（Grace 2026-11-21
/// 清单第 36 条）。只存当前目标应用这一轮的墙。
private struct LaunchHackGallerySession: Codable {
    let targetBundleID: String
    let items: [LaunchHackGalleryItem]
    let confirmedIDs: [String]
    let smallSkipped: Int
    let status: String
    /// 广告配置候选：旧落盘没有，可选带默认、解码兼容。
    var configItems: [LaunchHackConfigItem]? = nil
}

/// 第 100 条：差分哈希（dHash）——把图缩成 9×8 灰度，相邻像素
/// 逐个比大小，得 64 位「长相指纹」。同一张图改了尺寸、重新压过，
/// 指纹基本不变，用来把墙上重复出现的同图归成一组。不引第三方库。
/// 注意这跟已删除的截图比对不是一回事：这里只比墙上已有的图彼此
/// 像不像，不拿任何目标图去比对，也不产出任何识别结论。
private enum LaunchHackImageHash {
    static func dHash(of image: CGImage) -> UInt64? {
        let width = 9, height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var hash: UInt64 = 0
        for row in 0..<height {
            for col in 0..<(width - 1) {
                let bit: UInt64 = pixels[row * width + col] > pixels[row * width + col + 1] ? 1 : 0
                hash = (hash << 1) | bit
            }
        }
        return hash
    }

    /// 两个指纹差了多少位（汉明距离）。
    static func distance(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }

    /// 近纯色图的指纹会退化（几乎全 0 或全 1），彼此距离假小；
    /// 这类图不参与归组，免得一堆纯色图被串成一组。
    static func isDegenerate(_ hash: UInt64) -> Bool {
        let ones = hash.nonzeroBitCount
        return ones <= 3 || ones >= 61
    }
}

/// 只把图片解码出来量尺寸、做预览：LaunchHack 不再做任何画面
/// 比对（截图识别已按 Grace 2026-11-21 定案整条删除），解码只
/// 服务图片墙的展示与人工认图。
private enum LaunchHackImageProbe {
    struct Result {
        let pixelWidth: Int
        let pixelHeight: Int
        let previewData: Data?
        let detail: String
        /// 第 69 条：帧数（动图 >1）与动图原始数据（播放用）。
        let frameCount: Int
        let animationData: Data?
        /// 第 100 条：长相指纹，在预览再压缩之前的那张图上算，
        /// 保证同一文件每次扫描算出来都一样。
        let imageHash: UInt64?
    }

    struct Meta {
        let pixelWidth: Int
        let pixelHeight: Int
        let frameCount: Int
    }

    /// 只读图片头拿宽高和帧数，不整张解码。宽高与解码同一口径：
    /// 带 EXIF 方向的按摆正后算（缩略图解码用的是 WithTransform）。
    static func inspect(path: String, channel: Channel) -> Meta? {
        let maxBytes = 40 * 1024 * 1024
        guard let data = try? channel.read(path, maxBytes: maxBytes + 1),
              !data.isEmpty, data.count <= maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let frameCount = CGImageSourceGetCount(source)
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = props[kCGImagePropertyPixelWidth as String] as? Int,
              let height = props[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0 else { return nil }
        let orientation = props[kCGImagePropertyOrientation as String] as? Int ?? 1
        let rotated = orientation >= 5
        return Meta(pixelWidth: rotated ? height : width,
                    pixelHeight: rotated ? width : height,
                    frameCount: frameCount)
    }

    static func probe(path: String, relativePath: String, channel: Channel) -> Result? {
        let maxBytes = 40 * 1024 * 1024
        guard let data = try? channel.read(path, maxBytes: maxBytes + 1),
              !data.isEmpty, data.count <= maxBytes else { return nil }
        return probe(data: data)
    }

    /// 解码、预览、指纹：只给真正可能上墙的图用。数据直接从通道读，
    /// 不再每张图都拷一份到临时目录再读回来。
    static func probe(data: Data) -> Result? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let frameCount = CGImageSourceGetCount(source)
        // 动图把原始数据带回去放着播；太大的不带（只上墙第一帧）。
        let animationData = (frameCount > 1 && data.count <= 10 * 1024 * 1024) ? data : nil
        // 解码按方向标记摆正、限尺寸（手机照片常躺着存，靠标记
        // 摆正显示；墙上展示与量尺寸都要摆正后的）。
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 900
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        // 预览图：墙上当图、点开确认也用它。太大就缩一份小的。
        var preview = UIImage(cgImage: image).jpegData(compressionQuality: 0.65)
        if (preview?.count ?? 0) > 160 * 1024 {
            let scale = min(1, 480.0 / CGFloat(max(image.width, image.height)))
            let thumbSize = CGSize(width: CGFloat(image.width) * scale,
                                   height: CGFloat(image.height) * scale)
            let renderer = UIGraphicsImageRenderer(size: thumbSize)
            preview = renderer.jpegData(withCompressionQuality: 0.6) { _ in
                UIImage(cgImage: image).draw(in: CGRect(origin: .zero, size: thumbSize))
            }
            if (preview?.count ?? 0) > 160 * 1024 { preview = nil }
        }
        return Result(pixelWidth: image.width, pixelHeight: image.height,
                      previewData: preview,
                      detail: "图片 · \(image.width) × \(image.height)",
                      frameCount: frameCount,
                      animationData: animationData,
                      imageHash: LaunchHackImageHash.dHash(of: image))
    }
}

/// 第 69 条：视频探测——拷到本地后读时长、画面尺寸，抽一帧当
/// 墙上的预览图。系统播放器认不出的格式（webm/mkv 等）探测会
/// 失败，那些视频只走机器数据线、不上墙。
private enum LaunchHackVideoProbe {
    struct Result {
        let pixelWidth: Int
        let pixelHeight: Int
        let durationSeconds: Double
        let previewData: Data?
        /// 第 100 条：抽出的那帧的长相指纹，与图片同款算法——
        /// 开屏视频的画面常与同活动的开屏图是同一张，能归一组。
        let imageHash: UInt64?
    }

    static func probe(path: String, relativePath: String, channel: Channel) -> Result? {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchHackProbe-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let originalExt = (relativePath as NSString).pathExtension.lowercased()
            let knownExts: Set<String> = ["mp4", "mov", "m4v"]
            let ext = knownExts.contains(originalExt) ? originalExt : "mp4"
            let localURL = folder.appendingPathComponent("asset.\(ext)")
            try channel.copyToLocal(path: path, destination: localURL.path)
            let asset = AVURLAsset(url: localURL)
            let duration = CMTimeGetSeconds(asset.duration)
            guard duration.isFinite, duration > 0,
                  let track = asset.tracks(withMediaType: .video).first else { return nil }
            let natural = track.naturalSize.applying(track.preferredTransform)
            let width = Int(abs(natural.width))
            let height = Int(abs(natural.height))
            guard width > 0, height > 0 else { return nil }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 900, height: 900)
            let atSeconds = min(1.0, duration / 2)
            guard let cg = try? generator.copyCGImage(
                at: CMTime(seconds: atSeconds, preferredTimescale: 600), actualTime: nil) else { return nil }
            var preview = UIImage(cgImage: cg).jpegData(compressionQuality: 0.65)
            if (preview?.count ?? 0) > 160 * 1024 {
                let scale = min(1, 480.0 / CGFloat(max(cg.width, cg.height)))
                let thumbSize = CGSize(width: CGFloat(cg.width) * scale,
                                       height: CGFloat(cg.height) * scale)
                let renderer = UIGraphicsImageRenderer(size: thumbSize)
                preview = renderer.jpegData(withCompressionQuality: 0.6) { _ in
                    UIImage(cgImage: cg).draw(in: CGRect(origin: .zero, size: thumbSize))
                }
                if (preview?.count ?? 0) > 160 * 1024 { preview = nil }
            }
            return Result(pixelWidth: width, pixelHeight: height,
                          durationSeconds: duration, previewData: preview,
                          imageHash: LaunchHackImageHash.dHash(of: cg))
        } catch {
            return nil
        }
    }
}

/// 第 69 条：动图播放——把 GIF/动图 WebP 的帧解出来拼成会动的
/// 图，交给 UIImageView 播。帧数和总时长都封顶，免得长动图吃内存。
private enum LaunchHackAnimated {
    static func animatedImage(from data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return UIImage(data: data) }
        var frames: [UIImage] = []
        var total: TimeInterval = 0
        for index in 0..<min(count, 90) {
            guard let cg = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            frames.append(UIImage(cgImage: cg))
            let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let webp = props?[kCGImagePropertyWebPDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double)
                ?? (webp?[kCGImagePropertyWebPUnclampedDelayTime] as? Double)
                ?? (webp?[kCGImagePropertyWebPDelayTime] as? Double) ?? 0.1
            total += max(delay, 0.02)
            if total > 20 { break }
        }
        guard frames.count > 1 else { return UIImage(data: data) }
        return UIImage.animatedImage(with: frames, duration: max(total, 0.1))
    }
}

private struct AnimatedImageView: UIViewRepresentable {
    let data: Data

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.image = LaunchHackAnimated.animatedImage(from: data)
        view.startAnimating()
        return view
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {}
}

/// 第 69 条：视频详情里的播放区——打开详情才把视频拷到本地播，
/// 关掉就删临时文件。拷不下来或格式不支持时给一句说明，标记
/// 照样能标。
private struct LaunchHackVideoPlayerView: View {
    let item: LaunchHackGalleryItem
    let channel: Channel
    @State private var player: AVPlayer?
    @State private var tempURL: URL?
    @State private var failed = false

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
            } else if failed {
                Text("这个视频在本机播不了（格式不支持或文件读不到），可以照样标记它。")
                    .font(.system(size: 13)).foregroundStyle(Color.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            } else {
                ProgressView()
            }
        }
        .task {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("LaunchHackPlay-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let originalExt = (item.relativePath as NSString).pathExtension.lowercased()
                let knownExts: Set<String> = ["mp4", "mov", "m4v"]
                let ext = knownExts.contains(originalExt) ? originalExt : "mp4"
                let url = folder.appendingPathComponent("video.\(ext)")
                try channel.copyToLocal(path: item.rootPath + "/" + item.relativePath,
                                        destination: url.path)
                tempURL = url
                let p = AVPlayer(url: url)
                player = p
                p.play()
            } catch {
                failed = true
            }
        }
        .onDisappear {
            player?.pause()
            if let tempURL { try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent()) }
        }
    }
}

/// 按文件开头字节认图片/视频：SDWebImage 的 .image 缓存、无后缀的
/// 资源文件靠后缀认不出来，内容才是真的。只读前 16 个字节。
private enum LaunchHackMediaSniffer {
    static func sniff(path: String, channel: Channel) -> FileKind? {
        guard let data = try? channel.read(path, maxBytes: 16), data.count >= 4 else { return nil }
        let b = [UInt8](data.prefix(12))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return .image }        // PNG
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return .image }              // JPEG
        if b.starts(with: [0x47, 0x49, 0x46, 0x38]) { return .image }        // GIF8
        if b.starts(with: [0x42, 0x4D]) { return .image }                    // BMP
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 {         // RIFF....WEBP
            return .image
        }
        if b.count >= 12, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 {  // ....ftyp
            let brand = String(bytes: b[8..<12], encoding: .ascii) ?? ""
            if ["heic", "heix", "hevc", "mif1", "msf1", "avif", "avis"].contains(brand) { return .image }
            if ["isom", "iso2", "iso5", "mp41", "mp42", "avc1", "qt  ", "M4V ", "mmp4", "dash"].contains(brand) { return .video }
        }
        return nil
    }
}

/// 路径证据评分（旧版那套，按原样恢复）：规则目录、关键词、广告特征
/// 词逐项打分。两个用途：图片墙内部排序、机器那份数据出候选（只
/// 上传、不展示，Grace 2026-11-21 定）。
private enum LaunchHackAssessment {
    static func assess(relativePath: String) -> (score: Int, evidence: [String]) {
        let path = relativePath.lowercased()
        let components = path.split(separator: "/").map(String.init)
        let ext = (path as NSString).pathExtension
        let media = ["png", "jpg", "jpeg", "webp", "gif", "heic", "mp4", "mov", "m4v"].contains(ext)
        let config = ["plist", "json", "xml", "db", "sqlite", "sqlite3"].contains(ext)
        var score = 0
        var evidence: [String] = []

        for group in RulesStore.groups {
            for directory in group.directories {
                let marker = directory.lowercased()
                if path == marker || path.hasPrefix(marker + "/") {
                    score = max(score, 95)
                    evidence.append("[路径推测] 命中已知广告资源目录：\(group.group)")
                }
            }
        }

        if RulesStore.keywords.contains(where: { !$0.isEmpty && path.contains($0.lowercased()) }) {
            score = max(score, 75)
            evidence.append("[路径推测] 路径命中广告规则关键词")
        }

        let adTokens = [
            "splash", "cold_launch", "coldlaunch", "launch_ad", "startup_ad",
            "advertisement", "ad_cache", "advertising", "promotion", "campaign",
            "adsdk", "ad_material", "pangolin", "gdt", "beizi", "admob"
        ]
        if adTokens.contains(where: { token in components.contains(where: { $0.contains(token) }) }) {
            score = max(score, 65)
            evidence.append("[路径推测] 目录或文件名包含广告/启动资源特征")
        }

        if media && (path.contains("/caches/") || path.hasPrefix("caches/") || path.hasPrefix("tmp/")) {
            score = max(score, 42)
            evidence.append("[路径推测] 位于缓存目录的图片或视频，需人工认图")
        }

        if config && adTokens.contains(where: { path.contains($0) }) {
            score = max(score, 58)
            evidence.append("[路径推测] 疑似广告配置或索引文件")
        }

        if evidence.isEmpty {
            evidence.append("[待验证] 通用资源特征，尚无广告直接证据")
        }
        return (score, evidence)
    }
}

/// 扫描取消令牌（第 64 条）：界面在主线程置位，后台扫描在
/// 循环里读，NSLock 保证两边不打架。
private final class LaunchHackCancelToken {
    private let lock = NSLock()
    private var flag = false
    func cancel() { lock.lock(); flag = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

@MainActor
private final class LaunchHackModel: ObservableObject {
    /// 机器按证据查出的候选：只同步给主页作上传数据，不在本页展示。
    @Published var candidates: [LaunchHackCandidate] = []
    @Published var isRunning = false
    /// 真进度（已处理 ÷ 盘点总数）；盘点阶段为 nil，页面显示盘点中。
    @Published var scanProgress: Double? = nil
    @Published var visitedFiles = 0
    @Published var checkedMedia = 0
    @Published var totalContainers = 0
    @Published var gallery: [LaunchHackGalleryItem] = []
    @Published var confirmedGalleryIDs: Set<String> = []
    /// 疑似广告配置文件候选，素材墙下方单独一节展示。
    @Published var configItems: [LaunchHackConfigItem] = []
    @Published var gallerySmallSkipped = 0
    @Published var status = "点「开始扫描」，把所选应用里的大图和动态素材列出来，认出哪个是广告就标记哪个。"
    /// 本轮扫描所属的目标应用；图片墙落盘与恢复按它对号。
    private var sessionTargetID = ""
    var onLog: ((String, LogLevel) -> Void)?
    /// 第 64 条：本轮扫描的取消令牌，点「取消扫描」置位。
    private var cancelToken: LaunchHackCancelToken?

    func cancelScan() {
        cancelToken?.cancel()
    }

    /// 目标应用变了（清单第 47 条）：扫描状态全部重置——状态
    /// 文案回初始、进度清掉、墙先清空，再按新目标恢复它自己
    /// 的图片墙（第 36 条落盘按应用对号）。
    func handleTargetChange(state: AppState) {
        let newID = state.launchHackTargetChosen ? state.launchHackTarget.bundleID : ""
        // 目标没变、且图片墙落盘还在（没被「清除扫描」清掉）就不动；
        // 落盘被清了说明用户真清过，内存里的墙也要跟着重置。
        let sessionFileExists = FileManager.default.fileExists(atPath: gallerySessionURL.path)
        if newID == sessionTargetID && ((gallery.isEmpty && configItems.isEmpty) || sessionFileExists) { return }
        gallery = []
        confirmedGalleryIDs = []
        configItems = []
        gallerySmallSkipped = 0
        scanProgress = nil
        visitedFiles = 0
        checkedMedia = 0
        totalContainers = 0
        isRunning = false
        status = "点「开始扫描」，把所选应用里的大图和动态素材列出来，认出哪个是广告就标记哪个。"
        sessionTargetID = ""
        restoreSessionIfNeeded(state: state)
    }

    func syncFromState(_ findings: [LaunchHackCandidate]) {
        if candidates != findings { candidates = findings }
    }

    // MARK: - 图片墙落盘（关页面重开还在）

    private var gallerySessionURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("LaunchShield", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("launchhack-gallery.json")
    }

    private func persistSession() {
        guard !sessionTargetID.isEmpty else { return }
        let session = LaunchHackGallerySession(targetBundleID: sessionTargetID,
                                               items: gallery,
                                               confirmedIDs: Array(confirmedGalleryIDs),
                                               smallSkipped: gallerySmallSkipped,
                                               status: status,
                                               configItems: configItems)
        guard let data = try? JSONEncoder().encode(session) else { return }
        try? data.write(to: gallerySessionURL, options: [.atomic])
    }

    /// 进页面时把上次的墙恢复出来（目标应用对得上才恢复），预览图
    /// 落盘时没存，后台按路径逐张重新解码补回。
    func restoreSessionIfNeeded(state: AppState) {
        guard gallery.isEmpty, configItems.isEmpty, !isRunning else { return }
        guard state.launchHackTargetChosen, !state.launchHackTarget.bundleID.isEmpty else { return }
        guard let data = try? Data(contentsOf: gallerySessionURL),
              let session = try? JSONDecoder().decode(LaunchHackGallerySession.self, from: data),
              session.targetBundleID.caseInsensitiveCompare(state.launchHackTarget.bundleID) == .orderedSame,
              !session.items.isEmpty || !(session.configItems ?? []).isEmpty else { return }
        sessionTargetID = session.targetBundleID
        gallery = LaunchHackGalleryItem.sortedBySizeDescending(session.items)
        configItems = session.configItems ?? []
        confirmedGalleryIDs = Set(session.confirmedIDs)
        gallerySmallSkipped = session.smallSkipped
        status = session.status
        refillPreviews(channel: state.channel)
    }

    private func refillPreviews(channel: Channel) {
        // 成套素材补的是代表图（包里最大那张图，路径落盘时存了）；
        // 其余按种类各自重新探测（视频抽帧、动图连原始数据补回）。
        let missing = gallery.filter {
            $0.previewData == nil && (!$0.kind.isBundle || $0.bundlePreviewPath != nil)
        }
        guard !missing.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for item in missing {
                let full: String
                if item.kind.isBundle, let rep = item.bundlePreviewPath {
                    full = item.rootPath + "/" + rep
                } else {
                    full = item.rootPath + "/" + item.relativePath
                }
                if item.kind == .video {
                    guard let probe = LaunchHackVideoProbe.probe(
                        path: full, relativePath: item.relativePath, channel: channel) else { continue }
                    let preview = probe.previewData
                    let hash = probe.imageHash
                    DispatchQueue.main.async {
                        if let index = self.gallery.firstIndex(where: { $0.id == item.id }) {
                            self.gallery[index].previewData = preview
                            // 第 100 条：旧落盘没存指纹的，补探针时顺手补上。
                            if self.gallery[index].imageHash == nil {
                                self.gallery[index].imageHash = hash
                            }
                        }
                    }
                } else {
                    guard let probe = LaunchHackImageProbe.probe(
                        path: full, relativePath: item.relativePath, channel: channel) else { continue }
                    let preview = probe.previewData
                    let animation = probe.animationData
                    let hash = probe.imageHash
                    DispatchQueue.main.async {
                        if let index = self.gallery.firstIndex(where: { $0.id == item.id }) {
                            self.gallery[index].previewData = preview
                            if self.gallery[index].kind == .animated {
                                self.gallery[index].animationData = animation
                            }
                            if self.gallery[index].imageHash == nil {
                                self.gallery[index].imageHash = hash
                            }
                        }
                    }
                }
            }
        }
    }

    func start(containers: [ContainerInfo], state: AppState) {
        guard !isRunning else { return }
        guard state.channel.isAvailable else {
            status = state.channel.unavailableReason
            onLog?(status, .warning)
            return
        }
        // 只扫本页选中的目标应用（Grace 2026-11-21 定，2026-11-30 改为本页自选）：它的数据容器
        // 加关联共享容器，不再全机扫。
        guard state.launchHackTargetChosen, !state.launchHackTarget.bundleID.isEmpty else {
            status = "先选择一个要检测的目标应用，再开始检测。"
            return
        }
        let targetID = state.launchHackTarget.bundleID
        guard !state.isWhitelisted(targetID) else {
            status = "当前目标应用已加入排除白名单，不会检测。"
            onLog?("LaunchHack 跳过：\(state.launchHackTarget.name) 在排除白名单中", .warning)
            return
        }
        var targets: [LaunchHackScanTarget] = []
        if let app = containers.first(where: { !$0.isGroup && $0.bundleID.caseInsensitiveCompare(targetID) == .orderedSame })
            ?? state.channel.container(for: targetID) {
            targets.append(LaunchHackScanTarget(bundleID: targetID, appName: state.launchHackTarget.name,
                                                rootPath: app.path, groupID: nil))
        }
        for group in state.associatedGroups(for: targetID) where !group.path.isEmpty {
            targets.append(LaunchHackScanTarget(bundleID: targetID,
                appName: state.launchHackTarget.name + "（共享容器）", rootPath: group.path, groupID: group.bundleID))
        }
        var seen = Set<String>()
        targets = targets.filter { seen.insert($0.rootPath).inserted }
        guard !targets.isEmpty else {
            status = "没有找到\(state.launchHackTarget.name)的容器。请确认它已安装并打开过一次。"
            onLog?("LaunchHack 无法检测：找不到 \(state.launchHackTarget.name) 的容器", .warning)
            return
        }

        isRunning = true
        scanProgress = nil
        candidates = []
        gallery = []
        confirmedGalleryIDs = []
        configItems = []
        gallerySmallSkipped = 0
        visitedFiles = 0
        checkedMedia = 0
        totalContainers = targets.count
        sessionTargetID = targetID
        status = "正在扫描 \(state.launchHackTarget.name) 的 \(targets.count) 个容器…"
        onLog?("LaunchHack 开始扫描 \(state.launchHackTarget.name)：\(targets.count) 个容器（列图片墙＋机器数据只上传不展示）", .info)
        let channel = state.channel
        let token = LaunchHackCancelToken()
        cancelToken = token
        let appState = state
        appState.backgroundWorkActive = true

        DispatchQueue.global(qos: .userInitiated).async {
            let scanStartedAt = Date().timeIntervalSince1970
            var matches: [LaunchHackCandidate] = []
            var visited = 0
            var lastPublishedVisited = 0
            var mediaCount = 0
            var dataCount = 0
            var sniffedMedia = 0
            var decodedImages = 0
            // 分段计时：只写日志、不改行为。收尾把这七段的秒数报出来，
            // 真机跑一次就知道时间到底花在盘点、配置、图片还是数据线上。
            var timePlan = 0.0
            var timeConfig = 0.0
            var timeInspect = 0.0
            var timeDecode = 0.0
            var timeVideo = 0.0
            var timeData = 0.0
            var timeMatch = 0.0
            var timeMD5 = 0.0
            var timeBundle = 0.0
            // 只做统计、不改行为：数据线里到底有多少条配置证据、多少个 URL
            // 在跟每个文件比对，先量出来再决定要不要预计算。
            var configEvidenceCount = 0
            var configURLCount = 0
            var galleryPool: [LaunchHackGalleryItem] = []
            var configPool: [LaunchHackConfigItem] = []
            var dynamicPool: [LaunchHackGalleryItem] = []
            // 第 99 条：视频单独一摊，不再和动图/成套抢 dynamicPool
            // 的 30 个名额；视频自己也封顶 30 个（与原动态池同数，
            // 视频不再被挤掉，动图/成套的名额也不缩水）。
            var videoPool: [LaunchHackGalleryItem] = []
            var videoCount = 0
            var animatedCount = 0
            var bundleCount = 0
            var smallSkipped = 0
            var smallVideoSkipped = 0
            var failures: [String] = []
            var cancelled = false

            // 阶段一：盘点。先把每个容器的文件清单走完，真进度条的
            // 分母就有了；盘点期间 scanProgress 保持 nil（页面显示盘点中）。
            var plan: [(target: LaunchHackScanTarget, files: [FileItem], work: [FileItem])] = []
            let planStartedAt = Date().timeIntervalSince1970
            for target in targets {
                if token.isCancelled { cancelled = true; break }
                do {
                    let files = try channel.walkFiles(at: target.rootPath, limit: 16000,
                        skipDirNames: [".Trash", "Recently Deleted"],
                        skipDirSubstrings: PersonalMedia.personalDirectorySubstrings,
                        skipAccountDirs: true,
                        onVisit: { count in
                            // 通道的 onVisit 给的是累计已走条数
                            // （文件＋目录），直接用它；每多走 100 条
                            // 刷新一次页面计数。第 54 条：旧写法自己
                            // +1、满 300 才刷新，通道回调稀疏时计数
                            // 一直是 0。
                            visited = count
                            if count - lastPublishedVisited >= 100 {
                                lastPublishedVisited = count
                                let snapshot = count
                                DispatchQueue.main.async { self.visitedFiles = snapshot }
                            }
                        })
                    if files.count >= 16000 {
                        failures.append("\(target.appName)：达到单容器 16,000 文件上限，结果可能不完整")
                    }
                    let work = files.filter { file in
                        !file.isDirectory && !file.isSymlink
                            && file.path.hasPrefix(target.rootPath + "/")
                            && !PersonalMedia.isPersonal(bundleID: target.bundleID,
                                relativePath: String(file.path.dropFirst(target.rootPath.count + 1)))
                    }
                    plan.append((target: target, files: files, work: work))
                } catch {
                    failures.append("\(target.appName)：\(error.localizedDescription)")
                }
            }
            timePlan = Date().timeIntervalSince1970 - planStartedAt
            let totalWork = plan.reduce(0) { $0 + $1.work.count }
            var processed = 0
            if !cancelled {
                DispatchQueue.main.async {
                    self.status = "盘点完成：共 \(totalWork) 个文件，正在逐个查看…"
                }
            }

            // 阶段二：逐个处理，进度 = 已处理 ÷ 总数（真进度）。
            for entry in plan {
                if token.isCancelled { cancelled = true; break }
                let target = entry.target
                let relativeOf: (FileItem) -> String = {
                    String($0.path.dropFirst(target.rootPath.count + 1))
                }

                // 配置文件先读一遍作内容证据（只读）：每容器最多
                // 160 个、总计 24 MB，单文件上限 512 KB（旧版口径）。
                // 这份证据只喂机器那份上传数据，不展示给用户。
                var configEvidence: [LaunchHackContentEvidence] = []
                var configBytesRead: UInt64 = 0
                let configStartedAt = Date().timeIntervalSince1970
                for config in entry.files where !config.isDirectory && !config.isSymlink
                    && config.path.hasPrefix(target.rootPath + "/")
                    && LaunchHackContentAnalyzer.isReadableConfig(config.path, size: config.size) {
                    if configEvidence.count >= 160 { break }
                    if configBytesRead + config.size > 24 * 1024 * 1024 { continue }
                    let relative = String(config.path.dropFirst(target.rootPath.count + 1))
                    guard let data = try? channel.read(config.path, maxBytes: 512 * 1024) else { continue }
                    configBytesRead += UInt64(data.count)
                    guard let evidence = LaunchHackContentAnalyzer.analyze(
                        path: relative, relativePath: relative, data: data
                    ) else { continue }
                    configEvidence.append(evidence)
                    configEvidenceCount += 1
                    configURLCount += evidence.urls.count
                }
                timeConfig += Date().timeIntervalSince1970 - configStartedAt

                // 疑似广告配置文件候选：标准位置浅层（Documents、
                // Caches、Application Support、tmp）与已知广告目录
                // 里的小 json/plist，读内容按信号评分，够门槛才
                // 上卡片给人认。每容器最多评估 160 个、读 8 MB。
                let configCandidateStartedAt = Date().timeIntervalSince1970
                var configEvaluated = 0
                var configCandidateBytes: UInt64 = 0
                for file in entry.work {
                    if token.isCancelled { cancelled = true; break }
                    if configEvaluated >= 160 || configCandidateBytes > 8 * 1024 * 1024 { break }
                    let relative = relativeOf(file)
                    let ext = (relative as NSString).pathExtension.lowercased()
                    guard ext == "json" || ext == "plist",
                          file.size > 0, file.size <= 512 * 1024 else { continue }
                    let standardRoots = ["Documents/", "Library/Caches/",
                                         "Library/Application Support/", "tmp/"]
                    let shallow = standardRoots.contains { relative.hasPrefix($0) }
                        && relative.split(separator: "/").count <= 5
                    let inKnownAdDirectory = LocalADBlockRule.isInKnownAdDirectory(relativePath: relative)
                    guard shallow || inKnownAdDirectory else { continue }
                    // 已经清成合法空配置的没必要再认。
                    if EmptyConfigPayload.isAlreadyEmpty(path: file.path, size: file.size,
                                                         channel: channel) { continue }
                    guard let data = try? channel.read(file.path, maxBytes: 512 * 1024) else { continue }
                    configEvaluated += 1
                    configCandidateBytes += UInt64(data.count)
                    guard let assessment = LaunchHackContentAnalyzer.assessConfig(
                        relativePath: relative, data: data,
                        inKnownAdDirectory: inKnownAdDirectory) else { continue }
                    configPool.append(LaunchHackConfigItem(
                        bundleID: target.bundleID, groupID: target.groupID,
                        appName: target.appName, rootPath: target.rootPath,
                        relativePath: relative, size: file.size,
                        modifiedAt: file.modified, score: assessment.score,
                        signals: assessment.signals,
                        keyStructure: assessment.keyStructure))
                }
                timeConfig += Date().timeIntervalSince1970 - configCandidateStartedAt

                // 媒体判定：先看后缀，后缀认不出的再看文件内容
                // （SDWebImage 的 .image、无后缀缓存靠内容才认得出，
                // Grace 2026-11-21 定）。
                var kindOf: [String: FileKind] = [:]
                for file in entry.work {
                    let byExt = FileKind.of(relativeOf(file))
                    if byExt != .other {
                        kindOf[file.path] = byExt
                    } else if file.size > 0, file.size <= 40 * 1024 * 1024,
                              let byContent = LaunchHackMediaSniffer.sniff(path: file.path, channel: channel) {
                        kindOf[file.path] = byContent
                        sniffedMedia += 1
                    } else {
                        kindOf[file.path] = .other
                    }
                }

                // 图片排队：路径证据分高的、时间新的先解码，真广告
                // 先上墙（Grace 2026-11-21 定）；数据文件随后处理。
                let imageWork = entry.work
                    .filter { (kindOf[$0.path] ?? .other) == .image }
                    .map { (file: $0, score: LaunchHackAssessment.assess(relativePath: relativeOf($0)).score) }
                    .sorted { a, b in
                        if a.score != b.score { return a.score > b.score }
                        return a.file.modified > b.file.modified
                    }
                let dataWork = entry.work.filter {
                    let kind = kindOf[$0.path] ?? .other
                    return kind == .other || kind == .video
                }

                // 第一遍：只读图片头（不解码），按解码同一口径估「900px
                // 缩略图」的短边。旧版对每张图都先解码、再按解码后的
                // 短边判小图；这里用同一个公式先判，宽幅 banner 这类
                // 解出来也只有 900×70 的照样判掉，口径不变。
                var imageCandidates: [(file: FileItem, score: Int, frameCount: Int?)] = []
                let inspectStartedAt = Date().timeIntervalSince1970
                for imageEntry in imageWork {
                    if token.isCancelled { cancelled = true; break }
                    let file = imageEntry.file
                    processed += 1
                    if processed % 20 == 0 {
                        let snapshot = processed
                        DispatchQueue.main.async {
                            self.scanProgress = totalWork > 0 ? Double(snapshot) / Double(totalWork) : 1
                        }
                    }
                    guard file.size > 0, file.size <= 40 * 1024 * 1024 else { continue }
                    mediaCount += 1
                    if mediaCount % 20 == 0 {
                        let snapshot = mediaCount
                        DispatchQueue.main.async { self.checkedMedia = snapshot }
                    }
                    guard let meta = LaunchHackImageProbe.inspect(path: file.path, channel: channel) else {
                        // 头读不出来：交给解码线，和旧版一样由解码结果决定。
                        imageCandidates.append((file: file, score: imageEntry.score, frameCount: nil))
                        continue
                    }
                    let scale = min(1.0, 900.0 / Double(max(meta.pixelWidth, meta.pixelHeight)))
                    let thumbMin = Double(min(meta.pixelWidth, meta.pixelHeight)) * scale
                    // 250 以下按旧口径直接算小图，不再解码；250–380 之间
                    // 留给解码复核，避免缩略取整在门槛附近翻面。
                    if thumbMin < 250 {
                        smallSkipped += 1
                        continue
                    }
                    imageCandidates.append((file: file, score: imageEntry.score, frameCount: meta.frameCount))
                }
                timeInspect += Date().timeIntervalSince1970 - inspectStartedAt

                // 第二遍：只解可能上墙的图。图片墙 60、动图 30，两种名额
                // 都满了就不再往下解；解码失败不占位、继续下一张——旧版
                // 的顺序和补位语义因此原样保留，墙上还是同一批、同一顺序。
                let decodeStartedAt = Date().timeIntervalSince1970
                for candidate in imageCandidates {
                    if token.isCancelled { cancelled = true; break }
                    if galleryPool.count >= 60, dynamicPool.count >= 30 { break }
                    if let frames = candidate.frameCount {
                        if frames > 1, dynamicPool.count >= 30 { continue }
                        if frames <= 1, galleryPool.count >= 60 { continue }
                    }
                    let file = candidate.file
                    let relative = relativeOf(file)
                    decodedImages += 1
                    guard let probe = LaunchHackImageProbe.probe(path: file.path,
                        relativePath: relative, channel: channel) else { continue }
                    // 图片墙：大图（短边 ≥300）按证据顺序收录，小图只
                    // 计数不上墙（Grace 2026-11-21 定：小图没必要显示）。
                    if min(probe.pixelWidth, probe.pixelHeight) >= 300 {
                        if probe.frameCount > 1 {
                            // 第 69 条：多帧的是动图，进动态素材那摊，
                            // 墙上点开能看它动。
                            if dynamicPool.count < 30, let preview = probe.previewData {
                                var item = LaunchHackGalleryItem(
                                    bundleID: target.bundleID, groupID: target.groupID,
                                    appName: target.appName, rootPath: target.rootPath,
                                    relativePath: relative, size: file.size,
                                    modifiedAt: file.modified,
                                    pixelWidth: probe.pixelWidth, pixelHeight: probe.pixelHeight,
                                    pathScore: candidate.score, previewData: preview)
                                item.kind = .animated
                                item.animationData = probe.animationData
                                item.imageHash = probe.imageHash
                                dynamicPool.append(item)
                                animatedCount += 1
                            }
                        } else if galleryPool.count < 60, let preview = probe.previewData {
                            var item = LaunchHackGalleryItem(
                                bundleID: target.bundleID, groupID: target.groupID,
                                appName: target.appName, rootPath: target.rootPath,
                                relativePath: relative, size: file.size,
                                modifiedAt: file.modified,
                                pixelWidth: probe.pixelWidth, pixelHeight: probe.pixelHeight,
                                pathScore: candidate.score, previewData: preview)
                            item.imageHash = probe.imageHash
                            galleryPool.append(item)
                        }
                    } else {
                        smallSkipped += 1
                    }
                }
                timeDecode += Date().timeIntervalSince1970 - decodeStartedAt

                // 第 69 条：视频上墙——只收路径证据够的（缓存目录
                // 里的媒体起步 42 分），免得把应用自己的视频内容
                // 也堆上墙；顺序同样证据高的、时间新的在前。视频
                // 同时还留在下面的数据线里，机器数据口径不变。
                // 第 99 条补：视频进单独的 videoPool（自己 30 个
                // 名额），并照图片同口径加短边 ≥300 的门槛，小
                // 视频只计数不上墙。
                let videoStartedAt = Date().timeIntervalSince1970
                let videoWork = entry.work
                    .filter { (kindOf[$0.path] ?? .other) == .video }
                    .map { (file: $0, score: LaunchHackAssessment.assess(relativePath: relativeOf($0)).score) }
                    .filter { $0.score >= 42 }
                    .sorted { a, b in
                        if a.score != b.score { return a.score > b.score }
                        return a.file.modified > b.file.modified
                    }
                for videoEntry in videoWork {
                    if token.isCancelled { cancelled = true; break }
                    if videoPool.count >= 30 { break }
                    let file = videoEntry.file
                    // 进度计数不在这里加：视频文件在下面的数据线里
                    // 还会再处理一次，那边统一计数，免得进度超 100%。
                    let relative = relativeOf(file)
                    guard file.size > 0, file.size <= 256 * 1024 * 1024 else { continue }
                    mediaCount += 1
                    if mediaCount % 20 == 0 {
                        let snapshot = mediaCount
                        DispatchQueue.main.async { self.checkedMedia = snapshot }
                    }
                    guard let probe = LaunchHackVideoProbe.probe(path: file.path,
                        relativePath: relative, channel: channel) else { continue }
                    // 第 99 条：与图片同口径——探针回的天然尺寸短边
                    // 不到 300 的只计数不上墙（表情级小视频占名额
                    // 没用），略过数在收尾日志里报。
                    guard min(probe.pixelWidth, probe.pixelHeight) >= 300 else {
                        smallVideoSkipped += 1
                        continue
                    }
                    var item = LaunchHackGalleryItem(
                        bundleID: target.bundleID, groupID: target.groupID,
                        appName: target.appName, rootPath: target.rootPath,
                        relativePath: relative, size: file.size,
                        modifiedAt: file.modified,
                        pixelWidth: probe.pixelWidth, pixelHeight: probe.pixelHeight,
                        pathScore: videoEntry.score, previewData: probe.previewData)
                    item.kind = .video
                    item.durationSeconds = probe.durationSeconds
                    item.imageHash = probe.imageHash
                    videoPool.append(item)
                    videoCount += 1
                }
                timeVideo += Date().timeIntervalSince1970 - videoStartedAt

                let dataStartedAt = Date().timeIntervalSince1970
                for file in dataWork {
                    if token.isCancelled { cancelled = true; break }
                    processed += 1
                    if processed % 20 == 0 {
                        let snapshot = processed
                        DispatchQueue.main.async {
                            self.scanProgress = totalWork > 0 ? Double(snapshot) / Double(totalWork) : 1
                        }
                    }
                    let relative = relativeOf(file)
                    // 数据/配置文件走路径＋内容证据线，产出只进上传
                    // 数据，不展示给用户（Grace 2026-11-21 定）。
                    let assessment = LaunchHackAssessment.assess(relativePath: relative)
                    var score = assessment.score
                    var evidence = assessment.evidence
                    if LaunchHackContentAnalyzer.isReadableConfig(relative, size: file.size),
                       let parsed = configEvidence.first(where: { $0.sourcePath == relative }) {
                        if parsed.hasAdSignals {
                            score = max(score, 62)
                            evidence.append("[内容已读取] 配置内容包含广告/开屏字段或关键词")
                        }
                        if !parsed.urls.isEmpty {
                            score = max(score, 68)
                            evidence.append("[内容已读取] 配置中提取到 \(parsed.urls.count) 个 URL")
                            evidence.append(contentsOf: parsed.urls.prefix(3).map {
                                "[内容已读取] 配置 URL：\(LaunchHackContentAnalyzer.displayURL($0))"
                            })
                        }
                    }
                    let matchStartedAt = Date().timeIntervalSince1970
                    let matchingConfigs = configEvidence.filter {
                        !LaunchHackContentAnalyzer.resourceMatchReasons(relative, evidence: $0).isEmpty
                    }
                    if !matchingConfigs.isEmpty {
                        score = max(score, 88)
                        evidence.append("[关联证据] 资源文件名与配置 URL 的文件名或 URL-MD5 精确对应")
                        for config in matchingConfigs.prefix(2) {
                            evidence.append("[关联配置] \(config.sourcePath)")
                            evidence.append(contentsOf: LaunchHackContentAnalyzer.resourceMatchReasons(relative, evidence: config)
                                .map { "[关联证据] \($0)" })
                            evidence.append(contentsOf: config.urls.prefix(2).map {
                                "[内容已读取] 关联 URL：\(LaunchHackContentAnalyzer.displayURL($0))"
                            })
                        }
                    }
                    timeMatch += Date().timeIntervalSince1970 - matchStartedAt
                    guard score >= 40 else { continue }
                    let md5StartedAt = Date().timeIntervalSince1970
                    let md5 = file.size <= 32 * 1024 * 1024 ? try? channel.md5(file.path) : nil
                    timeMD5 += Date().timeIntervalSince1970 - md5StartedAt
                    matches.append(LaunchHackCandidate(bundleID: target.bundleID,
                        groupID: target.groupID, appName: target.appName,
                        relativePath: relative, size: file.size, modifiedAt: file.modified,
                        md5: md5, isFrozen: channel.isImmutable(file.path),
                        score: min(score, 98), evidence: Array(Set(evidence)).sorted(),
                        mediaDetails: nil, previewData: nil))
                    dataCount += 1
                }
                timeData += Date().timeIntervalSince1970 - dataStartedAt

                // 第 69 条：成套素材上墙——Lottie 动画（json＋图片
                // 成套）和网页广告包（文件夹里有 html）按整个文件
                // 夹成组列出，用户认的是整套、标记也按整套走。
                if dynamicPool.count < 30 {
                    let bundleStartedAt = Date().timeIntervalSince1970
                    var byFolder: [String: [FileItem]] = [:]
                    for file in entry.work {
                        let relative = relativeOf(file)
                        let folder = (relative as NSString).deletingLastPathComponent
                        if !folder.isEmpty { byFolder[folder, default: []].append(file) }
                    }
                    var testedBundles = 0
                    for folder in byFolder.keys.sorted() {
                        if token.isCancelled { cancelled = true; break }
                        if dynamicPool.count >= 30 || testedBundles >= 24 { break }
                        guard let members = byFolder[folder] else { continue }
                        let folderLower = folder.lowercased()
                        let jsonFiles = members.filter {
                            (relativeOf($0) as NSString).pathExtension.lowercased() == "json"
                                && $0.size > 0 && $0.size <= 512 * 1024
                        }
                        let htmlFiles = members.filter {
                            ["html", "htm"].contains((relativeOf($0) as NSString).pathExtension.lowercased())
                        }
                        let hasImage = members.contains { (kindOf[$0.path] ?? .other) == .image }
                        var bundleKind: LaunchHackGalleryItem.Kind? = nil
                        if !jsonFiles.isEmpty && (folderLower.contains("lottie") || hasImage) {
                            testedBundles += 1
                            if folderLower.contains("lottie") {
                                bundleKind = .lottie
                            } else {
                                for json in jsonFiles.prefix(3) {
                                    guard let data = try? channel.read(json.path, maxBytes: 64 * 1024),
                                          let text = String(data: data, encoding: .utf8) else { continue }
                                    if text.contains("\"layers\"") && text.contains("\"assets\"")
                                        && text.contains("\"v\"") {
                                        bundleKind = .lottie
                                        break
                                    }
                                }
                            }
                        }
                        if bundleKind == nil && !htmlFiles.isEmpty {
                            let folderScore = LaunchHackAssessment.assess(relativePath: folder).score
                            let tokenHit = ["mraid", "omsdk", "splash", "advert", "ad_"]
                                .contains { folderLower.contains($0) }
                            if folderScore >= 42 || tokenHit { bundleKind = .htmlBundle }
                        }
                        guard let kind = bundleKind else { continue }
                        let totalSize = members.reduce(UInt64(0)) { $0 + $1.size }
                        let newest = members.map { $0.modified }.max() ?? Date()
                        let contents = members
                            .sorted { relativeOf($0) < relativeOf($1) }
                            .prefix(10)
                            .map { "\((relativeOf($0) as NSString).lastPathComponent)（\(ByteCountFormatter.string(fromByteCount: Int64($0.size), countStyle: .file))）" }
                        var item = LaunchHackGalleryItem(
                            bundleID: target.bundleID, groupID: target.groupID,
                            appName: target.appName, rootPath: target.rootPath,
                            relativePath: folder, size: totalSize,
                            modifiedAt: newest,
                            pixelWidth: 0, pixelHeight: 0,
                            pathScore: LaunchHackAssessment.assess(relativePath: folder).score,
                            previewData: nil)
                        item.kind = kind
                        item.bundleFileCount = members.count
                        item.bundleContents = Array(contents)
                        // 判断依据：包里最大的图当代表图，扫描时顺手
                        // 解码存下，用户在墙上和详情里能先看个影子。
                        if let rep = members.filter({ (kindOf[$0.path] ?? .other) == .image })
                            .max(by: { $0.size < $1.size }) {
                            item.bundlePreviewPath = relativeOf(rep)
                            if let probe = LaunchHackImageProbe.probe(
                                path: rep.path, relativePath: relativeOf(rep), channel: channel) {
                                item.previewData = probe.previewData
                            }
                        }
                        dynamicPool.append(item)
                        bundleCount += 1
                    }
                    timeBundle += Date().timeIntervalSince1970 - bundleStartedAt
                }
            }

            if cancelled {
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.scanProgress = nil
                    self.cancelToken = nil
                    appState.backgroundWorkActive = false
                    self.status = "扫描已取消，需要时重新点「开始扫描」。"
                    self.onLog?("LaunchHack 扫描已取消", .notice)
                }
                return
            }

            let ordered = Array(matches.sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.modifiedAt > $1.modifiedAt
            }.prefix(500))
            let dynamicTotal = dynamicPool.count + videoPool.count
            var seenConfigIDs = Set<String>()
            let orderedConfigs = Array(configPool
                .filter { seenConfigIDs.insert($0.id).inserted }
                .sorted {
                    if $0.score != $1.score { return $0.score > $1.score }
                    return $0.modifiedAt > $1.modifiedAt
                }
                .prefix(30))
            DispatchQueue.main.async {
                self.candidates = ordered
                self.configItems = orderedConfigs
                self.gallery = LaunchHackGalleryItem.sortedBySizeDescending(galleryPool + dynamicPool + videoPool)
                self.gallerySmallSkipped = smallSkipped
                self.visitedFiles = visited
                self.checkedMedia = mediaCount
                self.isRunning = false
                self.cancelToken = nil
                appState.backgroundWorkActive = false
                self.scanProgress = 1
                var statusText: String
                if !failures.isEmpty {
                    statusText = "扫描完成但有 \(failures.count) 个容器未能完整读取；素材墙可能不完整。"
                } else if dynamicTotal > 0 {
                    statusText = "扫描完成：素材墙列出 \(galleryPool.count) 张大图、\(dynamicTotal) 项动态素材，点开认出广告就标记它。"
                } else {
                    statusText = "扫描完成：素材墙列出 \(galleryPool.count) 张大图，点开认出广告图就标记它。"
                }
                if !orderedConfigs.isEmpty {
                    statusText += "另有 \(orderedConfigs.count) 个疑似广告配置文件在素材墙下方，认准了标记它。"
                }
                self.status = statusText
                self.persistSession()
                self.onLog?(statusText, failures.isEmpty ? .success : .warning)
                let scanElapsed = Date().timeIntervalSince1970 - scanStartedAt
                func sec(_ value: Double) -> String { String(format: "%.1f", value) }
                self.onLog?("LaunchHack 扫描耗时 \(sec(scanElapsed)) 秒：盘点 \(sec(timePlan))、配置 \(sec(timeConfig))、图片头 \(sec(timeInspect))、解码 \(sec(timeDecode))、视频 \(sec(timeVideo))、数据线 \(sec(timeData))（匹配 \(sec(timeMatch))、md5 \(sec(timeMD5))）、成套 \(sec(timeBundle))", .info)
                self.onLog?("LaunchHack 扫描量：文件 \(totalWork) 个，实解码图片 \(decodedImages) 张、视频 \(videoCount) 个，已处理 \(processed) 个，配置证据 \(configEvidenceCount) 条、URL \(configURLCount) 个", .info)
                self.onLog?("LaunchHack 机器数据（只上传不展示）：按证据命中 \(dataCount) 项", .info)
                if !galleryPool.isEmpty || smallSkipped > 0 {
                    self.onLog?("LaunchHack 图片墙收录 \(galleryPool.count) 张大图（短边 ≥300），另略过 \(smallSkipped) 张小图", .info)
                }
                if dynamicTotal > 0 {
                    self.onLog?("LaunchHack 动态素材收录 \(dynamicTotal) 项（视频 \(videoCount)、动图 \(animatedCount)、成套 \(bundleCount)）", .info)
                }
                if videoCount > 0 || smallVideoSkipped > 0 {
                    self.onLog?("LaunchHack 视频墙收录 \(videoCount) 个视频（短边 ≥300），另略过 \(smallVideoSkipped) 个小视频", .info)
                }
                if sniffedMedia > 0 {
                    self.onLog?("LaunchHack 有 \(sniffedMedia) 个文件靠内容认出是图片/视频（后缀认不出）", .info)
                }
                for failure in failures.prefix(8) { self.onLog?("LaunchHack 容器异常：\(failure)", .warning) }
            }
        }
    }

    /// 第 100 条：把墙上长得一样的图归组——指纹距离 ≤5、宽高比
    /// 差 ≤5% 才算同图；逐项只跟每组的第一个成员（代表）比，防
    /// A 像 B、B 像 C、A 不像 C 也被链成一组。近纯色图的退化
    /// 指纹不参与。归组只影响显示和整组标记，绝不自动标记。
    var galleryClusters: [[LaunchHackGalleryItem]] {
        var groups: [[LaunchHackGalleryItem]] = []
        for item in gallery {
            guard let hash = item.imageHash, !LaunchHackImageHash.isDegenerate(hash),
                  item.pixelWidth > 0, item.pixelHeight > 0 else { continue }
            let ratio = Double(item.pixelWidth) / Double(item.pixelHeight)
            var placed = false
            for index in groups.indices {
                guard let rep = groups[index].first, let repHash = rep.imageHash,
                      rep.pixelWidth > 0, rep.pixelHeight > 0 else { continue }
                let repRatio = Double(rep.pixelWidth) / Double(rep.pixelHeight)
                guard abs(ratio - repRatio) / repRatio <= 0.05,
                      LaunchHackImageHash.distance(hash, repHash) <= 5 else { continue }
                groups[index].append(item)
                placed = true
                break
            }
            if !placed { groups.append([item]) }
        }
        return groups.filter { $0.count >= 2 }
    }

    /// 某一项所在同图组的总张数（含它自己）；不在组里回 0。
    func galleryClusterSize(of item: LaunchHackGalleryItem) -> Int {
        for group in galleryClusters where group.contains(where: { $0.id == item.id }) {
            return group.count
        }
        return 0
    }

    /// 格子角标文案：同图几张；不在组里就不显示。
    func galleryClusterBadge(of item: LaunchHackGalleryItem) -> String? {
        let size = galleryClusterSize(of: item)
        return size >= 2 ? "同图 \(size) 张" : nil
    }

    /// 某一项的同图组其他成员（不含它自己）；不在组里回空。
    func galleryClusterPeers(of item: LaunchHackGalleryItem) -> [LaunchHackGalleryItem] {
        for group in galleryClusters where group.contains(where: { $0.id == item.id }) {
            return group.filter { $0.id != item.id }
        }
        return []
    }

    /// 第 100 条：整组一起标记——必须是用户在详情页亲手点的动作，
    /// 对组内还没标记的逐个走现成的单项标记；已标记的自动跳过
    /// （单项标记自己有防重复）。取消仍逐项走单项取消。
    func confirmGalleryCluster(of item: LaunchHackGalleryItem, state: AppState) {
        confirmGalleryItem(item, state: state)
        for peer in galleryClusterPeers(of: item) {
            confirmGalleryItem(peer, state: state)
        }
    }

    /// 用户在素材墙里亲手认出一项广告素材：按它自带的完整路径
    /// 生成标记，存进主页的标记收集（跨应用保留、同步素材
    /// 清单），处理在素材清单那边统一做。成套素材的标记路径是
    /// 文件夹本身，同步时按整夹展开（第 69 条）。
    func confirmGalleryItem(_ item: LaunchHackGalleryItem, state: AppState) {
        guard !confirmedGalleryIDs.contains(item.id) else { return }
        confirmedGalleryIDs.insert(item.id)
        let confirmLine: String
        let detailLine: String
        let mediaDetails: String
        switch item.kind {
        case .image:
            confirmLine = "[用户确认] 在可疑图片墙中亲手认出这张是广告图"
            detailLine = "[只读分析] 图片 · \(item.pixelWidth) × \(item.pixelHeight)，原文件未被修改"
            mediaDetails = "图片 · \(item.pixelWidth) × \(item.pixelHeight)"
        case .video:
            confirmLine = "[用户确认] 在可疑素材墙中亲手认出这个视频是广告"
            let seconds = Int((item.durationSeconds ?? 0).rounded())
            detailLine = "[只读分析] 视频 · \(item.pixelWidth) × \(item.pixelHeight) · \(seconds) 秒，原文件未被修改"
            mediaDetails = "视频 · \(item.pixelWidth) × \(item.pixelHeight) · \(seconds) 秒"
        case .animated:
            confirmLine = "[用户确认] 在可疑素材墙中亲手认出这张动图是广告"
            detailLine = "[只读分析] 动图 · \(item.pixelWidth) × \(item.pixelHeight)，原文件未被修改"
            mediaDetails = "动图 · \(item.pixelWidth) × \(item.pixelHeight)"
        case .lottie, .htmlBundle:
            confirmLine = "[用户确认] 在可疑素材墙中亲手认出这一整套是广告素材（\(item.kind.badge)）"
            detailLine = "[只读分析] 整个文件夹共 \(item.bundleFileCount) 个文件，原文件未被修改"
            mediaDetails = "\(item.kind.badge) · 共 \(item.bundleFileCount) 个文件"
        }
        let locationLine = item.kind.isBundle
            ? "[位置] 文件夹：\(item.relativePath)"
            : "[位置] 所在文件夹：\(item.folderPath.isEmpty ? "（根目录）" : item.folderPath)"
        let candidate = LaunchHackCandidate(
            bundleID: item.bundleID, groupID: item.groupID, appName: item.appName,
            relativePath: item.relativePath, size: item.size, modifiedAt: item.modifiedAt,
            md5: nil,
            isFrozen: state.channel.isImmutable(item.rootPath + "/" + item.relativePath),
            score: 95,
            evidence: [confirmLine, locationLine, detailLine],
            mediaDetails: mediaDetails,
            previewData: item.previewData)
        state.addLaunchHackMark(candidate)
        persistSession()
        onLog?("LaunchHack 已标记：\(item.relativePath)", .success)
    }

    /// 第 82 条：取消标记。把确认状态撤掉、让 AppState 把
    /// 标记记录删掉（主页素材清单同步撤），详情页不关、
    /// 当场翻回未标记状态，还能重新标。
    func unconfirmGalleryItem(_ item: LaunchHackGalleryItem, state: AppState) {
        guard confirmedGalleryIDs.contains(item.id) else { return }
        confirmedGalleryIDs.remove(item.id)
        state.removeLaunchHackMark(bundleID: item.bundleID, groupID: item.groupID, relativePath: item.relativePath)
        persistSession()
        onLog?("LaunchHack 已取消标记：\(item.relativePath)", .info)
    }

    /// 用户亲手认出一个广告配置文件：走现成标记收集（落盘、
    /// 同步主页素材清单），应用容器里的再存一条本地规则，
    /// 以后扫描自动带上。清除时写合法空内容再冻结。
    func confirmConfigItem(_ item: LaunchHackConfigItem, state: AppState) {
        guard !state.launchHackMarks.contains(where: { $0.id == item.markID }) else { return }
        let candidate = LaunchHackCandidate(
            bundleID: item.bundleID, groupID: item.groupID, appName: item.appName,
            relativePath: item.relativePath, size: item.size, modifiedAt: item.modifiedAt,
            md5: nil,
            isFrozen: state.channel.isImmutable(item.rootPath + "/" + item.relativePath),
            score: 95,
            evidence: ["[用户确认] 在疑似广告配置文件中亲手认出这个是广告配置",
                       "[信号] " + item.signals.joined(separator: "、"),
                       "[位置] \(item.relativePath)"],
            mediaDetails: "广告配置文件",
            previewData: nil,
            configSignals: item.signals,
            configKeyStructure: item.keyStructure)
        state.addLaunchHackMark(candidate)
        if item.groupID == nil {
            _ = RulesStore.addLocalCandidate(bundleID: item.bundleID,
                                             appName: item.appName,
                                             relativePath: item.relativePath)
        }
        persistSession()
        onLog?("LaunchHack 已标记广告配置：\(item.relativePath)", .success)
    }

    func unconfirmConfigItem(_ item: LaunchHackConfigItem, state: AppState) {
        guard state.launchHackMarks.contains(where: { $0.id == item.markID }) else { return }
        state.removeLaunchHackMark(bundleID: item.bundleID, groupID: item.groupID,
                                   relativePath: item.relativePath)
        persistSession()
        onLog?("LaunchHack 已取消标记广告配置：\(item.relativePath)", .info)
    }
}

struct LaunchHackView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = LaunchHackModel()
    @State private var selectedGalleryItem: LaunchHackGalleryItem?
    @State private var showUploadConfirm = false
    @State private var showTargetPicker = false

    /// 当前目标应用名下已标记的数量（顶部只显示这个数）。
    private var markedCount: Int {
        guard state.launchHackTargetChosen else { return state.launchHackMarks.count }
        return state.launchHackMarks.filter {
            $0.bundleID?.caseInsensitiveCompare(state.launchHackTarget.bundleID) == .orderedSame
        }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    targetPanel
                    summaryPanel
                    scanPanel
                    gallerySection
                    configSection
                }
                .padding(16)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .background(Color.appBackground.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .onAppear {
            model.onLog = { message, level in state.log(message, level) }
            model.syncFromState(state.launchHackFindings)
            model.handleTargetChange(state: state)
        }
        .onChange(of: state.launchHackTarget.bundleID) { _, _ in
            model.handleTargetChange(state: state)
        }
        // 弹窗重构（Grace 2026-11-26）：统一走居中卡片对话框。
        .overlay {
            if showUploadConfirm {
                AppDialog(icon: "arrow.up.circle",
                          title: "上传本次识别数据？",
                          message: state.launchHackUploadResultUncertain
                              ? "上次上传结果未确认，服务器可能已经收到数据。请先核对服务器记录，再决定是否重试。"
                              : "有哪份传哪份：你标记的、机器识别的和扫描识别数据都会传。仅上传文字信息（路径、文件指纹和脱敏证据），不上传图片、视频或其他原始文件。",
                          actions: [AppDialogAction(title: "确认上传") {
                              showUploadConfirm = false
                              state.uploadAllRecognitionData()
                          }],
                          onCancel: { showUploadConfirm = false })
            }
        }
        .onChange(of: model.candidates) { _, findings in
            state.syncLaunchHackFindings(findings)
        }
        .onChange(of: state.launchHackFindings) { _, findings in
            model.syncFromState(findings)
        }
        .sheet(item: $selectedGalleryItem) { item in
            galleryDetail(item)
        }
        .sheet(isPresented: $showTargetPicker) {
            AppPickerView(mode: .launchHack).environmentObject(state)
        }

    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "viewfinder")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Color.accentCyan)
                    .frame(width: 48, height: 48)
                    .background(Color.accentWash.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                VStack(alignment: .leading, spacing: 3) {
                    Text("LaunchHack").font(.system(size: 21, weight: .semibold)).foregroundStyle(Color.primaryText)
                    Text("列图片和动态素材 · 手动标记").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.secondaryText)
                }
            }
            Text("扫描所选应用，把大图、视频、动图和成套的动画/网页包列出来，你认出哪个是广告就标记哪个。标记会同步到主页素材清单，在那里统一处理；机器按证据查到的数据不展示，上传时默认一并带上。")
                .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
        }
        .padding(.vertical, 3)
    }

    /// 顶部：已标记数量＋上传（Grace 2026-11-21 流程定稿）。
    /// 本页自己的目标应用栏（Grace 2026-11-30）：照主页目标卡的样子，
    /// 在这里单独选应用，跟主页的勾选互不影响。
    private var targetPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("目标应用", systemImage: "app.badge")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.secondaryText)
                Spacer()
                Button {
                    showTargetPicker = true
                } label: {
                    Text("浏览应用列表")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.accentCyan)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.accentWash.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primaryText.opacity(0.08))
                        .frame(width: 52, height: 52)
                    if state.launchHackTargetChosen,
                       let icon = state.appIcons[state.launchHackTarget.bundleID] {
                        Image(uiImage: icon)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else if state.launchHackTargetChosen {
                        Image(systemName: "app")
                            .font(.system(size: 22))
                            .foregroundStyle(Color.primaryText.opacity(0.7))
                    } else {
                        Image(systemName: "cloud.fill")
                            .font(.system(size: 25))
                            .foregroundStyle(Color.primaryText.opacity(0.88))
                    }
                }
                if state.launchHackTargetChosen {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(state.launchHackTarget.name)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color.primaryText)
                        Text(state.isWhitelisted(state.launchHackTarget.bundleID) ? "已加入排除白名单" : state.launchHackTarget.bundleID)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.secondaryText)
                    }
                    Spacer()
                    StatusBadge(text: state.isWhitelisted(state.launchHackTarget.bundleID) ? "已排除" : (state.launchHackTargetPath == nil ? "没有容器" : "已找到"),
                                tint: state.isWhitelisted(state.launchHackTarget.bundleID) || state.launchHackTargetPath == nil ? .orange : .green)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("未选择应用")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color.primaryText)
                        Text("先选择一个应用，再开始检测广告资源")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.secondaryText)
                    }
                    Spacer()
                    StatusBadge(text: "未选择", tint: .orange)
                }
            }
        }
        .padding(15).panel()
    }

    private var summaryPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("已标记").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.primaryText)
                Spacer()
                Text("\(markedCount)").font(.system(size: 26, weight: .semibold, design: .rounded)).foregroundStyle(Color.primaryText)
                Text("项").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.secondaryText)
            }
            Button {
                showUploadConfirm = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.up.circle")
                        .font(.system(size: 16, weight: .semibold))
                    Text(state.isUploadingMergedRecognition ? "正在上传…" : "上传识别数据")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(Color.accentCyan)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(Color.accentWash.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(state.isUploadingMergedRecognition || state.isUploadingLaunchHackFindings || state.isBusy)
            if !state.mergedUploadMessage.isEmpty {
                Text(state.mergedUploadMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(state.mergedUploadMessage.hasPrefix("已上传") ? Color.accentCyan : Color.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(15).panel()
    }

    private var scanPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                runScan()
            } label: {
                HStack {
                    Image(systemName: "magnifyingglass")
                    Text(model.isRunning ? "正在扫描…" : "开始扫描")
                }
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                .frame(maxWidth: .infinity).frame(height: 50)
                .background(Color.accentCoral, in: RoundedRectangle(cornerRadius: 14))
            }
            .disabled(model.isRunning)
            if model.isRunning {
                if let progress = model.scanProgress {
                    ProgressView(value: progress)
                    Text("已访问 \(model.visitedFiles) 个文件，已查看 \(model.checkedMedia) 个素材 · \(Int(progress * 100))%")
                        .font(.system(size: 11)).foregroundStyle(Color.secondaryText)
                } else {
                    ProgressView()
                    Text("正在盘点文件…已访问 \(model.visitedFiles) 个文件")
                        .font(.system(size: 11)).foregroundStyle(Color.secondaryText)
                }
                Button {
                    model.cancelScan()
                } label: {
                    Text("取消扫描")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .background(Color.accentCoral, in: RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
            }
            Text(model.status).font(.system(size: 12)).foregroundStyle(Color.secondaryText)
        }
        .padding(15).panel()
    }

    private var gallerySection: some View {
        Group {
            if !model.gallery.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("可疑素材").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.primaryText)
                        Spacer()
                        Text("\(model.gallery.count) 项")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.secondaryText)
                    }
                    Text("按证据排出的大图和动态素材，小图已略过。点开看：视频能播、动图会动，成套的看代表图和整个文件夹的内容。认出是广告就标记它，标记会同步到主页素材清单，回主页点「开始去除」统一处理。")
                        .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                    // 第 62 条：固定三列、每格等大正方形；图片用
                    // overlay 塞进格子并裁切，绝不溢出压到邻格；
                    // 已标记的勾在格子内最上层，不会被图盖住。
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                        ForEach(model.gallery) { item in
                            Button { selectedGalleryItem = item } label: {
                                VStack(spacing: 4) {
                                    Color.clear
                                        .aspectRatio(1, contentMode: .fit)
                                        .overlay {
                                            if let data = item.previewData, let ui = UIImage(data: data) {
                                                Image(uiImage: ui).resizable().scaledToFill()
                                            } else if item.kind.isBundle {
                                                // 成套素材没有单张预览图：
                                                // 图标＋种类＋文件数。
                                                ZStack {
                                                    Rectangle().fill(Color.accentWash.opacity(0.10))
                                                    VStack(spacing: 5) {
                                                        Image(systemName: item.kind == .lottie ? "play.square.stack" : "globe")
                                                            .font(.system(size: 22))
                                                            .foregroundStyle(Color.accentCyan)
                                                        Text(item.kind.badge)
                                                            .font(.system(size: 10, weight: .semibold))
                                                            .foregroundStyle(Color.primaryText)
                                                        Text("共 \(item.bundleFileCount) 个文件")
                                                            .font(.system(size: 9))
                                                            .foregroundStyle(Color.secondaryText)
                                                    }
                                                }
                                            } else {
                                                Rectangle().fill(Color.secondaryText.opacity(0.15))
                                            }
                                        }
                                        .overlay(alignment: .bottomLeading) {
                                            // 第 69 条：视频/动图在格子左下
                                            // 角标明种类，视频带时长。成套素材
                                            // 有代表图时也标：免得把整包看成
                                            // 单张图。
                                            if item.kind == .video || item.kind == .animated
                                                || (item.kind.isBundle && item.previewData != nil) {
                                                Text(item.kind.isBundle
                                                     ? "\(item.kind.badge) · 共 \(item.bundleFileCount) 个文件"
                                                     : kindBadgeText(item))
                                                    .font(.system(size: 9, weight: .semibold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                                    .background(Color.black.opacity(0.55),
                                                                in: RoundedRectangle(cornerRadius: 5))
                                                    .padding(4)
                                            }
                                        }
                                        .overlay(alignment: .topTrailing) {
                                            if model.confirmedGalleryIDs.contains(item.id) {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 17))
                                                    .foregroundStyle(.white)
                                                    .background(Circle().fill(Color.accentCyan).padding(2.5))
                                                    .padding(4)
                                            }
                                        }
                                        .overlay(alignment: .bottomTrailing) {
                                            // 第 100 条：同图归组角标（右下，
                                            // 与左下种类角标、右上已标记勾错开）。
                                            if let badge = model.galleryClusterBadge(of: item) {
                                                Text(badge)
                                                    .font(.system(size: 9, weight: .semibold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                                    .background(Color.black.opacity(0.55),
                                                                in: RoundedRectangle(cornerRadius: 5))
                                                    .padding(4)
                                            }
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                        // 第 74 条：太宽的图画面虽被裁住，
                                        // 点击区域却会溢出到左右邻格（从
                                        // 旁边格子能点到这张宽图）。把命
                                        // 中区域也锁死在这块圆角正方形里。
                                        .contentShape(RoundedRectangle(cornerRadius: 10))
                                    Text(item.tileCaption).font(.system(size: 10)).foregroundStyle(Color.secondaryText)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if model.gallerySmallSkipped > 0 {
                        Text("另有 \(model.gallerySmallSkipped) 张小图（短边不到 300）已略过。")
                            .font(.system(size: 11)).foregroundStyle(Color.secondaryText)
                    }
                }
                .padding(15).panel()
            }
        }
    }

    /// 疑似广告配置文件：素材墙下方单独一节。卡片给文件名、
    /// 位置、命中信号和键名结构（值打码），整卡可点切换标记；
    /// 标记后同步到主页素材清单，清除时写合法空内容再冻结。
    private var configSection: some View {
        Group {
            if !model.configItems.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("疑似广告配置文件").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.primaryText)
                        Spacer()
                        Text("\(model.configItems.count) 项")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.secondaryText)
                    }
                    ForEach(model.configItems) { item in
                        configCard(item)
                    }
                }
                .padding(15).panel()
            }
        }
    }

    private func configCard(_ item: LaunchHackConfigItem) -> some View {
        let marked = state.launchHackMarks.contains { $0.id == item.markID }
        return Button {
            if marked {
                model.unconfirmConfigItem(item, state: state)
            } else {
                model.confirmConfigItem(item, state: state)
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: item.isJSON ? "curlybraces" : "list.bullet.rectangle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.accentCoral)
                        .frame(width: 32, height: 32)
                        .background(Color.accentCoral.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 9))
                    Text(item.fileName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.primaryText)
                        .lineLimit(1)
                    Spacer()
                    if marked {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Color.accentCyan)
                    }
                }
                Text("\(item.relativePath) · \(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))")
                    .font(.system(size: 11)).foregroundStyle(Color.secondaryText)
                    .lineLimit(2)
                FlowBadges(signals: item.signals)
                Text(item.keyStructure)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color.primaryText.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.secondaryText.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 10))
                Text(marked ? "已标记为广告配置" : "就是它，标记为广告配置")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(marked ? Color.white : Color.accentCyan)
                    .frame(maxWidth: .infinity).frame(height: 44)
                    .background(marked ? Color.accentCyan : Color.clear,
                                in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.accentCyan, lineWidth: marked ? 0 : 1.5))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.appBackground, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16)
                .stroke(marked ? Color.accentCyan : Color.primaryText.opacity(0.08),
                        lineWidth: marked ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }

    /// 格子左下角的种类角标：视频带时长，动图就写「动图」。
    private func kindBadgeText(_ item: LaunchHackGalleryItem) -> String {
        switch item.kind {
        case .video:
            let total = Int((item.durationSeconds ?? 0).rounded())
            return "视频 \(total / 60):\(String(format: "%02d", total % 60))"
        case .animated:
            return "动图"
        default:
            return item.kind.badge
        }
    }

    private func galleryDetail(_ item: LaunchHackGalleryItem) -> some View {
        NavigationStack {
            // 第 63 条：整页不滚动——图片区占满剩余高度、图缩进
            // 框内，下面的路径信息和标记按钮一屏内直接可见。
            VStack(alignment: .leading, spacing: 12) {
                    ZStack {
                        switch item.kind {
                        case .video:
                            LaunchHackVideoPlayerView(item: item, channel: state.channel)
                        case .animated:
                            if let data = item.animationData {
                                AnimatedImageView(data: data)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else if let data = item.previewData, let ui = UIImage(data: data) {
                                Image(uiImage: ui).resizable().scaledToFit()
                            }
                        case .lottie, .htmlBundle:
                            // 成套素材认整套：有代表图先看影子（包里
                            // 最大的一张），再对着文件名单认。
                            VStack(alignment: .leading, spacing: 6) {
                                Label(item.kind.badge, systemImage: item.kind == .lottie ? "play.square.stack" : "globe")
                                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.primaryText)
                                if let data = item.previewData, let ui = UIImage(data: data) {
                                    Image(uiImage: ui).resizable().scaledToFit()
                                        .frame(maxWidth: .infinity, maxHeight: 120, alignment: .center)
                                    Text(item.kind == .lottie
                                         ? "这是包里最大的一张图，动画的样子主要看它："
                                         : "这是包里最大的一张图，这个网页包的样子主要看它：")
                                        .font(.system(size: 11)).foregroundStyle(Color.secondaryText)
                                }
                                Text("整个文件夹共 \(item.bundleFileCount) 个文件：")
                                    .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                                ForEach(Array(item.bundleContents.prefix(item.previewData == nil ? 8 : 5).enumerated()), id: \.offset) { _, line in
                                    Text(line).font(.system(size: 11)).foregroundStyle(Color.secondaryText)
                                        .lineLimit(1)
                                }
                                if item.bundleFileCount > (item.previewData == nil ? 8 : 5) {
                                    Text("还有 \(item.bundleFileCount - (item.previewData == nil ? 8 : 5)) 个文件没列出来。")
                                        .font(.system(size: 11)).foregroundStyle(Color.secondaryText)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        case .image:
                            if let data = item.previewData, let ui = UIImage(data: data) {
                                Image(uiImage: ui).resizable().scaledToFit()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Text(item.relativePath)
                        .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                    if item.kind.isBundle {
                        Text("这是一个文件夹，标记后夹里的文件会一起进素材清单。")
                            .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                        Text("共 \(item.bundleFileCount) 个文件 · 总大小 \(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))")
                            .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                        Text("注意：处理时是整个文件夹 \(item.bundleFileCount) 个文件一起清零冻结，不是只处理一张图。")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.primaryText)
                        Text(item.kind == .lottie
                             ? "这类是广告动画包：清掉只影响广告动画的播放，不影响应用本身的功能。"
                             : "这类是广告网页包：清掉只影响广告页面的展示，不影响应用本身的功能。")
                            .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                        Text("清之前会自动备份，标错了可以在备份页还原这个应用。")
                            .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                    } else {
                        Text("所在文件夹：\(item.folderPath.isEmpty ? "（根目录）" : item.folderPath)")
                            .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                        if item.kind == .video {
                            let total = Int((item.durationSeconds ?? 0).rounded())
                            Text("尺寸 \(item.pixelWidth) × \(item.pixelHeight) · 时长 \(total / 60):\(String(format: "%02d", total % 60)) · 大小 \(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))")
                                .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                        } else {
                            Text("尺寸 \(item.pixelWidth) × \(item.pixelHeight) · 大小 \(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))")
                                .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                        }
                    }
                    // 第 100 条：同图组——还有几张长得一样的，列个
                    // 缩略条，点任意一张跳过去看它自己那页。整组标记
                    // 第 102 条起并进下面那个蓝色按钮，不再单设按钮。
                    let clusterPeers = model.galleryClusterPeers(of: item)
                    if !clusterPeers.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("还有 \(clusterPeers.count) 张长得一样的，应该是同一张图在不同地方存了多份：")
                                .font(.system(size: 12)).foregroundStyle(Color.secondaryText)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(clusterPeers) { peer in
                                        Button { selectedGalleryItem = peer } label: {
                                            ZStack {
                                                if let data = peer.previewData, let ui = UIImage(data: data) {
                                                    Image(uiImage: ui).resizable().scaledToFill()
                                                } else {
                                                    Rectangle().fill(Color.secondaryText.opacity(0.15))
                                                }
                                            }
                                            .frame(width: 54, height: 54)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                            .overlay(alignment: .topTrailing) {
                                                if model.confirmedGalleryIDs.contains(peer.id) {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .font(.system(size: 13))
                                                        .foregroundStyle(.white)
                                                        .background(Circle().fill(Color.accentCyan).padding(2))
                                                        .padding(2)
                                                }
                                            }
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                    if model.confirmedGalleryIDs.contains(item.id) {
                        Label("已标记，会同步到主页素材清单，在那里处理它。", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(Color.primaryText)
                        Button {
                            model.unconfirmGalleryItem(item, state: state)
                        } label: {
                            HStack {
                                Image(systemName: "xmark.circle")
                                Text("取消标记")
                            }
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(.red)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.red, lineWidth: 1.5))
                        }
                    } else {
                        Button {
                            // 第 102 条：两个按钮合一——有同图组就整组
                            // 一起标记、文案换「这组」；没有就只标这张。
                            // 标完照旧关页。
                            if clusterPeers.isEmpty {
                                model.confirmGalleryItem(item, state: state)
                            } else {
                                model.confirmGalleryCluster(of: item, state: state)
                            }
                            selectedGalleryItem = nil
                        } label: {
                            HStack {
                                Image(systemName: "checkmark.circle")
                                Text(clusterPeers.isEmpty ? item.markButtonText : item.clusterMarkButtonText)
                            }
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(Color.accentCyan, in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
            }
            .padding(16)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.appBackground.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { selectedGalleryItem = nil }
                }
            }
        }
    }

    private func runScan() {
        guard !model.isRunning else { return }
        if state.didLoadContainers {
            model.start(containers: state.containers, state: state)
        } else {
            state.refreshContainers {
                self.model.start(containers: self.state.containers, state: self.state)
            }
        }
    }
}
