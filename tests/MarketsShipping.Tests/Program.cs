using System.Text.Json;
using Site_2024.Web.Api.Services;
static void Check(bool b, string msg) { if (!b) throw new Exception(msg); }
var d = new MarketsShippingDraft { Economy=15m, International=17m, Express=50m };
Check(MarketsShippingPlan.Name(d)=="15/17","name");
var domestic=MarketsShippingPlan.Domestic(d,"Priority","Standard Paid");
var international=MarketsShippingPlan.International(d,"International");
Check(domestic.Length==3 && domestic[0].Price==0 && domestic[1].Name=="Priority" && domestic[2].Price==50,"free domestic");
Check(international.Length==1 && international[0].Price==17,"international only");
var paid=new MarketsShippingDraft {FreeStandard=false, PaidStandard=25, Economy=25, International=69};
Check(MarketsShippingPlan.Name(paid)=="25/69 no free" && MarketsShippingPlan.Domestic(paid,"Economy","Standard Paid")[0].Price==25,"paid");
try { MarketsShippingPlan.Name(new MarketsShippingDraft{Economy=1.123m, International=2}); throw new Exception("invalid accepted"); } catch(ArgumentException) {}
Check(MarketsShippingPlan.PickName(new[]{"Priority"},"Economy","Priority")=="Priority","DEV alias");
var json=JsonSerializer.SerializeToElement(MarketsShippingPlan.CreateInput(domestic,"collection","location")).GetProperty("delivery").GetProperty("shipping");
Check(!json.TryGetProperty("optionDefinitionsToUpdate",out _) && !json.TryGetProperty("optionDefinitionsToDelete",out _),"additive only");
foreach (var entry in json.GetProperty("optionDefinitionsToCreate").EnumerateArray()) {
 var g=entry.GetProperty("flatRate").GetProperty("rateGroups")[0];
 Check(g.GetProperty("conditions").GetProperty("collectionsToAdd")[0].GetString()=="collection","collection scoped");
 Check(g.GetProperty("conditions").GetProperty("originLocationsToAdd")[0].GetString()=="location","location scoped");
}
var sample = JsonSerializer.SerializeToElement(new {
    __typename="DeliveryFlatRateOptionDefinition", name="Priority", currency="USD", isActive=true,
    freeDeliveryMinimumValue=(object?)null,
    rateGroups=new {pageInfo=new {hasNextPage=false},nodes=new[] {new {
        conditions=new {
            collections=new {nodes=new[] {new {id="collection"}},pageInfo=new {hasNextPage=false}},
            originLocations=new {nodes=new[] {new {id="location"}},pageInfo=new {hasNextPage=false}}
        },
        rate=new {price=new {amount="15.0",currencyCode="USD"},transitTimeMinSeconds=(int?)null,transitTimeMaxSeconds=(int?)null}
    }}}
});
Check(MarketsShippingPlan.Matches(sample, domestic[1],"collection","location"),"verified matching rate");
Check(!MarketsShippingPlan.Matches(sample, domestic[1],"wrong-collection","location"),"reject wrong collection");
Check(!MarketsShippingPlan.Matches(sample, domestic[1],"collection","wrong-location"),"reject wrong location");
Check(!MarketsShippingPlan.Matches(sample, new MarketsRate("Priority",16m),"collection","location"),"reject wrong price");
Check(!MarketsShippingPlan.Matches(sample, new MarketsRate("Economy",15m),"collection","location"),"reject wrong option label");
Check(!MarketsShippingPlan.Matches(sample, new MarketsRate("Priority",15m,86400,172800),"collection","location"),"reject wrong estimate");
var partial=JsonDocument.Parse(sample.GetRawText().Replace("false","true")).RootElement;
Check(!MarketsShippingPlan.Matches(partial,domestic[1],"collection","location"),"reject incomplete verification");
try { MarketsShippingPlan.Name(new MarketsShippingDraft{FreeStandard=false,Economy=25,International=69}); throw new Exception("missing paid Standard accepted"); } catch(ArgumentException) {}
try { MarketsShippingPlan.Name(new MarketsShippingDraft{Economy=15,International=17,Express=0}); throw new Exception("zero Express accepted"); } catch(ArgumentException) {}
var deleteId="gid://shopify/DeliveryFlatRateOptionDefinition/123";
var deletion=JsonSerializer.SerializeToElement(MarketsShippingPlan.DeleteInput(new[]{deleteId})).GetProperty("delivery").GetProperty("shipping");
Check(deletion.GetProperty("optionDefinitionsToDelete")[0].GetString()==deleteId,"targeted deletion");
Check(!deletion.TryGetProperty("optionDefinitionsToUpdate",out _) && !deletion.TryGetProperty("optionDefinitionsToCreate",out _),"no shared option edits");
try { MarketsShippingPlan.DeleteInput(new[]{deleteId,deleteId}); throw new Exception("duplicate deletion accepted"); } catch(ArgumentException) {}
try { MarketsShippingPlan.DeleteInput(new[]{"gid://shopify/Market/123"}); throw new Exception("wrong deletion type accepted"); } catch(ArgumentException) {}
var owned=JsonDocument.Parse(sample.GetRawText().Insert(1,"\"id\":\""+deleteId+"\",")).RootElement;
Check(MarketsShippingPlan.OwnedRatesMatch(new[]{owned},new[]{deleteId},new[]{domestic[1]},"collection","location"),"owned rate deletion");
Check(!MarketsShippingPlan.OwnedRatesMatch(new[]{owned},new[]{deleteId},new[]{domestic[1]},"other-collection","location"),"reject shared or changed collection");
Check(!MarketsShippingPlan.OwnedRatesMatch(new[]{owned},new[]{deleteId},new[]{new MarketsRate("Priority",999m)},"collection","location"),"reject modified rate");
Console.WriteLine("Markets shipping plan tests passed.");
