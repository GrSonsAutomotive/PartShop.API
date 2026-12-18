-- READ ONLY: run on Site_2024 before and after installation.
SET NOCOUNT ON;
IF DB_NAME() <> N'Site_2024' THROW 52000,'Wrong database. Expected Site_2024 production.',1;
SELECT DB_NAME() AS DatabaseName, SYSUTCDATETIME() AS CheckedUtc, USER_NAME() AS DatabaseUser;
SELECT COUNT_BIG(*) AS PartsCount FROM dbo.Parts;
SELECT COUNT_BIG(*) AS ShippingPolicyCount FROM dbo.ShippingPolicies;
SELECT COUNT_BIG(*) AS OpenShippingJobs FROM dbo.ShopifyShippingReassignmentJobs WHERE IsOpen=1;
SELECT COL_LENGTH(N'dbo.Parts',N'UnavailableSinceUtc') AS UnavailableDateColumnBytes;
SELECT x.ObjectName,x.ExpectedType,CASE WHEN OBJECT_ID(N'dbo.'+x.ObjectName,x.ExpectedType) IS NULL THEN 'MISSING' ELSE 'PRESENT' END AS Status
FROM (VALUES (N'InventoryCleanupDeletedParts',N'U'),
(N'InventoryCleanupAuditArchive',N'U'),
(N'InventoryCleanupPhotoQueue',N'U'),
(N'InventoryCleanupShopifyOperations',N'U'),
(N'ShippingPolicies_Retired',N'U'),
(N'ShippingPolicyMarketsProvisioning',N'U'),
(N'InventoryCleanup_Delete',N'P'),
(N'InventoryCleanupShopify_Begin',N'P'),
(N'InventoryCleanupShopify_CancelPrepared',N'P'),
(N'InventoryCleanupShopify_MarkAttempt',N'P'),
(N'InventoryCleanupShopify_MarkDeleted',N'P'),
(N'InventoryCleanupShopify_RecordError',N'P'),
(N'InventoryCleanupShopify_Finalize',N'P'),
(N'ShippingPolicies_ManageList',N'P'),
(N'ShippingPolicies_ManageCreate',N'P'),
(N'ShippingPolicies_ManageDelete',N'P'),
(N'ShippingPolicyMarkets_Reserve',N'P'),
(N'ShippingPolicyMarkets_Record',N'P'),
(N'ShippingPolicyMarkets_List',N'P'),
(N'ShippingPolicyMarkets_RetirementRead',N'P'),
(N'ShippingPolicyMarkets_RetirementStep',N'P'),
(N'Parts_SetUnavailableSince',N'TR'),
(N'InventoryCleanupShopify_BlockPartUpdate',N'TR'),
(N'TR_Parts_MarketsPolicyAssignment',N'TR'),
(N'TR_ShippingJobs_MarketsPolicyAssignment',N'TR')) x(ObjectName,ExpectedType);
SELECT Id,Name,IsActive,AllowsOnlineCheckout,ShopifyProfileId,ShopifyShippingCollectionGid FROM dbo.ShippingPolicies ORDER BY Id;
