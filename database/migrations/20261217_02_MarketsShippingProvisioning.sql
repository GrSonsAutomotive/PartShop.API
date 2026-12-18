-- Install on DEV only for the isolated Markets creation pilot. No Shopify or inventory writes.
IF OBJECT_ID(N'dbo.ShippingPolicyMarketsProvisioning', N'U') IS NULL
BEGIN
 CREATE TABLE dbo.ShippingPolicyMarketsProvisioning (
   PolicyId int NOT NULL PRIMARY KEY,
   RequestJson nvarchar(max) NOT NULL,
   Stage nvarchar(40) NOT NULL,
   CollectionGid nvarchar(255) NULL,
   VerifiedOptionsJson nvarchar(max) NULL,
   CreatedUtc datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME(),
   UpdatedUtc datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME()
 );
END;
GO
CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_Reserve
 @Name nvarchar(128), @RequestJson nvarchar(max), @Id int OUTPUT
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 IF EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE LOWER(LTRIM(RTRIM(Name)))=LOWER(@Name))
 OR EXISTS(SELECT 1 FROM dbo.ShippingPolicies_Retired WITH(UPDLOCK,HOLDLOCK) WHERE LOWER(LTRIM(RTRIM(Name)))=LOWER(@Name))
 BEGIN ROLLBACK; THROW 51102,'Name already exists or is pending/retired. Do not retry a partially created profile.',1; END;
 INSERT dbo.ShippingPolicies(Name,IsActive,AllowsOnlineCheckout) VALUES(@Name,0,1);
 SET @Id=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.ShippingPolicyMarketsProvisioning(PolicyId,RequestJson,Stage) VALUES(@Id,@RequestJson,N'Reserved');
 COMMIT;
END;
GO
CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_Record
 @Id int, @Stage nvarchar(40), @CollectionGid nvarchar(255)=NULL, @VerifiedOptionsJson nvarchar(max)=NULL
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 IF NOT EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE Id=@Id AND IsActive=0)
 BEGIN ROLLBACK; THROW 51110,'Expected inactive pending policy.',1; END;
 UPDATE dbo.ShippingPolicyMarketsProvisioning
 SET Stage=@Stage,CollectionGid=COALESCE(@CollectionGid,CollectionGid),
 VerifiedOptionsJson=COALESCE(@VerifiedOptionsJson,VerifiedOptionsJson),UpdatedUtc=SYSUTCDATETIME()
 WHERE PolicyId=@Id AND Stage<>N'Verified';
 IF @@ROWCOUNT<>1 BEGIN ROLLBACK; THROW 51111,'Pending provisioning row not found.',1; END;
 IF @CollectionGid IS NOT NULL UPDATE dbo.ShippingPolicies SET ShopifyShippingCollectionGid=@CollectionGid,DateModified=SYSUTCDATETIME() WHERE Id=@Id;
 IF @Stage=N'Verified'
 BEGIN
   IF @VerifiedOptionsJson IS NULL OR @CollectionGid IS NULL
   BEGIN ROLLBACK; THROW 51112,'Verified mapping is required.',1; END;
   UPDATE dbo.ShippingPolicies SET IsActive=1,DateModified=SYSUTCDATETIME() WHERE Id=@Id;
 END;
 COMMIT;
END;
GO
CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_List
AS
BEGIN
 SET NOCOUNT ON;
 SELECT p.Id,p.Name,p.IsActive,m.Stage,m.CollectionGid,m.UpdatedUtc
 FROM dbo.ShippingPolicyMarketsProvisioning m JOIN dbo.ShippingPolicies p ON p.Id=m.PolicyId ORDER BY p.Id DESC;
END;
GO
-- Do not allow legacy local retirement to discard a newly provisioned remote mapping.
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
 IF EXISTS(SELECT 1 FROM dbo.ShippingPolicyMarketsProvisioning WHERE PolicyId=@Id)
 BEGIN ROLLBACK; THROW 51106,'Markets-managed policy requires coordinated remote retirement; local deletion is blocked.',1; END;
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
