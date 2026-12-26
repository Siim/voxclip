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
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

    /// `request` with its scene drawn from the grey twin when the page holds a picture of the creator's own, and whether it
    /// was; the request unchanged otherwise. A picture counts as the creator's own unless the page's record names it as an
    /// illustration, so a page without a record has only grey cards.
    static func request(_ request: RenderRequest) throws -> (request: RenderRequest, grey: Bool) {
        guard !HarnessFinishedPicture.showsPrivatePictures, let scene = request.scene else { return (request, false) }
        let assets = SceneAssets(root: scene.folder.deletingLastPathComponent())
        let record = SceneToolHost.record(scene.asset, assets: assets)
        let folder = try SceneFolder.read(scene.folder, limits: .standard)
        let own = folder.files.filter { file in
            imageExtensions.contains(URL(fileURLWithPath: file.path).pathExtension.lowercased())
                && record?.pictures[file.path] != ScenePictureChoice.Kind.illustration.rawValue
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
            try (cards.contains(file.path) ? card(like: file.data) : file.data).write(to: url)
        }
        let twin = try assets.store(staging)
        try assets.allow(twin)
        var next = request
        next.scene = SceneRenderInput(sceneId: scene.sceneId, asset: twin, folder: SceneRenderInput.folder(asset: twin, dataRoot: assets.root.deletingLastPathComponent()),
                                      cache: scene.cache, layers: scene.layers, shape: scene.shape, beats: scene.beats, groups: scene.groups,
                                      fps: scene.fps, frameCount: scene.frameCount, width: scene.width, height: scene.height, captions: scene.captions)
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
}
