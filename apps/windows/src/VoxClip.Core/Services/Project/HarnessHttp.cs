using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

namespace VoxClip.Core.Services.Project;

internal sealed record HarnessConnection(Uri Url, string Secret)
{
    internal JsonObject Config => new() { ["mcpServers"] = new JsonObject { ["voxclip"] = new JsonObject
        { ["type"] = "http", ["url"] = Url.AbsoluteUri, ["headers"] = new JsonObject { ["Authorization"] = $"Bearer {Secret}" } } } };
}

internal sealed class HarnessHttp : IDisposable
{
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly CancellationTokenSource lifetime = new();
    private readonly SemaphoreSlim capacity = new(16);
    private readonly Task accept;
    private readonly HarnessRpc rpc;
    private int stopped;
    internal Uri Url { get; }
    internal string Secret { get; } = RandomNumberGenerator.GetHexString(64);
    internal HarnessConnection Connection => new(Url, Secret);

    internal HarnessHttp(HarnessRpc rpc)
    {
        this.rpc = rpc;
        listener.Start(16);
        Url = new($"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}/mcp");
        accept = AcceptAsync(lifetime.Token);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref stopped, 1) != 0) return;
        lifetime.Cancel();
        listener.Stop();
        _ = accept.ContinueWith(_ => lifetime.Dispose(), TaskScheduler.Default);
    }

    private async Task AcceptAsync(CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested)
            {
                var client = await listener.AcceptTcpClientAsync(ct).ConfigureAwait(false);
                if (!capacity.Wait(0)) { client.Dispose(); continue; }
                _ = ServeAsync(client, ct);
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (SocketException) when (ct.IsCancellationRequested) { }
        catch (ObjectDisposedException) when (ct.IsCancellationRequested) { }
    }

    private async Task ServeAsync(TcpClient client, CancellationToken ct)
    {
        using (client)
        {
            try
            {
                using var stream = client.GetStream();
                var (status, body) = await RespondAsync(stream, ct).ConfigureAwait(false);
                var header = Encoding.ASCII.GetBytes($"HTTP/1.1 {status}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {body.Length}\r\n\r\n");
                await stream.WriteAsync(header, ct).ConfigureAwait(false);
                if (body.Length > 0) await stream.WriteAsync(body, ct).ConfigureAwait(false);
            }
            catch (Exception error) when (error is IOException or SocketException or OperationCanceledException or ObjectDisposedException) { }
            finally { capacity.Release(); }
        }
    }

    private async Task<(string Status, byte[] Body)> RespondAsync(NetworkStream stream, CancellationToken ct)
    {
        const int maxHeader = 16_384;
        var buffer = new byte[maxHeader + 4];
        var count = 0;
        int boundary;
        while ((boundary = buffer.AsSpan(0, count).IndexOf("\r\n\r\n"u8)) < 0)
        {
            if (count == buffer.Length) return ("431 Request Header Fields Too Large", []);
            var read = await stream.ReadAsync(buffer.AsMemory(count), ct).ConfigureAwait(false);
            if (read == 0) return ("400 Bad Request", []);
            count += read;
        }
        var lines = Encoding.UTF8.GetString(buffer, 0, boundary).Split("\r\n");
        var fields = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var line in lines.Skip(1))
        {
            var colon = line.IndexOf(':');
            if (colon < 1 || !fields.TryAdd(line[..colon], line[(colon + 1)..].Trim())) return ("400 Bad Request", []);
        }
        if (fields.GetValueOrDefault("Host") != Url.Authority || fields.ContainsKey("Origin")) return ("403 Forbidden", []);
        if (fields.GetValueOrDefault("Authorization") != $"Bearer {Secret}") return ("401 Unauthorized", []);
        var request = lines[0].Split(' ');
        if (request.Length != 3 || request[2] != "HTTP/1.1") return ("400 Bad Request", []);
        if (request[1] != "/mcp") return ("404 Not Found", []);
        if (request[0] != "POST") return ("405 Method Not Allowed", []);
        if (!string.Equals(fields.GetValueOrDefault("Content-Type")?.Split(';')[0], "application/json", StringComparison.OrdinalIgnoreCase)
            || fields.ContainsKey("Transfer-Encoding") || !int.TryParse(fields.GetValueOrDefault("Content-Length"), out var length)
            || length is < 1 or > HarnessProposal.MaximumBytes) return ("400 Bad Request", []);
        var initial = count - (boundary + 4);
        if (initial > length) return ("400 Bad Request", []);
        var body = new byte[length];
        buffer.AsSpan(boundary + 4, initial).CopyTo(body);
        await stream.ReadExactlyAsync(body.AsMemory(initial), ct).ConfigureAwait(false);
        ct.ThrowIfCancellationRequested();
        var reply = await rpc.ReceiveAsync(body, ct).ConfigureAwait(false);
        return reply is null ? ("202 Accepted", []) : ("200 OK", Encoding.UTF8.GetBytes(reply.ToJsonString()));
    }
}
