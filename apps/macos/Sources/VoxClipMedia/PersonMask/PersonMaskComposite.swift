import CoreImage

/// Puts a layer behind the person: the video where the mask says person, the layer over the video everywhere else.
///
/// result = mask · video + (1 − mask) · (layer + (1 − layer alpha) · video)
///
/// Linear in the mask and in the layer, so there is no dark or grey rim from the maths: where the layer is empty the
/// result is the video, and with an empty mask the layer is simply on top. Built-in filters only (source-over and
/// blend-with-mask), on whatever working space the caller's context uses (the app's compositor uses none).
public enum PersonMaskComposite {
    /// - Parameters:
    ///   - video: the framed picture (opaque).
    ///   - layer: premultiplied, the same size and place as `video`.
    ///   - mask: grey, framed exactly as `video` (`PersonMaskFrame.image` with the frame's own crop and zoom).
    ///     Outside its extent nobody is there.
    public static func behind(video: CIImage, layer: CIImage, mask: CIImage) -> CIImage {
        let layerOnTop = layer.composited(over: video)
        return video.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: layerOnTop,
            kCIInputMaskImageKey: mask,
        ]).cropped(to: video.extent)
    }
}
