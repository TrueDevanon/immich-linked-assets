# Immich Linked Assets

Linked Assets shares photos and videos between [Immich](https://immich.app/) accounts through a tag. Each recipient gets their own database records for linked assets, albums, tags, and people. Copies share the original media files.

---

### ✅ Tested Immich version **v3.4.3**

This guide assumes Immich is already running with Docker Compose. Run the SQL files from the repository root on your Docker host. The commands use the default PostgreSQL container, `immich_postgres`. [Immich Docker Compose setup](https://docs.immich.app/install/docker-compose/)

| File | Use |
| --- | --- |
| `immich_linked_asset.sql` | Install for the first time and clone assets already marked for sharing. |
| `immich_disable_linked_triggers.sql` | Pause the addon before an Immich upgrade. It keeps cloned assets and their mappings. |
| `immich_update_linked_trigger.sql` | Update or re-enable an existing addon installation. |
| `immich_delete_linked_asset.sql` | Uninstall the addon and remove cloned assets, stacks, tags, and albums. |

---

## 🚀 Overview

Add the sharing tag to a photo or video in Immich to create a copy for each other participant in your sharing group. You can choose the tag name. This guide uses `linked`.

---

## 🧩 How It Works

### On First Run

* Assets with the `linked` tag are cloned for the other participants in the same linked album. Assets in Locked Folder wait until they leave it.
* The following are included in the cloning process:

  * Asset with metadata
  * Asset tags
  * Albums containing those assets
  * People associated with those assets
  * Data used for context search/face similarity

### After Initial Setup

Apply the linked tag in Immich after uploading the asset.

* Each linked user gets asset metadata, tags, and available face and search data.
* The triggers sync supported metadata and ordinary tags. The owner's removal of the linked tag takes effect when the transaction finishes.

> ⚠️ **Note:** If you add the `linked` tag *after* running the script, linked assets will still sync, but albums containing them will **not** be cloned.

---

## ⚙️ Setup Guide

Keep **Storage Template** disabled, including when Immich reads its configuration from a file.

0. **Verify Immich version compatibility.**

1. **Backup Your Database**

   The script modifies your Immich database directly. Create a backup before proceeding. [Immich backup guide](https://docs.immich.app/administration/backup-and-restore/)

2. **Create a Linked Album**

   * In Immich, create a new album named `linked album`.
   * Set its description to the exact sharing tag name, `linked` in this example.
   * Share this album with users who should participate in synchronization.

3. **(Optional) Set a Display Name**

   * Update your display name in Immich settings. This name is used as part of the automatic tagging system. Each `linked` asset will have:

     1. A shared `linked` tag
     2. A tag with the owner’s name

4. **Prepare Shared Assets**

   * In each participant's account, create a tag with the same name as the setup album's description.
   * Tag all assets you intend to share.
   * Doing this before the first run improves performance significantly.

> You can delete the setup album after installation. The addon uses tag IDs, so a tag recreated under the same name needs a new mapping.

5. **Install the Script**

   Pause Immich user traffic and background jobs during the installation. Each linked participant must have a separate Immich cluster group and no pending group invitations.

   Run the command below. Adjust the container or database details if you changed the Immich defaults.

   ```bash
   docker exec -i immich_postgres psql --set=ON_ERROR_STOP=1 --dbname=immich --username=postgres < ./immich_linked_asset.sql
   ```

6. **Check Sharing**

   Resume Immich. Add the sharing tag to one previously unshared photo outside Locked Folder, then check the recipient's timeline for the copy. If the tag appears but the copy is missing, check that you used the tag created in the owner's account and that the setup album was shared with the recipient when you ran the installer.

---

## ❌ Removing the Script

To uninstall, back up the database and pause Immich user traffic and background jobs. Run the command below to remove the addon's triggers, functions, tables, and cloned records.

```bash
docker exec -i immich_postgres psql --set=ON_ERROR_STOP=1 --dbname=immich --username=postgres < ./immich_delete_linked_asset.sql
```

**Clean up leftover files.** After the script finishes, resume Immich and run a full scan. Review the **Untracked files** report and delete only files you can identify as leftovers from removed clones. The report covers the whole instance. [Immich System Integrity](https://docs.immich.app/administration/system-integrity/#integrity-report)

The script detaches borrowed portraits recorded by the addon. Older copies with unrecorded portrait paths keep their paths. Immich's **Person Cleanup** job removes people left without faces. People who still have faces on remaining assets are kept and can regenerate any missing portrait.

The uninstall also removes tags recorded as copies, including their assignments on assets that remain. Restoring a pre-install backup replaces the entire database and discards database changes made since that backup. [Immich backup and restore guide](https://docs.immich.app/administration/backup-and-restore/#restoring-a-database-backup)

> To pause the addon and keep linked assets, use `immich_disable_linked_triggers.sql` as described below.

---

## 🔁 Updating the Script

### Update Linked Assets only

Back up the database, pause Immich user traffic and background jobs, and run the update script. Resume them after it succeeds.

```bash
docker exec -i immich_postgres psql --set=ON_ERROR_STOP=1 --dbname=immich --username=postgres < ./immich_update_linked_trigger.sql
```

The update checks the Immich schema, removes obsolete addon objects and stale face or asset mappings, and installs the same functions and triggers as a clean installation.

If the update reports a face mapping mismatch, use the face, asset, and account IDs in the error detail to check the pre-upgrade backup and the Immich migration logs. Fix an incomplete Immich migration before retrying. If the face or its ownership already differs in the backup, diagnose that mapping on a test copy before changing the live database. The failed addon update rolls back its changes.

### Upgrade Immich with Linked Assets installed

Back up the database. Stop the Immich server and background jobs, leave PostgreSQL running, and run the disable script before upgrading Immich.

```bash
docker exec -i immich_postgres psql --set=ON_ERROR_STOP=1 --dbname=immich --username=postgres < ./immich_disable_linked_triggers.sql
```

This step removes the addon's triggers, detaches recorded borrowed portraits, cleans up obsolete addon objects, and restores known owners of linked albums. Resolve any warning about albums without an owner before upgrading. Once Immich's database migrations finish, run the [addon update above](#update-linked-assets-only) before resuming user traffic and background jobs.

<details>
<summary>If the disable script reports albums without an owner</summary>

List those albums and confirm each owner before upgrading. The Immich migration that requires album owners deletes albums without one.

```sql
SELECT a.id, a."albumName"
FROM public.album AS a
WHERE NOT EXISTS (
    SELECT 1 FROM public.album_user AS au WHERE au."albumId" = a.id AND au.role = 'owner'
);
```

After confirming the owner of an album, restore that membership in PostgreSQL:

```sql
INSERT INTO public.album_user ("albumId","userId",role)
VALUES ('<album UUID>','<owner UUID>','owner')
ON CONFLICT ("albumId","userId") DO UPDATE SET role = excluded.role;
```

</details>

Use **Generate Thumbnails → Missing** in the admin job queue or select a feature photo to generate missing portraits on existing people.

A linked copy is removed when its owner's linked tag is still absent at the end of the transaction. If Immich removes and restores the tag in the same transaction during metadata extraction, the copy is kept.

Only the original asset's owner can remove the `linked` tag. The tag stays on copies so Immich keeps it in the shared XMP. Immich may report a successful removal on a copy before a refresh shows that the tag is still there.

Linked users must keep separate Immich cluster groups. On Immich 3.4.x, **Face Detection → Reset** fails before deleting faces managed by Linked Assets. Use **Face Detection → Missing** for routine processing. **Facial Recognition → Reset** remains unsupported for linked users.

Always check the **tested version** listed at the top before applying updates.

---

## 🧭 Manual Linked Album Management

After setup, you can link or unlink an album with a command in its description. Replace the whole description with the command. The addon clears the field after applying it.

### 🔗 Create a Linked Album

Set the description of an album you own to the following command and save.

```
create linked album
```

This will:

* Create an album copy for the other linked users.
* Add each user's existing linked asset copies to their album copy.

### ❌ Remove a Linked Album

Set the description of the original linked album to the following command and save.

```
delete linked album
```

This will remove the album for all linked users except the owner.

---

## 🔄 Synchronization & Permissions

The original and its copies belong to separate accounts. Synchronization follows the rules below for each kind of record.

### Owner Permissions (Changes Are Synced)

* **Trash Item** — Immich trashes the original and archives its linked copies.
* **Permanently delete Item** — Deleted for everyone.
* **Remove linked Tag** — Asset is unlinked and deleted for all others.
* **Locked Folder** — Moving an asset into the Locked Folder removes its linked copies, including the motion video of a Live Photo. Moving it back recreates the copies if the owner kept the linked tag.
* **Edit person metadata** — Changes will propagate to others.
* **Edit album metadata** — Changes will propagate to others.
* **Edit tag metadata** — Changes will propagate to others.
* **Create stack** — Changes will propagate to others.

### Non-Owner Permissions

* **Trash linked Item** — **Linked** asset will be **archived**. (Local Only)
* **Add to albums** - Add or remove to linked and non-linked albums.
* **Unstack linked assets** - Unstack linked assets (Local Only).

### Owner and Non-Owner

* **Edit asset Metadata** — Synced to all users (instant).
* **Add or remove ordinary tags** — Synced to all users (instant).
* **Modify people** - Add, change, or delete people. (Local for non-owner)

### People/Face & Album Sync Details

* **People Metadata** — Changes to the source person's name, hidden status, birth date, and color are synced. Feature photo and favorite status can be set per account.
* **People Thumbnails** — A new linked person reuses the source portrait when it is available. Selecting a feature photo generates a portrait for that account. Deleting a person preserves the JPEG while any other person references it. Immich's **File Migration** job reports an error for shared portraits and leaves their files in place.
* **Linked Faces** — Not automatically synced; re-tag the asset to re-sync.
* **Merging People** — Within your account, merge your person into the linked person to keep its link for future copied faces. Each account keeps its own feature photo. If the merge target has no thumbnail yet, select a feature photo on that person or let Immich generate the missing thumbnail.
* **Albums** — Any linked user can add linked assets to any linked album. However, the asset’s owner can remove that asset from any album across accounts, while non-owners can only remove it locally within their own account.

### Summary Table

| Action                   | Owner | Non-Owner | Synced?                      |   
| ------------------------ | ----- | --------- | --------------------------   | 
| Edit Asset Metadata      | ✅     | ✅         | ✅                          |   
| Add or remove ordinary tags | ✅  | ✅         | ✅                          |
| Modify Person on Asset   | ✅     | ✅         | ❌ (Requires re-link)       |   
| Delete Asset             | ✅     | ✅         | ✅ (Owner deletes globally) |   
| Remove linked Tag        | ✅     | ❌         | ✅ (Owner unlinks globally) |
| Edit Album Metadata      | ✅     | ✅ (Local copy) | Changes to the original album sync to its copies. |
| Add or Remove Linked Asset | ✅     | ✅       | ✅ (Owner deletes globally) |   
| Delete Album             | ✅     | ✅         | ✅ (Owner deletes globally) |   
| Link or Unlink Album        | ✅     | ❌      | ✅                          |   
| Edit Tag or Person Metadata | ✅     | ✅      | ✅ (Owner overwrites)       |  
| Edit asset (crop/rotate/etc) | ✅     | ✅       | ❌ (Requires re-link)        |  

---

## 😎 Pro Tips

* A copied stack contains its linked assets. If the owner's primary asset is absent from the copy, the copy uses another linked member as its primary asset.
* Be careful with deduplication feature in Immich.
* Linking assets is not instant — expect ~1–2 seconds per asset on slower disks.
---
