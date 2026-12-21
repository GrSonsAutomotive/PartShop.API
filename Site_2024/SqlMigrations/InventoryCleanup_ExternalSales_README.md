# External-sales Inventory Cleanup — DEV-only extension

**Purpose:** An administrator needs to remove ~200 items sold outside the website
but never marked Unavailable in Site_2024. This feature does not synthesize
Shopify orders or suppress the financial-history guards.

## UI workflow

1. Admin Actions > Inventory Cleanup > inventory status **All** (or Available).
2. Search by name, part number, or exact ID. The search has no minimum age by
   default, while still supporting older unavailable-only filters.
3. Select a part and inspect the existing right-side detail card.
4. Choose **Mark Sold Outside Website**, type the exact Part ID, enter a
   meaningful reason, and attest that it was sold outside this website.
5. For a Shopify-linked part, the API verifies the authenticated connected
   store and ownership tags, and moves an ACTIVE product to DRAFT before making
   local changes. If Shopify fails, it does not record the local sale.
6. SQL records who confirmed the external sale, reason, previous quantity/status,
   reported sale date (optional), and Shopify product ID, then sets quantity zero
   and availability Unavailable.
7. After refresh, the existing Delete Part flow becomes eligible immediately
   **only because the external sale was independently attested**, even if the
   UnavailableSinceUtc timestamp is newer than 90 days.
8. Shopify deletion and local cleanup retain their existing recovery journal,
   ID confirmation, shared-image protection, and photo purge queue.

## DEV deployment order

1. Backup the DEV database.
2. Confirm both previous Inventory Cleanup migrations are installed.
3. **Review and manually execute**:
   `Site_2024/SqlMigrations/20261221_InventoryCleanup_ExternalSales_DEV.sql`
   in DEV Azure SQL only. This is the only required new migration.
4. Deploy matching DEV API branch, then matching DEV React branch.
5. Keep production untouched. Shopify-linked outside sale confirmations reuse
   the existing independently gated Shopify deletion authorization:
   `ShopifySettings__AllowInventoryCleanupShopifyDeleteWrites` and actual-shop
   identity validation. Both should remain OFF for an unapproved environment.
6. Test first with a disposable, currently Available, Shopify ACTIVE item from
   the isolated DEV store, without actual orders/returns/discount dependencies.

## Essential tests

- Status filters All/Available/Unavailable search correctly; All + any-age
  includes Available and recently Unavailable inventory.
- Existing Unavailable listings without a manual sale still require 90 days.
- An Available part cannot be directly deleted without external-sale attestation.
- Outside-sale confirmation requires explicit acknowledgement, 10+ character
  reason, and matching Part ID. AdminLow gets 403.
- External sale with Shopify ACTIVE safely becomes DRAFT; SQL quantity becomes 0
  and status becomes Unavailable; audit attestation persists after final deletion.
- A Shopify product owned by another local part is never unpublished/deleted.
- Wrong Shopify store, failed network request, missing ownership tags, pending
  shipping job, recorded Shopify order/sale, return or discount all block the
  outside-sale path.
- Test concurrent confirmations for the same part. Only one attestation allowed.
- Shopify-linked confirmed outside sale bypasses the 90-day minimum only with
  matching persisted `InventoryCleanupExternalSales` record.
- Simulate remote deletion timeout and SQL finalize failure; recovery journal
  works without retrying a destructive operation blindly.
- An ordinary recent Unavailable part still fails deletion.
- After final deletion, audit archive and image cleanup are correct.

## Constraints and risk

- **Do not bulk-delete 200 parts without individual verification.** The
  confirmation is intentionally per part.
- An 'outside sale' is a declaration by an AdminHigh user, not proof of an
  order. The administrator must reconcile with actual client receipts.
- The API checks local order/return tables but cannot prove that an
  out-of-band payment happened; never use this path for Shopify-paid orders.
- A Shopify unpublish can succeed before a later SQL failure; the API reports
  this and the operator must inspect the record before retry.
- If the item is referenced in real sales/refund history, use archival instead
  of permanent deletion.
