-- Site_2024 production upgrade, December 17, 2026.
-- Run in SSMS/Azure SQL connected directly to the production database.
-- Confirm a recoverable backup/point-in-time restore and maintenance window first.
-- No Shopify calls, DEV data, inventory deletions or test fixtures.
-- Legacy unavailable dates are unknown: conservatively start the 90-day clock now.
SET NOCOUNT ON;
SET XACT_ABORT ON;
IF DB_NAME() <> N'Site_2024' THROW 52000,'Wrong database. Expected Site_2024 production.',1;
IF @@TRANCOUNT <> 0 THROW 52000,'Run as a standalone batch, outside an existing transaction.',1;
IF OBJECT_ID(N'dbo.Parts',N'U') IS NULL OR OBJECT_ID(N'dbo.ShippingPolicies',N'U') IS NULL
 OR OBJECT_ID(N'dbo.ShopifyShippingReassignmentJobs',N'U') IS NULL
 OR OBJECT_ID(N'dbo.EmailDeliveryLog',N'U') IS NULL
 OR COL_LENGTH(N'dbo.ShippingPolicies',N'ShopifyShippingCollectionGid') IS NULL
 OR OBJECT_ID(N'dbo.Parts_Checkout_GetById',N'P') IS NULL
 THROW 52001,'Production schema prerequisites missing; no migration performed.',1;
BEGIN TRY
 BEGIN TRANSACTION;
 DECLARE @PartsBefore bigint = (SELECT COUNT_BIG(*) FROM dbo.Parts WITH(HOLDLOCK));
 DECLARE @PoliciesBefore bigint = (SELECT COUNT_BIG(*) FROM dbo.ShippingPolicies WITH(HOLDLOCK));

-- Source migration: Site_2024/SqlMigrations/20261117_InventoryCleanup_DEV.sql
 EXEC sys.sp_executesql N'SET XACT_ABORT ON;';
 EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.Parts'', N''UnavailableSinceUtc'') IS NULL
  ALTER TABLE dbo.Parts ADD UnavailableSinceUtc datetime2(0) NULL;';
 EXEC sys.sp_executesql N'UPDATE p SET UnavailableSinceUtc=CONVERT(datetime2(0),SYSUTCDATETIME())
FROM dbo.Parts p JOIN dbo.Available a ON a.id=p.availableId
WHERE LOWER(LTRIM(RTRIM(a.status)))=N''unavailable''
  AND p.UnavailableSinceUtc IS NULL;';
 EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.Parts_SetUnavailableSince
ON dbo.Parts AFTER INSERT, UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT UPDATE(availableId) RETURN;
    UPDATE p
       SET UnavailableSinceUtc=CASE
           WHEN LOWER(LTRIM(RTRIM(a.status)))=N''unavailable'' THEN SYSUTCDATETIME()
           ELSE NULL END
    FROM dbo.Parts p
      JOIN inserted i ON i.id=p.id
      LEFT JOIN deleted d ON d.id=i.id
      JOIN dbo.Available a ON a.id=i.availableId
    WHERE d.id IS NULL OR d.availableId<>i.availableId;
END;';
 EXEC sys.sp_executesql N'IF OBJECT_ID(N''dbo.InventoryCleanupDeletedParts'', N''U'') IS NULL
BEGIN
  CREATE TABLE dbo.InventoryCleanupDeletedParts
  (
    Id bigint IDENTITY(1,1) NOT NULL PRIMARY KEY,
    PartId int NOT NULL,
    PartName nvarchar(128) NOT NULL,
    DeletedByUserId int NOT NULL,
    DeletedAtUtc datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME(),
    PartSnapshotJson nvarchar(max) NOT NULL,
    AuditRowCount int NOT NULL,
    PhotoQueueCount int NOT NULL
  );
  CREATE INDEX IX_InventoryCleanupDeletedParts_PartId ON dbo.InventoryCleanupDeletedParts (PartId);
END;';
 EXEC sys.sp_executesql N'IF OBJECT_ID(N''dbo.InventoryCleanupAuditArchive'', N''U'') IS NULL
BEGIN
  CREATE TABLE dbo.InventoryCleanupAuditArchive
  (
    Id bigint IDENTITY(1,1) NOT NULL PRIMARY KEY,
    PartId int NOT NULL,
    OriginalAuditId int NOT NULL,
    ChangedByUserId int NOT NULL,
    ChangeType nvarchar(50) NOT NULL,
    ColumnName nvarchar(128) NOT NULL,
    OldValue nvarchar(4000) NULL,
    NewValue nvarchar(4000) NULL,
    ChangedOn datetime NOT NULL,
    ArchivedAtUtc datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME()
  );
  CREATE INDEX IX_InventoryCleanupAuditArchive_PartId ON dbo.InventoryCleanupAuditArchive (PartId);
END;';
 EXEC sys.sp_executesql N'IF OBJECT_ID(N''dbo.InventoryCleanupPhotoQueue'', N''U'') IS NULL
BEGIN
  CREATE TABLE dbo.InventoryCleanupPhotoQueue
  (
    Id bigint IDENTITY(1,1) NOT NULL PRIMARY KEY,
    PartId int NOT NULL,
    Url nvarchar(260) NOT NULL,
    Status nvarchar(20) NOT NULL DEFAULT N''Pending'',
    Attempts int NOT NULL DEFAULT 0,
    LastError nvarchar(2000) NULL,
    DateCreatedUtc datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME(),
    DateModifiedUtc datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME()
  );
  CREATE INDEX IX_InventoryCleanupPhotoQueue_Status ON dbo.InventoryCleanupPhotoQueue (Status, Id);
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.InventoryCleanup_Delete
    @PartId int,
    @DeletedByUserId int,
    @MinimumAgeDays int = 90
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @PartId <= 0 OR @DeletedByUserId <= 0
        THROW 51001, ''Invalid part or administrator.'', 1;
    IF @MinimumAgeDays < 90
        SET @MinimumAgeDays = 90;

    DECLARE @PartName nvarchar(128), @PartSnapshot nvarchar(max),
            @Status nvarchar(128), @UnavailableSinceUtc datetime2(0),
            @ProductId bigint, @VariantId bigint, @InventoryId bigint,
            @AuditRowCount int, @PhotoQueueCount int;

    BEGIN TRY
        BEGIN TRANSACTION;
        SELECT @PartName=p.name, @UnavailableSinceUtc=p.UnavailableSinceUtc,
               @ProductId=p.ShopifyProductId, @VariantId=p.ShopifyVariantId,
               @InventoryId=p.ShopifyInventoryItemId, @Status=a.status
        FROM dbo.Parts p WITH (UPDLOCK, HOLDLOCK)
        INNER JOIN dbo.Available a ON a.id=p.availableId
        WHERE p.id=@PartId;

        IF @PartName IS NULL
            THROW 51002, ''Part no longer exists.'', 1;
        IF LOWER(LTRIM(RTRIM(@Status))) <> N''unavailable''
            THROW 51003, ''Only unavailable parts may be permanently deleted.'', 1;
        IF @UnavailableSinceUtc IS NULL OR @UnavailableSinceUtc > DATEADD(DAY, -@MinimumAgeDays, SYSUTCDATETIME())
            THROW 51004, ''Part has not satisfied the minimum unavailable age.'', 1;
        IF @ProductId IS NOT NULL OR @VariantId IS NOT NULL OR @InventoryId IS NOT NULL
            THROW 51005, ''A Shopify link remains; coordinated Shopify deletion is required.'', 1;

        IF EXISTS (SELECT 1 FROM dbo.PartSales WHERE PartId=@PartId)
          OR EXISTS (SELECT 1 FROM dbo.RefundRequests WHERE PartId=@PartId)
          OR EXISTS (SELECT 1 FROM dbo.RefundRequestItems WHERE PartId=@PartId)
          OR EXISTS (SELECT 1 FROM dbo.RefundFinalizationItems WHERE PartId=@PartId)
          OR EXISTS (SELECT 1 FROM dbo.RefundInventoryDispositionActions WHERE PartId=@PartId)
          OR EXISTS (SELECT 1 FROM dbo.RefundInventoryDispositionItems WHERE PartId=@PartId)
            THROW 51006, ''This part has sales or refund history. Preserve it instead of permanently deleting.'', 1;

        IF EXISTS (SELECT 1 FROM dbo.AdminDiscountCodes WHERE PartId=@PartId)
            THROW 51007, ''This part is referenced by a discount. Resolve the discount before deleting.'', 1;

        SELECT @PartSnapshot = (
            SELECT * FROM dbo.Parts WHERE id=@PartId FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
        );

        INSERT dbo.InventoryCleanupAuditArchive
          (PartId,OriginalAuditId,ChangedByUserId,ChangeType,ColumnName,OldValue,NewValue,ChangedOn)
        SELECT PartId,Id,ChangedByUserId,ChangeType,ColumnName,OldValue,NewValue,ChangedOn
        FROM dbo.PartsAudit WHERE PartId=@PartId;
        SET @AuditRowCount=@@ROWCOUNT;

        ;WITH Photos AS (
          SELECT [Url] FROM dbo.PartImages WHERE PartId=@PartId
          UNION
          SELECT [image] FROM dbo.Parts WHERE id=@PartId AND [image] IS NOT NULL
        )
        INSERT dbo.InventoryCleanupPhotoQueue (PartId, Url)
        SELECT @PartId, photos.[Url]
        FROM Photos photos
        WHERE photos.[Url] LIKE N''/uploads/items/%''
          AND NOT EXISTS (SELECT 1 FROM dbo.PartImages pi
                          WHERE pi.PartId<>@PartId AND pi.[Url]=photos.[Url])
          AND NOT EXISTS (SELECT 1 FROM dbo.Parts p
                          WHERE p.id<>@PartId AND p.[image]=photos.[Url])
          AND NOT EXISTS (SELECT 1 FROM dbo.InventoryCleanupPhotoQueue q
                          WHERE q.PartId=@PartId AND q.[Url]=photos.[Url]);
        SET @PhotoQueueCount=@@ROWCOUNT;

        DELETE FROM dbo.PartCategories WHERE PartId=@PartId;
        DELETE FROM dbo.PartFitments WHERE PartId=@PartId;
        DELETE FROM dbo.PartImages WHERE PartId=@PartId;
        DELETE FROM dbo.PartsAudit WHERE PartId=@PartId;
        DELETE FROM dbo.Parts WHERE id=@PartId;

        INSERT dbo.InventoryCleanupDeletedParts
          (PartId,PartName,DeletedByUserId,PartSnapshotJson,AuditRowCount,PhotoQueueCount)
        VALUES (@PartId,@PartName,@DeletedByUserId,@PartSnapshot,@AuditRowCount,@PhotoQueueCount);
        COMMIT TRANSACTION;
        SELECT @PhotoQueueCount AS PhotoQueueCount, @AuditRowCount AS ArchivedAuditCount;
    END TRY
    BEGIN CATCH
        IF XACT_STATE()<>0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;';

-- Source migration: Site_2024/SqlMigrations/20261117_InventoryCleanup_Shopify_DEV.sql
 EXEC sys.sp_executesql N'SET XACT_ABORT ON;';
 EXEC sys.sp_executesql N'IF OBJECT_ID(N''dbo.InventoryCleanupShopifyOperations'',N''U'') IS NULL
BEGIN
    CREATE TABLE dbo.InventoryCleanupShopifyOperations
    (
        Id bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_InventoryCleanupShopifyOperations PRIMARY KEY,
        PartId int NOT NULL,
        ShopifyProductId bigint NOT NULL,
        ShopDomain nvarchar(255) NOT NULL,
        State nvarchar(32) NOT NULL, -- Prepared, Attempted, ShopifyDeleted, Completed, Cancelled
        RequestedByUserId int NOT NULL,
        CreatedAtUtc datetime2(0) NOT NULL CONSTRAINT DF_InventoryCleanupShopifyOperations_Created DEFAULT SYSUTCDATETIME(),
        UpdatedAtUtc datetime2(0) NOT NULL CONSTRAINT DF_InventoryCleanupShopifyOperations_Updated DEFAULT SYSUTCDATETIME(),
        AttemptCount int NOT NULL CONSTRAINT DF_InventoryCleanupShopifyOperations_Attempts DEFAULT 0,
        LastAttemptAtUtc datetime2(0) NULL,
        ShopifyDeletedAtUtc datetime2(0) NULL,
        LocalDeletedAtUtc datetime2(0) NULL,
        LastError nvarchar(2000) NULL,
        CONSTRAINT UQ_InventoryCleanupShopifyOperations_PartId UNIQUE (PartId),
        CONSTRAINT CK_InventoryCleanupShopifyOperations_State
          CHECK (State IN (N''Prepared'',N''Attempted'',N''ShopifyDeleted'',N''Completed'',N''Cancelled''))
    );
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.InventoryCleanupShopify_BlockPartUpdate
ON dbo.Parts
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    IF CONVERT(int, ISNULL(SESSION_CONTEXT(N''InventoryCleanupShopifyFinalizing''),0)) = 1 RETURN;
    IF EXISTS
    (
        SELECT 1 FROM inserted i
        INNER JOIN dbo.InventoryCleanupShopifyOperations o ON o.PartId=i.id
        WHERE o.State IN (N''Prepared'', N''Attempted'', N''ShopifyDeleted'')
    )
      THROW 51100, ''Part is locked for coordinated Shopify cleanup. Finish or recover that operation first.'', 1;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.InventoryCleanupShopify_Begin
    @PartId int, @UserId int, @ShopDomain nvarchar(255),
    @ShopifyProductId bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @PartId<=0 OR @UserId<=0 OR @ShopifyProductId<=0
        THROW 51101, ''Invalid cleanup request.'', 1;
    IF NULLIF(LTRIM(RTRIM(@ShopDomain)),N'''') IS NULL
        THROW 51102, ''Shopify store identity is required.'', 1;

    BEGIN TRY
      BEGIN TRANSACTION;
      DECLARE @status nvarchar(128), @since datetime2(0),
              @product bigint, @variant bigint, @inventory bigint,
              @sold bigint, @lastOrder bigint, @soldOn datetime2(0),
              @found bit=0;
      SELECT @status=a.status, @since=p.UnavailableSinceUtc,
             @product=p.ShopifyProductId, @variant=p.ShopifyVariantId,
             @inventory=p.ShopifyInventoryItemId, @sold=ps.QuantitySold,
             @lastOrder=p.ShopifyOrderId, @soldOn=p.SoldOnUtc, @found=1
      FROM dbo.Parts p WITH (UPDLOCK,HOLDLOCK)
      INNER JOIN dbo.Available a ON a.id=p.availableId
      OUTER APPLY (SELECT SUM(CONVERT(bigint,QuantitySold)) QuantitySold
                   FROM dbo.PartSales WHERE PartId=p.id) ps
      WHERE p.id=@PartId;

      IF @found=0 OR @product IS NULL OR @product<>@ShopifyProductId
         THROW 51103, ''Part missing or Shopify product linkage changed.'', 1;
      IF LOWER(LTRIM(RTRIM(@status)))<>N''unavailable''
         THROW 51104, ''Part must be unavailable.'', 1;
      IF @since IS NULL OR @since>DATEADD(DAY,-90,SYSUTCDATETIME())
         THROW 51105, ''Part has not been unavailable for 90 days.'', 1;
      IF ISNULL(@sold,0)>0 OR @lastOrder IS NOT NULL OR @soldOn IS NOT NULL
         THROW 51106, ''Sales history requires archival, not deletion.'', 1;

      IF EXISTS(SELECT 1 FROM dbo.PartSales WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundRequests WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundRequestItems WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundFinalizationItems WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundInventoryDispositionActions WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundInventoryDispositionItems WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.AdminDiscountCodes WHERE PartId=@PartId)
         THROW 51107, ''Sales, return, or discount dependency prevents deletion.'', 1;

      IF EXISTS(SELECT 1 FROM dbo.Parts WHERE id<>@PartId AND ShopifyProductId=@ShopifyProductId)
         THROW 51108, ''Another listing references this Shopify product.'', 1;

      IF EXISTS(SELECT 1 FROM dbo.InventoryCleanupShopifyOperations WHERE PartId=@PartId)
      BEGIN
         IF EXISTS(SELECT 1 FROM dbo.InventoryCleanupShopifyOperations
                       WHERE PartId=@PartId AND State=N''Cancelled'')
         BEGIN
            UPDATE dbo.InventoryCleanupShopifyOperations
            SET ShopifyProductId=@ShopifyProductId, ShopDomain=@ShopDomain,
                RequestedByUserId=@UserId, State=N''Prepared'',
                AttemptCount=0, LastAttemptAtUtc=NULL, ShopifyDeletedAtUtc=NULL,
                LocalDeletedAtUtc=NULL, LastError=NULL, UpdatedAtUtc=SYSUTCDATETIME()
            WHERE PartId=@PartId;
         END
         ELSE IF NOT EXISTS(SELECT 1 FROM dbo.InventoryCleanupShopifyOperations
                       WHERE PartId=@PartId AND ShopifyProductId=@ShopifyProductId
                         AND ShopDomain=@ShopDomain
                         AND State IN (N''Prepared'',N''Attempted'',N''ShopifyDeleted''))
            THROW 51109, ''An incompatible or finished cleanup operation exists.'', 1;
      END
      ELSE
      BEGIN
        INSERT dbo.InventoryCleanupShopifyOperations
            (PartId,ShopifyProductId,ShopDomain,State,RequestedByUserId)
        VALUES (@PartId,@ShopifyProductId,@ShopDomain,N''Prepared'',@UserId);
      END
      COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
      IF XACT_STATE()<>0 ROLLBACK TRANSACTION;
      THROW;
    END CATCH
    SELECT Id, PartId, ShopifyProductId, ShopDomain, State, AttemptCount
    FROM dbo.InventoryCleanupShopifyOperations WHERE PartId=@PartId;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.InventoryCleanupShopify_CancelPrepared
    @PartId int, @ShopDomain nvarchar(255), @ShopifyProductId bigint
AS
BEGIN
    SET NOCOUNT ON;

    UPDATE dbo.InventoryCleanupShopifyOperations
    SET State=N''Cancelled'', UpdatedAtUtc=SYSUTCDATETIME()
    WHERE PartId=@PartId AND ShopDomain=@ShopDomain
      AND ShopifyProductId=@ShopifyProductId AND State=N''Prepared''
      AND AttemptCount=0;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.InventoryCleanupShopify_MarkAttempt
    @PartId int, @ShopDomain nvarchar(255), @ShopifyProductId bigint
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.InventoryCleanupShopifyOperations
    SET State=N''Attempted'', AttemptCount=AttemptCount+1,
        LastAttemptAtUtc=SYSUTCDATETIME(), UpdatedAtUtc=SYSUTCDATETIME(),
        LastError=NULL
    WHERE PartId=@PartId AND ShopDomain=@ShopDomain
      AND ShopifyProductId=@ShopifyProductId AND State IN (N''Prepared'',N''Attempted'');
    IF @@ROWCOUNT<>1 THROW 51110, ''Shopify operation is not eligible for an attempt.'', 1;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.InventoryCleanupShopify_MarkDeleted
    @PartId int, @ShopDomain nvarchar(255), @ShopifyProductId bigint
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.InventoryCleanupShopifyOperations
    SET State=N''ShopifyDeleted'',
        ShopifyDeletedAtUtc=COALESCE(ShopifyDeletedAtUtc,SYSUTCDATETIME()),
        UpdatedAtUtc=SYSUTCDATETIME(), LastError=NULL
    WHERE PartId=@PartId AND ShopDomain=@ShopDomain AND ShopifyProductId=@ShopifyProductId
      AND State IN (N''Prepared'',N''Attempted'',N''ShopifyDeleted'');
    IF @@ROWCOUNT<>1 THROW 51111, ''Shopify deletion acknowledgement did not match the operation.'', 1;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.InventoryCleanupShopify_RecordError
    @PartId int, @ShopDomain nvarchar(255), @Message nvarchar(2000)
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.InventoryCleanupShopifyOperations
    SET LastError=LEFT(@Message,2000), UpdatedAtUtc=SYSUTCDATETIME()
    WHERE PartId=@PartId AND ShopDomain=@ShopDomain
      AND State IN (N''Prepared'',N''Attempted'',N''ShopifyDeleted'');
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.InventoryCleanupShopify_Finalize
    @PartId int, @UserId int, @ShopDomain nvarchar(255), @ShopifyProductId bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
      BEGIN TRANSACTION;
      DECLARE @found int=0;
      SELECT @found=1 FROM dbo.InventoryCleanupShopifyOperations WITH(UPDLOCK,HOLDLOCK)
      WHERE PartId=@PartId AND ShopifyProductId=@ShopifyProductId
        AND ShopDomain=@ShopDomain AND State=N''ShopifyDeleted'';
      IF @found=0 THROW 51112, ''Shopify product deletion has not been confirmed.'', 1;

      IF NOT EXISTS(SELECT 1 FROM dbo.Parts WITH(UPDLOCK,HOLDLOCK)
                    WHERE id=@PartId AND ShopifyProductId=@ShopifyProductId)
        THROW 51113, ''Local Shopify link changed since external deletion.'', 1;


      IF EXISTS(SELECT 1 FROM dbo.Parts WHERE id=@PartId
                AND (ShopifyOrderId IS NOT NULL OR SoldOnUtc IS NOT NULL))
          OR EXISTS(SELECT 1 FROM dbo.PartSales WHERE PartId=@PartId)
        THROW 51114, ''Sales history appeared during deletion.'', 1;

      EXEC sys.sp_set_session_context @key=N''InventoryCleanupShopifyFinalizing'',@value=1;
      UPDATE dbo.Parts
        SET ShopifyProductId=NULL, ShopifyVariantId=NULL, ShopifyInventoryItemId=NULL
        WHERE id=@PartId AND ShopifyProductId=@ShopifyProductId;
      IF @@ROWCOUNT<>1 THROW 51115, ''Local Shopify unlink failed.'', 1;

      EXEC dbo.InventoryCleanup_Delete
           @PartId=@PartId, @DeletedByUserId=@UserId, @MinimumAgeDays=90;

      UPDATE dbo.InventoryCleanupShopifyOperations
         SET State=N''Completed'', LocalDeletedAtUtc=SYSUTCDATETIME(),
             UpdatedAtUtc=SYSUTCDATETIME(), LastError=NULL
      WHERE PartId=@PartId AND State=N''ShopifyDeleted'';
      IF @@ROWCOUNT<>1 THROW 51116, ''Unable to mark cleanup as finished.'', 1;

      COMMIT TRANSACTION;
      EXEC sys.sp_set_session_context @key=N''InventoryCleanupShopifyFinalizing'',@value=NULL;
    END TRY
    BEGIN CATCH
      IF XACT_STATE()<>0 ROLLBACK TRANSACTION;
      EXEC sys.sp_set_session_context @key=N''InventoryCleanupShopifyFinalizing'',@value=NULL;
      THROW;
    END CATCH
END;';

-- Source migration: database/migrations/20261217_01_ShippingPolicyManagement.sql
 EXEC sys.sp_executesql N'IF OBJECT_ID(N''dbo.ShippingPolicies_Retired'', N''U'') IS NULL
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
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicies_ManageList
AS
BEGIN
 SET NOCOUNT ON;
 SELECT s.Id,s.Name,s.AllowsOnlineCheckout,
 CONVERT(varchar(30),s.ShopifyProfileId),s.ShopifyShippingCollectionGid,
 (SELECT COUNT(*) FROM dbo.Parts p WHERE p.ShippingPolicyId=s.Id),
 (SELECT COUNT(*) FROM dbo.ShopifyShippingReassignmentJobs j WHERE j.FromPolicyId=s.Id OR j.ToPolicyId=s.Id),
 CONVERT(bit,CASE WHEN LOWER(LTRIM(RTRIM(s.Name))) IN (''general'',''default'',''general shipping'',''general profile'',''calculated shipping'') THEN 1 ELSE 0 END)
 FROM dbo.ShippingPolicies s WHERE s.IsActive=1 ORDER BY s.Name,s.Id;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicies_ManageCreate
 @Name nvarchar(128), @AllowsOnlineCheckout bit, @Id int OUTPUT
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 SET @Name=LTRIM(RTRIM(@Name));
 IF @Name IS NULL OR LEN(@Name)=0 THROW 51101,''Name is required.'',1;
 BEGIN TRAN;
 IF EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE LOWER(LTRIM(RTRIM(Name)))=LOWER(@Name))
 OR EXISTS(SELECT 1 FROM dbo.ShippingPolicies_Retired WITH(UPDLOCK,HOLDLOCK) WHERE LOWER(LTRIM(RTRIM(Name)))=LOWER(@Name))
 BEGIN ROLLBACK; THROW 51102,''A shipping policy with this name already exists or has a retired Shopify mapping.'',1; END;
 INSERT dbo.ShippingPolicies(Name,AllowsOnlineCheckout,IsActive) VALUES(@Name,@AllowsOnlineCheckout,1);
 SET @Id=CONVERT(int,SCOPE_IDENTITY());
 COMMIT;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicies_ManageDelete
 @Id int, @RetireMapped bit = 0
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 DECLARE @Name nvarchar(128), @Profile bigint, @Collection nvarchar(255);
 SELECT @Name=Name,@Profile=ShopifyProfileId,@Collection=ShopifyShippingCollectionGid FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE Id=@Id AND IsActive=1;
 IF @Name IS NULL BEGIN ROLLBACK; THROW 51103,''Active shipping policy not found.'',1; END;
 IF LOWER(LTRIM(RTRIM(@Name))) IN (''general'',''default'',''general shipping'',''general profile'',''calculated shipping'')
 BEGIN ROLLBACK; THROW 51104,''Protected shipping policy.'',1; END;
 IF EXISTS(SELECT 1 FROM dbo.Parts WITH(UPDLOCK,HOLDLOCK) WHERE ShippingPolicyId=@Id)
 OR EXISTS(SELECT 1 FROM dbo.ShopifyShippingReassignmentJobs WITH(UPDLOCK,HOLDLOCK) WHERE FromPolicyId=@Id OR ToPolicyId=@Id)
 BEGIN ROLLBACK; THROW 51105,''Shipping policy is referenced by inventory or shipping job history.'',1; END;


 IF @Profile IS NOT NULL OR NULLIF(LTRIM(RTRIM(@Collection)),'''') IS NOT NULL
 BEGIN
   IF @RetireMapped=0 BEGIN ROLLBACK; THROW 51106,''Confirm local retirement of this Shopify-mapped policy.'',1; END;
   INSERT dbo.ShippingPolicies_Retired(PolicyId,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,OriginalDateCreated)
   SELECT Id,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,DateCreated FROM dbo.ShippingPolicies WHERE Id=@Id;
 END;
 DELETE dbo.ShippingPolicies WHERE Id=@Id;
 COMMIT;
END;';

-- Source migration: database/migrations/20261217_02_MarketsShippingProvisioning.sql
 EXEC sys.sp_executesql N'IF OBJECT_ID(N''dbo.ShippingPolicyMarketsProvisioning'', N''U'') IS NULL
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
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_Reserve
 @Name nvarchar(128), @RequestJson nvarchar(max), @Id int OUTPUT
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 IF EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE LOWER(LTRIM(RTRIM(Name)))=LOWER(@Name))
 OR EXISTS(SELECT 1 FROM dbo.ShippingPolicies_Retired WITH(UPDLOCK,HOLDLOCK) WHERE LOWER(LTRIM(RTRIM(Name)))=LOWER(@Name))
 BEGIN ROLLBACK; THROW 51102,''Name already exists or is pending/retired. Do not retry a partially created profile.'',1; END;
 INSERT dbo.ShippingPolicies(Name,IsActive,AllowsOnlineCheckout) VALUES(@Name,0,1);
 SET @Id=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.ShippingPolicyMarketsProvisioning(PolicyId,RequestJson,Stage) VALUES(@Id,@RequestJson,N''Reserved'');
 COMMIT;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_Record
 @Id int, @Stage nvarchar(40), @CollectionGid nvarchar(255)=NULL, @VerifiedOptionsJson nvarchar(max)=NULL
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 IF NOT EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE Id=@Id AND IsActive=0)
 BEGIN ROLLBACK; THROW 51110,''Expected inactive pending policy.'',1; END;
 UPDATE dbo.ShippingPolicyMarketsProvisioning
 SET Stage=@Stage,CollectionGid=COALESCE(@CollectionGid,CollectionGid),
 VerifiedOptionsJson=COALESCE(@VerifiedOptionsJson,VerifiedOptionsJson),UpdatedUtc=SYSUTCDATETIME()
 WHERE PolicyId=@Id AND Stage<>N''Verified'';
 IF @@ROWCOUNT<>1 BEGIN ROLLBACK; THROW 51111,''Pending provisioning row not found.'',1; END;
 IF @CollectionGid IS NOT NULL UPDATE dbo.ShippingPolicies SET ShopifyShippingCollectionGid=@CollectionGid,DateModified=SYSUTCDATETIME() WHERE Id=@Id;
 IF @Stage=N''Verified''
 BEGIN
   IF @VerifiedOptionsJson IS NULL OR @CollectionGid IS NULL
   BEGIN ROLLBACK; THROW 51112,''Verified mapping is required.'',1; END;
   UPDATE dbo.ShippingPolicies SET IsActive=1,DateModified=SYSUTCDATETIME() WHERE Id=@Id;
 END;
 COMMIT;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_List
AS
BEGIN
 SET NOCOUNT ON;
 SELECT p.Id,p.Name,p.IsActive,m.Stage,m.CollectionGid,m.UpdatedUtc
 FROM dbo.ShippingPolicyMarketsProvisioning m JOIN dbo.ShippingPolicies p ON p.Id=m.PolicyId ORDER BY p.Id DESC;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicies_ManageDelete
 @Id int, @RetireMapped bit = 0
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRAN;
 DECLARE @Name nvarchar(128), @Profile bigint, @Collection nvarchar(255);
 SELECT @Name=Name,@Profile=ShopifyProfileId,@Collection=ShopifyShippingCollectionGid FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE Id=@Id AND IsActive=1;
 IF @Name IS NULL BEGIN ROLLBACK; THROW 51103,''Active shipping policy not found.'',1; END;
 IF LOWER(LTRIM(RTRIM(@Name))) IN (''general'',''default'',''general shipping'',''general profile'',''calculated shipping'')
 BEGIN ROLLBACK; THROW 51104,''Protected shipping policy.'',1; END;
 IF EXISTS(SELECT 1 FROM dbo.Parts WITH(UPDLOCK,HOLDLOCK) WHERE ShippingPolicyId=@Id)
 OR EXISTS(SELECT 1 FROM dbo.ShopifyShippingReassignmentJobs WITH(UPDLOCK,HOLDLOCK) WHERE FromPolicyId=@Id OR ToPolicyId=@Id)
 BEGIN ROLLBACK; THROW 51105,''Shipping policy is referenced by inventory or shipping job history.'',1; END;
 IF EXISTS(SELECT 1 FROM dbo.ShippingPolicyMarketsProvisioning WHERE PolicyId=@Id)
 BEGIN ROLLBACK; THROW 51106,''Markets-managed policy requires coordinated remote retirement; local deletion is blocked.'',1; END;
 IF @Profile IS NOT NULL OR NULLIF(LTRIM(RTRIM(@Collection)),'''') IS NOT NULL
 BEGIN
   IF @RetireMapped=0 BEGIN ROLLBACK; THROW 51106,''Confirm local retirement of this Shopify-mapped policy.'',1; END;
   INSERT dbo.ShippingPolicies_Retired(PolicyId,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,OriginalDateCreated)
   SELECT Id,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,DateCreated FROM dbo.ShippingPolicies WHERE Id=@Id;
 END;
 DELETE dbo.ShippingPolicies WHERE Id=@Id;
 COMMIT;
END;';

-- Source migration: database/migrations/20261217_03_MarketsShippingRetirement.sql
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_RetirementRead
 @Id int
AS
BEGIN
 SET NOCOUNT ON;
 SELECT p.Name,p.ShopifyShippingCollectionGid,m.RequestJson,m.VerifiedOptionsJson
 FROM dbo.ShippingPolicies p JOIN dbo.ShippingPolicyMarketsProvisioning m ON p.Id=m.PolicyId
 WHERE p.Id=@Id AND p.IsActive=1 AND p.AllowsOnlineCheckout=1 AND p.ShopifyProfileId IS NULL
 AND m.Stage=N''Verified'' AND m.VerifiedOptionsJson IS NOT NULL AND m.CollectionGid=p.ShopifyShippingCollectionGid
 AND NOT EXISTS(SELECT 1 FROM dbo.Parts WHERE ShippingPolicyId=@Id)
 AND NOT EXISTS(SELECT 1 FROM dbo.ShopifyShippingReassignmentJobs WHERE FromPolicyId=@Id OR ToPolicyId=@Id)
 AND NOT EXISTS(SELECT 1 FROM dbo.ShippingPolicies other WHERE other.Id<>@Id AND other.ShopifyShippingCollectionGid=p.ShopifyShippingCollectionGid);
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_RetirementStep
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
 BEGIN ROLLBACK; THROW 51120,''Policy or verified mapping not found.'',1; END;
 IF @Action LIKE N''ReviewRequired:%'' AND @Active=0 AND @Stage LIKE N''Retiring:%''
 BEGIN
   UPDATE dbo.ShippingPolicyMarketsProvisioning SET Stage=@Action,UpdatedUtc=SYSUTCDATETIME() WHERE PolicyId=@Id;
   COMMIT; RETURN;
 END;
 IF EXISTS(SELECT 1 FROM dbo.Parts WITH(UPDLOCK,HOLDLOCK) WHERE ShippingPolicyId=@Id)
 OR EXISTS(SELECT 1 FROM dbo.ShopifyShippingReassignmentJobs WITH(UPDLOCK,HOLDLOCK) WHERE FromPolicyId=@Id OR ToPolicyId=@Id)
 OR EXISTS(SELECT 1 FROM dbo.ShippingPolicies WITH(UPDLOCK,HOLDLOCK) WHERE Id<>@Id AND ShopifyShippingCollectionGid=@Gid)
 BEGIN ROLLBACK; THROW 51120,''Policy is referenced or shares a collection.'',1; END;
 DECLARE @Next nvarchar(40)=NULL;
 IF @Action=N''Begin'' AND @Active=1 AND @Stage=N''Verified''
 BEGIN
   UPDATE dbo.ShippingPolicies SET IsActive=0,DateModified=SYSUTCDATETIME() WHERE Id=@Id;
   SET @Next=N''Retiring:Begin'';
 END;
 IF @Active=0 AND @Action=N''DomesticRemoved'' AND @Stage=N''Retiring:Begin'' SET @Next=N''Retiring:DomesticRemoved'';
 IF @Active=0 AND @Action=N''InternationalRemoved'' AND @Stage=N''Retiring:DomesticRemoved'' SET @Next=N''Retiring:InternationalRemoved'';
 IF @Active=0 AND @Action=N''CollectionRemoved'' AND @Stage=N''Retiring:InternationalRemoved'' SET @Next=N''Retiring:CollectionRemoved'';
 IF @Active=0 AND @Action=N''Finalize'' AND @Stage=N''Retiring:CollectionRemoved''
 BEGIN
   INSERT dbo.ShippingPolicies_Retired(PolicyId,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,OriginalDateCreated)
   SELECT Id,Name,ShopifyProfileId,ShopifyShippingCollectionGid,AllowsOnlineCheckout,DateCreated FROM dbo.ShippingPolicies WHERE Id=@Id;
   DELETE dbo.ShippingPolicies WHERE Id=@Id;
   SET @Next=N''Retired'';
 END;
 IF @Next IS NULL BEGIN ROLLBACK; THROW 51120,''Invalid retirement state transition.'',1; END;
 UPDATE dbo.ShippingPolicyMarketsProvisioning SET Stage=@Next,UpdatedUtc=SYSUTCDATETIME() WHERE PolicyId=@Id;
 COMMIT;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.TR_Parts_MarketsPolicyAssignment ON dbo.Parts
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
 THROW 51121,''Pending or retiring Markets shipping policy cannot be assigned.'',1;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.TR_ShippingJobs_MarketsPolicyAssignment ON dbo.ShopifyShippingReassignmentJobs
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
 THROW 51121,''Pending or retiring Markets shipping policy cannot be assigned to a job.'',1;
END;';
 EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.ShippingPolicyMarkets_List
AS
BEGIN
 SET NOCOUNT ON;
 SELECT m.PolicyId,COALESCE(p.Name,a.Name),CONVERT(bit,COALESCE(p.IsActive,0)),m.Stage,m.CollectionGid,m.UpdatedUtc
 FROM dbo.ShippingPolicyMarketsProvisioning m
 LEFT JOIN dbo.ShippingPolicies p ON p.Id=m.PolicyId
 LEFT JOIN dbo.ShippingPolicies_Retired a ON a.PolicyId=m.PolicyId
 WHERE p.Id IS NOT NULL OR a.PolicyId IS NOT NULL
 ORDER BY m.PolicyId DESC;
END;';

 IF COL_LENGTH(N'dbo.Parts',N'UnavailableSinceUtc') IS NULL THROW 52002,'Unavailable date column missing.',1;
 IF OBJECT_ID(N'dbo.InventoryCleanupDeletedParts',N'U') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupAuditArchive',N'U') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupPhotoQueue',N'U') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupShopifyOperations',N'U') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicies_Retired',N'U') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicyMarketsProvisioning',N'U') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanup_Delete',N'P') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupShopify_Begin',N'P') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupShopify_CancelPrepared',N'P') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupShopify_MarkAttempt',N'P') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupShopify_MarkDeleted',N'P') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupShopify_RecordError',N'P') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupShopify_Finalize',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicies_ManageList',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicies_ManageCreate',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicies_ManageDelete',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicyMarkets_Reserve',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicyMarkets_Record',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicyMarkets_List',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicyMarkets_RetirementRead',N'P') IS NULL
 OR OBJECT_ID(N'dbo.ShippingPolicyMarkets_RetirementStep',N'P') IS NULL
 OR OBJECT_ID(N'dbo.Parts_SetUnavailableSince',N'TR') IS NULL
 OR OBJECT_ID(N'dbo.InventoryCleanupShopify_BlockPartUpdate',N'TR') IS NULL
 OR OBJECT_ID(N'dbo.TR_Parts_MarketsPolicyAssignment',N'TR') IS NULL
 OR OBJECT_ID(N'dbo.TR_ShippingJobs_MarketsPolicyAssignment',N'TR') IS NULL
 THROW 52002,'Required release object missing.',1;
 IF @PartsBefore <> (SELECT COUNT_BIG(*) FROM dbo.Parts) OR @PoliciesBefore <> (SELECT COUNT_BIG(*) FROM dbo.ShippingPolicies)
 THROW 52003,'Inventory or policy count changed during migration.',1;
 COMMIT TRANSACTION;
END TRY
BEGIN CATCH
 IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
 THROW;
END CATCH;
SELECT 'MIGRATION COMMITTED' AS Result;
SELECT DB_NAME() AS DatabaseName, COUNT_BIG(*) AS PartsCount FROM dbo.Parts;
SELECT COUNT_BIG(*) AS ShippingPolicyCount FROM dbo.ShippingPolicies;
EXEC sys.sp_executesql N'SELECT COUNT_BIG(*) AS HistoricalUnavailableCount FROM dbo.Parts WHERE UnavailableSinceUtc IS NOT NULL;';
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
