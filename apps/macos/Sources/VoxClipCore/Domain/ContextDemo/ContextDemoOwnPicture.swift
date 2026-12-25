import Foundation

/// Where the creator's own picture sits in an output frame: a rectangle in output pixels, top-left origin.
public struct ContextDemoOwnPictureFrame: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

/// The creator's own picture placed through Context demo (spec/context-demo.md, "Your own picture"). It is stored like a
/// generated illustration, as a silent H.264 still on the context-demo asset path, but under its own reserved v4 locator, so
/// the panel never calls it generated and both renderers show the whole picture instead of filling the frame with it.
public enum ContextDemoOwnPicture {
    /// The reserved locator: a storage marker, not an app to launch. Schema v4 already allows it as a `desktopApp` target.
    public static let target = ContextDemoTarget(kind: .desktopApp, displayName: "Picture", locator: "com.voxclip.picture")

    public static func isPicture(_ target: ContextDemoTarget) -> Bool {
        target.kind == Self.target.kind && target.locator == Self.target.locator
    }

    /// The largest rectangle with the picture's shape that fits the output, centred: the whole picture shows, with bars on
    /// the two sides it does not reach. Shared vectors: `shared/fixtures/context-demo/picture-fit.json`.
    public static func fit(pictureWidth: Double, pictureHeight: Double, outputWidth: Double, outputHeight: Double) -> ContextDemoOwnPictureFrame {
        guard pictureWidth > 0, pictureHeight > 0, outputWidth > 0, outputHeight > 0 else {
            return ContextDemoOwnPictureFrame(x: 0, y: 0, width: outputWidth, height: outputHeight)
        }
        let scale = min(outputWidth / pictureWidth, outputHeight / pictureHeight)
        let width = pictureWidth * scale, height = pictureHeight * scale
        return ContextDemoOwnPictureFrame(x: (outputWidth - width) / 2, y: (outputHeight - height) / 2, width: width, height: height)
    }
}
