# ADR 0005 — Campus reference limits and directional notices

Use the [NCHU Computer and Information Network Center announcement](https://cc.nchu.edu.tw/p/406-1000-788,r36.php?Lang=zh-tw) as a reference for directional limits. Use decimal GB for NetGuard's reference thresholds. Dormitory download and upload limits are 7 GB and 4 GB. Campus Wi-Fi uses the campus network reference of 10 GB and 5 GB. The UI labels observed bytes and remaining amounts as local estimates. Only measured bytes attributed to each scope enter its estimate. Unclassified bytes remain visible as a separate total.

Reuse the 70%, 85% and 95% tiers and persist the highest notification attempt separately for each direction, scope and Taipei accounting day. Optional daily-state fields `alert_download_ledger` and `alert_upload_ledger` reuse the existing scope-to-tier format. Older files can omit these fields. Keep the aggregate `alert_ledger` for the existing status and readers. An invalid alert ledger blocks threshold notifications for that day. Record attempts before dispatch to avoid duplicates after restart. Native macOS notification permission is required. An attempt does not establish delivery.

## Visual usage and connection classification

The App offers a dedicated daily usage window with directional progress bars and remaining estimates. The user can confirm the current wired link as dormitory and the concurrent Wi-Fi link as campus. These selections remain in memory and apply only to the matching link identity. Wi-Fi also requires matching association evidence and location permission. Clear selections when continuity is lost. Both physical interfaces feed the existing scoped accumulator independently. See [device evidence](../acceptance/CAMPUS-USAGE-DEVICE-EVIDENCE.md).
