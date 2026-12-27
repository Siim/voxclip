import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

/// Scene plan package 5, step 4 (the lead's points): what VoxClip measures in a page's pictures and the checker can't.
/// What the person hides of the words behind them, what `front` covers of the eyes, mouth and forehead, and the free
/// areas outside the person, the face and the captions' place; and the grey cards the chat's look shows for the creator's
/// own pictures. The face is an approved example photo of a fictional person (`shared/fixtures/clip-frames/faces/`).
@Suite(.offlineFixtures) struct ScenePersonNotesTests {
    typealias Rect = ClipEffect.Rect

    static func photo() throws -> CGImage {
        let url = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/clip-frames/faces/face-a.jpg")
        return try #require(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
    }

    /// An opaque white box at `rect` (normalized from the top left) in a picture of `size`, clear elsewhere.
    static func box(_ rect: Rect, _ size: CGSize) -> CIImage {
        CIImage(color: .white).cropped(to: CGRect(x: rect.x * size.width, y: (1 - rect.y - rect.height) * size.height,
                                                   width: rect.width * size.width, height: rect.height * size.height))
    }

    static func overlaps(_ a: Rect, _ b: Rect) -> Bool { ScenePersonNotes.overlaps(a, b) }

    @Test func theLargestFreeRectangleIsFound() {
        let o = true, x = false
        let grid: [[Bool]] = [[o, o, x, o, o, o],
                              [o, o, x, o, o, o],
                              [x, o, o, o, o, o],
                              [o, o, x, o, o, x]]
        let best = ScenePersonNotes.largest(grid)
        #expect(best?.x == 3 && best?.y == 0 && best?.width == 3 && best?.height == 3)
        #expect(ScenePersonNotes.largest([[x, x], [x, x]]) == nil)
        #expect(ScenePersonNotes.largest([]) == nil)
    }

    @Test func aShareCountsTheMostlyOpaquePixels() {
        // Left half opaque, right half clear.
        let plane = ScenePersonNotes.Plane(width: 4, height: 2, values: [1, 1, 0, 0, 1, 1, 0.2, 0])
        #expect(ScenePersonNotes.share(plane, in: Rect(x: 0, y: 0, width: 1, height: 1)) == 0.5)
        #expect(ScenePersonNotes.share(plane, in: Rect(x: 0, y: 0, width: 0.5, height: 1)) == 1)
        #expect(ScenePersonNotes.share(plane, in: Rect(x: 0.5, y: 0, width: 0.5, height: 1)) == 0)
    }

    /// A person standing in the middle third and the captions at the bottom: the free areas are the two sides above the
    /// captions, each at least a twentieth of the frame, and touch neither.
    @Test func theFreeAreasStayOutsideThePersonAndTheCaptions() {
        let size = CGSize(width: 270, height: 480)
        let width = 27, height = 48
        let values = (0..<height).flatMap { _ in (0..<width).map { x -> Float in x >= 9 && x < 18 ? 1 : 0 } }
        let mask = ScenePersonNotes.Plane(width: width, height: height, values: values)
        let captions = Rect(x: 0.1, y: 0.8, width: 0.8, height: 0.1)
        let free = ScenePersonNotes.freeAreas(mask: mask, blocked: [captions], size: size)
        #expect(free.count == 2)
        // The person's cells, a hair inside so touching edges don't count.
        let person = Rect(x: 1.0 / 3 + 0.001, y: 0, width: 1.0 / 3 - 0.002, height: 1)
        for area in free {
            #expect(!Self.overlaps(area, person) && !Self.overlaps(area, captions), "\(area)")
            #expect(area.width * area.height >= 0.05)
        }
        #expect(Set(free.map { $0.x < 0.5 }) == [true, false], "one on each side")
    }

    /// The measure on a real face: words drawn where the person stands are hidden, words beside them are not; a box in
    /// front on the eyes and mouth covers the face, a box on the band above them covers the forehead only, one at the
    /// bottom covers neither. The person here is a drawn mask in the middle, so the numbers are exact.
    @Test func whatThePersonHidesAndWhatCoversTheFaceAreMeasured() async throws {
        let photo = try Self.photo()
        let size = CGSize(width: photo.width, height: photo.height)
        let camera = StillPicture(image: CIImage(cgImage: photo), size: size)
        let features = try #require(try await VisionQueue.run(try camera.bitmap(edge: ScenePersonNotes.edge)) { image in
            try AppleFrameVision.faceAndFeatures(image)?.features
        })
        let person = Rect(x: 0.25, y: 0, width: 0.5, height: 1)
        func measure(behind: Rect, front: Rect) async throws -> ScenePersonNotes.Measured {
            try await ScenePersonNotes.measure(SceneFrameMeasure(size: size, under: nil, behind: Self.box(behind, size), front: Self.box(front, size),
                                                                 mask: Self.box(person, size), camera: camera, captions: nil))
        }
        let bottom = Rect(x: 0.3, y: 0.95, width: 0.4, height: 0.05)
        let hidden = try await measure(behind: Rect(x: 0.35, y: 0.1, width: 0.3, height: 0.1), front: features)
        #expect((hidden.hidden ?? 0) > 0.95)
        #expect((hidden.overFace ?? 0) > 0.9)
        #expect(hidden.face != nil)
        let beside = try await measure(behind: Rect(x: 0, y: 0.1, width: 0.2, height: 0.1), front: bottom)
        #expect((beside.hidden ?? 1) < 0.05)
        #expect((beside.overFace ?? 1) == 0 && (beside.overForehead ?? 0) < TextOverFace.coverLimit)
        let forehead = Rect(x: features.x, y: features.y - features.height * 0.55, width: features.width, height: features.height * 0.5)
        let above = try await measure(behind: Rect(x: 0, y: 0.1, width: 0.2, height: 0.1), front: forehead)
        #expect((above.overForehead ?? 0) > 0.8)
        #expect((above.overFace ?? 1) < TextOverFace.coverLimit)
        // A cell is free under a tenth covered, so the person's edge may reach into a free area by less than one cell.
        let core = Rect(x: person.x + 0.04, y: 0, width: person.width - 0.08, height: 1)
        #expect(!above.beside.isEmpty)
        for area in above.beside { #expect(!Self.overlaps(area, core) && !Self.overlaps(area, features), "\(area)") }
    }

    /// The lead's step 4 review: graphics in front may cover the hair and the body, so `over` leaves out only the face from
    /// the chin to the hairline, the captions' rows across the frame and 9:16's platform bands (the top 12% and the bottom
    /// 22%, as the export check takes them for titles). It offers the band under the chin first, the room a close shot has,
    /// before a strip beside the face.
    @Test func theOverAreasLeaveOutOnlyTheFaceTheCaptionsAndTheButtons() {
        let size = CGSize(width: 540, height: 960)
        // A close shot: the hairline just under the platform's top band, the chin at 0.53.
        let face = Rect(x: 0.1, y: 0.18, width: 0.8, height: 0.35), features = Rect(x: 0.3, y: 0.3, width: 0.4, height: 0.2)
        let captions = Rect(x: 0.42, y: 0.70, width: 0.16, height: 0.04)
        let over = ScenePersonNotes.overAreas(face: face, features: features, captions: captions, size: size)
        let blocked = [Rect(x: 0.1, y: 0.18, width: 0.8, height: 0.35),     // the face from the hairline to the chin
                       Rect(x: 0, y: 0.70, width: 1, height: 0.04),         // the captions' rows
                       Rect(x: 0, y: 0, width: 1, height: 0.12), Rect(x: 0, y: 0.78, width: 1, height: 0.22)]
        #expect(!over.isEmpty)
        for area in over {
            for place in blocked { #expect(!Self.overlaps(area, place), "\(area) reaches \(place)") }
        }
        let first = over.first
        #expect((first?.y ?? 0) >= 0.53 && (first?.width ?? 0) > 0.8, "the band under the chin comes first: \(over)")
        #expect(ScenePersonNotes.overAreas(face: nil, features: nil, captions: nil, size: size).first == Rect(x: 0, y: 6.0 / 48, width: 1, height: 31.0 / 48),
                "without a face or captions, the frame between the bands, on the 48-cell grid")
    }

    // MARK: The look's grey cards

    static func png(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// The picture's size and its centre pixel, red, green and blue.
    static func centre(_ data: Data) throws -> (width: Int, height: Int, rgb: [Int]) {
        let image = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
        return (image.width, image.height, pixel.prefix(3).map(Int.init))
    }

    /// A stored, allowed page with the creator's capture and an illustration, and a render request drawing it.
    static func page(_ root: URL, record: Bool, allow: Bool = true, more: [String: Data] = [:])
        throws -> (assets: SceneAssets, digest: String, request: RenderRequest, files: [String: Data]) {
        let staging = root.appendingPathComponent("page", isDirectory: true)
        let files = ["index.html": Data("<!doctype html><html><body><div data-layer=\"front\"></div></body></html>".utf8),
                     "pictures/shot.png": try png(width: 256, height: 144, red: 0.9, green: 0.1, blue: 0.1),
                     "logo.png": try png(width: 32, height: 32, red: 0.1, green: 0.1, blue: 0.9)].merging(more) { _, new in new }
        for (name, data) in files {
            let url = staging.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let assets = SceneAssets(root: root.appendingPathComponent("data/Scenes", isDirectory: true))
        let digest = try assets.store(staging)
        if allow { try assets.allow(digest) }
        if record {
            let kinds = ["pictures/shot.png": ScenePictureChoice.Kind.own.rawValue, "logo.png": ScenePictureChoice.Kind.illustration.rawValue]
            try JSONEncoder().encode(SceneToolHost.PictureRecord(pictures: kinds)).write(to: SceneToolHost.recordURL(digest, assets: assets))
        }
        let data = root.appendingPathComponent("data", isDirectory: true)
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 48_000, kept: [MediaInterval(startSample: 0, endSample: 48_000)])
        var request = RenderRequest(sourceURL: root.appendingPathComponent("none.mov"), plan: plan,
                                    output: OutputSpec(size: PixelSize(width: 540, height: 960), fps: 30, videoBitrate: 4_000_000))
        request.scene = SceneRenderInput(sceneId: "scene-1", asset: digest, folder: SceneRenderInput.folder(asset: digest, dataRoot: data),
                                         cache: data.appendingPathComponent("Cache", isDirectory: true), layers: [.front], shape: .portrait,
                                         beats: [], groups: [], fps: 30, frameCount: 30, width: 1080, height: 1920, captions: .shown)
        return (assets, digest, request, files)
    }

    /// The chat's look draws a twin page in which the creator's own picture is a plain grey card of the same size; the
    /// illustration and the page stay as they are, and so does the creator's page. Without a record every picture is the
    /// creator's own.
    @Test(arguments: [true, false])
    func theLookShowsTheCreatorsPicturesAsGreyCards(record: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-look-card-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (assets, digest, request, files) = try Self.page(root, record: record)
        let (carded, grey) = try SceneLookCard.request(request)
        #expect(grey)
        let twin = try #require(carded.scene)
        #expect(twin.asset != digest && assets.isAllowed(twin.asset))
        #expect(twin.layers == [.front] && twin.width == 1080 && twin.frameCount == 30)
        func read(_ asset: String, _ name: String) throws -> Data {
            try Data(contentsOf: SceneRenderInput.folder(asset: asset, dataRoot: assets.root.deletingLastPathComponent()).appendingPathComponent(name))
        }
        let shot = try Self.centre(try read(twin.asset, "pictures/shot.png"))
        #expect(shot.width == 256 && shot.height == 144)
        #expect(shot.rgb.allSatisfy { (120...136).contains($0) }, "\(shot.rgb)")
        #expect(try read(twin.asset, "index.html") == files["index.html"])
        let logo = try read(twin.asset, "logo.png")
        #expect(record ? logo == files["logo.png"] : (try Self.centre(logo).rgb.allSatisfy { (120...136).contains($0) }))
        #expect(try read(digest, "pictures/shot.png") == files["pictures/shot.png"], "the creator's page is unchanged")
    }

    /// A page with only illustrations is drawn as it is.
    @Test func aPageWithoutTheCreatorsPicturesIsDrawnAsItIs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-look-card-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (assets, digest, request, _) = try Self.page(root, record: true)
        let kinds = ["pictures/shot.png": ScenePictureChoice.Kind.illustration.rawValue, "logo.png": ScenePictureChoice.Kind.illustration.rawValue]
        try JSONEncoder().encode(SceneToolHost.PictureRecord(pictures: kinds)).write(to: SceneToolHost.recordURL(digest, assets: assets))
        let (same, grey) = try SceneLookCard.request(request)
        #expect(!grey && same.scene?.asset == digest)
    }

    /// Review 5, cause 2 (finding 6): every picture type the folder reader takes is a picture here, AVIF and SVG included.
    /// The creator's own AVIF photo and own SVG become grey cards of their size; an SVG the model wrote stays as it is.
    @Test func everyPictureTypeTheFolderReaderTakesIsCarded() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-look-card-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let svg = Data(##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20" viewBox="0 0 40 20"><rect width="40" height="20" fill="#e01010"/></svg>"##.utf8)
        let more = ["pictures/photo.avif": try Self.png(width: 120, height: 90, red: 0.9, green: 0.1, blue: 0.1),
                    "pictures/drawing.svg": svg, "made.svg": svg]
        let (assets, digest, request, files) = try Self.page(root, record: true, more: more)
        var kinds = try #require(SceneToolHost.record(digest, assets: assets)).pictures
        kinds["made.svg"] = ScenePictureChoice.Kind.illustration.rawValue
        try JSONEncoder().encode(SceneToolHost.PictureRecord(pictures: kinds)).write(to: SceneToolHost.recordURL(digest, assets: assets))
        let (carded, grey) = try SceneLookCard.request(request)
        let twin = try #require(carded.scene)
        #expect(grey)
        func read(_ name: String) throws -> Data {
            try Data(contentsOf: SceneRenderInput.folder(asset: twin.asset, dataRoot: assets.root.deletingLastPathComponent()).appendingPathComponent(name))
        }
        let photo = try Self.centre(try read("pictures/photo.avif"))
        #expect(photo.width == 120 && photo.height == 90 && photo.rgb.allSatisfy { (120...136).contains($0) }, "\(photo)")
        let drawing = String(decoding: try read("pictures/drawing.svg"), as: UTF8.self)
        #expect(!drawing.contains("#e01010") && drawing.contains(#"width="40""#) && drawing.contains(#"height="20""#), "\(drawing)")
        #expect(try read("made.svg") == files["made.svg"], "the model's own drawing stays")
        // read_scene's text files: the creator's drawing is withheld there too, the model's own is read.
        let text = try SceneToolHost.textFiles(assets.folder(digest))
        #expect(text["made.svg"] == svg && text["pictures/drawing.svg"] == nil, "\(text.keys.sorted())")
    }

    /// Why the look refuses `request`, or nil when it makes one.
    static func refusal(_ request: RenderRequest) -> String? {
        do { _ = try SceneLookCard.request(request); return nil } catch { return error.localizedDescription }
    }

    /// Review 5, cause 2 (finding 7): a twin is made only from a page this Mac allows whose folder still has its digest;
    /// otherwise the look hears the preview's own refusal and nothing is drawn or allowed.
    @Test func aPageThisMacHasNotAllowedOrThatChangedGetsThePreviewsRefusal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-look-card-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (assets, digest, request, _) = try Self.page(root, record: false, allow: false)
        #expect(Self.refusal(request) == SceneFrames.needsOK)
        #expect(assets.allowed() == [], "nothing allowed")
        try assets.allow(digest)
        let shot = assets.folder(digest).appendingPathComponent("pictures/shot.png")
        try Self.png(width: 256, height: 144, red: 0.1, green: 0.9, blue: 0.1).write(to: shot)
        #expect(Self.refusal(request) == SceneAssetProblem.changed.description)
        #expect(assets.allowed() == [digest])
    }

    /// Review 5, cause 2 (finding 15): the twin keeps the reason its page can't be drawn, so the look refuses as preview and
    /// export do.
    @Test func theTwinKeepsItsPagesProblem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-look-card-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var (_, _, request, _) = try Self.page(root, record: false)
        request.scene?.problem = "The 9:16 data has no beat \u{201C}chart\u{201D}."
        let (carded, grey) = try SceneLookCard.request(request)
        #expect(grey && carded.scene?.problem == "The 9:16 data has no beat \u{201C}chart\u{201D}.")
    }

    /// Review 5, cause 6 (finding 2): a small recording is measured at its own size, never scaled up, with its layers and
    /// its mask one size: a 320 x 180 frame with nobody in it and an opaque graphic behind at the bottom is measured, not
    /// read past the mask's end.
    @Test func aSmallPictureIsMeasuredAtItsOwnSize() async throws {
        let size = CGSize(width: 320, height: 180)
        let black = StillPicture(image: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)), size: size)
        let measured = try await ScenePersonNotes.measure(SceneFrameMeasure(size: size, under: nil, behind: Self.box(Rect(x: 0, y: 0.7, width: 1, height: 0.3), size),
                                                                            front: nil, mask: nil, camera: black, captions: nil))
        #expect((measured.hidden ?? 0) < 0.05)
    }

    /// Review 5, cause 6: "nobody in the picture" and "no mask" are two answers. A frame whose drawn mask says nobody is
    /// there hides nothing, though the camera picture shows a person; without a mask the person is found in the picture.
    @Test func nobodyInThePictureIsNotNoMask() async throws {
        let photo = try Self.photo()
        let size = CGSize(width: photo.width, height: photo.height)
        let camera = StillPicture(image: CIImage(cgImage: photo), size: size)
        let behind = Self.box(Rect(x: 0.3, y: 0.3, width: 0.4, height: 0.4), size)
        let nobody = try await ScenePersonNotes.measure(SceneFrameMeasure(size: size, under: nil, behind: behind, front: nil, mask: nil, camera: camera,
                                                                          captions: nil, nobody: true))
        #expect(nobody.hidden == 0)
        let unknown = try await ScenePersonNotes.measure(SceneFrameMeasure(size: size, under: nil, behind: behind, front: nil, mask: nil, camera: camera,
                                                                           captions: nil))
        #expect((unknown.hidden ?? 0) > 0.3, "the person is found in the camera picture")
    }
}
