# Production release gate — December 17, 2026

DEV user confirmed live shipping profile 16/18 creation (policy #26) and coordinated deletion. API and React shipping regression workflows succeeded on commits 50a1115 and 2df2e71. Test identifiers are DEV-only.

## Do not merge/deploy blindly
- API ShopifyTokenService currently rejects any non-DEV store before requesting a token. Preserve DEV isolation while introducing an independently authorized production store identity; otherwise a full merge breaks all production Shopify calls.
- ShopifyMarketsProvisioningController and Markets preflight hardcode the DEV shop and URL. Generalize via validated environment configuration with distinct production opt-in, exact actual-store identity checks, and DEV default-deny. No production writes until approved and production preflight has passed.
- Inspect both diverged branches and resolve production workflow, API host and settings differences. Never transfer DEV credentials, GIDs, test policies, or dev-only feature settings.
- Production SQL is separately migrated. Review inventory cleanup and Shopify inventory cleanup migrations, then shipping 01, 02, 03 in order; do not execute DEV-labelled scripts on production without reviewing prerequisites and guards. Verify current live schema and backup/recovery first.
- Existing shared-rate policies are not eligible for automated remote deletion; previously retired names remain reserved. Confirm no-free shipping and paid delivery estimates before enabling the new shipping workflow.
- Verify actual offer mailbox routing and customer confirmation on DEV with an approved test mailbox; loopback automated tests are not proof of real SMTP delivery. No private Shopify invoice implementation exists.
- Validate checkout, existing order/refund/discount/publishing/stock and inventory cleanup paths, and regression-test the shared DataProvider output-parameter fix. Confirm actual production Shopify scopes and rate naming via read-only preflight.

Production deployment is not authorized by this document.
