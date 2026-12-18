-- DEV only. Adds coordinated retirement; never contacts Shopify by itself.
-- Provisioning history is retained after the SQL shipping policy is removed.
CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_RetirementRead
 @Id int
AS
BEGIN
 SET NOCOUNT ON;
 SELECT p.Name,p.ShopifyShippingCollectionGid,m.RequestJson,m.VerifiedOptionsJson
 FROM dbo.ShippingPolicies p JOIN dbo.ShippingPolicyMarketsProvisioning m ON p.Id=m.PolicyId
 WHERE p.Id=@Id AND p.IsActive=1 AND p.AllowsOnlineCheckout=1 AND p.ShopifyProfileId IS NULL
 AND m.Stage=N'Verified' AND m.VerifiedOptionsJson IS NOT NULL AND m.CollectionGid=p.ShopifyShippingCollectionGid
 AND NOT EXISTS(SELECT 1 FROM dbo.Parts WHERE ShippingPolicyId=@Id)
 AND NOT EXISTS(SELECT 1 FROM dbo.ShopifyShippingReassignmentJobs WHERE FromPolicyId=@Id OR ToPolicyId=@Id)
 AND NOT EXISTS(SELECT 1 FROM dbo.ShippingPolicies other WHERE other.Id<>@Id AND other.ShopifyShippingCollectionGid=p.ShopifyShippingCollectionGid);
END;
GO
CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_RetirementStep
 @Id int, @Action nvarchar(40), @CollectionGid nvarchar(255)=NULL
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 DECLARE @Name nvarchar(128),@Active bit,@Stage nvarchar(40),@Gid nvarchar(255);
 SELECT @Name=Name,@Active=IsActive,@Gid=ShopifyShippingCollectionGid
 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE Id=@Id AND ShopifyProfileId IS NULL AND AllowsOnlineCheckout=1;
 SELECT @Stage=Stage FROM dbo.ShippingPolicyMarketsProvisioning WITH(UPDLOCK,HOLDLOCK)
 WHERE PolicyId=@Id AND CollectionGid=@Gid AND VerifiedOptionsJson IS NOT NULL;
 IF @Name IS NULL OR @Stage IS NULL OR (@CollectionGid IS NOT NULL AND @CollectionGid<>@Gid)
 BEGIN ROLLBACK; THROW 51120,'Policy or verified mapping not found.',1; END;
 IF @Action LIKE N'ReviewRequired:%' AND @Active=0 AND @Stage LIKE N'Retiring:%'
 BEGIN
   UPDATE dbo.ShippingPolicyMarketsProvisioning SET Stage=@Action,UpdatedUtc=SYSUTCDATETIME() WHERE PolicyId=@Id;
   COMMIT; RETURN;
 END;
 IF EXISTS(SELECT 1 FROM dbo.Parts WITH(UPDLOCK,HOLDLOCK) WHERE ShippingPolicyId=@Id)
 OR EXISTS(SELECT 1 FROM dbo.ShopifyShippingReassignmentJobs WITH(UPDLOCK,HOLDLOCK) WHERE FromPolicyId=@Id OR ToPolicyId=@Id)
 OR EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE Id<>@Id AND ShopifyShippingCollectionGid=@Gid)
 BEGIN ROLLBACK; THROW 51120,'Policy is referenced or shares a collection.',1; END;
 DECLARE @Next nvarchar(40)=NULL;
 IF @Action=N'Begin' AND @Active=1 AND @Stage=N'Verified'
 BEGIN
   UPDATE dbo.ShippingPolicies SET IsActive=0,DateModified=SYSUTCDATETIME() WHERE Id=@Id;
   SET @Next=N'Retiring:Begin';
 END;
 IF @Active=0 AND @Action=N'DomesticRemoved' AND @Stage=N'Retiring:Begin' SET @Next=N'Retiring:DomesticRemoved';
 IF @Active=0 AND @Action=N'InternationalRemoved' AND @Stage=N'Retiring:DomesticRemoved' SET @Next=N'Retiring:InternationalRemoved';
 IF @Active=0 AND @Action=N'CollectionRemoved' AND @Stage=N'Retiring:InternationalRemoved' SET @Next=N'Retiring:CollectionRemoved';
 IF @Active=0 AND @Action=N'Finalize' AND @Stage=N'Retiring:CollectionRemoved'
 BEGIN
   INSERT dbo.ShippingPolicies_Retired(PolicyId,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,OriginalDateCreated)
   SELECT Id,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,DateCreated FROM dbo.ShippingPolicies WHERE Id=@Id;
   DELETE dbo.ShippingPolicies WHERE Id=@Id;
   SET @Next=N'Retired';
 END;
 IF @Next IS NULL BEGIN ROLLBACK; THROW 51120,'Invalid retirement state transition.',1; END;
 UPDATE dbo.ShippingPolicyMarketsProvisioning SET Stage=@Next,UpdatedUtc=SYSUTCDATETIME() WHERE PolicyId=@Id;
 COMMIT;
END;
GO
-- Fail closed for new assignments during provisioning/retirement, including concurrent requests.
CREATE OR ALTER TRIGGER dbo.TR_Parts_MarketsPolicyAssignment ON dbo.Parts
AFTER INSERT,UPDATE
AS
BEGIN
 SET NOCOUNT ON;
 IF NOT UPDATE(ShippingPolicyId) RETURN;
 IF EXISTS(
    SELECT 1 FROM inserted i LEFT JOIN deleted d ON i.Id=d.Id
    JOIN dbo.ShippingPolicies p WITH(UPDLOCK,HOLDLOCK) ON p.Id=i.ShippingPolicyId
    JOIN dbo.ShippingPolicyMarketsProvisioning m ON m.PolicyId=p.Id
    WHERE p.IsActive=0 AND (d.Id IS NULL OR d.ShippingPolicyId IS NULL OR d.ShippingPolicyId<>i.ShippingPolicyId)
 )
 THROW 51121,'Pending or retiring Markets shipping policy cannot be assigned.',1;
END;
GO
CREATE OR ALTER TRIGGER dbo.TR_ShippingJobs_MarketsPolicyAssignment ON dbo.ShopifyShippingReassignmentJobs
AFTER INSERT,UPDATE
AS
BEGIN
 SET NOCOUNT ON;
 IF NOT (UPDATE(FromPolicyId) OR UPDATE(ToPolicyId)) RETURN;
 IF EXISTS(
    SELECT 1 FROM inserted i LEFT JOIN deleted d ON i.JobId=d.JobId
    CROSS APPLY (VALUES(i.FromPolicyId,d.FromPolicyId),(i.ToPolicyId,d.ToPolicyId)) v(NewId,OldId)
    JOIN dbo.ShippingPolicyMarketsProvisioning m WITH(UPDLOCK,HOLDLOCK) ON m.PolicyId=v.NewId
    LEFT JOIN dbo.ShippingPolicies p WITH(UPDLOCK,HOLDLOCK) ON p.Id=v.NewId
    WHERE (p.Id IS NULL OR p.IsActive=0) AND (d.JobId IS NULL OR v.NewId<>v.OldId)
 )
 THROW 51121,'Pending or retiring Markets shipping policy cannot be assigned to a job.',1;
END;
GO
CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_List
AS
BEGIN
 SET NOCOUNT ON;
 SELECT m.PolicyId,COALESCE(p.Name,a.Name),CONVERT(bit,COALESCE(p.IsActive,0)),m.Stage,m.CollectionGid,m.UpdatedUtc
 FROM dbo.ShippingPolicyMarketsProvisioning m
 LEFT JOIN dbo.ShippingPolicies p ON p.Id=m.PolicyId
 LEFT JOIN dbo.ShippingPolicies_Retired a ON a.PolicyId=m.PolicyId
 WHERE p.Id IS NOT NULL OR a.PolicyId IS NOT NULL
 ORDER BY m.PolicyId DESC;
END;
GO
