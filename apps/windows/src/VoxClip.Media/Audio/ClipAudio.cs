using System.Numerics;
using System.Runtime.InteropServices;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Media.Ffmpeg;
using VoxClip.Media.VoiceLab;

namespace VoxClip.Media.Audio;

/// <summary>Reads up to <paramref name="frames"/> interleaved stereo frames; 0 at the end.</summary>
internal delegate int StereoRead(Span<float> target, int frames, CancellationToken ct);

/// <summary>Pitch-preserving time stretch by waveform-similarity overlap-add (WSOLA), the Windows twin of Mac's
/// AVAudioTimePitchAlgorithm.spectral read of a scaled composition (ClipVoiceRenderer). Each 40 ms Hann frame of the input is
/// placed every 20 ms of output; its input position is the nominal one (output time × speed) moved by up to ±5 ms to the
/// offset whose waveform best continues the previous frame, so periods line up and the pitch stays where it was. The output
/// is unbounded: past the input's end it reads silence.</summary>
internal sealed class WsolaStretcher
{
    private readonly StereoRead source;
    private readonly int length;
    private readonly int hop;
    private readonly int tolerance;
    private readonly double analysisHop;
    private readonly float[] window;
    private readonly float[] accumulator;
    private readonly float[] reference;
    private readonly float[] candidates;
    private float[] input = new float[1 << 16];
    private long inputStart;
    private int inputFrames;
    private bool sourceEnded;
    private long frameIndex;
    private long previousStart;
    private int readyOffset;
    private int readyFrames;

    internal WsolaStretcher(StereoRead source, double speed, int rate)
    {
        if (!double.IsFinite(speed) || speed <= 0) throw new ArgumentOutOfRangeException(nameof(speed));
        this.source = source;
        hop = Math.Max(16, (int)Math.Round(rate * 0.02));
        length = hop * 2;
        tolerance = Math.Max(4, (int)Math.Round(rate * 0.005));
        analysisHop = hop * speed;
        window = new float[length];
        for (var index = 0; index < length; index++) window[index] = (float)(0.5 - 0.5 * Math.Cos(2 * Math.PI * index / length));
        accumulator = new float[length * 2];
        reference = new float[hop];
        candidates = new float[hop + tolerance * 2];
    }

    internal int Read(Span<float> target, int frames, CancellationToken ct)
    {
        var written = 0;
        while (written < frames)
        {
            if (readyFrames == 0) Produce(ct);
            var count = Math.Min(frames - written, readyFrames);
            accumulator.AsSpan(readyOffset * 2, count * 2).CopyTo(target[(written * 2)..]);
            readyOffset += count; readyFrames -= count; written += count;
            if (readyFrames == 0)
            {
                // Shift the second half of the accumulator forward for the next frame to add into.
                accumulator.AsSpan(hop * 2, hop * 2).CopyTo(accumulator);
                accumulator.AsSpan(hop * 2).Clear();
                readyOffset = 0;
            }
        }
        return written;
    }

    private void Produce(CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var nominal = (long)Math.Round(frameIndex * analysisHop, MidpointRounding.AwayFromZero);
        long start;
        if (frameIndex == 0) start = 0;
        else
        {
            var continuation = previousStart + hop;
            var lowest = Math.Max(0, nominal - tolerance);
            Ensure(Math.Max(continuation + hop, nominal + tolerance + length), ct);
            for (var index = 0; index < hop; index++) reference[index] = Mono(continuation + index);
            var span = (int)(nominal + tolerance - lowest) + hop;
            for (var index = 0; index < span; index++) candidates[index] = Mono(lowest + index);
            // Ties keep the nominal position, so silence never drifts.
            start = nominal;
            var best = Correlate(candidates.AsSpan((int)(nominal - lowest), hop));
            for (var offset = 0; offset + hop <= span; offset++)
            {
                var score = Correlate(candidates.AsSpan(offset, hop));
                if (score > best + 1e-9f) { best = score; start = lowest + offset; }
            }
        }
        Ensure(start + length, ct);
        var first = (int)(start - inputStart);
        for (var index = 0; index < length; index++)
        {
            // The first frame has no predecessor to overlap, so its rising half is flat.
            var weight = frameIndex == 0 && index < hop ? 1f : window[index];
            accumulator[index * 2] += weight * input[(first + index) * 2];
            accumulator[index * 2 + 1] += weight * input[(first + index) * 2 + 1];
        }
        previousStart = start;
        frameIndex++;
        readyOffset = 0; readyFrames = hop;
        var next = (long)Math.Round(frameIndex * analysisHop, MidpointRounding.AwayFromZero);
        Discard(Math.Min(start + hop, Math.Max(0, next - tolerance)));
    }

    private float Correlate(ReadOnlySpan<float> candidate)
    {
        var sum = Vector<float>.Zero;
        var left = MemoryMarshal.Cast<float, Vector<float>>(reference.AsSpan(0, hop));
        var right = MemoryMarshal.Cast<float, Vector<float>>(candidate);
        for (var index = 0; index < left.Length; index++) sum += left[index] * right[index];
        var total = Vector.Dot(sum, Vector<float>.One);
        for (var tail = left.Length * Vector<float>.Count; tail < hop; tail++) total += reference[tail] * candidate[tail];
        return total;
    }

    private float Mono(long frame)
    {
        var index = (int)(frame - inputStart);
        return (input[index * 2] + input[index * 2 + 1]) * 0.5f;
    }

    private void Ensure(long until, CancellationToken ct)
    {
        var needed = (int)(until - inputStart);
        if (needed <= inputFrames) return;
        if (needed * 2 > input.Length) Array.Resize(ref input, Math.Max(input.Length * 2, needed * 2));
        while (inputFrames < needed)
        {
            var count = sourceEnded ? 0 : source(input.AsSpan(inputFrames * 2, (needed - inputFrames) * 2), needed - inputFrames, ct);
            if (count <= 0)
            {
                sourceEnded = true;
                input.AsSpan(inputFrames * 2, (needed - inputFrames) * 2).Clear();
                inputFrames = needed;
            }
            else inputFrames += count;
        }
    }

    private void Discard(long keepFrom)
    {
        var drop = (int)(keepFrom - inputStart);
        if (drop <= 0 || drop < input.Length / 8) return;
        drop = Math.Min(drop, inputFrames);
        input.AsSpan(drop * 2, (inputFrames - drop) * 2).CopyTo(input);
        inputFrames -= drop; inputStart += drop;
    }
}

/// <summary>The audio half of a render's effects (Mac EffectAudio, ai.md §18.5). Bleeps and mutes silence the edited voice over
/// their words' output bounds, ramping over <see cref="ClipEffect.BleepRampSeconds"/> outside them; a bleep's 1 kHz tone is the
/// complement of that ramp on the rendered timeline. Sound effects play at their rendered start with their own gain.</summary>
internal static class EffectAudio
{
    /// <summary>The edited-time ranges (seconds) a bleep or mute silences, in order.</summary>
    internal static (double Start, double End)[] SilencedRanges(ComposeSnapshot snapshot)
    {
        if (snapshot.Clip?.Effects is not { } input) return [];
        var timeline = snapshot.Timeline;
        return input.Audio.Where(effect => effect.UsesWords)
            .Select(effect => (Start: timeline.MapTime(effect.Start), End: timeline.MapEndTime(effect.End)))
            .Where(range => range.End > range.Start).OrderBy(range => range.Start).ToArray();
    }

    /// <summary>The voice's gain at <paramref name="time"/> under <paramref name="ranges"/>: 0 inside, a linear ramp outside.</summary>
    internal static double VoiceGain(double time, ReadOnlySpan<(double Start, double End)> ranges)
    {
        const double ramp = ClipEffect.BleepRampSeconds;
        var gain = 1.0;
        foreach (var range in ranges)
        {
            if (time >= range.Start && time <= range.End) return 0;
            if (time < range.Start && range.Start - time < ramp) gain = Math.Min(gain, (range.Start - time) / ramp);
            if (time > range.End && time - range.End < ramp) gain = Math.Min(gain, (time - range.End) / ramp);
        }
        return gain;
    }

    /// <summary>A sound placed on the rendered timeline: its span, interleaved stereo samples and linear gain.</summary>
    internal sealed record PlacedSound(MusicMix.LoopPiece Span, float[] Samples, float Gain);

    /// <summary>The bleep tones (rendered seconds) and sounds of a render.</summary>
    internal sealed record Track((double Start, double End)[] Tones, PlacedSound[] Sounds)
    {
        internal bool IsEmpty => Tones.Length == 0 && Sounds.Length == 0;
    }

    /// <summary>The effects track of <paramref name="snapshot"/> at <paramref name="rate"/>; sounds decoded once.</summary>
    internal static Track Stage(ComposeSnapshot snapshot, int rate)
    {
        if (snapshot.Clip?.Effects is not { } input) return new([], []);
        var timeline = snapshot.Timeline;
        var speed = snapshot.Speed;
        double Map(double source) => speed.Rendered(timeline.MapTime(source));
        var outputFrames = (long)Math.Round(snapshot.RenderedDuration * rate, MidpointRounding.AwayFromZero);
        var tones = input.Audio.Where(effect => effect.Kind == "bleep")
            .Select(effect => (Start: Map(effect.Start), End: speed.Rendered(timeline.MapEndTime(effect.End))))
            .Where(range => range.End > range.Start).ToArray();
        var sounds = new List<PlacedSound>();
        foreach (var effect in input.Audio.Where(effect => effect.Kind == "sound"))
        {
            // A sound the Mac makes from its settings is silent here (SilentSounds says so).
            if (effect.Sound?.Source == "generated") continue;
            if (!input.SoundPaths.TryGetValue(effect.Id, out var path))
                throw new VoxClipException(VoxClipErrorCode.SharedResourcesMissing, "VoxClip's bundled sound effects are missing. Reinstall VoxClip. Your edits are saved.");
            var start = (long)Math.Round(Map(effect.Start) * rate, MidpointRounding.AwayFromZero);
            if (start >= outputFrames) continue;
            var assetLength = effect.Sound?.DurationSeconds ?? ClipEffect.MaximumSoundSeconds;
            var length = effect.End - effect.Start;
            var edited = effect.MediaOffsetSeconds.HasValue || effect.FadeInSeconds.HasValue || effect.FadeOutSeconds.HasValue ||
                effect.GainPoints is not null || Math.Abs(length - assetLength) >= 1e-6;
            var samples = edited ? Decode(path, length, rate, effect.MediaOffsetSeconds ?? 0) : Decode(path, assetLength, rate);
            if (edited)
            {
                var frames = Math.Min(samples.Length / 2, (int)Math.Round(length * rate, MidpointRounding.AwayFromZero));
                if (frames < samples.Length / 2) Array.Resize(ref samples, frames * 2);
                var shape = new ItemShape(effect.FadeInSeconds, effect.FadeOutSeconds, effect.GainPoints);
                for (var frame = 0; frame < frames; frame++)
                {
                    var gain = (float)MusicMix.ItemGain(frame / (double)rate, shape, length);
                    samples[frame * 2] *= gain;
                    samples[frame * 2 + 1] *= gain;
                }
            }
            sounds.Add(new(new(0, start, samples.Length / 2), samples, (float)Math.Pow(10, (effect.GainDb ?? 0) / 20)));
        }
        var ordered = sounds.OrderBy(sound => sound.Span.OutputStart).ToArray();
        var spans = MusicMix.CrossfadeSpans(ordered.Select(sound => sound.Span).ToArray(), rate, keepWhole: true);
        for (var index = 0; index < ordered.Length; index++) ordered[index] = ordered[index] with { Span = spans[index] };
        return new(tones, ordered);
    }

    /// <summary>Adds the effects track at rendered frames <paramref name="firstFrame"/>… into <paramref name="target"/>.</summary>
    internal static void Mix(Track track, Span<float> target, long firstFrame, int frames, int rate)
    {
        const double ramp = ClipEffect.BleepRampSeconds;
        var blockStart = firstFrame / (double)rate;
        var blockEnd = (firstFrame + frames) / (double)rate;
        foreach (var tone in track.Tones)
        {
            if (tone.Start - ramp >= blockEnd || tone.End + ramp <= blockStart) continue;
            var first = Math.Max(firstFrame, (long)Math.Floor((tone.Start - ramp) * rate));
            var last = Math.Min(firstFrame + frames, (long)Math.Ceiling((tone.End + ramp) * rate) + 1);
            ReadOnlySpan<(double, double)> only = [tone];
            for (var frame = first; frame < last; frame++)
            {
                var seconds = frame / (double)rate;
                var level = 1 - VoiceGain(seconds, only);
                var value = (float)(ClipEffect.BleepToneAmplitude * level * Math.Sin(2 * Math.PI * ClipEffect.BleepToneHz * seconds));
                var index = (int)(frame - firstFrame) * 2;
                target[index] += value; target[index + 1] += value;
            }
        }
        foreach (var sound in track.Sounds)
        {
            var span = sound.Span;
            var from = Math.Max(firstFrame, span.OutputStart);
            var to = Math.Min(firstFrame + frames, span.OutputStart + span.Count);
            for (var frame = from; frame < to; frame++)
            {
                var local = frame - span.OutputStart;
                var source = (int)local * 2;
                var index = (int)(frame - firstFrame) * 2;
                var weight = (float)MusicMix.PieceWeight(span, local);
                target[index] += sound.Samples[source] * sound.Gain * weight;
                target[index + 1] += sound.Samples[source + 1] * sound.Gain * weight;
            }
        }
    }

    /// <summary>A sound file as interleaved stereo floats at <paramref name="rate"/>, at most <paramref name="seconds"/> long. WAV is
    /// read directly (the bundled sounds); other formats go through FFmpeg.</summary>
    internal static float[] Decode(string path, double seconds, int rate) => Decode(path, seconds, rate, 0);

    private static float[] Decode(string path, double seconds, int rate, double offset)
    {
        if (!File.Exists(path))
            throw new VoxClipException(VoxClipErrorCode.ExportFailed, $"Export stopped: the sound effect {Path.GetFileName(path)} is missing. Your edits are saved.");
        int sourceRate;
        float[] stereo;
        if (Path.GetExtension(path).Equals(".wav", StringComparison.OrdinalIgnoreCase))
        {
            var wave = VoiceLabWavePcm.Parse(File.ReadAllBytes(path));
            sourceRate = wave.Rate;
            var first = Math.Min(wave.Frames, (int)Math.Round(offset * sourceRate, MidpointRounding.AwayFromZero));
            var frames = (int)Math.Min(wave.Frames - first, Math.Ceiling(seconds * sourceRate));
            stereo = new float[frames * 2];
            for (var frame = 0; frame < frames; frame++)
            {
                stereo[frame * 2] = (float)wave.Sample(first + frame, 0);
                stereo[frame * 2 + 1] = (float)wave.Sample(first + frame, Math.Min(1, wave.Channels - 1));
            }
        }
        else
        {
            FfmpegLoader.InitializeAsync(CancellationToken.None).GetAwaiter().GetResult();
            using var decoder = new AudioDecoder(path, 2);
            sourceRate = decoder.SampleRate;
            var frames = (int)Math.Ceiling(seconds * sourceRate);
            stereo = new float[frames * 2];
            if (offset > 0) decoder.Seek((long)Math.Round(offset * sourceRate, MidpointRounding.AwayFromZero));
            decoder.Read(stereo, frames, CancellationToken.None);
        }
        return sourceRate == rate ? stereo : Resample(stereo, sourceRate, rate);
    }

    /// <summary>Linear-interpolation resample of a short interleaved stereo sound.</summary>
    internal static float[] Resample(float[] stereo, int from, int to)
    {
        var frames = stereo.Length / 2;
        var output = (int)Math.Round(frames * (double)to / from);
        var result = new float[output * 2];
        for (var frame = 0; frame < output; frame++)
        {
            var position = frame * (double)from / to;
            var index = (int)position;
            if (index >= frames) break;
            var fraction = (float)(position - index);
            var next = Math.Min(frames - 1, index + 1);
            for (var channel = 0; channel < 2; channel++)
                result[frame * 2 + channel] = stereo[index * 2 + channel] * (1 - fraction) + stereo[next * 2 + channel] * fraction;
        }
        return result;
    }
}

/// <summary>The audio a preview or export plays for a snapshot: the edited voice with bleeps and mutes silenced, stretched to the
/// clip's speed with its pitch kept, its volume, fades and mute applied on the rendered clock, the effects track (bleep tones
/// and sound effects) and the music bed (<see cref="MusicBed"/>) added on that clock (design §6.9, ai.md §18.5, music.md §4; Mac
/// ClipVoiceRenderer, EffectAudio and MusicBedRenderer). Without clip controls, audio effects or music it reads the edited voice
/// unchanged, sample for sample.</summary>
internal sealed class RenderedAudioReader : IDisposable
{
    private readonly StereoRead edited;
    private readonly IDisposable? owner;
    private readonly int rate;
    private readonly (double Start, double End)[] silenced;
    private readonly WsolaStretcher? stretcher;
    private readonly (long InputEnd, long OutputEnd, double Rate)[] sections = [];
    private WsolaStretcher? sectionStretch;
    private int sectionIndex;
    private readonly ProjectClipControls? gain;
    private readonly EffectAudio.Track effects;
    private readonly MusicBed? music;
    private readonly double renderedStart;
    private readonly double renderedDuration;
    private readonly double editedStart;
    private readonly long renderedFirstFrame;
    private readonly bool passthrough;
    private long editedRead;
    private long produced;

    /// <summary>Rendered frames from the start position to the end.</summary>
    internal long TotalFrames { get; }

    /// <summary>The rendered audio of <paramref name="snapshot"/> from edited time <paramref name="startEdited"/>, with
    /// <paramref name="music"/> (staged once by <c>MusicBed.Stage</c> for the same snapshot and rate) under the voice.</summary>
    internal static RenderedAudioReader Open(ComposeSnapshot snapshot, int rate, double startEdited = 0, VoiceLabRenderSession? session = null,
        CancellationToken ct = default, MusicBed? music = null) => Open(snapshot, rate, startEdited, session, true, ct, music);

    /// <summary>The voice the music bed measures (Mac: the composition's voice track): the clip's speed, volume, fades and mute,
    /// bleeps and mutes silent, without the tones, sound effects or music.</summary>
    internal static RenderedAudioReader OpenVoiceForMusic(ComposeSnapshot snapshot, int rate, VoiceLabRenderSession? session, CancellationToken ct)
        => Open(snapshot, rate, 0, session, false, ct, null);

    /// <summary>The edited voice alone for the edited WAV (Mac withoutClipControls + withoutAudio): 1×, no clip levels, bleeps and
    /// mutes silent, no tones or sounds.</summary>
    internal static RenderedAudioReader OpenEditedVoice(ComposeSnapshot snapshot, int rate, VoiceLabRenderSession? session, CancellationToken ct, double start = 0)
        => Open(EditedVoiceSnapshot(snapshot), rate, start, session, false, ct, null);

    /// <summary>The snapshot the edited WAV reads: no controls, no sounds, bleeps and mutes kept.</summary>
    internal static ComposeSnapshot EditedVoiceSnapshot(ComposeSnapshot snapshot) => snapshot with { Clip = snapshot.Clip?.ForEditedAudio };

    private static RenderedAudioReader Open(ComposeSnapshot snapshot, int rate, double startEdited, VoiceLabRenderSession? session, bool effectsTrack,
        CancellationToken ct, MusicBed? music)
    {
        if (snapshot.Media.Audio is null)
        {
            var timeline = snapshot.Timeline;
            var start = Math.Clamp(Native.Round(startEdited * timeline.SampleRate), 0, timeline.OutputSamples);
            var frames = Native.Round((timeline.OutputSamples - start) * rate / timeline.SampleRate);
            return new(snapshot, rate, startEdited, ReadSilence, null, frames, effectsTrack, music);
        }
        var reader = new EditedAudioReader(snapshot, rate, startEdited, session, ct);
        try { return new(snapshot, rate, startEdited, reader.Read, reader, reader.TotalFrames, effectsTrack, music); }
        catch { reader.Dispose(); throw; }
    }

    private static int ReadSilence(Span<float> target, int frames, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        target[..(frames * 2)].Clear();
        return frames;
    }

    internal RenderedAudioReader(ComposeSnapshot snapshot, int rate, double startEdited, StereoRead edited, IDisposable? owner, long editedFrames,
        bool effectsTrack = true, MusicBed? music = null)
    {
        this.edited = edited; this.owner = owner; this.rate = rate; this.music = music;
        editedStart = startEdited;
        silenced = EffectAudio.SilencedRanges(snapshot);
        effects = effectsTrack ? EffectAudio.Stage(snapshot, rate) : new([], []);
        var controls = snapshot.Clip?.Controls;
        var speed = snapshot.Speed;
        if (controls is not null && (controls.GainDb != 0 || controls.FadeInSeconds > 0 || controls.FadeOutSeconds > 0 || controls.MuteSource)) gain = controls;
        renderedStart = speed.Rendered(startEdited);
        renderedDuration = snapshot.RenderedDuration;
        renderedFirstFrame = (long)Math.Round(renderedStart * rate, MidpointRounding.AwayFromZero);
        if (speed.Spans.Count > 0)
        {
            long Frames(double seconds) => (long)Math.Round(seconds * rate, MidpointRounding.AwayFromZero);
            TotalFrames = Math.Max(0, Frames(renderedDuration) - renderedFirstFrame);
            sections = speed.Segments(startEdited, snapshot.Timeline.Duration).Select(span =>
                (Frames(span.End - startEdited), Frames(speed.Rendered(span.End)) - renderedFirstFrame, span.Rate)).ToArray();
        }
        else if (speed.Speed != 1)
        {
            stretcher = new(Silenced, speed.Speed, rate);
            TotalFrames = Math.Max(0, (long)Math.Round(renderedDuration * rate, MidpointRounding.AwayFromZero) - renderedFirstFrame);
        }
        else TotalFrames = editedFrames;
        passthrough = sections.Length == 0 && stretcher is null && gain is null && silenced.Length == 0 && effects.IsEmpty && music is null;
    }

    internal int Read(Span<float> target, int frames, CancellationToken ct)
    {
        frames = (int)Math.Min(frames, TotalFrames - produced);
        if (frames <= 0) return 0;
        if (passthrough)
        {
            var count = edited(target, frames, ct);
            produced += count;
            return count;
        }
        var voice = target[..(frames * 2)];
        if (sections.Length > 0) ReadSections(voice, frames, ct);
        else if (stretcher is not null) stretcher.Read(voice, frames, ct);
        else
        {
            var count = Silenced(voice, frames, ct);
            if (count < frames) voice[(count * 2)..].Clear();
        }
        if (gain is not null)
            for (var frame = 0; frame < frames; frame++)
            {
                var seconds = renderedStart + (produced + frame) / (double)rate;
                var level = (float)ClipAudioMix.Gain(seconds, renderedDuration, gain);
                voice[frame * 2] *= level; voice[frame * 2 + 1] *= level;
            }
        if (!effects.IsEmpty) EffectAudio.Mix(effects, voice, renderedFirstFrame + produced, frames, rate);
        music?.Mix(voice, renderedFirstFrame + produced, frames);
        produced += frames;
        return frames;
    }

    private void ReadSections(Span<float> target, int frames, CancellationToken ct)
    {
        var writeOffset = 0;
        Span<float> discard = stackalloc float[2048];
        while (writeOffset < frames && sectionIndex < sections.Length)
        {
            var section = sections[sectionIndex];
            var count = (int)Math.Min(frames - writeOffset, section.OutputEnd - (produced + writeOffset));
            if (count > 0)
            {
                var output = target.Slice(writeOffset * 2, count * 2);
                if (section.Rate == 1) output[(ReadSectionSource(output, count, ct) * 2)..].Clear();
                else (sectionStretch ??= new(ReadSectionSource, section.Rate, rate)).Read(output, count, ct);
                writeOffset += count;
            }
            if (produced + writeOffset < section.OutputEnd) break;
            while (ReadSectionSource(discard, discard.Length / 2, ct) > 0) { }
            sectionStretch = null;
            sectionIndex++;
        }
        target[(writeOffset * 2)..].Clear();
    }

    private int ReadSectionSource(Span<float> target, int frames, CancellationToken ct)
    {
        var count = (int)Math.Min(frames, sections[sectionIndex].InputEnd - editedRead);
        return count > 0 ? Silenced(target, count, ct) : 0;
    }

    /// <summary>The edited voice with bleeps and mutes silenced on the edited clock.</summary>
    private int Silenced(Span<float> target, int frames, CancellationToken ct)
    {
        var count = edited(target, frames, ct);
        if (silenced.Length > 0)
            for (var frame = 0; frame < count; frame++)
            {
                var level = (float)EffectAudio.VoiceGain(editedStart + (editedRead + frame) / (double)rate, silenced);
                if (level == 1) continue;
                target[frame * 2] *= level; target[frame * 2 + 1] *= level;
            }
        editedRead += count;
        return count;
    }

    public void Dispose() => owner?.Dispose();
}
