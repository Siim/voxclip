import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VoxClipCore
import VoxClipSceneClient

/// The finished picture the chat looks at never shows the creator's own pictures (scene plan package 5, decision 5). A
/// clip whose graphics use one is drawn for the chat from a twin of its page in which each of those pictures is a plain
/// grey card of the same size, so the model can judge the layout and never sees the picture. The twin is stored and
/// allowed on this Mac like any page; the creator's page and project are unchanged. The owner may allow the real pictures
/// later: `HarnessFinishedPicture.showsPrivatePictures` stays the one constant.
enum SceneLookCard {
    /// The grey of the card: a mid grey, opaque.
    static let grey: CGFloat = 0.5
    /// The picture types the folder reader takes (`SceneFolder.types`), AVIF and SVG among them (review 5, cause 2).
    static let pictureExtensions = Set(SceneFolder.types.filter { $0.value.hasPrefix("image/") }.keys)

    static func isPicture(_ path: String) -> Bool {
        pictureExtensions.contains(URL(fileURLWithPath: path, isDirectory: false).pathExtension.lowercased())
    }

    /// `request` with its scene drawn from the grey twin when the page holds a picture of the creator's own, and whether it
    /// was; the request unchanged otherwise. A picture counts as the creator's own unless the page's record names it as an
    /// illustration, so a page without a record has only grey cards. A twin is made only from a page this Mac allows,
    /// from the bytes its digest names (review 5, cause 2); any other page hears the preview's refusal. The twin keeps the
    /// reason its page can't be drawn, if it has one.
    static func request(_ request: RenderRequest) throws -> (request: RenderRequest, grey: Bool) {
        guard !HarnessFinishedPicture.showsPrivatePictures, let scene = request.scene else { return (request, false) }
        let assets = SceneAssets(root: scene.folder.deletingLastPathComponent())
        let folder = try SceneToolHost.allowedFolder(scene.asset, assets: assets)
        let record = SceneToolHost.record(scene.asset, assets: assets)
        let own = folder.files.filter { file in
            isPicture(file.path) && record?.pictures[file.path] != ScenePictureChoice.Kind.illustration.rawValue
        }
        guard !own.isEmpty else { return (request, false) }
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appendingPathComponent("voxclip-scene-card-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        let cards = Set(own.map(\.path))
        for file in folder.files {
            let url = staging.appendingPathComponent(file.path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let svg = URL(fileURLWithPath: file.path, isDirectory: false).pathExtension.lowercased() == "svg"
            try (cards.contains(file.path) ? (svg ? svgCard(like: file.data) : card(like: file.data)) : file.data).write(to: url)
        }
        let twin = try assets.store(staging)
        try assets.allow(twin)
        var next = request
        var input = SceneRenderInput(sceneId: scene.sceneId, asset: twin, folder: SceneRenderInput.folder(asset: twin, dataRoot: assets.root.deletingLastPathComponent()),
                                     cache: scene.cache, layers: scene.layers, shape: scene.shape, beats: scene.beats, groups: scene.groups,
                                     fps: scene.fps, frameCount: scene.frameCount, width: scene.width, height: scene.height, captions: scene.captions)
        input.problem = scene.problem
        next.scene = input
        return (next, true)
    }

    /// A plain grey PNG of the picture's own size; a picture whose size can't be read becomes a 64 x 64 card.
    static func card(like picture: Data) throws -> Data {
        var width = 64, height = 64
        if let source = CGImageSourceCreateWithData(picture as CFData, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = properties[kCGImagePropertyPixelWidth] as? Int, let h = properties[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 {
            width = w; height = h
        }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw HarnessError.invalid("VoxClip couldn't draw the finished picture.")
        }
        context.setFillColor(CGColor(srgbRed: grey, green: grey, blue: grey, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw HarnessError.invalid("VoxClip couldn't draw the finished picture.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw HarnessError.invalid("VoxClip couldn't draw the finished picture.") }
        return data as Data
    }

    /// A plain grey SVG in place of a drawing: the drawing's own `width`, `height` and `viewBox` when they are plain
    /// numbers, else 64 x 64. Nothing else of the drawing is kept.
    static func svgCard(like drawing: Data) -> Data {
        let text = String(decoding: drawing.prefix(65_536), as: UTF8.self)
        var sizes: [String] = []
        if let tag = (try? Regex(#"<svg\b[^>]*>"#)).flatMap({ text.firstMatch(of: $0) }).map({ String(text[$0.range]) }) {
            for (name, plain) in [("width", #"[0-9]+(\.[0-9]+)?(px)?"#), ("height", #"[0-9]+(\.[0-9]+)?(px)?"#), ("viewBox", #"[-0-9.eE, ]+"#)] {
                guard let attribute = (try? Regex(#"\s\#(name)\s*=\s*"([^"]*)""#)).flatMap({ tag.firstMatch(of: $0) }),
                      let value = attribute.output[1].substring.map(String.init),
                      (try? Regex(plain)).flatMap({ value.wholeMatch(of: $0) }) != nil else { continue }
                sizes.append("\(name)=\"\(value)\"")
            }
        }
        if sizes.isEmpty { sizes = [#"width="64""#, #"height="64""#] }
        let grey = Int((Self.grey * 255).rounded())
        let colour = String(format: "#%02x%02x%02x", grey, grey, grey)
        return Data(#"<svg xmlns="http://www.w3.org/2000/svg" \#(sizes.joined(separator: " "))><rect width="100%" height="100%" fill="\#(colour)"/></svg>"#.utf8)
    }
}
