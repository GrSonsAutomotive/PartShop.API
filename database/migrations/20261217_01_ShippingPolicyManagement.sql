-- Apply to DEV first. Additive only; no inventory or Shopify writes during installation.
IF OBJECT_ID(N'dbo.ShippingPolicies_Retired', N'U') IS NULL
BEGIN
 CREATE TABLE dbo.ShippingPolicies_Retired
 (
   PolicyId int NOT NULL PRIMARY KEY,
   Name nvarchar(128) NOT NULL,
   ShopifyProfileId bigint NULL,
   ShopifyShippingCollectionGid nvarchar(255) NULL,
   AllowsOnlineCheckout bit NOT NULL,
   OriginalDateCreated datetime2(0) NOT NULL,
   RetiredAtUtc datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME()
 );
END;
GO
CREATE OR ALTER PROCEDURE dbo.ShippingPolicies_ManageList
AS
BEGIN
 SET NOCOUNT ON;
 SELECT s.Id,s.Name,s.AllowsOnlineCheckout,
 CONVERT(varchar(30),s.ShopifyProfileId),s.ShopifyShippingCollectionGid,
 (SELECT COUNT(*) FROM dbo.Parts p WHERE p.ShippingPolicyId=s.Id),
 (SELECT COUNT(*) FROM dbo.ShopifyShippingReassignmentJobs j WHERE j.FromPolicyId=s.Id OR j.ToPolicyId=s.Id),
 CONVERT(bit,CASE WHEN LOWER(LTRIM(RTRIM(s.Name))) IN ('general','default','general shipping','general profile','calculated shipping') THEN 1 ELSE 0 END)
 FROM dbo.ShippingPolicies s WHERE s.IsActive=1 ORDER BY s.Name,s.Id;
END;
GO
CREATE OR ALTER PROCEDURE dbo.ShippingPolicies_ManageCreate
 @Name nvarchar(128), @AllowsOnlineCheckout bit, @Id int OUTPUT
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 SET @Name=LTRIM(RTRIM(@Name));
 IF @Name IS NULL OR LEN(@Name)=0 THROW 51101,'Name is required.',1;
 BEGIN TRAN;
 IF EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE LOWER(LTRIM(RTRIM(Name)))=LOWER(@Name))
 OR EXISTS(SELECT 1 FROM dbo.ShippingPolicies_Retired WITH(UPDLOCK,HOLDLOCK) WHERE LOWER(LTRIM(RTRIM(Name)))=LOWER(@Name))
 BEGIN ROLLBACK; THROW 51102,'A shipping policy with this name already exists or has a retired Shopify mapping.',1; END;
 INSERT dbo.ShippingPolicies(Name,AllowsOnlineCheckout,IsActive) VALUES(@Name,@AllowsOnlineCheckout,1);
 SET @Id=CONVERT(int,SCOPE_IDENTITY());
 COMMIT;
END;
GO
CREATE OR ALTER PROCEDURE dbo.ShippingPolicies_ManageDelete
 @Id int, @RetireMapped bit = 0
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 DECLARE @Name nvarchar(128), @Profile bigint, @Collection nvarchar(255);
 SELECT @Name=Name,@Profile=ShopifyProfileId,@Collection=ShopifyShippingCollectionGid FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE Id=@Id AND IsActive=1;
 IF @Name IS NULL BEGIN ROLLBACK; THROW 51103,'Active shipping policy not found.',1; END;
 IF LOWER(LTRIM(RTRIM(@Name))) IN ('general','default','general shipping','general profile','calculated shipping')
 BEGIN ROLLBACK; THROW 51104,'Protected shipping policy.',1; END;
 IF EXISTS(SELECT 1 FROM dbo.Parts WITH(UPDLOCK,HOLDLOCK) WHERE ShippingPolicyId=@Id)
 OR EXISTS(SELECT 1 FROM dbo.ShopifyShippingReassignmentJobs WITH(UPDLOCK,HOLDLOCK) WHERE FromPolicyId=@Id OR ToPolicyId=@Id)
 BEGIN ROLLBACK; THROW 51105,'Shipping policy is referenced by inventory or shipping job history.',1; END;
 -- A mapped policy may be retired locally only with explicit confirmation.
 -- Preserve its mapping and never delete remote rates, profiles, or collections.
 IF @Profile IS NOT NULL OR NULLIF(LTRIM(RTRIM(@Collection)),'') IS NOT NULL
 BEGIN
   IF @RetireMapped=0 BEGIN ROLLBACK; THROW 51106,'Confirm local retirement of this Shopify-mapped policy.',1; END;
   INSERT dbo.ShippingPolicies_Retired(PolicyId,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,OriginalDateCreated)
   SELECT Id,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,DateCreated FROM dbo.ShippingPolicies WHERE Id=@Id;
 END;
 DELETE dbo.ShippingPolicies WHERE Id=@Id;
 COMMIT;
END;
GO
