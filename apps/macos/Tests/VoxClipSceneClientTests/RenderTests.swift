import Foundation
import CoreVideo
import Testing
@testable import VoxClipSceneClient

/// The proof's rendering checks (the renderer proof), now automatic, against the real helper (sandboxed copy).
@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(10))) struct RenderTests {
    static let frames = [20, 88, 200, 354, 380, 446, 520, 656, 786, 843]

    func graphics(views: Int = 1, layers: [SceneLayer] = [.behind, .front], w: Int = 1080, h: Int = 1920) async throws -> SceneSession {
        try await SceneSession.open(SceneSpec(folder: Fixture.page("graphics"), width: w, height: h, frameCount: 844, layers: layers, views: views),
                                    helper: Fixture.helper)
    }

    /// Same frame, same bytes: reverse order with random frames between, a second view (own web process), after a pause.
    @Test func sameFrameSameBytes() async throws {
        let a = try await graphics(views: 2)
        func draw(_ n: Int, _ view: Int) async throws -> [UInt8] {
            try await a.render(frame: n, capture: .layers([.behind, .front]), view: view, preview: false) { p in
                Array(UnsafeRawBufferPointer(start: p[0], count: 1080 * 1920 * 4)) + Array(UnsafeRawBufferPointer(start: p[1], count: 1080 * 1920 * 4))
            }.0
        }
        var hashes: [Int: [UInt8]] = [:]
        for n in Self.frames { hashes[n] = try await draw(n, 0) }
        var same = 0, other = 0
        for n in Self.frames.reversed() {
            _ = try await draw(Int.random(in: 0..<844), 0)
            if try await draw(n, 0) == hashes[n] { same += 1 }
        }
        for n in Self.frames.shuffled() where try await draw(n, 1) == hashes[n] { other += 1 }
        #expect(same == Self.frames.count, "same view, reverse and interleaved: \(same)/\(Self.frames.count)")
        #expect(other == Self.frames.count, "second view: \(other)/\(Self.frames.count)")
        // frames really differ from each other (the test would pass trivially otherwise)
        #expect(Set(Self.frames.map { hashes[$0]! }).count == Self.frames.count)
        await a.close()
    }

    /// Never captured early: the stamp page writes the frame number in DOM, canvas and SVG after an image decode and a
    /// font; 4 views, random frames.
    @Test func neverCapturedEarly() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("stamp"), width: 1080, height: 1920, frameCount: 4096,
                                                      layers: [.front], views: 4), helper: Fixture.helper)
        let n = 400
        let wrong = try await withThrowingTaskGroup(of: Int.self) { g in
            for _ in 0..<8 {
                g.addTask {
                    var wrong = 0
                    for _ in 0..<(n / 8) {
                        let f = Int.random(in: 0..<4096), b = makeBuffer()
                        try await s.render(frame: f, layer: .front, into: b)
                        let got = [stampValue(b, row: 120), stampValue(b, row: 230), stampValue(b, row: 330)]
                        if got != [f, f, f] { wrong += 1 }
                    }
                    return wrong
                }
            }
            return try await g.reduce(0, +)
        }
        #expect(wrong == 0, "\(wrong) of \(n) frames showed another frame")
        await s.close()
    }

    /// The check catches broken pages: drawing a second after seek resolves gives stale frames; drawing in
    /// requestAnimationFrame never draws offscreen. A second, not 50 ms: a hosted runner once took longer than that to take
    /// its picture, and the page had caught up.
    @Test(arguments: ["1000", "raf"]) func latePagesAreCaught(late: String) async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("stamp"), width: 1080, height: 1920, frameCount: 4096,
                                                      sceneJSON: Fixture.json(["late": late]), layers: [.front]), helper: Fixture.helper)
        var stale = 0
        for f in stride(from: 101, to: 4000, by: 197) {
            // one capture, as in the proof: what the page holds the moment seek resolves
            let v = try await s.render(frame: f, capture: .flat(background: "#000", againAfterMs: nil), view: nil, preview: false) { p in
                stampValue(p[0], width: 1080, row: 120)
            }.0
            if v != f { stale += 1 }
        }
        #expect(stale == 20, "\(stale)/20 stale")
        await s.close()
    }

    /// Transparent: each layer matted from its black and white captures, put back over a colour, equals the page drawn
    /// over that colour in one capture: soft shadows, blur glows, thin strokes, dim and shade gradients included.
    @Test(arguments: [(1080, 1920), (1920, 1080)])
    func layersRecomposeExactly(w: Int, h: Int) async throws {
        let s = try await graphics(layers: [.under, .behind, .front], w: w, h: h)
        let bg: (Float, Float, Float) = (0xd5, 0x7b, 0x3a)   // #3a7bd5 as B, G, R
        var worst = 0, over2 = 0
        for n in [20, 88, 354, 446, 656, 786] {
            let flat = try await s.render(frame: n, capture: .flat(background: "#3a7bd5", againAfterMs: nil), view: nil, preview: false) { p in
                Array(UnsafeRawBufferPointer(start: p[0], count: w * h * 4))
            }.0
            let layers = try await s.render(frame: n, capture: .layers([.under, .behind, .front]), view: nil, preview: false) { p in
                p.map { Array(UnsafeRawBufferPointer(start: $0, count: w * h * 4)) }
            }.0
            let (m, o) = flat.withUnsafeBufferPointer { f in recompose(layers, over: bg, against: f.baseAddress!, pixels: w * h) }
            worst = max(worst, m); over2 += o
        }
        #expect(worst <= 2, "max difference \(worst)/255, \(over2) pixels over 2")
        await s.close()
    }

    /// Colour: the bytes are the page's sRGB code values, untouched.
    @Test func patchesKeepTheirExactColours() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("patches"), width: 1080, height: 1920, frameCount: 1,
                                                      layers: [.under, .behind, .front]), helper: Fixture.helper)
        let under = makeBuffer(), behind = makeBuffer(), front = makeBuffer()
        try await s.render(frame: 0, layers: [.under, .behind, .front], into: [under, behind, front])
        let flat: [(Int, [Int])] = [(0, [0, 0, 0]), (120, [255, 255, 255]), (240, [128, 128, 128]), (360, [0, 0, 255]), (480, [0, 255, 0]),
                                    (600, [255, 0, 0]), (720, [0xfc, 0x67, 0x51]), (840, [0x30, 0x20, 0x10]), (960, [0xd0, 0xe0, 0xf0])]
        for (x, bgr) in flat { #expect(pixel(front, x + 60, 60) == bgr + [255], "patch at \(x)") }
        // see-through fills: premultiplied, within 1
        for (x, want) in [(0, [0, 0, 128, 128]), (200, [64, 64, 64, 64]), (400, [0, 0, 0, 153]), (600, [76, 31, 24, 77])] {
            let got = pixel(front, x + 100, 300)
            #expect(zip(got, want).allSatisfy { abs($0 - $1) <= 1 }, "fill at \(x): \(got) vs \(want)")
        }
        #expect(pixel(behind, 100, 600) == [0, 0xcc, 0xff, 255] && pixel(front, 100, 600)[3] == 0)
        #expect(pixel(under, 700, 600) == [0xff, 0xcc, 0, 255] && pixel(behind, 700, 600)[3] == 0)
        // the gradient rises steadily from 0 to 255 across the frame
        var last = -1, steps = 0
        for x in stride(from: 0, to: 1080, by: 8) {
            let v = pixel(front, x, 1100)[1]
            #expect(v >= last); last = v
            if abs(Double(v) - 255 * (Double(x) + 0.5) / 1080) > 2 { steps += 1 }
        }
        #expect(steps == 0, "\(steps) gradient samples more than 2 off a straight sRGB ramp")
        await s.close()
    }
}

import Synchronization

/// Source-over of premultiplied layers on an opaque colour, compared with a flat capture: (max difference, pixels over 2).
func recompose(_ layers: [[UInt8]], over bg: (Float, Float, Float), against flat: UnsafePointer<UInt8>, pixels: Int) -> (Int, Int) {
    var worst = 0, over2 = 0
    let all = layers.flatMap { $0 }, stride = pixels * 4, n = layers.count
    return all.withUnsafeBufferPointer { a -> (Int, Int) in
    for px in 0..<pixels {
        let i = px &* 4
        var b = bg.0, g = bg.1, r = bg.2
        for k in 0..<n {
            let l = a.baseAddress! + k * stride
            let ia = 1 - Float(l[i &+ 3]) / 255
            b = Float(l[i]) + b * ia; g = Float(l[i &+ 1]) + g * ia; r = Float(l[i &+ 2]) + r * ia
        }
        let d = max(abs(Int(b.rounded()) - Int(flat[i])), abs(Int(g.rounded()) - Int(flat[i &+ 1])), abs(Int(r.rounded()) - Int(flat[i &+ 2])))
        if d > worst { worst = d }
        if d > 2 { over2 += 1 }
    }
    return (worst, over2)
    }
}

/// The stamp number in a raw slot (bit i white at x = 80 + 80 i in row `row`).
func stampValue(_ p: UnsafeRawPointer, width: Int, row: Int) -> Int {
    let b = p.assumingMemoryBound(to: UInt8.self)
    var v = 0
    for i in 0..<12 where b[(row * width + 80 + i * 80) * 4 + 1] > 128 { v |= 1 << i }
    return v
}
