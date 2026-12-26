import Foundation
import CoreImage
import CoreVideo
import VideoToolbox
import Testing
@testable import VoxClipSceneClient

@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(10))) struct CheckerTests {
    @Test func aPageThatFollowsTheContractPasses() async throws {
        let r = await SceneChecker.check(SceneSpec(folder: Fixture.page("good"), width: 1080, height: 1920, fps: 30, frameCount: 240), helper: Fixture.helper)
        print(r.text)
        print(String(format: "check took %.1f s, %d values", r.seconds, r.valuesChecked))
        #expect(r.passed, "\(r.text)")
        #expect(r.findings.isEmpty, "\(r.findings.map(\.message))")
        #expect(r.valuesChecked == r.valuesTotal && r.valuesTotal >= 20)
        #expect(r.text.hasPrefix(PageText.notice) && r.text.contains("\(r.valuesTotal) of \(r.valuesTotal) values checked"))
    }

    /// The example in doc/spec/scenes.md section 9, with the scene.json of section 6, copied verbatim.
    @Test func theContractsExamplePasses() async throws {
        let r = await SceneChecker.check(SceneSpec(folder: Fixture.page("minimal"), width: 1080, height: 1920, fps: 30, frameCount: 150), helper: Fixture.helper)
        print(r.text)
        #expect(r.passed && r.findings.isEmpty, "\(r.text)")
    }

    @Test func aBrokenPageGetsEveryProblemNamed() async throws {
        let r = await SceneChecker.check(SceneSpec(folder: Fixture.page("bad"), width: 1080, height: 1920, fps: 30, frameCount: 240), helper: Fixture.helper)
        print(r.text)
        #expect(!r.passed)
        for code in ["late", "nondeterministic", "forbidden.timer", "forbidden.random", "forbidden.clock", "textSmall",
                     "textCut", "outsideLayers", "opaque", "overflow", "valuesSkipped"] {
            #expect(r.has(code), "missing \(code)")
        }
        // one line per problem, not one per frame
        #expect(r.findings.filter { $0.code == "textCut" }.count == 1 && r.findings.filter { $0.code == "forbidden.timer" }.count == 1)
    }

    /// A repeatable page that ignores two of its values: exactly those two are named.
    @Test func ignoredValuesAreNamed() async throws {
        var data = try JSONSerialization.jsonObject(with: Data(contentsOf: Fixture.page("good").appendingPathComponent("scene.json"))) as! [String: Any]
        data["subtitle"] = "never drawn"
        var colors = data["colors"] as! [String: Any]; colors["shadow"] = "#123456"; data["colors"] = colors
        let r = await SceneChecker.check(SceneSpec(folder: Fixture.page("good"), width: 1080, height: 1920, fps: 30, frameCount: 240,
                                                   sceneJSON: Fixture.json(data)), helper: Fixture.helper)
        print(r.text)
        let unused = r.findings.filter { $0.code == "unusedValue" }.map(\.message)
        #expect(unused.count == 2 && unused.contains { $0.contains("subtitle") } && unused.contains { $0.contains("colors.shadow") }, "\(unused)")
    }

    /// The lead's point on package 5's replay: a landing of 0.3 s, its length in the data, is over before a beat's middle
    /// frame; the frame about 0.1 s after the start still sees it, so the length counts as used and the page passes.
    @Test func aShortLandingWhoseLengthIsInTheDataCounts() async throws {
        let s = Scratch()
        s.write("index.html", """
        <!doctype html><html><head><meta charset="utf-8"><style>
        html, body { margin: 0; background: transparent; overflow: hidden }
        [data-layer] { position: absolute; left: 0; top: 0; width: 100%; height: 100%; isolation: isolate }
        .n { position: absolute; font: 800 200px -apple-system, sans-serif; white-space: nowrap }
        </style></head><body><div data-layer="front" id="front"></div><script>
        let fps = 30, beats = [];
        window.scene = {
          ready: Promise.resolve(),
          init(data, info) {
            fps = info.fps;
            beats = data.beats.map(b => {
              const e = document.createElement('div'); e.className = 'n'; e.textContent = b.text;
              e.style.left = `${b.x}px`; e.style.top = `${b.y}px`; e.style.color = data.color;
              document.getElementById('front').appendChild(e); return { b, e };
            });
          },
          async seek(frame) {
            const t = frame / fps;
            for (const { b, e } of beats) {
              const p = Math.min(1, Math.max(0, (t - b.start) / b.land));
              e.style.opacity = t >= b.start && t < b.end ? p : 0;
              e.style.transform = `translateY(${(1 - p) * 60}px)`;
            }
          },
        };
        </script></body></html>
        """)
        s.write("scene.json", ##"{"color": "#ffffff", "beats": [{"id": "eleven", "text": "11", "x": 400, "y": 800, "start": 1.0, "end": 3.0, "land": 0.3}]}"##)
        let r = await SceneChecker.check(SceneSpec(folder: s.url, width: 1080, height: 1920, fps: 30, frameCount: 120), helper: Fixture.helper)
        print(r.text)
        #expect(r.passed && !r.has("unusedValue"), "\(r.text)")
        #expect(r.valuesChecked == r.valuesTotal && r.valuesTotal == 7, "\(r.text)")
    }

    @Test func runawayAndBrokenContractsAreReportedNotThrown() async throws {
        let loop = await SceneChecker.check(SceneSpec(folder: Fixture.page("runaway"), width: 1080, height: 1920, frameCount: 10,
                                                      sceneJSON: Fixture.json(["mode": "loop"])), helper: Fixture.helper)
        #expect(loop.has("slowSeek") && loop.text.contains("At frame 0, seek used more than 1 s of processor time"), "\(loop.text)")
        #expect(!loop.passed && !loop.complete)
        let s = Scratch(); s.write("index.html", "<script>window.scene={ready:1,seek(){}}</script>"); s.write("scene.json", "{}")
        let noInit = await SceneChecker.check(SceneSpec(folder: s.url, width: 1080, height: 1920, frameCount: 10), helper: Fixture.helper)
        #expect(noInit.has("contract") && noInit.text.contains("init"), "\(noInit.text)")
        let n = Scratch(); n.write("index.html", "<script>window.scene={init(){},seek(){}}</script>"); n.write("scene.json", "{}")
        let noReady = await SceneChecker.check(SceneSpec(folder: n.url, width: 1080, height: 1920, frameCount: 10), helper: Fixture.helper)
        #expect(noReady.has("contract") && noReady.text.contains("ready is not a promise"), "\(noReady.text)")
    }

    /// A check stopped half way never passes and says it did not finish.
    @Test func aStoppedCheckNeverPasses() async throws {
        let t = Task { await SceneChecker.check(SceneSpec(folder: Fixture.page("good"), width: 1080, height: 1920, fps: 30, frameCount: 240), helper: Fixture.helper) }
        try await Task.sleep(for: .seconds(3))
        t.cancel()
        let r = await t.value
        print(r.text)
        #expect(!r.passed && !r.complete && r.text.contains("did not finish"), "\(r.text)")
    }

    /// A small page in a scratch folder: the minimal example's frame with `body` inside its <body>.
    func page(_ body: String, style: String = "", data: [String: Any] = ["t": "x"], files: [String: Data] = [:]) -> Scratch {
        let s = Scratch()
        s.write("index.html", """
        <!doctype html><html><head><meta charset="utf-8"><style>html,body{margin:0;background:transparent;overflow:hidden}
        [data-layer]{position:absolute;left:0;top:0;width:100%;height:100%;isolation:isolate}\(style)</style></head><body>\(body)</body></html>
        """)
        s.write("scene.json", String(decoding: Fixture.json(data), as: UTF8.self))
        for (k, v) in files { try! v.write(to: s.url.appendingPathComponent(k)) }
        return s
    }
    func check(_ s: Scratch, layers: [SceneLayer] = [.behind, .front], frames: Int = 30) async -> SceneCheckReport {
        let r = await SceneChecker.check(SceneSpec(folder: s.url, width: 1080, height: 1920, fps: 30, frameCount: frames, layers: layers), helper: Fixture.helper)
        print(r.text)
        return r
    }
    static let drawT = "window.scene={ready:Promise.resolve(),init(d){window.d=d},seek(n){document.getElementById('t').textContent=window.d.t+n}};"

    /// The checker uses the layers VoxClip asked for: a nested layer, an unrequested layer with graphics, and paint
    /// outside every layer are errors.
    @Test func layerStructureIsChecked() async throws {
        let r = await check(page("""
        <div data-layer="under"><div style="position:absolute;left:0;top:0;width:500px;height:500px;background:#f00"></div></div>
        <div data-layer="behind"><div data-layer="front"><p id="t" style="font:80px sans-serif;color:#fff;margin:300px 100px"></p></div></div>
        <div style="position:absolute;left:600px;top:1500px;width:100px;height:100px;background:#0f0"></div>
        <script>\(Self.drawT)</script>
        """))
        for code in ["nestedLayer", "unrequestedLayer", "outsideLayers"] { #expect(r.findings.contains { $0.code == code && $0.severity == .error }, "missing \(code)") }
    }

    /// CSS that keeps the background or a hidden layer from changing would spoil the mattes: a clear contract error.
    @Test(arguments: [":root:root{background:transparent!important}", "body [data-layer][data-layer][data-layer]{visibility:visible!important;opacity:1!important}"])
    func cssThatOverridesTheCaptureIsRefused(css: String) async throws {
        let r = await check(page("""
        <div data-layer="behind"></div><div data-layer="front"><p id="t" style="font:80px sans-serif;color:#fff;margin:300px 100px"></p></div>
        <script>\(Self.drawT)</script>
        """, style: css))
        #expect(r.has("contract") && (r.text.contains("overrides the background") || r.text.contains("visible while VoxClip draws another layer")), "\(r.text)")
    }

    /// Words in the source are hints; what the page does decides. A comment about Math.random passes; a cookie written
    /// at run time is an error.
    @Test func hintsFromTheSourceErrorsFromTheRun() async throws {
        let ok = await check(page("""
        <div data-layer="behind"></div><div data-layer="front"><p id="t" style="font:80px sans-serif;color:#fff;margin:300px 100px"></p></div>
        <script>// no Math.random here, so frames repeat
        \(Self.drawT)</script>
        """))
        #expect(ok.passed, "\(ok.text)")
        #expect(ok.findings.contains { $0.code == "forbidden.random" && $0.severity == .hint })
        let cookie = await check(page("""
        <div data-layer="behind"></div><div data-layer="front"><p id="t" style="font:80px sans-serif;color:#fff;margin:300px 100px"></p></div>
        <script>window.scene={ready:Promise.resolve(),init(d){window.d=d},seek(n){document.cookie='f='+n;document.getElementById('t').textContent=window.d.t+n}};</script>
        """))
        #expect(cookie.findings.contains { $0.code == "forbidden.storage" && $0.severity == .error }, "\(cookie.text)")
    }

    /// A failure names the frame, the phase and the page's words (quoted).
    @Test func aFailureNamesFrameAndPhase() async throws {
        let r = await check(page("""
        <div data-layer="behind"></div><div data-layer="front"><p id="t" style="font:80px sans-serif;color:#fff;margin:300px 100px"></p></div>
        <script>window.scene={ready:Promise.resolve(),init(d){window.d=d},seek(n){if(n===12)throw new Error('chart.png did not load');document.getElementById('t').textContent=window.d.t+n}};</script>
        """, data: ["t": "x"]), frames: 30)
        #expect(r.text.contains("At frame 12, in seek: the page threw \u{201C}chart.png did not load\u{201D}"), "\(r.text)")
        #expect(!r.passed && !r.complete)
    }

    /// Text height as drawn: squeezed to a quarter is small; a wide label turned 90 degrees is not.
    @Test func textIsMeasuredAsDrawn() async throws {
        let r = await check(page("""
        <div data-layer="behind"></div><div data-layer="front">
        <p id="t" style="position:absolute;left:100px;top:300px;font:40px sans-serif;color:#fff;margin:0;transform:scaleY(0.25)"></p>
        <p style="position:absolute;left:300px;top:900px;font:40px sans-serif;color:#fff;margin:0;rotate:90deg;white-space:nowrap">a wide label turned on its side</p></div>
        <script>\(Self.drawT)</script>
        """))
        let small = r.findings.filter { $0.code == "textSmall" }
        #expect(small.count == 1 && small[0].message.contains("drawn 10 px"), "\(small.map(\.message))")
        #expect(!small.contains { $0.message.contains("wide label") })
    }

    /// A picture named in the data is loaded and awaited; the checker never renames it, so the page passes.
    @Test func picturesNamedInTheDataAreLeftAlone() async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
        let r = await check(page("""
        <div data-layer="behind"></div><div data-layer="front"><p id="t" style="font:80px sans-serif;color:#fff;margin:300px 100px"></p>
        <img id="i" style="position:absolute;left:100px;top:800px;width:200px;height:200px"></div>
        <script>window.scene={ready:Promise.resolve(),async init(d){window.d=d;const i=document.getElementById('i');i.src=d.picture;await i.decode()},
        seek(n){document.getElementById('t').textContent=window.d.t+n}};</script>
        """, data: ["t": "x", "picture": "chart.png"], files: ["chart.png": png]))
        #expect(r.passed, "\(r.text)")
    }

    /// A changed value that breaks the page, in its reload (init) or while it draws (seek): the check is not complete
    /// and names the value it was trying (round 3 called the first complete and dropped the path from the second).
    @Test(arguments: ["init", "seek"]) func aChangedValueThatBreaksThePageEndsTheCheck(at: String) async throws {
        let guardN = "if(window.d.n!==5)throw new Error('bad')"
        let r = await check(page("""
        <div data-layer="behind"></div><div data-layer="front"><p id="t" style="font:80px sans-serif;color:#fff;margin:300px 100px"></p></div>
        <script>window.scene={ready:Promise.resolve(),init(d){window.d=d;\(at == "init" ? guardN : "")},
        seek(n){\(at == "seek" ? guardN : "");document.getElementById('t').textContent=window.d.t+n}};</script>
        """, data: ["t": "x", "n": 5]))
        #expect(!r.complete && !r.passed, "\(r.text)")
        #expect(r.stoppedBecause?.contains("“n”") == true, "\(r.stoppedBecause ?? "nil")")
        #expect(r.findings.contains { $0.severity == (at == "init" ? .warning : .error) && $0.message.contains("“n”") }, "\(r.text)")
    }
}

/// Colour. A scene's bytes are sRGB code values. VoxClip's compositor works on code values (`workingColorSpace: NSNull()`)
/// and tags its output BT.709, the same way it draws captions, so the scene is composited as is and the encoder applies
/// only the BT.709 matrix. No transfer-function conversion: that would shift the scene's tones away from the page and
/// from VoxClip's own captions.
@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(10))) struct ColorTests {
    static let patches: [(x: Int, rgb: (Double, Double, Double))] = [(60, (0, 0, 0)), (180, (255, 255, 255)), (300, (128, 128, 128)),
        (420, (255, 0, 0)), (540, (0, 255, 0)), (660, (0, 0, 255)), (780, (0x51, 0x67, 0xfc)), (900, (0x10, 0x20, 0x30)), (1020, (0xf0, 0xe0, 0xd0))]

    func front() async throws -> CVPixelBuffer {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("patches"), width: 1080, height: 1920, frameCount: 1, layers: [.front]),
                                            helper: Fixture.helper)
        let b = makeBuffer()
        try await s.render(frame: 0, layer: .front, into: b)
        await s.close()
        return b
    }

    /// BT.709, 8-bit video range, from code values.
    static func ycbcr(_ r: Double, _ g: Double, _ b: Double) -> (Int, Int, Int) {
        let R = r / 255, G = g / 255, B = b / 255
        let y = 0.2126 * R + 0.7152 * G + 0.0722 * B
        return (Int((16 + 219 * y).rounded()), Int((128 + 224 * (B - y) / 1.8556).rounded()), Int((128 + 224 * (R - y) / 1.5748).rounded()))
    }

    static func tag709(_ b: CVPixelBuffer) {
        CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }

    /// VoxClip's path: composite the scene over the video in a CIContext without colour management, tag BT.709, encode
    /// to 4:2:0 video range. Flat patches land on the BT.709 formula of their code values; the gradient stays a straight ramp.
    @Test func compositeAndEncodeKeepCodeValues() async throws {
        let scene = try await front()
        let W = 1080, H = 1920, extent = CGRect(x: 0, y: 0, width: W, height: H)
        let ctx = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        let video = CIImage(color: CIColor(red: 0.2, green: 0.3, blue: 0.4)).cropped(to: extent)
        let composed = CIImage(cvPixelBuffer: scene, options: [.colorSpace: NSNull()]).composited(over: video)
        let bgra = makeBuffer()
        ctx.render(composed, to: bgra, bounds: extent, colorSpace: nil)
        Self.tag709(bgra)
        // opaque patches: untouched code values
        for p in Self.patches { #expect(pixel(bgra, p.x, 60) == pixel(scene, p.x, 60), "patch at \(p.x)") }
        // half-transparent red over the video: premultiplied source-over on code values
        let keep: Double = 1 - 128.0 / 255
        let wb: Int = Int((102.0 * keep).rounded()), wg: Int = Int((77.0 * keep).rounded()), wr: Int = Int((128.0 + 51.0 * keep).rounded())
        let got = pixel(bgra, 100, 300), want: [Int] = [wb, wg, wr, 255]
        #expect(zip(got, want).allSatisfy { abs($0 - $1) <= 2 }, "\(got) vs \(want)")

        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        var yuv: CVPixelBuffer?
        CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary, &yuv)
        let dst = try #require(yuv)
        Self.tag709(dst)
        #expect(VTPixelTransferSessionTransferImage(try #require(session), from: bgra, to: dst) == noErr)
        CVPixelBufferLockBaseAddress(dst, .readOnly); defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let yP = CVPixelBufferGetBaseAddressOfPlane(dst, 0)!.assumingMemoryBound(to: UInt8.self), yR = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
        let cP = CVPixelBufferGetBaseAddressOfPlane(dst, 1)!.assumingMemoryBound(to: UInt8.self), cR = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)
        func at(_ x: Int, _ y: Int) -> (Int, Int, Int) { (Int(yP[y * yR + x]), Int(cP[(y / 2) * cR + (x / 2) * 2]), Int(cP[(y / 2) * cR + (x / 2) * 2 + 1])) }
        var report: [String] = []
        for p in Self.patches {
            let want = Self.ycbcr(p.rgb.0, p.rgb.1, p.rgb.2), got = at(p.x, 60)
            report.append("\(p.rgb) -> \(got) want \(want)")
            #expect(abs(got.0 - want.0) <= 1 && abs(got.1 - want.1) <= 1 && abs(got.2 - want.2) <= 1, "patch \(p.rgb): \(got) vs \(want)")
        }
        // the grey ramp: Y follows 16 + 219 * v / 255 for the ramp's own code values, chroma stays neutral
        var off = 0
        for x in stride(from: 8, to: 1072, by: 16) {
            let v = Double(pixel(bgra, x, 1100)[1]), (y, cb, cr) = at(x, 1100)
            if abs(y - Int((16 + 219 * v / 255).rounded())) > 1 || abs(cb - 128) > 1 || abs(cr - 128) > 1 { off += 1 }
        }
        #expect(off == 0, "\(off) ramp samples off the BT.709 formula")
        print("BT.709 patches: " + report.joined(separator: "; "))
    }

    /// What not to do: colour-managing sRGB into ITU-R 709 changes the code values (mid grey moves), so the scene
    /// would no longer match the page Claude saw or VoxClip's captions.
    @Test func colourManagedConversionWouldShiftGrey() async throws {
        let scene = try await front()
        let extent = CGRect(x: 0, y: 0, width: 1080, height: 1920)
        let ctx = CIContext()
        let img = CIImage(cvPixelBuffer: scene, options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        let out = makeBuffer()
        ctx.render(img, to: out, bounds: extent, colorSpace: CGColorSpace(name: CGColorSpace.itur_709)!)
        let grey = pixel(out, 300, 60)[1]
        print("sRGB 128 grey, colour-managed into ITU-R 709: \(grey)")
        #expect(abs(grey - 128) > 4, "expected a visible shift, got \(grey)")
    }
}
