using System.Data;
using System.Data.SqlClient;
using System.ComponentModel.DataAnnotations;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Site_2024.Web.Api.Interfaces;

namespace Site_2024.Web.Api.Controllers;

[ApiController]
[Route("api/shippingpolicies/manage")]
[Authorize(Policy = "PartsDelete")]
public sealed class ShippingPolicyManagementController : ControllerBase
{
    private readonly IDataProvider data;
    public ShippingPolicyManagementController(IDataProvider data) => this.data = data;

    [HttpGet]
    public IActionResult List()
    {
        var items = new List<object>();
        data.ExecuteCmd("dbo.ShippingPolicies_ManageList", null, (r, _) =>
            items.Add(new { Id = r.GetInt32(0), Name = r.GetString(1), AllowsOnlineCheckout = r.GetBoolean(2),
                ShopifyProfileId = r.IsDBNull(3) ? null : r.GetString(3),
                ShopifyShippingCollectionGid = r.IsDBNull(4) ? null : r.GetString(4),
                PartCount = r.GetInt32(5), JobCount = r.GetInt32(6), IsProtected = r.GetBoolean(7) }));
        return Ok(new { item = items });
    }

    public sealed class CreateRequest
    {
        [Required, StringLength(128, MinimumLength = 1)]
        public string Name { get; set; } = "";
        public bool AllowsOnlineCheckout { get; set; }
    }

    [HttpPost]
    public IActionResult Create(CreateRequest request)
    {
        if (string.IsNullOrWhiteSpace(request.Name)) return BadRequest(new { errors = new[] { "Name is required." } });
        try
        {
            int id = 0;
            data.ExecuteNonQuery("dbo.ShippingPolicies_ManageCreate", inputParamMapper: p =>
            {
                p.Add("@Name", SqlDbType.NVarChar, 128).Value = request.Name.Trim();
                p.Add("@AllowsOnlineCheckout", SqlDbType.Bit).Value = request.AllowsOnlineCheckout;
                p.Add(new SqlParameter("@Id", SqlDbType.Int) { Direction = ParameterDirection.Output });
            }, returnParameters: p => id = (int)p["@Id"].Value);
            return StatusCode(201, new { item = id });
        }
        catch (SqlException ex) when (ex.Number == 51102) { return Conflict(new { errors = new[] { ex.Message } }); }
    }

    [HttpDelete("{id:int}")]
    public IActionResult Delete(int id, [FromQuery] bool retireMapped = false)
    {
        try
        {
            data.ExecuteNonQuery("dbo.ShippingPolicies_ManageDelete", inputParamMapper: p =>
            {
                p.Add("@Id", SqlDbType.Int).Value = id;
                p.Add("@RetireMapped", SqlDbType.Bit).Value = retireMapped;
            });
            return Ok(new { isSuccessful = true });
        }
        catch (SqlException ex) when (ex.Number == 51103) { return NotFound(new { errors = new[] { ex.Message } }); }
        catch (SqlException ex) when (ex.Number is 51104 or 51105 or 51106 or 547 or 1205)
        {
            return Conflict(new { errors = new[] { ex.Number == 547 || ex.Number == 1205 ? "Policy is in use or busy. Refresh and retry." : ex.Message } });
        }
    }
}
