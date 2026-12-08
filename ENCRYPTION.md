# Database encryption and recovery

Database encryption protects the SQLite database, including recorded text and database metadata, using SQLCipher. The database key is derived from the Retrace master key. The master key is stored with iCloud Keychain synchronization enabled.

This setting does **not** encrypt screen-recording files, thumbnails, exported files, logs, or backups made before encryption. It does not erase copies retained by APFS snapshots, Time Machine, cloud backup, or other applications. Use full-disk encryption and appropriate backup protection for those files.

## Before encrypting an existing library

1. Keep an independent, current backup of the library and its recording files.
2. Save the **22-word master recovery phrase** separately from the library. An offline copy or a trusted password manager is appropriate. Anyone with the phrase can unlock the encrypted database.
3. Confirm that the saved phrase is complete and readable. Enabling iCloud Keychain does not prove that the key has reached another device. A second Mac successfully opening the same encrypted library is stronger evidence.
4. Close other Retrace instances that could use the library. Keep external storage connected and leave the requested free disk space available until migration finishes.
5. Start encryption in Settings → Privacy. Recording pauses while the database is copied, transformed, verified and replaced.

Retrace requires a backup acknowledgement for the current key. Viewing a phrase alone does not count. If the key changes, an acknowledgement for the old key does not apply. There is no password-reset service or support backdoor for encrypted data.

## If a key is missing or unavailable

Keep the encrypted library intact. Do not delete Keychain entries, reset keys, create a replacement library over the original, or repeatedly try unrelated recovery phrases.

- **Keychain is locked or access is denied:** unlock the Mac/Keychain and retry. This is different from a missing key; Retrace must not replace an inaccessible key.
- **The key has not arrived from iCloud:** verify the intended iCloud account and Keychain synchronization, or restore the offline recovery phrase. Waiting for sync is not a substitute for a recovery backup.
- **You have a recovery phrase:** use Restore Key and paste the complete phrase or import its TXT export. Retrace checks that the phrase opens this encrypted database before attempting to save it.
- **The phrase belongs to a different key:** recovery must stop without replacing an existing key. Preserve both keys and their matching libraries. Opening multiple libraries with different master keys needs separate key selection; do not reset a key to work around a mismatch.
- **An older library asks for 24 words:** this is a legacy database recovery key. It is different from the 22-word master recovery phrase. Both formats are recognized by the database recovery flow.
- **Every usable Keychain copy and the matching recovery phrase are lost:** the encrypted database cannot be decrypted. An independent readable backup is the remaining recovery option. Recording files have a separate encryption scope, as described above.

## If migration stops or fails

Reopen the **same library** with a compatible Retrace version and its original key. Do not delete files with `.migration.shadow_a`, `.migration.shadow_b`, or `.migration.backup` suffixes or the `Migration` directory to dismiss an error. Keep these files private: an encryption attempt may leave plaintext recovery copies until cleanup succeeds.

| Situation | Safe behavior and next action |
| --- | --- |
| Not enough free space | Stop before replacement. Free space without deleting library or recovery files, then retry the same operation. |
| Another reader or writer holds the database | Stop before copying/replacement. Close the other instance and retry. |
| App exit or restart before replacement | Rebuild from the current live database. Partial shadows must not overwrite writes accepted after the interruption. |
| Exit after replacement | Identify the exact migrated generation and finish cleanup. Preserve the new live database's WAL. |
| Verification fails | Keep the original live database and recovery copies. Record the error and retain a backup before further investigation. |
| Cleanup fails | Keep the job resumable and report that cleanup is incomplete. Encryption is not complete while plaintext migration copies remain. |
| Storage disconnects or reports write errors | Reconnect the same device; preserve every surviving file. Do not replace the library with an empty database. |
| Job belongs to another folder or a newer app version | Stop without changing that library. Reopen the original folder with a compatible version. |

Removing plaintext artifacts is ordinary filesystem deletion, not a promise of secure erasure of historical backups or storage snapshots.

## Engineering safety requirements

- Confirm a stored/recovered key by reading back the exact bytes before treating it as usable. Never silently mint a replacement for an existing encrypted library or inaccessible Keychain item.
- Require a recovery-backup acknowledgement for the exact active master key at the recording coordinator, including hotkey and alternate entry points. A UI prompt alone is not enforcement.
- Keep development and production settings and keys separate. Signing must authorize the actual application identity and Keychain group; an unsigned test cannot establish signed-app Keychain readiness.
- Serialize migrations across processes. Hold exclusive SQLite access to the old generation while copying and replacing it; refuse unsafe database-file links.
- Bind jobs to the selected database and storage root. Keep an unresolved job's recovery identity instead of overwriting it with another operation.
- Verify schema, metadata and typed row contents, including search-index storage. Equal row counts alone do not prove a faithful copy.
- Flush target, backup and checkpoint state before replacement. Replace the pathname atomically and bind cleanup to the recorded target generation.
- Keep migration copies and state private. Keep SQLite temporary stores in memory; SQLCipher does not encrypt every kind of transient file. See [SQLCipher's design documentation](https://www.zetetic.net/sqlcipher/design/).
- Never expose key material or recovery words in logs, errors, metrics, screenshots used as evidence, or support reports. Recovery TXT files are secrets and must have restrictive permissions.

## Verification and release gates

Automated tests exercise real SQLite/SQLCipher files and injected Keychain API outcomes. Crash tests run a separate process that exits at persisted transform checkpoints, then reopen, write to, and resume the surviving database. Private snapshot experiments use a copy of the Dev library, never the original database.

Keep the encryption PR in draft until the following have evidence on the final revision:

- Targeted migration, content-parity, wrong-key, storage-failure and recovery tests pass.
- A signed app encrypts and reopens a real library copy, including the first-launch action and backup acknowledgement.
- Missing-key restore and recovery export work in the signed app, including cancellation and denied authentication.
- Two Macs can open the same encrypted copy using the intended synchronized key. A signing-account match alone does not prove this.
- A valid recovery phrase for a different existing master key has a safe library-scoped recovery path. It must never require deleting another library's key.
- Large-library migration memory use and duration are measured. Verification must not spill decrypted sort data to an unencrypted temporary store.
- Distribution-profile packaging, supported-upgrade histories, timeline reopen, search-result navigation and storage-picker checks pass.
- Recovery documentation and error messages match the observed behavior. Remaining limitations are visible to the user and release reviewer.
