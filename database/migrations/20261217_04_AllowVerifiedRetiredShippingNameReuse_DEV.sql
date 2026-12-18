-- DEV only: permit name reuse after verified coordinated Shopify retirement.
-- Keep all archived policies and provisioning history. No data or Shopify writes.
SET NOCOUNT ON;
IF DB_NAME() <> N'Site_2024_Dev'
 THROW 52000,'Wrong database. Expected Site_2024_Dev.',1;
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
