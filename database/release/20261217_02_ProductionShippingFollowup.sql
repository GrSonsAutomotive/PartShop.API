-- Production shipping follow-up: name reuse and retirement recovery.
-- No data modification, no Shopify calls; preserve all audit history.
SET XACT_ABORT ON;
IF DB_NAME() <> N'Site_2024' THROW 52000,'Wrong database. Expected Site_2024.',1;
BEGIN TRY
 BEGIN TRAN;
-- PROD only: permit name reuse after verified coordinated Shopify retirement.
-- Keep all archived policies and provisioning history. No data or Shopify writes.
SET NOCOUNT ON;
IF DB_NAME() <> N'Site_2024'
 THROW 52000,'Wrong database. Expected Site_2024.',1;
IF OBJECT_ID(N'dbo.ShippingPolicyMarketsProvisioning',N'U') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicies_Retired',N'U') IS NULL
 THROW 52001,'Shipping retirement schema missing.',1;
EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_Reserve
 @Name nvarchar(128), @RequestJson nvarchar(max), @Id int OUTPUT
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 IF EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE LOWER(LTRIM(RTRIM(Name)))=LOWER(LTRIM(RTRIM(@Name))))
 OR EXISTS(
   SELECT 1 FROM dbo.ShippingPolicies_Retired a WITH(UPDLOCK,HOLDLOCK)
   WHERE LOWER(LTRIM(RTRIM(a.Name)))=LOWER(LTRIM(RTRIM(@Name)))
   AND NOT EXISTS(
     SELECT 1 FROM dbo.ShippingPolicyMarketsProvisioning m WITH(UPDLOCK,HOLDLOCK)
     WHERE m.PolicyId=a.PolicyId AND m.Stage=N''Retired''
       AND a.AllowsOnlineCheckout=1 AND a.ShopifyProfileId IS NULL
       AND a.ShopifyShippingCollectionGid IS NOT NULL
       AND m.CollectionGid=a.ShopifyShippingCollectionGid
       AND m.VerifiedOptionsJson IS NOT NULL
   )
 )
 BEGIN ROLLBACK; THROW 51102,''Name already exists, is pending, or has an unverified retirement. Do not retry a partially created profile.'',1; END;
 INSERT dbo.ShippingPolicies(Name,IsActive,AllowsOnlineCheckout) VALUES(@Name,0,1);
 SET @Id=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.ShippingPolicyMarketsProvisioning(PolicyId,RequestJson,Stage) VALUES(@Id,@RequestJson,N''Reserved'');
 COMMIT;
END;';
SELECT 'Reservation procedure updated' AS Result;

-- PROD only. Recovery for late coordinated retirement failures.
-- The AdminHigh API performs Shopify verification before calling Finalize.
SET NOCOUNT ON;
IF DB_NAME() <> N'Site_2024' THROW 52000,'Wrong database. Expected Site_2024.',1;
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

 IF OBJECT_ID(N'dbo.ShippingPolicyMarkets_Reserve',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicyMarkets_ReconcileRetirementRead',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicyMarkets_ReconcileRetirementFinalize',N'P') IS NULL
 THROW 52002,'Missing shipping recovery procedure.',1;
 COMMIT;
 SELECT 'SHIPPING FOLLOW-UP MIGRATION COMMITTED' AS Result, DB_NAME() AS DatabaseName;
END TRY
BEGIN CATCH
 IF @@TRANCOUNT > 0 ROLLBACK;
 THROW;
END CATCH;
