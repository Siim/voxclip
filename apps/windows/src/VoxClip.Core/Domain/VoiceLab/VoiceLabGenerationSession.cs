#pragma warning disable CS1591
namespace VoxClip.Core.Domain.VoiceLab;

public interface IVoiceLabTakeRunner
{
    Task<VoiceLabTakeRunQuote> PrepareAsync(VoiceLabTakeInput input, CancellationToken ct = default);
    Task<VoiceLabTakeRunResult> ExecuteAsync(VoiceLabTakeRunQuote quote, bool approved,
        Func<IReadOnlyList<VoiceLabTakeRow>, Task>? progress = null, CancellationToken ct = default);
    Task DiscardPendingAsync();
    void InvalidatePreparation();
    Task InvalidateAsync() { InvalidatePreparation(); return DiscardPendingAsync(); }
    bool IsQuoteFresh(VoiceLabTakeRunQuote quote);
    Task<VoiceLabMonthlyCap?> RefreshMonthlyCapAsync(VoiceLabMonthlyCap? cap, CancellationToken ct = default);
    async Task<decimal?> ReadMonthlySpendAsync(VoiceLabMonthlyCap? fallback, CancellationToken ct = default) =>
        (await RefreshMonthlyCapAsync(fallback ?? new(decimal.MaxValue, 0), ct).ConfigureAwait(false))?.Spent;
    Task<VoiceLabTakeRunResult> ExecuteWithDispatchAsync(VoiceLabTakeRunQuote quote, VoiceLabRunDispatch dispatch,
        Func<IReadOnlyList<VoiceLabTakeRow>, Task>? progress = null, CancellationToken ct = default);
    /// <summary>The guard's free local verdict on each of these phrases before any price (voice-lab.md §6.9, ADR-R41; Mac
    /// <c>VoiceLabTakeRun.screenGuard</c>). A runner without a speaker check leaves every phrase unchecked: the run's own guard decides at
    /// dispatch.</summary>
    Task<IReadOnlyList<VoxClip.Core.Services.VoiceLab.VoiceGuardVerdict>> ScreenGuardAsync(IReadOnlyList<VoiceLabTakeInput> inputs, CancellationToken ct = default) =>
        Task.FromResult<IReadOnlyList<VoxClip.Core.Services.VoiceLab.VoiceGuardVerdict>>(inputs.Select(_ => VoxClip.Core.Services.VoiceLab.VoiceGuardVerdict.Unchecked).ToArray());
}

public enum VoiceLabGenerationAction { Completed, ConfirmationRequired }

public sealed class VoiceLabGenerationSession(IVoiceLabTakeRunner runner)
{
    private sealed record Preparation(long Revision, VoiceLabTakeInput Input, VoiceLabMonthlyCap? Cap, CancellationTokenSource Cancellation);
    private readonly object sync = new();
    private readonly SemaphoreSlim serial = new(1, 1);
    private long revision;
    private bool executing;
    private bool preparing;
    private Guid? continuing;
    private CancellationTokenSource? active;
    private TaskCompletionSource? executionFinished;
    private VoiceLabTakeInput? input;
    private VoiceLabMonthlyCap? cap;
    private VoiceLabTakeRunQuote? quote;
    private VoiceLabCostPresentationResult? cost;
    private Exception? preparationFailure;
    private Guid? selectedTakeId;
    private Guid? auditionedTakeId;
    private IReadOnlyList<VoiceLabTakeRow> rows = Array.Empty<VoiceLabTakeRow>();
    private IReadOnlyList<VoiceLabTakeRow> earlier = Array.Empty<VoiceLabTakeRow>();
    /// <summary>Automatic fixes (voice-lab.md §8.2.2): a new run's takes are listed after the earlier ones, numbered on from
    /// them, so no paid take is replaced. Off, each run replaces the rows, as before.</summary>
    public bool KeepsEarlierTakes { get; set; }
    public Func<CancellationToken, Task<decimal?>>? ReadMonthlyCapAsync { get; set; }
    public Func<string, CancellationToken, Task<bool>>? ConfirmCostAsync { get; set; }
    public VoiceLabTakeRunQuote? PendingQuote { get { lock (sync) { ExpireQuote(); return quote; } } }
    public VoiceLabCostPresentationResult? Cost { get { lock (sync) { ExpireQuote(); return cost; } } }
    public Exception? PreparationFailure { get { lock (sync) return preparationFailure; } }
    public bool IsPreparing { get { lock (sync) return preparing; } }
    public IReadOnlyList<VoiceLabTakeRow> Rows { get { lock (sync) return rows; } }
    public Guid? SelectedTakeId { get { lock (sync) return selectedTakeId; } }
    public Guid? AuditionedTakeId { get { lock (sync) return auditionedTakeId; } }

    public void SelectTake(Guid? id)
    {
        lock (sync)
        {
            RequireRow(id);
            if (rows.Any(row => row.Id == id && row.RequiresJoinAdvisoryAcceptance)) throw new VoiceLabProjectException(VoiceLabProjectErrorCode.QaRejected);
            selectedTakeId = id;
        }
    }
    public void UseTakeAnyway(Guid id, DateTimeOffset acceptedAt)
    {
        lock (sync)
        {
            if (executing) throw new VoiceLabException(VoiceLabErrorKind.InvalidInput);
            var row = rows.FirstOrDefault(row => row.Id == id) ?? throw new VoiceLabException(VoiceLabErrorKind.InvalidInput);
            var accepted = row.AcceptingJoinAdvisory(acceptedAt);
            rows = Array.AsReadOnly(rows.Select(candidate => candidate.Id == id ? accepted : candidate).ToArray());
            selectedTakeId = id;
        }
    }
    public void AuditionTake(Guid? id) { lock (sync) { RequireRow(id); auditionedTakeId = id; } }
    private void RequireRow(Guid? id)
    {
        if (id.HasValue && !rows.Any(row => row.Id == id)) throw new VoiceLabException(VoiceLabErrorKind.InvalidInput);
    }

    public Task<VoiceLabGenerationAction> TryAnotherAsync(CancellationToken ct = default) => ContinueAsync(ct);
    public Task<VoiceLabGenerationAction> GenerateAgainAsync(CancellationToken ct = default) => ContinueAsync(ct);
    public async Task CancelAsync()
    {
        Task? completion;
        lock (sync)
        {
            if (!executing && continuing is null) return;
            Cancel(active);
            completion = executionFinished?.Task;
        }
        if (completion is not null) await completion.ConfigureAwait(false);
    }
    public async Task InvalidateAsync()
    {
        lock (sync)
        {
            revision++;
            runner.InvalidatePreparation();
            Cancel(active);
            quote = null; cost = null; input = null; preparing = false;
            continuing = null;
            rows = Array.Empty<VoiceLabTakeRow>(); earlier = Array.Empty<VoiceLabTakeRow>(); selectedTakeId = null; auditionedTakeId = null;
        }
        await serial.WaitAsync().ConfigureAwait(false);
        try { await runner.InvalidateAsync().ConfigureAwait(false); }
        finally { serial.Release(); }
    }
    public Task<VoiceLabTakeRunQuote> TryAnotherAsync(VoiceLabTakeInput input, VoiceLabMonthlyCap? cap = null, CancellationToken ct = default) => PrepareAsync(input, cap, ct);
    public Task<VoiceLabTakeRunQuote> GenerateAgainAsync(VoiceLabTakeInput input, VoiceLabMonthlyCap? cap = null, CancellationToken ct = default) => PrepareAsync(input, cap, ct);
    public Task<VoiceLabTakeRunQuote> PrepareAsync(VoiceLabTakeInput input, VoiceLabMonthlyCap? cap = null, CancellationToken ct = default)
    {
        lock (sync) if (executing) throw new VoiceLabException(VoiceLabErrorKind.InvalidInput);
        return UpdateInputsAsync(input, cap, ct);
    }

    public Task<VoiceLabTakeRunQuote> UpdateInputsAsync(VoiceLabTakeInput input, VoiceLabMonthlyCap? cap = null, CancellationToken ct = default)
    {
        var snapshot = input.Snapshot();
        Preparation request;
        CancellationTokenSource? retired;
        lock (sync)
        {
            retired = active;
            request = BeginPreparation(snapshot, cap, ct);
        }
        Cancel(retired);
        return PrepareCurrentAsync(request);
    }

    private Preparation BeginPreparation(VoiceLabTakeInput snapshot, VoiceLabMonthlyCap? monthlyCap, CancellationToken ct)
    {
        runner.InvalidatePreparation();
        continuing = null;
        quote = null; cost = null; preparationFailure = null; preparing = true;
        input = snapshot; cap = monthlyCap;
        active = CancellationTokenSource.CreateLinkedTokenSource(ct);
        return new(++revision, snapshot, monthlyCap, active);
    }
    private async Task<VoiceLabTakeRunQuote> PrepareCurrentAsync(Preparation request)
    {
        var entered = false;
        try
        {
            await serial.WaitAsync(request.Cancellation.Token).ConfigureAwait(false);
            entered = true;
            await runner.DiscardPendingAsync().ConfigureAwait(false);
            if (!request.Input.ProviderConsent) throw new VoiceLabException(VoiceLabErrorKind.ConsentRequired);
            var monthlyCap = await CurrentCapAsync(request.Cancellation.Token).ConfigureAwait(false);
            var prepared = await runner.PrepareAsync(request.Input, request.Cancellation.Token).ConfigureAwait(false);
            lock (sync)
            {
                request.Cancellation.Token.ThrowIfCancellationRequested();
                if (revision != request.Revision) throw new OperationCanceledException(request.Cancellation.Token);
                var indices = prepared.Takes.Count == 1 && prepared.Takes[0].AdoptedAsset is not null ? new[] { 0 } : new[] { 0, 1, 2 };
                if (!prepared.Takes.Select(take => take.Index).SequenceEqual(indices) || !runner.IsQuoteFresh(prepared))
                    throw new VoiceLabException(VoiceLabErrorKind.InvalidInput);
                quote = prepared;
                cost = VoiceLabCostPresentation.Kind(prepared.Estimate, false, "ElevenLabs", monthlyCap);
            }
            return prepared;
        }
        catch (Exception error)
        {
            if (entered) await runner.DiscardPendingAsync().ConfigureAwait(false);
            lock (sync) if (revision == request.Revision) { quote = null; cost = null; preparationFailure = error; }
            throw;
        }
        finally
        {
            lock (sync) if (revision == request.Revision) { preparing = false; if (ReferenceEquals(active, request.Cancellation)) active = null; }
            if (entered) serial.Release();
            request.Cancellation.Dispose();
        }
    }

    public async Task<VoiceLabGenerationAction> ContinueAsync(CancellationToken ct = default)
    {
        VoiceLabTakeRunQuote prepared;
        var owner = Guid.NewGuid();
        CancellationTokenSource cancellation;
        var finished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (sync)
        {
            prepared = RequireQuote();
            continuing = owner;
            active = cancellation = CancellationTokenSource.CreateLinkedTokenSource(ct);
            executionFinished = finished;
        }
        try
        {
            var decision = await CurrentDecisionAsync(prepared, cancellation.Token).ConfigureAwait(false);
            Task<VoiceLabTakeRunResult?> execution;
            lock (sync)
            {
                cancellation.Token.ThrowIfCancellationRequested();
                if (continuing != owner || !ReferenceEquals(quote, prepared)) throw new VoiceLabException(VoiceLabErrorKind.ConsentRequired);
                continuing = null;
                _ = RequireQuote();
                cost = decision;
                if (decision.Kind == VoiceLabCostPresentationKind.Confirm) return VoiceLabGenerationAction.ConfirmationRequired;
                execution = ApproveAsync(prepared, true, cancellation.Token);
            }
            await execution.ConfigureAwait(false);
            lock (sync) return ReferenceEquals(quote, prepared) ? VoiceLabGenerationAction.ConfirmationRequired : VoiceLabGenerationAction.Completed;
        }
        finally
        {
            lock (sync)
            {
                if (continuing == owner) continuing = null;
                if (ReferenceEquals(active, cancellation)) active = null;
            }
            cancellation.Dispose();
            finished.TrySetResult();
        }
    }

    private async Task<VoiceLabMonthlyCap?> CurrentCapAsync(CancellationToken ct)
    {
        VoiceLabMonthlyCap? fallback;
        lock (sync) fallback = cap;
        var spent = await runner.ReadMonthlySpendAsync(fallback, ct).ConfigureAwait(false);
        decimal? limit;
        if (ReadMonthlyCapAsync is { } read) limit = await read(ct).ConfigureAwait(false);
        else { lock (sync) limit = cap?.Limit; }
        ct.ThrowIfCancellationRequested();
        if (limit is null) return null;
        if (spent is null || limit < 0) throw new VoiceLabException(VoiceLabErrorKind.ConsentRequired);
        return new(limit.Value, spent.Value);
    }
    private async Task<VoiceLabCostPresentationResult> CurrentDecisionAsync(VoiceLabTakeRunQuote expected, CancellationToken ct)
    {
        var current = await CurrentCapAsync(ct).ConfigureAwait(false);
        ct.ThrowIfCancellationRequested();
        return VoiceLabCostPresentation.Kind(expected.Estimate, false, "ElevenLabs", current);
    }

    public async Task<VoiceLabTakeRunResult?> ApproveAsync(VoiceLabTakeRunQuote expected, bool approved, CancellationToken ct = default)
    {
        VoiceLabTakeInput snapshot;
        VoiceLabMonthlyCap? monthlyCap;
        long version;
        CancellationTokenSource cancellation;
        Task lease;
        TaskCompletionSource finished;
        VoiceLabCostPresentationResult? approvedCost;
        lock (sync)
        {
            if (!ReferenceEquals(RequireQuote(), expected)) throw new VoiceLabException(VoiceLabErrorKind.ConsentRequired);
            if (!approved) return null;
            approvedCost = cost;
            snapshot = input!; monthlyCap = cap; version = revision;
            quote = null; cost = null; executing = true;
            executionFinished = finished = new(TaskCreationOptions.RunContinuationsAsynchronously);
            cancellation = CancellationTokenSource.CreateLinkedTokenSource(ct);
            active = cancellation;
            lease = serial.WaitAsync();
        }
        var entered = false;
        var retain = false;
        var started = false;
        try
        {
            await lease.ConfigureAwait(false);
            entered = true;
            lock (sync)
            {
                cancellation.Token.ThrowIfCancellationRequested();
                if (revision != version || !runner.IsQuoteFresh(expected)) throw new VoiceLabException(VoiceLabErrorKind.ConsentRequired);
            }
            void Validate()
            {
                cancellation.Token.ThrowIfCancellationRequested();
                if (revision != version || !snapshot.ProviderConsent || !started && !runner.IsQuoteFresh(expected))
                    throw new VoiceLabException(VoiceLabErrorKind.ConsentRequired);
            }
            var dispatch = new VoiceLabRunDispatch(async (_, token) =>
            {
                while (true)
                {
                    var decision = await CurrentDecisionAsync(expected, token).ConfigureAwait(false);
                    lock (sync) { Validate(); cost = decision; }
                    if (decision.Kind != VoiceLabCostPresentationKind.Confirm || decision == approvedCost) return;
                    if (ConfirmCostAsync is not { } confirm || !await confirm(decision.Text, token).ConfigureAwait(false))
                        throw new VoiceLabConfirmationRequiredException(decision);
                    lock (sync) { Validate(); approvedCost = decision; }
                }
            }, action =>
            {
                lock (sync)
                {
                    Validate(); action();
                    if (!started)
                    {
                        earlier = KeepsEarlierTakes ? rows : Array.Empty<VoiceLabTakeRow>();
                        rows = earlier;
                        if (earlier.Count == 0) selectedTakeId = null;
                        auditionedTakeId = null;
                    }
                    started = true;
                }
            });
            await dispatch.AuthorizeAsync(expected.Takes[0].Synthesis.Review.RequestId, cancellation.Token).ConfigureAwait(false);
            var result = await runner.ExecuteWithDispatchAsync(expected, dispatch, progress =>
            {
                lock (sync)
                {
                    if (revision != version) return Task.CompletedTask;
                    UpdateRows(progress);
                    if (rows.Count == 0) { selectedTakeId = null; auditionedTakeId = null; }
                }
                return Task.CompletedTask;
            }, cancellation.Token).ConfigureAwait(false);
            lock (sync) if (started && revision == version) UpdateRows(result.Rows);
            return result;
        }
        catch (VoiceLabConfirmationRequiredException error)
        {
            lock (sync)
            {
                if (!started && revision == version && runner.IsQuoteFresh(expected))
                { retain = true; quote = expected; cost = error.Decision; }
            }
            if (!retain) throw;
            return null;
        }
        finally
        {
            try
            {
                if (entered && !retain) await runner.DiscardPendingAsync().ConfigureAwait(false);
                Preparation? next = null;
                lock (sync)
                {
                    executing = false;
                    if (ReferenceEquals(active, cancellation)) active = null;
                    if (!retain && revision == version)
                        next = BeginPreparation(snapshot with { Seed = started ? unchecked(snapshot.Seed + 3) : snapshot.Seed }, monthlyCap, CancellationToken.None);
                }
                if (entered) serial.Release();
                cancellation.Dispose();
                if (next is not null)
                {
                    try { await PrepareCurrentAsync(next).ConfigureAwait(false); }
                    catch (Exception) { }
                }
            }
            finally { finished.TrySetResult(); }
        }
    }

    private void UpdateRows(IReadOnlyList<VoiceLabTakeRow> updated)
    {
        var offset = earlier.Count;
        rows = Array.AsReadOnly(earlier.Concat(updated.Where(row => earlier.All(kept => kept.Id != row.Id))
            .Select(row => offset == 0 ? row : row with { Index = offset + row.Index }).Select(row =>
        {
            var prior = rows.FirstOrDefault(candidate => candidate.Id == row.Id);
            var accepted = row.Selectable && row.HasJoinAdvisory && prior is { RequiresJoinAdvisoryAcceptance: false, AcceptedJoinAdvisory: { } acceptance } &&
                acceptance.Seams.SequenceEqual(row.Qa!.JoinSeams) ? acceptance : null;
            return row with { AcceptedJoinAdvisory = accepted };
        })).ToArray());
        if (selectedTakeId is { } selected && !rows.Any(row => row.Id == selected && row.Selectable && !row.RequiresJoinAdvisoryAcceptance)) selectedTakeId = null;
    }

    /// <summary>ADR-R37: the approved run's pooled voice check settles its waiting short takes in place, keeping their numbers
    /// and order. A selection the check fails is cleared. Returns whether any row changed.</summary>
    public bool ApplyVoiceChecks(IReadOnlyDictionary<Guid, VoiceLabTakeRow> checkedRows)
    {
        lock (sync)
        {
            if (!rows.Any(row => checkedRows.ContainsKey(row.Id))) return false;
            VoiceLabTakeRow Checked(VoiceLabTakeRow row) => checkedRows.TryGetValue(row.Id, out var update)
                ? update with { Index = row.Index, AcceptedJoinAdvisory = row.AcceptedJoinAdvisory } : row;
            rows = Array.AsReadOnly(rows.Select(Checked).ToArray());
            earlier = Array.AsReadOnly(earlier.Select(Checked).ToArray());
            if (selectedTakeId is { } selected && !rows.Any(row => row.Id == selected && row.Selectable && !row.RequiresJoinAdvisoryAcceptance)) selectedTakeId = null;
            return true;
        }
    }

    private VoiceLabTakeRunQuote RequireQuote()
    {
        ExpireQuote();
        if (executing || preparing || continuing is not null || quote is null) throw new VoiceLabException(VoiceLabErrorKind.ConsentRequired);
        return quote;
    }
    private void ExpireQuote()
    {
        if (quote is not null && !runner.IsQuoteFresh(quote)) { quote = null; cost = null; }
    }
    private static void Cancel(CancellationTokenSource? source)
    {
        try { source?.Cancel(); }
        catch (ObjectDisposedException) { }
    }
}
