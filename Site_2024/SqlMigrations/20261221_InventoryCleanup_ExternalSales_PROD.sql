-- PRODUCTION release candidate. Run only after baseline verification and DEV restock regression validation.
-- Reviewed against existing Inventory Cleanup migrations; take a database backup first.
-- Depends on 20261117_InventoryCleanup_DEV.sql and
-- 20261117_InventoryCleanup_Shopify_DEV.sql.
SET XACT_ABORT ON;
GO

IF OBJECT_ID(N'dbo.InventoryCleanupExternalSales', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.InventoryCleanupExternalSales
    (
        PartId int NOT NULL PRIMARY KEY, -- intentionally no FK; audit persists after deletion
        PartName nvarchar(128) NOT NULL,
        PartNumber nvarchar(128) NULL,
        ShopifyProductId bigint NULL,
        VerifiedShopDomain nvarchar(255) NULL,
        InvalidatedAtUtc datetime2(0) NULL,
        PriorAvailableId int NOT NULL,
        PriorQuantity int NOT NULL,
        ReportedSoldOnUtc datetime2(0) NULL,
        Reason nvarchar(2000) NOT NULL,
        ConfirmedByUserId int NOT NULL,
        ConfirmedAtUtc datetime2(0) NOT NULL
            CONSTRAINT DF_InventoryCleanupExternalSales_Confirmed DEFAULT SYSUTCDATETIME(),
        CONSTRAINT CK_InventoryCleanupExternalSales_Reason
            CHECK (LEN(LTRIM(RTRIM(Reason))) >= 10)
    );
END;
GO
IF COL_LENGTH(N'dbo.InventoryCleanupExternalSales', N'VerifiedShopDomain') IS NULL
    ALTER TABLE dbo.InventoryCleanupExternalSales ADD VerifiedShopDomain nvarchar(255) NULL;
GO
IF COL_LENGTH(N'dbo.InventoryCleanupExternalSales', N'InvalidatedAtUtc') IS NULL
    ALTER TABLE dbo.InventoryCleanupExternalSales ADD InvalidatedAtUtc datetime2(0) NULL;
GO

-- Preserve historical attestations, but revoke immediate-delete eligibility
-- when stock is restored or the listing is reactivated/relinked.
CREATE OR ALTER TRIGGER dbo.InventoryCleanupExternalSales_InvalidateOnRestock
ON dbo.Parts AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    IF CONVERT(int, ISNULL(SESSION_CONTEXT(N'InventoryCleanupShopifyFinalizing'),0)) = 1 RETURN;
    UPDATE x SET InvalidatedAtUtc=SYSUTCDATETIME()
    FROM dbo.InventoryCleanupExternalSales x
    JOIN inserted i ON i.id=x.PartId
    JOIN dbo.Available a ON a.id=i.availableId
    WHERE x.InvalidatedAtUtc IS NULL
      AND (i.Quantity<>0
           OR LOWER(LTRIM(RTRIM(a.status)))<>N'unavailable'
           OR ISNULL(i.ShopifyProductId,-1)<>ISNULL(x.ShopifyProductId,-1));
END;
GO
-- Invalidate already-incompatible attestations when upgrading an existing DEV database.
UPDATE x SET InvalidatedAtUtc=SYSUTCDATETIME()
FROM dbo.InventoryCleanupExternalSales x
JOIN dbo.Parts p ON p.id=x.PartId
JOIN dbo.Available a ON a.id=p.availableId
WHERE x.InvalidatedAtUtc IS NULL
  AND (p.Quantity<>0 OR LOWER(LTRIM(RTRIM(a.status)))<>N'unavailable'
       OR ISNULL(p.ShopifyProductId,-1)<>ISNULL(x.ShopifyProductId,-1));
GO

-- Record an externally sold part ONLY after Shopify has been separately
-- verified to be DRAFT or absent. This SQL procedure deliberately does not
-- contact Shopify; the API must verify the store and product first.
CREATE OR ALTER PROCEDURE dbo.InventoryCleanup_RecordExternalSale
    @PartId int,
    @AdminUserId int,
    @ExpectedShopifyProductId bigint = NULL,
    @VerifiedShopDomain nvarchar(255) = NULL,
    @Reason nvarchar(2000),
    @ReportedSoldOnUtc datetime2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @PartId <= 0 OR @AdminUserId <= 0 OR
       LEN(LTRIM(RTRIM(COALESCE(@Reason,N'')))) < 10 OR
       LEN(@Reason) > 2000
        THROW 51200, 'Part, administrator and explanation (10+ characters) required.', 1;
    IF @ReportedSoldOnUtc > SYSUTCDATETIME()
        THROW 51201, 'Reported sale date cannot be in the future.', 1;

    DECLARE @AvailableId int, @CurrentStatus nvarchar(128),
            @UnavailableId int, @CurrentQuantity int,
            @Name nvarchar(128), @PartNumber nvarchar(128),
            @ProductId bigint, @VariantId bigint, @InventoryId bigint,
            @OrderId bigint, @SoldOnUtc datetime2(0);

    BEGIN TRY
        BEGIN TRANSACTION;

        SELECT @UnavailableId=a.id
        FROM dbo.Available a
        WHERE LOWER(LTRIM(RTRIM(a.status)))=N'unavailable';

        IF @UnavailableId IS NULL
            THROW 51202, 'Unavailable status is missing in lookup table.', 1;

        SELECT @AvailableId=p.availableId, @CurrentStatus=a.status,
               @CurrentQuantity=p.Quantity,
               @Name=p.name, @PartNumber=p.partnumber,
               @ProductId=p.ShopifyProductId,
               @VariantId=p.ShopifyVariantId,
               @InventoryId=p.ShopifyInventoryItemId,
               @OrderId=p.ShopifyOrderId, @SoldOnUtc=p.SoldOnUtc
        FROM dbo.Parts p WITH(UPDLOCK,HOLDLOCK)
        INNER JOIN dbo.Available a ON a.id=p.availableId
        WHERE p.id=@PartId;

        IF @Name IS NULL
            THROW 51203, 'Part does not exist.', 1;
        IF LOWER(LTRIM(RTRIM(@CurrentStatus))) NOT IN (N'available', N'unavailable')
            THROW 51204, 'Only Available or Unavailable parts can be marked externally sold.', 1;
        IF @ProductId<>@ExpectedShopifyProductId OR
           (@ProductId IS NULL AND @ExpectedShopifyProductId IS NOT NULL) OR
           (@ProductId IS NOT NULL AND @ExpectedShopifyProductId IS NULL)
            THROW 51205, 'Shopify linkage changed; refresh and retry.', 1;
        IF (@ProductId IS NULL AND (@VariantId IS NOT NULL OR @InventoryId IS NOT NULL))
            THROW 51206, 'Incomplete Shopify linkage requires manual repair.', 1;
        IF @ProductId IS NOT NULL AND NULLIF(LTRIM(RTRIM(COALESCE(@VerifiedShopDomain,N''))),N'') IS NULL
            THROW 51213, 'Verified Shopify store identity is required.', 1;
        IF @OrderId IS NOT NULL OR @SoldOnUtc IS NOT NULL
            THROW 51207, 'Recorded Shopify sale exists; keep transaction history.', 1;
        IF EXISTS(SELECT 1 FROM dbo.PartSales WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundRequests WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundRequestItems WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundFinalizationItems WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundInventoryDispositionActions WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundInventoryDispositionItems WHERE PartId=@PartId)
            THROW 51208, 'Recorded sale or return history exists. Archival is required.', 1;
        IF EXISTS(SELECT 1 FROM dbo.AdminDiscountCodes WHERE PartId=@PartId)
            THROW 51209, 'Part is referenced by a discount. Resolve discount first.', 1;
        IF EXISTS(SELECT 1 FROM dbo.InventoryCleanupShopifyOperations
                  WHERE PartId=@PartId AND State IN (N'Prepared',N'Attempted',N'ShopifyDeleted'))
            THROW 51210, 'An existing Shopify deletion operation is in progress.', 1;
        IF EXISTS(SELECT 1 FROM dbo.InventoryCleanupExternalSales WHERE PartId=@PartId)
            THROW 51211, 'This part has already been marked sold externally.', 1;

        INSERT dbo.InventoryCleanupExternalSales
           (PartId,PartName,PartNumber,ShopifyProductId,VerifiedShopDomain,PriorAvailableId,
            PriorQuantity,ReportedSoldOnUtc,Reason,ConfirmedByUserId)
        VALUES
           (@PartId,@Name,@PartNumber,@ProductId,@VerifiedShopDomain,@AvailableId,
            @CurrentQuantity,@ReportedSoldOnUtc,LTRIM(RTRIM(@Reason)),@AdminUserId);

        UPDATE dbo.Parts
           SET availableId=@UnavailableId, Quantity=0, datemodified=GETUTCDATE(),
               ReservedUntilUtc=NULL, ReservedCartGuid=NULL
        WHERE id=@PartId;

        INSERT dbo.PartsAudit (PartId,ChangedByUserId,ChangeType,ColumnName,OldValue,NewValue,ChangedOn)
        VALUES
            (@PartId,@AdminUserId,N'ExternalSale',N'availableId',
             CONVERT(nvarchar(100),@AvailableId),CONVERT(nvarchar(100),@UnavailableId),GETUTCDATE()),
            (@PartId,@AdminUserId,N'ExternalSale',N'Quantity',
             CONVERT(nvarchar(100),@CurrentQuantity),N'0',GETUTCDATE()),
            (@PartId,@AdminUserId,N'ExternalSale',N'ManualSaleAttestation',
             NULL,N'Confirmed external sale; see InventoryCleanupExternalSales',GETUTCDATE());

        COMMIT TRANSACTION;
        SELECT @PartId AS PartId, @UnavailableId AS AvailableId;
    END TRY
    BEGIN CATCH
        IF XACT_STATE()<>0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

-- Make the old permanent-delete procedure eligible for one narrow, audited
-- exception: manual external sale with no actual Shopify order/return history.
-- It still requires Unavailable status, all dependency checks, and the exact
-- product deletion confirmation when Shopify-linked.
CREATE OR ALTER PROCEDURE dbo.InventoryCleanup_Delete
    @PartId int,
    @DeletedByUserId int,
    @MinimumAgeDays int = 90,
    @ExternalSaleOverride bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @PartId <= 0 OR @DeletedByUserId <= 0
        THROW 51001, 'Invalid part or administrator.', 1;
    IF @MinimumAgeDays < 90 SET @MinimumAgeDays=90;

    DECLARE @PartName nvarchar(128), @PartSnapshot nvarchar(max),
            @Status nvarchar(128), @UnavailableSinceUtc datetime2(0),
            @ProductId bigint, @VariantId bigint, @InventoryId bigint,
            @OrderId bigint, @SoldOnUtc datetime2(0), @Quantity int,
            @AuditRowCount int, @PhotoQueueCount int;

    BEGIN TRY
        BEGIN TRANSACTION;
        SELECT @PartName=p.name, @UnavailableSinceUtc=p.UnavailableSinceUtc,
               @ProductId=p.ShopifyProductId, @VariantId=p.ShopifyVariantId,
               @InventoryId=p.ShopifyInventoryItemId, @Status=a.status,
               @OrderId=p.ShopifyOrderId, @SoldOnUtc=p.SoldOnUtc, @Quantity=p.Quantity
        FROM dbo.Parts p WITH(UPDLOCK,HOLDLOCK)
        INNER JOIN dbo.Available a ON a.id=p.availableId
        WHERE p.id=@PartId;

        IF @PartName IS NULL THROW 51002, 'Part no longer exists.', 1;
        IF LOWER(LTRIM(RTRIM(@Status))) <> N'unavailable'
            THROW 51003, 'Only unavailable parts may be permanently deleted.', 1;

        IF @ExternalSaleOverride=1 AND (@Quantity<>0 OR NOT EXISTS(
            SELECT 1 FROM dbo.InventoryCleanupExternalSales WHERE PartId=@PartId AND InvalidatedAtUtc IS NULL))
            THROW 51212, 'No active external sale attestation for this zero-stock part.', 1;

        IF @UnavailableSinceUtc IS NULL OR
           @UnavailableSinceUtc > DATEADD(DAY,-@MinimumAgeDays,SYSUTCDATETIME())
        BEGIN
            IF @ExternalSaleOverride<>1 OR NOT EXISTS(
                SELECT 1 FROM dbo.InventoryCleanupExternalSales WHERE PartId=@PartId AND InvalidatedAtUtc IS NULL)
                THROW 51004, 'Part has not satisfied minimum unavailable age.', 1;
        END;

        IF @ProductId IS NOT NULL OR @VariantId IS NOT NULL OR @InventoryId IS NOT NULL
            THROW 51005, 'Shopify link remains; coordinated Shopify deletion required.', 1;

        -- Do not let SQL's PartSales ON DELETE CASCADE erase financial history.
        IF @OrderId IS NOT NULL OR @SoldOnUtc IS NOT NULL
          OR EXISTS(SELECT 1 FROM dbo.PartSales WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundRequests WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundRequestItems WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundFinalizationItems WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundInventoryDispositionActions WHERE PartId=@PartId)
          OR EXISTS(SELECT 1 FROM dbo.RefundInventoryDispositionItems WHERE PartId=@PartId)
            THROW 51006, 'This part has sales or refund history. Preserve it.', 1;

        IF EXISTS (SELECT 1 FROM dbo.AdminDiscountCodes WHERE PartId=@PartId)
            THROW 51007, 'This part is referenced by a discount.', 1;

        SELECT @PartSnapshot=(
            SELECT * FROM dbo.Parts WHERE id=@PartId
            FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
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
        INSERT dbo.InventoryCleanupPhotoQueue (PartId,Url)
        SELECT @PartId,photos.[Url] FROM Photos photos
        WHERE photos.[Url] LIKE N'/uploads/items/%'
          AND NOT EXISTS(SELECT 1 FROM dbo.PartImages pi
                         WHERE pi.PartId<>@PartId AND pi.[Url]=photos.[Url])
          AND NOT EXISTS(SELECT 1 FROM dbo.Parts p
                         WHERE p.id<>@PartId AND p.[image]=photos.[Url])
          AND NOT EXISTS(SELECT 1 FROM dbo.InventoryCleanupPhotoQueue q
                         WHERE q.PartId=@PartId AND q.[Url]=photos.[Url]);
        SET @PhotoQueueCount=@@ROWCOUNT;

        DELETE FROM dbo.PartCategories WHERE PartId=@PartId;
        DELETE FROM dbo.PartFitments WHERE PartId=@PartId;
        DELETE FROM dbo.PartImages WHERE PartId=@PartId;
        DELETE FROM dbo.PartsAudit WHERE PartId=@PartId;
        DELETE FROM dbo.Parts WHERE id=@PartId;

        INSERT dbo.InventoryCleanupDeletedParts
          (PartId,PartName,DeletedByUserId,PartSnapshotJson,AuditRowCount,PhotoQueueCount)
        VALUES(@PartId,@PartName,@DeletedByUserId,@PartSnapshot,@AuditRowCount,@PhotoQueueCount);
        COMMIT TRANSACTION;
        SELECT @PhotoQueueCount AS PhotoQueueCount,@AuditRowCount AS ArchivedAuditCount;
    END TRY
    BEGIN CATCH
        IF XACT_STATE()<>0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

-- Shopify operations must also permit the same audited exception. The
-- coordinator sets @ExternalSaleOverride only when an attestation is found.
CREATE OR ALTER PROCEDURE dbo.InventoryCleanupShopify_Begin
    @PartId int, @UserId int, @ShopDomain nvarchar(255),
    @ShopifyProductId bigint, @ExternalSaleOverride bit=0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @PartId<=0 OR @UserId<=0 OR @ShopifyProductId<=0
        THROW 51101, 'Invalid cleanup request.', 1;
    IF NULLIF(LTRIM(RTRIM(@ShopDomain)),N'') IS NULL
        THROW 51102, 'Shopify store identity is required.', 1;

    BEGIN TRY
      BEGIN TRANSACTION;
      DECLARE @status nvarchar(128), @since datetime2(0),
              @product bigint, @orderId bigint, @soldOn datetime2(0), @quantity int,
              @found bit=0;
      SELECT @status=a.status,@since=p.UnavailableSinceUtc,
             @product=p.ShopifyProductId,@orderId=p.ShopifyOrderId,
             @soldOn=p.SoldOnUtc,@quantity=p.Quantity,@found=1
      FROM dbo.Parts p WITH(UPDLOCK,HOLDLOCK)
      INNER JOIN dbo.Available a ON a.id=p.availableId WHERE p.id=@PartId;

      IF @found=0 OR @product IS NULL OR @product<>@ShopifyProductId
         THROW 51103, 'Part missing or Shopify product linkage changed.', 1;
      IF LOWER(LTRIM(RTRIM(@status)))<>N'unavailable'
         THROW 51104, 'Part must be unavailable.', 1;
      IF @ExternalSaleOverride=1 AND (@quantity<>0 OR NOT EXISTS(
          SELECT 1 FROM dbo.InventoryCleanupExternalSales
          WHERE PartId=@PartId AND InvalidatedAtUtc IS NULL
            AND ShopifyProductId=@ShopifyProductId AND VerifiedShopDomain=@ShopDomain))
         THROW 51212, 'No active external sale attestation matching this zero-stock Shopify listing.', 1;
      IF @since IS NULL OR @since>DATEADD(DAY,-90,SYSUTCDATETIME())
      BEGIN
         IF @ExternalSaleOverride<>1 OR NOT EXISTS(
             SELECT 1 FROM dbo.InventoryCleanupExternalSales WHERE PartId=@PartId AND InvalidatedAtUtc IS NULL)
             THROW 51105, 'Part has not been unavailable for 90 days.', 1;
      END;
      IF @orderId IS NOT NULL OR @soldOn IS NOT NULL
         THROW 51106, 'Recorded sale history requires archival.', 1;
      IF EXISTS(SELECT 1 FROM dbo.PartSales WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundRequests WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundRequestItems WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundFinalizationItems WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundInventoryDispositionActions WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.RefundInventoryDispositionItems WHERE PartId=@PartId)
        OR EXISTS(SELECT 1 FROM dbo.AdminDiscountCodes WHERE PartId=@PartId)
         THROW 51107, 'Sales, return, or discount dependency prevents deletion.', 1;
      IF EXISTS(SELECT 1 FROM dbo.Parts WHERE id<>@PartId AND ShopifyProductId=@ShopifyProductId)
         THROW 51108, 'Another listing references this Shopify product.', 1;

      IF EXISTS(SELECT 1 FROM dbo.InventoryCleanupShopifyOperations WHERE PartId=@PartId)
      BEGIN
         IF EXISTS(SELECT 1 FROM dbo.InventoryCleanupShopifyOperations
                   WHERE PartId=@PartId AND State=N'Cancelled')
         BEGIN
            UPDATE dbo.InventoryCleanupShopifyOperations
            SET ShopifyProductId=@ShopifyProductId,ShopDomain=@ShopDomain,
                RequestedByUserId=@UserId,State=N'Prepared',
                AttemptCount=0,LastAttemptAtUtc=NULL,ShopifyDeletedAtUtc=NULL,
                LocalDeletedAtUtc=NULL,LastError=NULL,UpdatedAtUtc=SYSUTCDATETIME()
            WHERE PartId=@PartId;
         END
         ELSE IF NOT EXISTS(SELECT 1 FROM dbo.InventoryCleanupShopifyOperations
                   WHERE PartId=@PartId AND ShopifyProductId=@ShopifyProductId
                     AND ShopDomain=@ShopDomain
                     AND State IN(N'Prepared',N'Attempted',N'ShopifyDeleted'))
            THROW 51109, 'An incompatible or finished cleanup operation exists.', 1;
      END
      ELSE
      BEGIN
        INSERT dbo.InventoryCleanupShopifyOperations
          (PartId,ShopifyProductId,ShopDomain,State,RequestedByUserId)
        VALUES(@PartId,@ShopifyProductId,@ShopDomain,N'Prepared',@UserId);
      END
      COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
      IF XACT_STATE()<>0 ROLLBACK TRANSACTION;
      THROW;
    END CATCH
    SELECT Id,PartId,ShopifyProductId,ShopDomain,State,AttemptCount
    FROM dbo.InventoryCleanupShopifyOperations WHERE PartId=@PartId;
END;
GO

-- This finalizer passes the exception through to InventoryCleanup_Delete,
-- preserving its existing SQL-atomic Shopify unlink + local delete.
CREATE OR ALTER PROCEDURE dbo.InventoryCleanupShopify_Finalize
    @PartId int, @UserId int, @ShopDomain nvarchar(255),
    @ShopifyProductId bigint, @ExternalSaleOverride bit=0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
      BEGIN TRANSACTION;
      DECLARE @found int=0;
      SELECT @found=1 FROM dbo.InventoryCleanupShopifyOperations WITH(UPDLOCK,HOLDLOCK)
      WHERE PartId=@PartId AND ShopifyProductId=@ShopifyProductId
        AND ShopDomain=@ShopDomain AND State=N'ShopifyDeleted';
      IF @found=0 THROW 51112, 'Shopify product deletion has not been confirmed.', 1;

      IF NOT EXISTS(SELECT 1 FROM dbo.Parts WITH(UPDLOCK,HOLDLOCK)
                    WHERE id=@PartId AND ShopifyProductId=@ShopifyProductId)
        THROW 51113, 'Local Shopify link changed since external deletion.', 1;
      IF EXISTS(SELECT 1 FROM dbo.Parts WHERE id=@PartId
                 AND (ShopifyOrderId IS NOT NULL OR SoldOnUtc IS NOT NULL))
          OR EXISTS(SELECT 1 FROM dbo.PartSales WHERE PartId=@PartId)
        THROW 51114, 'Sales history appeared during deletion.', 1;

      EXEC sys.sp_set_session_context @key=N'InventoryCleanupShopifyFinalizing',@value=1;
      UPDATE dbo.Parts
      SET ShopifyProductId=NULL,ShopifyVariantId=NULL,ShopifyInventoryItemId=NULL
      WHERE id=@PartId AND ShopifyProductId=@ShopifyProductId;
      IF @@ROWCOUNT<>1 THROW 51115, 'Local Shopify unlink failed.', 1;

      EXEC dbo.InventoryCleanup_Delete
           @PartId=@PartId,@DeletedByUserId=@UserId,@MinimumAgeDays=90,
           @ExternalSaleOverride=@ExternalSaleOverride;

      UPDATE dbo.InventoryCleanupShopifyOperations
      SET State=N'Completed',LocalDeletedAtUtc=SYSUTCDATETIME(),
          UpdatedAtUtc=SYSUTCDATETIME(),LastError=NULL
      WHERE PartId=@PartId AND State=N'ShopifyDeleted';
      IF @@ROWCOUNT<>1 THROW 51116, 'Unable to mark cleanup as finished.', 1;

      COMMIT TRANSACTION;
      EXEC sys.sp_set_session_context @key=N'InventoryCleanupShopifyFinalizing',@value=NULL;
    END TRY
    BEGIN CATCH
      IF XACT_STATE()<>0 ROLLBACK TRANSACTION;
      EXEC sys.sp_set_session_context @key=N'InventoryCleanupShopifyFinalizing',@value=NULL;
      THROW;
    END CATCH
END;
GO

-- Read-only post-install checks:
-- SELECT OBJECT_ID(N'dbo.InventoryCleanupExternalSales',N'U') AS AttestationTable;
-- SELECT OBJECT_ID(N'dbo.InventoryCleanup_RecordExternalSale',N'P') AS SaleProcedure;
-- SELECT TOP 10 * FROM dbo.InventoryCleanupExternalSales ORDER BY ConfirmedAtUtc DESC;
