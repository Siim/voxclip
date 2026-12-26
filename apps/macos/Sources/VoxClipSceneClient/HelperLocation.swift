import Foundation

/// The one place VoxClip looks for its scene helper, and never on `PATH`.
/// - Code running from an app bundle (`<name>.app/Contents/MacOS/`, the app or the CLI inside it) uses that bundle's
///   `Contents/Helpers/voxclip-scene`, and nothing else.
/// - Code running from a build folder (`swift run`, a debug build) or from a test bundle in it uses the build folder's
///   `voxclip-scene`.
/// A missing helper is one `SceneError.helperUnavailable` in plain words; nothing is started.
public enum SceneHelper {
    public static let fileName = "voxclip-scene"

    /// The helper for the code running now.
    public static func locate() throws -> URL {
        guard let image = runningImage() else {
            throw SceneError.helperUnavailable("VoxClip could not tell where it is running from, so it can't find the scene helper.")
        }
        return try locate(runningFrom: image)
    }

    /// The helper for code in `image`: the executable or test bundle binary this module is linked into.
    package static func locate(runningFrom image: URL) throws -> URL {
        let place = expectedPlace(runningFrom: image)
        var isFolder: ObjCBool = false
        let fm = FileManager.default
        if fm.fileExists(atPath: place.url.path, isDirectory: &isFolder), !isFolder.boolValue, fm.isExecutableFile(atPath: place.url.path) {
            return place.url
        }
        if place.inApp {
            throw SceneError.helperUnavailable("it is missing from this copy of VoxClip (Contents/Helpers/\(fileName)). Reinstall VoxClip.")
        }
        throw SceneError.helperUnavailable("there is no \(fileName) in the build folder \(place.url.deletingLastPathComponent().path). "
                                           + "Build it with `swift build --product \(fileName)`.")
    }

    /// Where the helper has to be for code in `image`, and whether that place is inside an app bundle.
    package static func expectedPlace(runningFrom image: URL) -> (url: URL, inApp: Bool) {
        let file = image.resolvingSymlinksInPath()
        let folder = file.deletingLastPathComponent(), contents = folder.deletingLastPathComponent(), bundle = contents.deletingLastPathComponent()
        if folder.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents" {
            if bundle.pathExtension == "app" { return (contents.appendingPathComponent("Helpers/\(fileName)"), true) }
            if bundle.pathExtension == "xctest" { return (bundle.deletingLastPathComponent().appendingPathComponent(fileName), false) }
        }
        return (folder.appendingPathComponent(fileName), false)
    }

    /// The file this module's code was loaded from: the app's or CLI's executable, or a test bundle's binary.
    static func runningImage() -> URL? {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return nil }
        return URL(fileURLWithPath: String(cString: name))
    }
}
