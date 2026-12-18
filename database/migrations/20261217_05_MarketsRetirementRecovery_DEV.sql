-- DEV only. Recovery for late coordinated retirement failures.
-- The AdminHigh API performs Shopify verification before calling Finalize.
SET NOCOUNT ON;
IF DB_NAME() <> N'Site_2024_Dev' THROW 52000,'Wrong database. Expected Site_2024_Dev.',1;
IF OBJECT_ID(N'dbo.ShippingPolicyMarketsProvisioning',N'U') IS NULL OR OBJECT_ID(N'dbo.ShippingPolicies_Retired',N'U') IS NULL
 THROW 52001,'Shipping retirement schema missing.',1;
EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_ReconcileRetirementRead @Id int
AS
BEGIN
 SET NOCOUNT ON;
 SELECT p.Name,p.ShopifyShippingCollectionGid,m.RequestJson,m.VerifiedOptionsJson
 FROM dbo.ShippingPolicies p JOIN dbo.ShippingPolicyMarketsProvisioning m ON p.Id=m.PolicyId
 WHERE p.Id=@Id AND p.IsActive=0 AND p.AllowsOnlineCheckout=1 AND p.ShopifyProfileId IS NULL
 AND m.Stage IN (N''ReviewRequired:Collection'',N''ReviewRequired:Finalize'')
 AND m.VerifiedOptionsJson IS NOT NULL AND m.CollectionGid=p.ShopifyShippingCollectionGid
 AND NOT EXISTS(SELECT 1 FROM dbo.Parts WHERE ShippingPolicyId=@Id)
 AND NOT EXISTS(SELECT 1 FROM dbo.ShopifyShippingReassignmentJobs WHERE FromPolicyId=@Id OR ToPolicyId=@Id)
 AND NOT EXISTS(SELECT 1 FROM dbo.ShippingPolicies other WHERE other.Id<>@Id AND other.ShopifyShippingCollectionGid=p.ShopifyShippingCollectionGid);
END;';
EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_ReconcileRetirementFinalize @Id int,@CollectionGid nvarchar(255)
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 IF NOT EXISTS(
  SELECT 1 FROM dbo.ShippingPolicies p WITH(UPDLOCK,HOLDLOCK)
  JOIN dbo.ShippingPolicyMarketsProvisioning m WITH(UPDLOCK,HOLDLOCK) ON p.Id=m.PolicyId
  WHERE p.Id=@Id AND p.IsActive=0 AND p.AllowsOnlineCheckout=1 AND p.ShopifyProfileId IS NULL
  AND m.Stage IN (N''ReviewRequired:Collection'',N''ReviewRequired:Finalize'')
  AND m.VerifiedOptionsJson IS NOT NULL AND m.CollectionGid=@CollectionGid AND p.ShopifyShippingCollectionGid=@CollectionGid
 ) OR EXISTS(SELECT 1 FROM dbo.Parts WITH(UPDLOCK,HOLDLOCK) WHERE ShippingPolicyId=@Id)
 OR EXISTS(SELECT 1 FROM dbo.ShopifyShippingReassignmentJobs WITH(UPDLOCK,HOLDLOCK) WHERE FromPolicyId=@Id OR ToPolicyId=@Id)
 OR EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE Id<>@Id AND ShopifyShippingCollectionGid=@CollectionGid)
 BEGIN ROLLBACK; THROW 51120,''Retirement recovery eligibility changed.'',1; END;
 INSERT dbo.ShippingPolicies_Retired(PolicyId,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,OriginalDateCreated)
 SELECT Id,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,DateCreated FROM dbo.ShippingPolicies WHERE Id=@Id;
 DELETE dbo.ShippingPolicies WHERE Id=@Id;
 UPDATE dbo.ShippingPolicyMarketsProvisioning SET Stage=N''Retired'',UpdatedUtc=SYSUTCDATETIME() WHERE PolicyId=@Id;
 COMMIT;
END;';
SELECT 'Retirement recovery procedures installed' AS Result;
