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
Console.WriteLine("Markets shipping plan tests passed.");
