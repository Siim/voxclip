using System.Buffers;
using System.Runtime.InteropServices;
using FFmpeg.AutoGen;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Media.Ffmpeg;

internal sealed unsafe class VideoDecoder : IDisposable
{
    private readonly DecodeSession decoder;
    private readonly string? cameraLogProfile;
    private readonly NativeHandle transfer;
    private NativeHandle? scale;
    private byte[]? conversionScratch;
    private ToneMapper? toneMapper;
    private AVPixelFormat scaleFormat = AVPixelFormat.AV_PIX_FMT_NONE;
    private bool scaleFullInput;
    private AVColorSpace scaleColorSpace = AVColorSpace.AVCOL_SPC_UNSPECIFIED;
    private int scaleWidth;
    private int scaleHeight;
    private int toneWidth;
    private int toneHeight;
    private AVPixelFormat toneFormat = AVPixelFormat.AV_PIX_FMT_NONE;
    private byte[] current;
    private byte[] next;
    private bool hasCurrent;
    private bool hasNext;
    private double nextPts;
    internal double Position { get; private set; }
    internal int Width { get; }
    internal int Height { get; }
    /// <summary>The stream's display rotation (0, 90, 180 or 270), as the probe reads it.</summary>
    internal int RotationDegrees => VoxClip.Media.Pipeline.FfmpegMediaProbe.Rotation(decoder.Stream->codecpar);

    internal VideoDecoder(string path, bool hardware = true, bool localQuickTime = false)
    {
        decoder = new(path, AVMediaType.AVMEDIA_TYPE_VIDEO, hardware, localQuickTime);
        try
        {
            Width = decoder.Codec->width; Height = decoder.Codec->height;
            current = ArrayPool<byte>.Shared.Rent(checked(Width * Height * 4));
            next = ArrayPool<byte>.Shared.Rent(checked(Width * Height * 4));
            cameraLogProfile = DetectCameraLog(decoder, path);
            transfer = NativeHandle.Own(ffmpeg.av_frame_alloc(), NativeKind.Frame);
        }
        catch { Dispose(); throw; }
    }

    internal PixelBuffer ReadAt(double sourceTime, bool exact, CancellationToken ct)
    {
        if (hasCurrent && (sourceTime < Position || sourceTime - Position > 2)) Seek(sourceTime);
        Prime(sourceTime, ct);
        var halfFrame = exact ? 0.5 / Math.Max(1, ffmpeg.av_q2d(decoder.Stream->avg_frame_rate)) : 0;
        while (hasNext && (exact ? Position < sourceTime - halfFrame : nextPts <= sourceTime + 1e-9)) Advance(ct);
        return Current;
    }

    /// <summary>The first frame from <paramref name="tolerance"/> seconds before <paramref name="sourceTime"/> on, as the Mac's
    /// image generator returns a frame within its tolerance without decoding up to the time itself (the frame analyzer, ADR-R48).
    /// The frame already decoded is kept while it lies within the tolerance; <see cref="Position"/> is the frame's own time.</summary>
    internal PixelBuffer ReadNear(double sourceTime, double tolerance, CancellationToken ct)
    {
        tolerance = Math.Max(0, tolerance);
        var earliest = sourceTime - tolerance;
        if (hasCurrent && (sourceTime + tolerance < Position || earliest - Position > 2)) Seek(sourceTime);
        Prime(sourceTime, ct);
        while (hasNext && Position < earliest) Advance(ct);
        return Current;
    }

    private PixelBuffer Current => new(current.AsMemory(0, Width * Height * 4), Width, Height, Width * 4)
        { CameraLogProfile = cameraLogProfile };

    internal static string? DetectCameraLog(DecodeSession session, string source)
    {
        string? Read(string key)
        {
            var entry = ffmpeg.av_dict_get(session.Stream->metadata, key, null, 0);
            if (entry == null) entry = ffmpeg.av_dict_get(session.Format->metadata, key, null, 0);
            return entry == null ? null : Marshal.PtrToStringUTF8((nint)entry->value);
        }

        var parameters = session.Stream->codecpar;
        var transfer = Read("LogTransferFunction") ?? Read("com.apple.quicktime.log-transfer-function")
            ?? ffmpeg.av_color_transfer_name(parameters->color_trc);
        var profile = Read("camera_profile") ?? Read("picture_profile") ?? Read("com.apple.quicktime.colorProfile");
        var primaries = parameters->color_primaries == AVColorPrimaries.AVCOL_PRI_UNSPECIFIED
            ? null : ffmpeg.av_color_primaries_name(parameters->color_primaries);
        return DetectCameraLog(source, session.Stream->id, transfer, primaries, profile);
    }

    internal static string? DetectCameraLog(string source, int trackId, string? transfer, string? primaries, string? profile) =>
        CameraLog.Detect(transfer, primaries, profile) ?? QuickTimeLog.Read(source, trackId);

    private void Prime(double sourceTime, CancellationToken ct)
    {
        if (hasCurrent) return;
        if (sourceTime > 2) decoder.Seek(sourceTime);
        if (!Read(current, out var pts, ct)) throw new VoxClipException(VoxClipErrorCode.DecodeFailed, "VoxClip couldn't decode this video: the video contains no decoded frames. Your edits are saved.");
        Position = pts; hasCurrent = true;
        hasNext = Read(next, out nextPts, ct);
    }

    private void Advance(CancellationToken ct)
    {
        (current, next) = (next, current);
        Position = nextPts;
        hasNext = Read(next, out nextPts, ct);
    }

    internal void Seek(double sourceTime)
    {
        decoder.Seek(Math.Max(0, sourceTime));
        hasCurrent = false; hasNext = false;
    }

    private bool Read(byte[] destination, out double pts, CancellationToken ct)
    {
        pts = 0;
        if (!decoder.Next(ct)) return false;
        pts = decoder.Timestamp;
        var frame = decoder.Frame;
        if ((AVPixelFormat)frame->format == AVPixelFormat.AV_PIX_FMT_D3D11)
        {
            var software = (AVFrame*)transfer.Pointer;
            ffmpeg.av_frame_unref(software);
            Native.Check(ffmpeg.av_hwframe_transfer_data(software, frame, 0), "Copy hardware video frame");
            Native.Check(ffmpeg.av_frame_copy_props(software, frame), "Copy hardware frame colour properties");
            frame = software;
        }
        if (frame->color_trc is AVColorTransferCharacteristic.AVCOL_TRC_SMPTE2084 or AVColorTransferCharacteristic.AVCOL_TRC_ARIB_STD_B67 && ToneMapper.Available)
        {
            if (toneMapper is null || toneWidth != frame->width || toneHeight != frame->height || toneFormat != (AVPixelFormat)frame->format)
            {
                toneMapper?.Dispose();
                toneMapper = new(frame, decoder.Stream->time_base);
                toneWidth = frame->width; toneHeight = frame->height; toneFormat = (AVPixelFormat)frame->format;
            }
            frame = toneMapper.Convert(frame);
        }
        if (frame->width <= 0 || frame->height <= 0 || frame->data[0] == null)
            throw new VoxClipException(VoxClipErrorCode.DecodeFailed, "VoxClip couldn't decode this video: a video frame cannot be converted. Your edits are saved.");
        var precise = Bt709BgraConverter.Supports(frame);
        var sourceFormat = precise ? AVPixelFormat.AV_PIX_FMT_BGRA : (AVPixelFormat)frame->format;
        var fullInput = frame->color_range == AVColorRange.AVCOL_RANGE_JPEG ||
            (AVPixelFormat)frame->format == AVPixelFormat.AV_PIX_FMT_YUVJ420P;
        if (!precise || frame->width != Width || frame->height != Height)
        {
            if (scale is null || scaleWidth != frame->width || scaleHeight != frame->height ||
                scaleFormat != sourceFormat || (!precise &&
                    (scaleFullInput != fullInput || scaleColorSpace != frame->colorspace)))
            {
                scale?.Dispose(); scale = null;
                var context = ffmpeg.sws_getContext(frame->width, frame->height, sourceFormat,
                    Width, Height, AVPixelFormat.AV_PIX_FMT_BGRA, (int)SwsFlags.SWS_BILINEAR, null, null, null);
                if (context == null) throw new VoxClipException(VoxClipErrorCode.DecodeFailed, "VoxClip couldn't decode this video: a video frame cannot be converted. Your edits are saved.");
                scale = NativeHandle.Own(context, NativeKind.Scale);
                if (!precise) Native.Colors((SwsContext*)scale.Pointer, fullInput, frame->colorspace);
                scaleWidth = frame->width; scaleHeight = frame->height; scaleFormat = sourceFormat;
                scaleFullInput = fullInput; scaleColorSpace = frame->colorspace;
            }
        }
        fixed (byte* pixels = destination)
        {
            if (precise && frame->width == Width && frame->height == Height)
            {
                Bt709BgraConverter.Convert(frame, pixels, Width * 4);
                return true;
            }
            if (precise)
            {
                var bytes = checked(frame->width * frame->height * 4);
                if (conversionScratch is null || conversionScratch.Length < bytes)
                {
                    var replacement = ArrayPool<byte>.Shared.Rent(bytes);
                    var previous = conversionScratch;
                    conversionScratch = replacement;
                    if (previous is not null) ArrayPool<byte>.Shared.Return(previous);
                }
                fixed (byte* converted = conversionScratch)
                {
                    Bt709BgraConverter.Convert(frame, converted, frame->width * 4);
                    var planes = new byte_ptrArray4(); planes[0] = converted;
                    var planeStrides = new int_array4(); planeStrides[0] = frame->width * 4;
                    var target = new byte_ptrArray4(); target[0] = pixels;
                    var targetStrides = new int_array4(); targetStrides[0] = Width * 4;
                    var count = ffmpeg.sws_scale((SwsContext*)scale!.Pointer, planes, planeStrides, 0, frame->height, target, targetStrides);
                    Native.Check(count, "Scale decoded video");
                    if (count != Height) throw new VoxClipException(VoxClipErrorCode.DecodeFailed, "VoxClip couldn't decode this video: a video frame cannot be converted. Your edits are saved.");
                    return true;
                }
            }
            var output = new byte_ptrArray4(); output[0] = pixels;
            var strides = new int_array4(); strides[0] = Width * 4;
            var rows = ffmpeg.sws_scale((SwsContext*)scale!.Pointer, frame->data, frame->linesize, 0, frame->height, output, strides);
            Native.Check(rows, "Convert decoded video");
            if (rows != Height) throw new VoxClipException(VoxClipErrorCode.DecodeFailed, "VoxClip couldn't decode this video: a video frame cannot be converted. Your edits are saved.");
        }
        return true;
    }

    public void Dispose()
    {
        toneMapper?.Dispose(); scale?.Dispose(); transfer?.Dispose(); decoder?.Dispose();
        if (conversionScratch is not null) { ArrayPool<byte>.Shared.Return(conversionScratch); conversionScratch = null; }
        if (current is not null) { ArrayPool<byte>.Shared.Return(current); current = null!; }
        if (next is not null) { ArrayPool<byte>.Shared.Return(next); next = null!; }
    }
}
