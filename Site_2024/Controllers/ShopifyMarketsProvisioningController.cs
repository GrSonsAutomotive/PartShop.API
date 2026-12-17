using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Options;
using Site_2024.Web.Api.Interfaces;
using Site_2024.Web.Api.Models;
using Site_2024.Web.Api.Services;
using System.Data;
using System.Data.SqlClient;
using System.Text;
using System.Text.Json;

namespace Site_2024.Web.Api.Controllers;

[ApiController]
[Authorize(Policy = "PartsDelete")]
[Route("api/shippingpolicies/markets-provisioning")]
public sealed class ShopifyMarketsProvisioningController : ControllerBase
{
    private const string DevShop = "gr-sons-shipping-dev.myshopify.com";
    private readonly ShopifySettings settings;
    private readonly IDataProvider data;
    private readonly IShopifyTokenService token;
    private readonly IShopifyAdminService admin;
    private readonly IHttpClientFactory factory;
    private readonly ILogger<ShopifyMarketsProvisioningController> logger;

    public ShopifyMarketsProvisioningController(IOptions<ShopifySettings> settings, IDataProvider data,
        IShopifyTokenService token, IShopifyAdminService admin, IHttpClientFactory factory,
        ILogger<ShopifyMarketsProvisioningController> logger)
    {
        this.settings = settings.Value; this.data = data; this.token = token;
        this.admin = admin; this.factory = factory; this.logger = logger;
    }

    private bool IsDev => string.Equals(settings.ShopDomain?.Trim(), DevShop, StringComparison.OrdinalIgnoreCase);
    private static object Error(string message) => new { errors = new[] { message } };

    [HttpGet]
    public IActionResult List()
    {
        if (!IsDev) return Conflict(Error("DEV store only."));
        var rows = new List<object>();
        data.ExecuteCmd("dbo.ShippingPolicyMarkets_List", null, (r, _) => rows.Add(new {
            id = r.GetInt32(0), name = r.GetString(1), isActive = r.GetBoolean(2), stage = r.GetString(3),
            collectionGid = r.IsDBNull(4) ? null : r.GetString(4), updatedUtc = r.GetDateTime(5)
        }));
        return Ok(new { item = rows });
    }

    private async Task<JsonElement> Graph(string accessToken, string query, object variables, CancellationToken ct)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, $"https://{DevShop}/admin/api/2026-07/graphql.json");
        request.Headers.Add("X-Shopify-Access-Token", accessToken);
        request.Content = new StringContent(JsonSerializer.Serialize(new { query, variables }), Encoding.UTF8, "application/json");
        using var client = factory.CreateClient();
        using var reply = await client.SendAsync(request, ct);
        reply.EnsureSuccessStatusCode();
        await using var stream = await reply.Content.ReadAsStreamAsync(ct);
        using var doc = await JsonDocument.ParseAsync(stream, cancellationToken: ct);
        if (doc.RootElement.TryGetProperty("errors", out var errors))
            throw new InvalidOperationException("GraphQL errors: " + errors.ToString());
        return doc.RootElement.GetProperty("data").Clone();
    }

    private async Task<List<JsonElement>> Pages(string accessToken, string query, string? id, string path, CancellationToken ct)
    {
        var result = new List<JsonElement>();
        string? after = null;
        for (int page = 0; page < 100; page++)
        {
            object variables = id == null ? new { after } : (object)new { id, after };
            var d = await Graph(accessToken, query, variables, ct);
            foreach (string key in path.Split('.')) d = d.GetProperty(key);
            result.AddRange(d.GetProperty("nodes").EnumerateArray());
            var info = d.GetProperty("pageInfo");
            if (!info.GetProperty("hasNextPage").GetBoolean()) return result;
            var next = info.GetProperty("endCursor").GetString();
            if (string.IsNullOrEmpty(next) || next == after) throw new InvalidOperationException("Invalid pagination cursor.");
            after = next;
        }
        throw new InvalidOperationException("Pagination limit reached; no incomplete reads accepted.");
    }

    private Task<List<JsonElement>> Options(string accessToken, string id, CancellationToken ct) => Pages(accessToken,
        @"query($id: ID!, $after: String) { market(id: $id) { delivery { shipping {
           optionDefinitions(first: 30, after: $after) { pageInfo { hasNextPage endCursor }
             nodes { __typename id ... on DeliveryFlatRateOptionDefinition { name } } }
        } } } }", id, "market.delivery.shipping.optionDefinitions", ct);

    private async Task<List<JsonElement>> OptionDetails(string accessToken, string id, CancellationToken ct) => await Pages(accessToken,
        @"query($id: ID!, $after: String) { market(id: $id) { delivery { shipping {
          optionDefinitions(first: 3, after: $after) { pageInfo { hasNextPage endCursor }
            nodes { __typename id currency isActive freeDeliveryMinimumValue { amount }
              ... on DeliveryFlatRateOptionDefinition { name rateGroups(first: 2) { pageInfo { hasNextPage }
                nodes { id conditions { collections(first: 2) { nodes { id } pageInfo { hasNextPage } }
                  originLocations(first: 2) { nodes { id } pageInfo { hasNextPage } } }
                  rate { price { amount currencyCode } transitTimeMinSeconds transitTimeMaxSeconds } }
              } }
            }
          }
        } } } }", id, "market.delivery.shipping.optionDefinitions", ct);

    private static string Id(JsonElement e) => e.GetProperty("id").GetString() ?? throw new InvalidOperationException("Missing Shopify ID.");
    private static string[] Names(IEnumerable<JsonElement> options) => options.Where(x => x.TryGetProperty("name", out _)).Select(x => x.GetProperty("name").GetString() ?? "").ToArray();

    private void Record(int id, string stage, string? gid = null, string? verified = null) =>
        data.ExecuteNonQuery("dbo.ShippingPolicyMarkets_Record", p => {
            p.Add("@Id", SqlDbType.Int).Value = id;
            p.Add("@Stage", SqlDbType.NVarChar, 40).Value = stage;
            p.Add("@CollectionGid", SqlDbType.NVarChar, 255).Value = (object?)gid ?? DBNull.Value;
            p.Add("@VerifiedOptionsJson", SqlDbType.NVarChar, -1).Value = (object?)verified ?? DBNull.Value;
        });

    private async Task<string[]> CreateRates(string accessToken, string market, MarketsRate[] rates, string gid, string location, CancellationToken ct)
    {
        var before = (await Options(accessToken, market, ct)).Select(Id).ToHashSet(StringComparer.Ordinal);
        var payload = await Graph(accessToken, @"mutation($id: ID!, $input: MarketUpdateInput!) {
          marketUpdate(id: $id, input: $input) { market { id } userErrors { field message } }
        }", new { id = market, input = MarketsShippingPlan.CreateInput(rates, gid, location) }, ct);
        var update = payload.GetProperty("marketUpdate");
        if (update.GetProperty("userErrors").GetArrayLength() != 0)
            throw new InvalidOperationException("Market update rejected: " + update.GetProperty("userErrors"));
        var after = await OptionDetails(accessToken, market, ct);
        if (!before.IsSubsetOf(after.Select(Id))) throw new InvalidOperationException("An existing rate option is missing after mutation.");
        var added = after.Where(x => !before.Contains(Id(x))).ToArray();
        if (added.Length != rates.Length) throw new InvalidOperationException("Unexpected new rate count; manual reconciliation required.");
        var verified = new HashSet<string>(StringComparer.Ordinal);
        foreach (var rate in rates) {
            var match = added.Where(x => MarketsShippingPlan.Matches(x, rate, gid, location)).ToArray();
            if (match.Length != 1 || !verified.Add(Id(match[0])))
                throw new InvalidOperationException("Created rate did not match requested price, scope, or shipping method.");
        }
        return verified.ToArray();
    }

    [HttpPost]
    public async Task<IActionResult> Create(MarketsShippingDraft draft, CancellationToken ct)
    {
        if (!IsDev || !settings.AllowMarketDrivenShippingCollectionSourceWrites || !settings.IsAsyncShippingStoreAuthorized())
            return Conflict(Error("Creation is restricted to the isolated DEV store and requires the existing collection-write feature flag."));
        string name;
        try { name = MarketsShippingPlan.Name(draft); }
        catch (ArgumentException ex) { return BadRequest(Error(ex.Message)); }
        int id = 0;
        string stage = "Preflight";
        try {
            var accessToken = await token.GetAccessTokenAsync();
            var identity = await Graph(accessToken, "query { shop { myshopifyDomain features { marketDrivenShipping } } currentAppInstallation { accessScopes { handle } } }", new { }, ct);
            var shop = identity.GetProperty("shop");
            var scopes = identity.GetProperty("currentAppInstallation").GetProperty("accessScopes").EnumerateArray().Select(x => x.GetProperty("handle").GetString()).ToArray();
            if (shop.GetProperty("myshopifyDomain").GetString() != DevShop || !shop.GetProperty("features").GetProperty("marketDrivenShipping").GetBoolean() ||
                !scopes.Contains("read_markets") || !scopes.Contains("write_markets"))
                return Conflict(Error("DEV store identity, Markets feature or scope verification failed."));
            var markets = await Pages(accessToken, @"query($after: String) { markets(first: 20, after: $after) {
              pageInfo { hasNextPage endCursor } nodes { id name status delivery { shipping { isEnabled } } }
            } }", null, "markets", ct);
            string Market(string n) {
                var matches = markets.Where(m => m.GetProperty("name").GetString() == n && m.GetProperty("status").GetString() == "ACTIVE").ToArray();
                if (matches.Length != 1 || !matches[0].GetProperty("delivery").GetProperty("shipping").GetProperty("isEnabled").GetBoolean())
                    throw new InvalidOperationException("Expected exactly one enabled shipping market: " + n);
                return Id(matches[0]);
            }
            string domestic = Market("United States"), international = Market("International");
            var locations = await Pages(accessToken, @"query($after: String) { locations(first: 25, after: $after) {
              pageInfo { hasNextPage endCursor } nodes { id name isActive }
            } }", null, "locations", ct);
            var eligible = locations.Where(l => l.GetProperty("isActive").GetBoolean() &&
                (string.IsNullOrWhiteSpace(settings.DefaultLocationGid) ? l.GetProperty("name").GetString() == "Shop location" : Id(l) == settings.DefaultLocationGid)).ToArray();
            if (eligible.Length != 1) return Conflict(Error("Could not resolve a unique active fulfillment location."));
            string location = Id(eligible[0]);
            var dNames = Names(await Options(accessToken, domestic, ct));
            var iNames = Names(await Options(accessToken, international, ct));
            var dRates = MarketsShippingPlan.Domestic(draft, MarketsShippingPlan.PickName(dNames, "Economy", "Priority"), MarketsShippingPlan.PickName(dNames, "Standard Paid", "Standard"));
            var iRates = MarketsShippingPlan.International(draft, MarketsShippingPlan.PickName(iNames, "Standard", "International"));
            stage = "Reserve";
            data.ExecuteNonQuery("dbo.ShippingPolicyMarkets_Reserve", p => {
                p.Add("@Name", SqlDbType.NVarChar, 128).Value = name;
                p.Add("@RequestJson", SqlDbType.NVarChar, -1).Value = JsonSerializer.Serialize(new { draft, domestic, international, location, dRates, iRates });
                p.Add(new SqlParameter("@Id", SqlDbType.Int) { Direction = ParameterDirection.Output });
            }, p => id = (int)p["@Id"].Value);
            if (id <= 0) throw new InvalidOperationException("SQL did not reserve a policy ID.");
            stage = "Collection";
            Record(id, stage);
            var collection = await admin.CreateAutomatedShippingCollectionAsync(new ShippingPolicy { Id = id, Name = name, IsActive = true, AllowsOnlineCheckout = true });
            string gid = collection.CollectionGid;
            Record(id, "CollectionCreated", gid);
            var snapshot = await admin.GetShippingCollectionAsync(gid);
            if (snapshot == null || snapshot.ProductCount != 0 || snapshot.Handle != $"site-shipping-class-{id}" ||
                snapshot.Sources.Count != 1 || snapshot.ShippingClassTags.Count != 1 || snapshot.ShippingClassTags[0] != $"ShippingClass_{id}")
                throw new InvalidOperationException("Collection identity, membership or tag did not verify.");
            stage = "DomesticRates";
            Record(id, stage);
            var domesticIds = await CreateRates(accessToken, domestic, dRates, gid, location, ct);
            Record(id, "DomesticVerified", gid, JsonSerializer.Serialize(new { domestic, domesticIds }));
            stage = "InternationalRates";
            Record(id, stage);
            var internationalIds = await CreateRates(accessToken, international, iRates, gid, location, ct);
            stage = "Activate";
            Record(id, "Verified", gid, JsonSerializer.Serialize(new { domestic, domesticIds, international, internationalIds, location }));
            return StatusCode(201, new { item = new { id, name, collectionGid = gid, domesticIds, internationalIds, verified = true } });
        }
        catch (SqlException ex) when (id == 0 && ex.Number == 51102) { return Conflict(Error(ex.Message)); }
        catch (Exception ex)
        {
            logger.LogError(ex, "DEV shipping profile provisioning failed at {Stage} for {PolicyId}", stage, id);
            // Never retry an ambiguous mutation or activate after a partial failure.
            if (id > 0) {
                try { Record(id, "ReviewRequired:" + stage); } catch (Exception recordError) { logger.LogError(recordError, "Could not record provisioning failure for {PolicyId}", id); }
            }
            return StatusCode(502, Error(id > 0 ? $"Policy #{id} requires reconciliation at {stage}; it remains pending unless activation already committed. Do not recreate it." :
                $"Shipping preflight failed at {stage}. No Shopify writes were requested; inspect DEV API logs."));
        }
    }
}
