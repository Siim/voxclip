using System.Buffers.Binary;
using System.Text;
using VoxClip.Core.Domain.Clips;

namespace VoxClip.Media.Ffmpeg;

internal static class QuickTimeLog
{
    private readonly record struct Atom(uint Type, long Start, long End);

    internal static string? Read(string source, int trackId)
    {
        if (trackId <= 0 || Path.GetExtension(source).ToLowerInvariant() is not (".mov" or ".mp4" or ".m4v")) return null;
        try
        {
            using var file = File.OpenRead(source);
            if (Child(file, new(0, 0, file.Length), "moov"u8) is not { } movie) return null;
            foreach (var track in Children(file, movie.Start, movie.End))
            {
                if (track.Type != Code("trak"u8) || Child(file, track, "tkhd"u8) is not { } header ||
                    TrackId(file, header) != trackId || Child(file, track, "mdia"u8) is not { } media ||
                    Child(file, media, "hdlr"u8) is not { } handler || handler.End - handler.Start < 12 ||
                    Child(file, media, "minf"u8) is not { } information || Child(file, information, "stbl"u8) is not { } table ||
                    Child(file, table, "stsd"u8) is not { } descriptions) continue;
                file.Position = handler.Start + 8;
                if (ReadCode(file) != Code("vide"u8)) continue;
                foreach (var entry in Children(file, descriptions.Start + 8, descriptions.End))
                {
                    var visualExtensions = new Atom(0, entry.Start + 78, entry.End);
                    if (Child(file, visualExtensions, "logs"u8) is not { } log || log.End - log.Start is not (> 0 and <= 128)) continue;
                    file.Position = log.Start;
                    var identifier = new byte[log.End - log.Start];
                    file.ReadExactly(identifier);
                    var profile = CameraLog.Detect(Encoding.ASCII.GetString(identifier).TrimEnd('\0'), null, null);
                    if (profile is not null) return profile;
                }
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        return null;
    }

    private static uint TrackId(Stream file, Atom header)
    {
        file.Position = header.Start;
        var offset = file.ReadByte() switch { 0 => 12, 1 => 20, _ => 0 };
        if (offset == 0 || header.End - header.Start < offset + 4) return 0;
        file.Position = header.Start + offset;
        return ReadCode(file);
    }

    private static Atom? Child(Stream file, Atom parent, ReadOnlySpan<byte> type)
    {
        var code = Code(type);
        foreach (var atom in Children(file, parent.Start, parent.End))
            if (atom.Type == code) return atom;
        return null;
    }

    private static IEnumerable<Atom> Children(Stream file, long start, long end)
    {
        while (end - start >= 8)
        {
            file.Position = start;
            long size = ReadCode(file);
            var type = ReadCode(file);
            if (size == 1)
            {
                if (end - start < 16) yield break;
                size = ((long)ReadCode(file) << 32) | ReadCode(file);
            }
            else if (size == 0) size = end - start;
            var headerSize = file.Position - start;
            if (size < headerSize || size > end - start) yield break;
            yield return new(type, start + headerSize, start + size);
            start += size;
        }
    }

    private static uint ReadCode(Stream file)
    {
        Span<byte> bytes = stackalloc byte[4];
        file.ReadExactly(bytes);
        return Code(bytes);
    }

    private static uint Code(ReadOnlySpan<byte> bytes) => BinaryPrimitives.ReadUInt32BigEndian(bytes);
}
