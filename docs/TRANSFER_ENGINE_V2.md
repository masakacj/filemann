# Transfer engine v2

Builds on PR 22's share audit, inventory completeness and stale scan generation guards.

## References
- [Immich](https://github.com/immich-app/immich): separate foreground upload scheduling from OS background scheduling.
- [Nextcloud iOS](https://github.com/nextcloud/ios): a durable upload ledger and explicit recovery of interrupted jobs.
- [Apple background URLSession](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background(withidentifier:)): system-owned transfer sessions and callback recovery.

## Implementation
- SQLite WAL queue with transactional migration, stable IDs, ordered rows, and durable attempt checkpoints before PUT. Old JSON/preferences remain as migration backups; do not downgrade over the new queue.
- One main-actor scheduling coordinator coalesces wakeups. Small files use a foreground session while active; large files and background work use the system background sessions. A cancelled foreground PUT is reconciled before retry, not blindly repeated.
- Distinct attempt IDs prevent stale callbacks from completing a newer submission. Transient network/HTTP failures retry up to five times with backoff. User pause remains durable.
- Verification retains the exact endpoint, path and size; ambiguous interrupted writes additionally compare source contents. No successful archive cleanup before verification is durable. File-level recovery does not imply byte-range resumption on all WebDAV servers.
- Update the duplicate inventory with newly verified files instead of walking the directory after every completion. Remove temporary comparison downloads in defer.
- Clear/remove wait for relevant URLSession work to settle. Only queue-owned share staging is discarded; failed cleanup retains the task. Failed queue DB access blocks archive submission and destructive cleanup. Stale tmp cleanup requires an empty queue and no active transfer or recovery.
- Existing QNAP configuration, filename decisions and duplicate decisions remain compatible. The new DB stores task rows, not all settings. SwiftUI transfer list sections are separated.

## Acceptance
CI: iOS build/tests, 223-row migration and reopen, rollback, stale callback rejection, scheduling policy.
Device: reconcile selected/staged/queued/verified/skipped counts with 156 photos and mixed videos; lock, disconnect, pause/resume, relaunch and reclaim staging. iOS does not guarantee scheduling after force-quit. System-owned upload copies can outlive app-owned temporary files.
