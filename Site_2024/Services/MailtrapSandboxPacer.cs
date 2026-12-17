using System;
using System.Diagnostics;
using System.Threading;

namespace Site_2024.Web.Api.Services
{
    // Mailtrap Email Testing may allow only one message per second.
    // Scoped email services share this process-wide gate; real SMTP bypasses it.
    public static class MailtrapSandboxPacer
    {
        private static readonly object Gate = new();
        private static readonly TimeSpan Interval = TimeSpan.FromSeconds(2);
        private static long? lastCompleted;

        public static bool IsSandbox(string? host) =>
            string.Equals(host?.Trim(), "sandbox.smtp.mailtrap.io", StringComparison.OrdinalIgnoreCase);

        public static void Send(string? host, Action send)
        {
            if (!IsSandbox(host))
            {
                send();
                return;
            }

            lock (Gate)
            {
                if (lastCompleted.HasValue)
                {
                    var remaining = Interval - Stopwatch.GetElapsedTime(lastCompleted.Value);
                    while (remaining > TimeSpan.Zero)
                    {
                        Thread.Sleep((int)Math.Ceiling(remaining.TotalMilliseconds));
                        remaining = Interval - Stopwatch.GetElapsedTime(lastCompleted.Value);
                    }
                }

                try
                {
                    send();
                }
                finally
                {
                    // Pace attempts, even when SMTP rejects a message. Do not retry
                    // an ambiguous delivery or suppress the original exception.
                    lastCompleted = Stopwatch.GetTimestamp();
                }
            }
        }
    }
}
