using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Options;
using Site_2024.Web.Api.Models;
using Site_2024.Web.Api.Services;
using System.Text;
using System.Text.Json;

namespace Site_2024.Web.Api.Controllers;

[ApiController]
[Authorize(Policy = "PartsDelete")]
[Route("api/shippingpolicies/markets-preflight")]
public sealed class ShopifyMarketsPreflightController : ControllerBase
{
    private const string DevShop = "gr-sons-shipping-dev.myshopify.com";
    private readonly ShopifySettings settings;
    private readonly IShopifyTokenService token;
    private readonly IHttpClientFactory factory;
    private readonly ILogger<ShopifyMarketsPreflightController> logger;

    public ShopifyMarketsPreflightController(IOptions<ShopifySettings> settings,
        IShopifyTokenService token, IHttpClientFactory factory,
        ILogger<ShopifyMarketsPreflightController> logger)
    {
        this.settings = settings.Value;
        this.token = token;
        this.factory = factory;
        this.logger = logger;
    }

    private bool IsDev => string.Equals(settings.ShopDomain?.Trim(), DevShop, StringComparison.OrdinalIgnoreCase);

    private async Task<JsonElement> ReadAsync(string accessToken, string query, object variables, CancellationToken ct)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, $"https://{DevShop}/admin/api/2026-07/graphql.json");
        request.Headers.Add("X-Shopify-Access-Token", accessToken);
        request.Content = new StringContent(JsonSerializer.Serialize(new { query, variables }), Encoding.UTF8, "application/json");
        using var client = factory.CreateClient();
        using var response = await client.SendAsync(request, ct);
        response.EnsureSuccessStatusCode();
        await using var stream = await response.Content.ReadAsStreamAsync(ct);
        using var doc = await JsonDocument.ParseAsync(stream, cancellationToken: ct);
        if (doc.RootElement.TryGetProperty("errors", out _))
            throw new InvalidOperationException("Shopify rejected the read-only GraphQL query.");
        return doc.RootElement.GetProperty("data").Clone();
    }

    private async Task<(string AccessToken, JsonElement Identity)> VerifyAsync(CancellationToken ct)
    {
        var accessToken = await token.GetAccessTokenAsync();
        var identity = await ReadAsync(accessToken, "query { shop { myshopifyDomain features { marketDrivenShipping } } currentAppInstallation { accessScopes { handle } } }", new { }, ct);
        var actual = identity.GetProperty("shop").GetProperty("myshopifyDomain").GetString();
        if (!string.Equals(actual, DevShop, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Unexpected Shopify store.");
        return (accessToken, identity);
    }

    [HttpGet]
    public async Task<IActionResult> Get([FromQuery] string? after, CancellationToken ct)
    {
        if (!IsDev) return Conflict(new { errors = new[] { "This preflight is restricted to the isolated Shopify DEV store." } });
        try
        {
            var (accessToken, identity) = await VerifyAsync(ct);
            var scopes = identity.GetProperty("currentAppInstallation").GetProperty("accessScopes")
                .EnumerateArray().Select(s => s.GetProperty("handle").GetString()).ToArray();
            bool readMarkets = scopes.Contains("read_markets");
            bool writeMarkets = scopes.Contains("write_markets");
            bool marketDrivenShipping = identity.GetProperty("shop").GetProperty("features").GetProperty("marketDrivenShipping").GetBoolean();
            JsonElement? markets = null;
            if (readMarkets && marketDrivenShipping)
            {
                var data = await ReadAsync(accessToken, @"query($after: String) {
                  markets(first: 20, after: $after) {
                    pageInfo { hasNextPage endCursor }
                    nodes { id name handle status type delivery { shipping { isEnabled optionDefinitionsCount { count } } } }
                  }
                }", new { after }, ct);
                markets = data.GetProperty("markets");
            }
            return Ok(new { readOnly = true, shop = DevShop, readMarkets, writeMarkets, marketDrivenShipping, markets });
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception ex)
        {
            logger.LogWarning("Markets preflight failed: {FailureType}", ex.GetType().Name);
            return StatusCode(502, new { errors = new[] { "Markets preflight failed. Verify DEV app permissions and API version." } });
        }
    }

    [HttpGet("rates")]
    public async Task<IActionResult> Rates([FromQuery] string marketId, [FromQuery] string? after, CancellationToken ct)
    {
        if (!IsDev) return Conflict(new { errors = new[] { "This preflight is restricted to the isolated Shopify DEV store." } });
        const string prefix = "gid://shopify/Market/";
        if (string.IsNullOrEmpty(marketId) || !marketId.StartsWith(prefix, StringComparison.Ordinal) ||
            !long.TryParse(marketId[prefix.Length..], out var id) || id <= 0)
            return BadRequest(new { errors = new[] { "A valid Shopify market GID is required." } });
        try
        {
            var (accessToken, identity) = await VerifyAsync(ct);
            var data = await ReadAsync(accessToken, @"query($id: ID!, $after: String) {
              market(id: $id) { id name status delivery { shipping {
                isEnabled
                optionDefinitions(first: 4, after: $after) {
                  pageInfo { hasNextPage endCursor }
                  nodes { __typename id currency isActive description freeDeliveryMinimumValue { amount currencyCode }
                    ... on DeliveryFlatRateOptionDefinition {
                      name
                      rateGroups(first: 5) {
                        pageInfo { hasNextPage endCursor }
                        nodes { id conditions {
                          collections(first: 5) { nodes { id title } pageInfo { hasNextPage endCursor } }
                          originLocations(first: 5) { nodes { id name } pageInfo { hasNextPage endCursor } }
                        } rate { price { amount currencyCode } transitTimeMinSeconds transitTimeMaxSeconds } }
                      }
                    }
                  }
                }
              } } }
            }", new { id = marketId, after }, ct);
            return Ok(new { readOnly = true, shop = DevShop, market = data.GetProperty("market") });
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception ex)
        {
            logger.LogWarning("Markets rate inspection failed: {FailureType}", ex.GetType().Name);
            return StatusCode(502, new { errors = new[] { "Could not read the selected market's shipping settings." } });
        }
    }
}
