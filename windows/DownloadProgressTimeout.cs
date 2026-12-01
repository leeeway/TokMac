using System;
using System.Threading;
using System.Threading.Tasks;

namespace TokMac;

internal sealed class DownloadProgressTimeout(TimeSpan timeout, TimeProvider clock)
{
    private long lastProgress = clock.GetTimestamp();
    private long receivedBytes;

    internal TimeSpan Remaining => timeout - clock.GetElapsedTime(lastProgress);

    internal void RecordBytes(long bytes)
    {
        if (bytes <= receivedBytes) return;
        receivedBytes = bytes;
        lastProgress = clock.GetTimestamp();
    }

    internal async Task WaitAsync(Task completion, CancellationToken token)
    {
        while (!completion.IsCompleted)
        {
            token.ThrowIfCancellationRequested();
            var remaining = Remaining;
            if (remaining <= TimeSpan.Zero)
                throw new TimeoutException("连续 30 秒没有收到视频数据，请重试");
            try
            {
                await completion.WaitAsync(remaining, clock, token);
            }
            catch (TimeoutException)
            {
                // Byte events can extend the deadline while we await the native completion.
            }
        }
        await completion;
    }
}
