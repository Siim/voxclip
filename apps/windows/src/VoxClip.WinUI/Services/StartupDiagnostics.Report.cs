namespace VoxClip.App.Services;

internal static partial class StartupDiagnostics
{
    internal static void Write(StartupCheck check, string reportPath, Action<string> logFailure, Action<int>? retryDelay = null)
    {
        retryDelay ??= Thread.Sleep;
        for (var retries = 0; ; retries++)
        {
            try
            {
                check.Save(reportPath);
                return;
            }
            catch (Exception exception) when (retries < 5 && exception is IOException or UnauthorizedAccessException)
            {
                retryDelay(100);
            }
            catch (Exception exception)
            {
                logFailure($"self-check report unavailable type={exception.GetType().Name}");
                return;
            }
        }
    }
}
