using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using Site_2024.Web.Api.Controllers;
using Site_2024.Web.Api.Models;
using Site_2024.Web.Api.Requests;
using Site_2024.Web.Api.Services;

static void Check(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}
static int Status(ContactApiController controller, ContactEmailRequest request) =>
    ((ObjectResult)controller.Send(request).Result!).StatusCode ?? 200;

await using var smtp = new LocalSmtp();
var settings = new ContactEmailSettings {
    SmtpHost = "127.0.0.1", SmtpPort = smtp.Port, SmtpUsername = "local-test",
    SmtpPassword = "local-test", EnableSsl = false,
    FromEmail = "sender@example.invalid", SalesEmail = "sales@example.invalid",
    GeneralEmail = "general@example.invalid", PartsEmail = "parts@example.invalid",
    SiteBaseUrl = "https://dev.example.invalid"
};
var email = new SmtpEmailService(Options.Create(settings), null!);
var parts = DispatchProxy.Create<IPartService, PartLookup>();
var lookup = (PartLookup)(object)parts;
lookup.Part = new Part { Id = 42, Name = "Test part", Price = 100m, Quantity = 1,
    Available = new Available { Status = "Available" } };
var log = new DeliveryLog();
var controller = new ContactApiController(email, log, parts, NullLogger<ContactApiController>.Instance);

ContactEmailRequest Offer(decimal? amount = 75.25m) => new() {
    ClientSubmissionId = Guid.NewGuid(), InquiryType = " Offer ", Name = "Test buyer",
    Email = "buyer@example.invalid", Phone = "", Subject = "Private offer: Test part",
    Message = "Please consider my private offer.", PartId = 42, OfferAmount = amount
};
Check(email.GetContactRecipientEmail("offer") == settings.SalesEmail, "Offer must route to sales");
Check(Status(controller, Offer(null)) == 400, "Missing amount must fail");
Check(Status(controller, Offer(0)) == 400, "Zero amount must fail");
Check(Status(controller, Offer(-1)) == 400, "Negative amount must fail");
Check(Status(controller, Offer(1.001m)) == 400, "Fractional cents must fail");
Check(Status(controller, Offer(1000000000m)) == 400, "Above maximum must fail");
var wrongType = Offer(); wrongType.InquiryType = "parts";
Check(Status(controller, wrongType) == 400, "Non-offer with amount must fail");
var noPart = Offer(); noPart.PartId = null;
Check(Status(controller, noPart) == 400, "Missing listing must fail");
var missing = Offer(); missing.PartId = 999;
Check(Status(controller, missing) == 404, "Unknown listing must fail");
lookup.Part.Quantity = 0;
Check(Status(controller, Offer()) == 400, "Out-of-stock listing must fail");
lookup.Part.Quantity = 1;
lookup.Part.Available.Status = "Unavailable";
Check(Status(controller, Offer()) == 400, "Unavailable listing must fail");
lookup.Part.Available.Status = "Available";
Check(log.Sent.Count == 0, "Invalid submissions must not send email");
var valid = Offer();
Check(Status(controller, valid) == 200, "Valid offer failed");
Check(Status(controller, valid) == 200, "Duplicate submission failed");
Check(log.Sent.Count == 2, "Exactly two delivery log keys must be sent");
var messages = smtp.Messages.ToArray();
Check(messages.Length == 2, "Exactly two SMTP messages expected");
var sales = messages.Single(m => m.Recipient.Contains("sales@example.invalid"));
var customer = messages.Single(m => m.Recipient.Contains("buyer@example.invalid"));
Check(sales.Body.Contains("Listed unit price: USD 100.00") && sales.Body.Contains("Customer offer (one unit): USD 75.25"), "Sales email must include authoritative price and offer");
Check(sales.Body.Contains("https://dev.example.invalid/admin/part/42") && sales.Body.Contains("https://dev.example.invalid/browse/part/42"), "Sales listing links missing");
Check(customer.Body.Contains("Your offer (one unit): USD 75.25") && customer.Body.Contains("not an accepted sale or reservation"), "Customer confirmation terms missing");
Check(lookup.Part.Price == 100m && lookup.Part.Quantity == 1, "An offer must not change price or reserve stock");
Console.WriteLine("PASS: Offer validation, sales routing, both SMTP deliveries, authoritative price, links, duplicate suppression, and unchanged inventory. Loopback only; no real email sent.");

Check(MailtrapSandboxPacer.IsSandbox(" SANDBOX.SMTP.MAILTRAP.IO "), "Sandbox host should be recognized");
Check(!MailtrapSandboxPacer.IsSandbox("smtp.gmail.com") && !MailtrapSandboxPacer.IsSandbox("live.smtp.mailtrap.io") &&
    !MailtrapSandboxPacer.IsSandbox("127.0.0.1"), "Only sandbox SMTP should be paced");
long firstCompleted = 0;
MailtrapSandboxPacer.Send("sandbox.smtp.mailtrap.io", () => firstCompleted = System.Diagnostics.Stopwatch.GetTimestamp());
long nextStarted = 0;
MailtrapSandboxPacer.Send("sandbox.smtp.mailtrap.io", () => nextStarted = System.Diagnostics.Stopwatch.GetTimestamp());
Check(System.Diagnostics.Stopwatch.GetElapsedTime(firstCompleted, nextStarted) >= TimeSpan.FromSeconds(2), "Sandbox attempts must be spaced by at least two seconds");
bool productionCalled = false;
MailtrapSandboxPacer.Send("smtp.gmail.com", () => productionCalled = true);
Check(productionCalled, "Production SMTP must still execute");
Console.WriteLine("PASS: Sandbox-only SMTP pacing; live SMTP bypass.");

public class PartLookup : DispatchProxy
{
    public Part Part { get; set; } = null!;
    protected override object? Invoke(MethodInfo? targetMethod, object?[]? args) =>
        targetMethod?.Name == nameof(IPartService.GetPartByIdCustomer)
            ? ((int)args![0]! == Part.Id ? Part : null)
            : throw new InvalidOperationException("Unexpected part operation: " + targetMethod?.Name);
}

public sealed class DeliveryLog : IEmailDeliveryLogService
{
    public HashSet<string> Sent { get; } = new();
    private readonly HashSet<string> started = new();
    public bool TryBegin(string key, string messageType, string entityType, int? entityId, string recipient) => started.Add(key);
    public void MarkSent(string key) => Sent.Add(key);
    public void MarkFailed(string key, string error) => throw new Exception("Unexpected mail failure: " + error);
}

// Minimal SMTP sink, bound only to localhost. It never relays messages.
public sealed class LocalSmtp : IAsyncDisposable
{
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly CancellationTokenSource cancellation = new();
    private readonly Task server;
    public System.Collections.Concurrent.ConcurrentQueue<(string Recipient, string Body)> Messages { get; } = new();
    public int Port => ((IPEndPoint)listener.LocalEndpoint).Port;
    public LocalSmtp()
    {
        listener.Start();
        server = Task.Run(Run);
    }
    private async Task Run()
    {
        try {
            while (!cancellation.IsCancellationRequested)
            {
                using var client = await listener.AcceptTcpClientAsync(cancellation.Token);
                using var stream = client.GetStream();
                using var reader = new StreamReader(stream, Encoding.ASCII);
                using var writer = new StreamWriter(stream, Encoding.ASCII) { NewLine = "\r\n", AutoFlush = true };
                await writer.WriteLineAsync("220 loopback ESMTP");
                string recipient = "";
                while (await reader.ReadLineAsync(cancellation.Token) is string line)
                {
                    if (line.StartsWith("EHLO", StringComparison.OrdinalIgnoreCase) || line.StartsWith("HELO", StringComparison.OrdinalIgnoreCase))
                        await writer.WriteLineAsync("250 localhost");
                    else if (line.StartsWith("MAIL FROM", StringComparison.OrdinalIgnoreCase))
                        await writer.WriteLineAsync("250 OK");
                    else if (line.StartsWith("RCPT TO", StringComparison.OrdinalIgnoreCase))
                    { recipient = line; await writer.WriteLineAsync("250 OK"); }
                    else if (line.Equals("DATA", StringComparison.OrdinalIgnoreCase))
                    {
                        await writer.WriteLineAsync("354 End with dot");
                        var data = new StringBuilder();
                        while (await reader.ReadLineAsync(cancellation.Token) is string part && part != ".")
                            data.AppendLine(part.StartsWith("..") ? part[1..] : part);
                        Messages.Enqueue((recipient, Decode(data.ToString())));
                        await writer.WriteLineAsync("250 Accepted");
                    }
                    else if (line.Equals("QUIT", StringComparison.OrdinalIgnoreCase))
                    { await writer.WriteLineAsync("221 Bye"); break; }
                    else await writer.WriteLineAsync("250 OK");
                }
            }
        } catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
          catch (SocketException) when (cancellation.IsCancellationRequested) { }
    }
    private static string Decode(string message)
    {
        var split = message.Replace("\r\n", "\n").Split(new[] {"\n\n"}, 2, StringSplitOptions.None);
        if (split.Length != 2) return message;
        if (split[0].Contains("Content-Transfer-Encoding: base64", StringComparison.OrdinalIgnoreCase))
            return Encoding.UTF8.GetString(Convert.FromBase64String(split[1]));
        if (split[0].Contains("Content-Transfer-Encoding: quoted-printable", StringComparison.OrdinalIgnoreCase))
            return Regex.Replace(split[1].Replace("=\n", ""), "=([0-9A-Fa-f]{2})",
                m => ((char)Convert.ToInt32(m.Groups[1].Value, 16)).ToString());
        return split[1];
    }
    public async ValueTask DisposeAsync()
    {
        cancellation.Cancel();
        listener.Stop();
        await server;
        cancellation.Dispose();
    }
}
