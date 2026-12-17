using System.Globalization;
using System.Text.Json;

namespace Site_2024.Web.Api.Services;

public sealed class MarketsShippingDraft
{
    public bool FreeStandard { get; set; } = true;
    public decimal? PaidStandard { get; set; }
    public decimal? Economy { get; set; }
    public decimal? Express { get; set; }
    public decimal? International { get; set; }
}

public sealed record MarketsRate(string Name, decimal Price, int? MinSeconds = null, int? MaxSeconds = null);

public static class MarketsShippingPlan
{
    private static bool Valid(decimal? v, bool allowZero = false) =>
        v.HasValue && v.Value >= (allowZero ? 0m : 0.01m) &&
        v.Value <= 999999.99m && decimal.Round(v.Value, 2) == v.Value;
    private static string Amount(decimal value) => value.ToString("0.##", CultureInfo.InvariantCulture);

    public static string Name(MarketsShippingDraft d)
    {
        if (!Valid(d.Economy) || !Valid(d.International) ||
            (!d.FreeStandard && !Valid(d.PaidStandard)) ||
            (d.FreeStandard && d.PaidStandard.HasValue) ||
            (d.Express.HasValue && !Valid(d.Express)))
            throw new ArgumentException("Enter valid positive USD rates (at most two decimal places); paid Standard is required only for no-free profiles.");
        return Amount(d.Economy!.Value) + "/" + Amount(d.International!.Value) + (d.FreeStandard ? "" : " no free");
    }

    public static MarketsRate[] Domestic(MarketsShippingDraft d, string economy, string paidStandard)
    {
        _ = Name(d);
        var result = new List<MarketsRate> {
            new(d.FreeStandard ? "Standard" : paidStandard, d.FreeStandard ? 0m : d.PaidStandard!.Value,
                d.FreeStandard ? 259200 : null, d.FreeStandard ? 432000 : null),
            new(economy, d.Economy!.Value)
        };
        if (d.Express.HasValue) result.Add(new("Express", d.Express.Value));
        return result.ToArray();
    }

    public static MarketsRate[] International(MarketsShippingDraft d, string name)
    {
        _ = Name(d);
        return new[] { new MarketsRate(name, d.International!.Value) };
    }

    // Each option is collection-specific, not an update to any existing shared rate.
    public static object CreateInput(IEnumerable<MarketsRate> rates, string collection, string location) =>
        new { delivery = new { shipping = new { optionDefinitionsToCreate = rates.Select(r => new {
            flatRate = new { name = r.Name, currency = "USD", isActive = true, rateGroups = new[] {
                new { conditions = new { collectionsToAdd = new[] { collection }, originLocationsToAdd = new[] { location } },
                      rate = new { price = new { amount = Amount(r.Price), currencyCode = "USD" },
                                   transitTimeMinSeconds = r.MinSeconds, transitTimeMaxSeconds = r.MaxSeconds } }
            } }
        }).ToArray() } } };

    public static object DeleteInput(string[] ids)
    {
        const string prefix = "gid://shopify/DeliveryFlatRateOptionDefinition/";
        if (ids.Length == 0 || ids.Distinct(StringComparer.Ordinal).Count() != ids.Length ||
            ids.Any(x => !x.StartsWith(prefix, StringComparison.Ordinal) ||
                !long.TryParse(x[prefix.Length..], out var id) || id <= 0))
            throw new ArgumentException("Only distinct saved flat-rate option IDs may be deleted.");
        return new { delivery = new { shipping = new { optionDefinitionsToDelete = ids } } };
    }

    // Only options created for this collection, with unchanged rates, qualify.
    public static bool OwnedRatesMatch(IEnumerable<JsonElement> options, string[] ids,
        MarketsRate[] expected, string collection, string location)
    {
        if (ids.Length != expected.Length || ids.Distinct(StringComparer.Ordinal).Count() != ids.Length)
            return false;
        var matched = new HashSet<string>(StringComparer.Ordinal);
        foreach (var rate in expected)
        {
            var hits = options.Where(o => ids.Contains(o.GetProperty("id").GetString()) &&
                Matches(o, rate, collection, location)).ToArray();
            if (hits.Length != 1 || !matched.Add(hits[0].GetProperty("id").GetString()!)) return false;
        }
        return matched.SetEquals(ids);
    }

    public static string PickName(IEnumerable<string> names, string preferred, string fallback) =>
        names.Contains(preferred, StringComparer.OrdinalIgnoreCase) ? preferred :
        names.Contains(fallback, StringComparer.OrdinalIgnoreCase) ? fallback : preferred;

    public static bool Matches(JsonElement option, MarketsRate rate, string collection, string location)
    {
        try {
            if (option.GetProperty("__typename").GetString() != "DeliveryFlatRateOptionDefinition" ||
                option.GetProperty("name").GetString() != rate.Name ||
                option.GetProperty("currency").GetString() != "USD" ||
                !option.GetProperty("isActive").GetBoolean() ||
                option.GetProperty("freeDeliveryMinimumValue").ValueKind != JsonValueKind.Null) return false;
            var groupConnection = option.GetProperty("rateGroups");
            if (groupConnection.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean()) return false;
            var groups = groupConnection.GetProperty("nodes");
            if (groups.GetArrayLength() != 1) return false;
            var g = groups[0];
            var c = g.GetProperty("conditions");
            bool One(JsonElement x, string id) => !x.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean() &&
                x.GetProperty("nodes").GetArrayLength() == 1 && x.GetProperty("nodes")[0].GetProperty("id").GetString() == id;
            if (!One(c.GetProperty("collections"), collection) || !One(c.GetProperty("originLocations"), location)) return false;
            var r = g.GetProperty("rate");
            var price = r.GetProperty("price");
            return price.GetProperty("currencyCode").GetString() == "USD" &&
                decimal.TryParse(price.GetProperty("amount").ToString(), NumberStyles.Number, CultureInfo.InvariantCulture, out var amount) &&
                amount == rate.Price &&
                (r.GetProperty("transitTimeMinSeconds").ValueKind == JsonValueKind.Null ? (int?)null : r.GetProperty("transitTimeMinSeconds").GetInt32()) == rate.MinSeconds &&
                (r.GetProperty("transitTimeMaxSeconds").ValueKind == JsonValueKind.Null ? (int?)null : r.GetProperty("transitTimeMaxSeconds").GetInt32()) == rate.MaxSeconds;
        } catch (Exception) { return false; }
    }
}
