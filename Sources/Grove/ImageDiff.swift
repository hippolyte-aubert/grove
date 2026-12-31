import GroveCore
import SwiftUI

/// The picture before and after a change.
struct PicturePair {
    enum Side {
        /// The file isn't there in this version.
        case missing
        case picture(Image, pixels: CGSize, bytes: Int)
        /// Why it can't be shown.
        case unreadable(String)
    }
    let old: Side, new: Side
    let isSame: Bool

    static let sizeLimit = 50_000_000
    private static let extensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "tif", "tiff", "bmp", "ico", "icns", "heic", "heif", "avif", "svg"]
    static func canShow(_ path: String) -> Bool { extensions.contains((path as NSString).pathExtension.lowercased()) }
    /// These are also text, so both views make sense.
    static func isText(_ path: String) -> Bool { (path as NSString).pathExtension.lowercased() == "svg" }

    /// Decodes both versions. Slow for big pictures, so call it off the main thread.
    init(old: Data?, new: Data?, of file: FileChange) {
        let isNew = file.kind == .added || file.kind == .untracked
        self.old = isNew ? .missing : Self.decode(old, file.oldPath ?? file.path)
        self.new = file.kind == .deleted ? .missing : Self.decode(new, file.path)
        isSame = old != nil && old == new
    }

    private static func decode(_ data: Data?, _ path: String) -> Side {
        guard let data else { return .unreadable("This version couldn't be read, or is over 50 MB.") }
        if data.starts(with: Data("version https://git-lfs".utf8)) { return .unreadable("This version is in Git LFS and hasn't been downloaded.") }
        if isText(path) {
            guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return .unreadable("This version isn't a valid picture.") }
            return .picture(Image(nsImage: image), pixels: image.size, bytes: data.count)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return .unreadable("This version isn't a valid picture.") }
        // Icon files hold several sizes. Show the biggest.
        func width(_ index: Int) -> Int {
            (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int ?? 0
        }
        let index = (0..<min(CGImageSourceGetCount(source), 30)).max { width($0) < width($1) } ?? 0
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: 4000]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int else {
            return .unreadable("This version isn't a valid picture.")
        }
        // Photos can be stored on their side. The decoded picture is upright, so follow its shape.
        let turned = (w > h) != (image.width > image.height) && w != h
        let pixels = turned ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        return .picture(Image(decorative: image, scale: 1), pixels: pixels, bytes: data.count)
    }
}

enum PictureMode: String, CaseIterable {
    case sideBySide = "Side by Side", swipe = "Swipe", fade = "Fade", difference = "Difference"
}

struct PictureDiffView: View {
    let pair: PicturePair
    let mode: PictureMode
    @State private var position = 0.5

    var body: some View {
        switch (pair.old, pair.new) {
        case (.missing, let side): column("Added", side).padding(16)
        case (let side, .missing): column("Deleted", side).padding(16)
        case (let side, _) where pair.isSame: column("The picture is the same. Only its name or permissions changed.", side).padding(16)
        case (.picture(let old, let oldPixels, let oldBytes), .picture(let new, let newPixels, let newBytes)) where mode != .sideBySide:
            VStack(spacing: 12) {
                HStack(spacing: 24) {
                    caption("Before", oldPixels, oldBytes)
                    caption("After", newPixels, newBytes, change: Self.change(oldBytes, newBytes))
                }
                overlay(old, oldPixels, new, newPixels)
                controls
            }
            .padding(16)
        default:
            HStack(spacing: 16) {
                column("Before", pair.old)
                column("After", pair.new, change: sizeChange)
            }
            .padding(16)
        }
    }

    @ViewBuilder private var controls: some View {
        if mode == .difference { Text("Black is unchanged. The brighter a spot, the more it changed.").font(.system(size: 12)).foregroundStyle(Theme.secondary) }
        else {
            HStack(spacing: 10) {
                Text("Before").foregroundStyle(Theme.secondary)
                Slider(value: $position, in: 0...1).frame(width: 260).accessibilityLabel(mode == .swipe ? "Dividing line" : "How much of the new version shows")
                Text("After").foregroundStyle(Theme.secondary)
            }
            .font(.system(size: 12))
        }
    }

    private var sizeChange: String? {
        guard case .picture(_, _, let old) = pair.old, case .picture(_, _, let new) = pair.new else { return nil }
        return Self.change(old, new)
    }

    private static func change(_ old: Int, _ new: Int) -> String? {
        guard old > 0, old != new else { return nil }
        let percent = Int((Double(abs(new - old)) / Double(old) * 100).rounded())
        return percent == 0 ? nil : "\(percent)% \(new > old ? "bigger" : "smaller")"
    }

    private func caption(_ title: String, _ pixels: CGSize, _ bytes: Int, change: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title).fontWeight(.semibold)
            Text("\(Int(pixels.width)) × \(Int(pixels.height)), \(bytes.formatted(.byteCount(style: .file).locale(Locale(identifier: "en"))))" + (change.map { " (\($0))" } ?? ""))
                .foregroundStyle(Theme.secondary)
        }
        .font(.system(size: 12)).lineLimit(1)
    }

    @ViewBuilder private func column(_ title: String, _ side: PicturePair.Side, change: String? = nil) -> some View {
        switch side {
        case .missing: EmptyView()
        case .unreadable(let reason):
            VStack(spacing: 10) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Placeholder(icon: "photo.badge.exclamationmark", title: "Can't show the picture", message: reason)
            }
        case .picture(let image, let pixels, let bytes):
            VStack(spacing: 10) {
                caption(title, pixels, bytes, change: change)
                GeometryReader { proxy in
                    let scale = Self.scale(pixels, in: proxy.size)
                    picture(image, pixels, scale).background(Checkerboard()).border(Theme.border)
                        .accessibilityElement().accessibilityLabel("\(title), \(Int(pixels.width)) by \(Int(pixels.height)) pixels")
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
        }
    }

    /// Big pictures shrink to fit. Icons grow, so there's something to see.
    private static func scale(_ pixels: CGSize, in space: CGSize) -> CGFloat {
        let fit = min(space.width / pixels.width, space.height / pixels.height)
        return max(0.001, min(fit, max(1, 160 / max(pixels.width, pixels.height))))
    }

    private func picture(_ image: Image, _ pixels: CGSize, _ scale: CGFloat) -> some View {
        image.resizable().interpolation(scale >= 2 ? .none : .high)
            .frame(width: pixels.width * scale, height: pixels.height * scale)
    }

    /// Both versions on top of each other, at the same scale, lined up at their top left corner.
    private func overlay(_ old: Image, _ oldPixels: CGSize, _ new: Image, _ newPixels: CGSize) -> some View {
        let whole = CGSize(width: max(oldPixels.width, newPixels.width), height: max(oldPixels.height, newPixels.height))
        return GeometryReader { proxy in
            let scale = Self.scale(whole, in: proxy.size)
            let size = CGSize(width: whole.width * scale, height: whole.height * scale)
            let before = picture(old, oldPixels, scale).frame(width: size.width, height: size.height, alignment: .topLeading)
            let after = picture(new, newPixels, scale).frame(width: size.width, height: size.height, alignment: .topLeading)
            ZStack(alignment: .topLeading) {
                switch mode {
                case .difference:
                    // Each version goes on black first, or half-transparent edges would show up as changes.
                    ZStack {
                        ZStack { Color.black; before }.compositingGroup()
                        ZStack { Color.black; after }.compositingGroup().blendMode(.difference)
                    }
                    .compositingGroup()
                case .fade:
                    Checkerboard()
                    before.opacity(1 - position)
                    after.opacity(position)
                default:
                    Checkerboard()
                    before.mask(alignment: .leading) { Rectangle().frame(width: size.width * position) }
                    after.mask(alignment: .trailing) { Rectangle().frame(width: size.width * (1 - position)) }
                    Theme.accent.frame(width: 2).offset(x: size.width * position - 1)
                }
            }
            .frame(width: size.width, height: size.height).clipped().border(Theme.border)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { position = min(1, max(0, $0.location.x / size.width)) }, including: mode == .swipe ? .all : .none)
            .accessibilityElement().accessibilityLabel("Both versions, \(mode.rawValue.lowercased())")
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

/// Shows through where a picture is transparent.
private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Theme.background))
            var squares = Path()
            for row in 0..<Int((size.height / 8).rounded(.up)) {
                for column in stride(from: row % 2, to: Int((size.width / 8).rounded(.up)), by: 2) {
                    squares.addRect(CGRect(x: CGFloat(column) * 8, y: CGFloat(row) * 8, width: 8, height: 8))
                }
            }
            context.fill(squares, with: .color(Theme.border.opacity(0.6)))
        }
    }
}
