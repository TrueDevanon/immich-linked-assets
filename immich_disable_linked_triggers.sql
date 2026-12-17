BEGIN;
-- Fail the upgrade preparation if another session is holding a required lock.
SET LOCAL lock_timeout = '5s';

---- drop triggers on addon tables

drop trigger if exists trigger_insert_linked_asset_face on linked.asset;
drop trigger if exists trigger_link_new_asset_exif on linked.asset;
drop trigger if exists trigger_link_new_asset_file on linked.asset;
drop trigger if exists trigger_link_new_asset_ocr on linked.asset;
drop trigger if exists trigger_link_new_ocr_search on linked.asset;
drop trigger if exists trigger_link_new_smart_search on linked.asset;
drop trigger if exists trigger_insert_linked_person on linked.asset_face;
drop trigger if exists trigger_unlink_asset on linked.pending_unlink;

---- drop addon triggers on Immich tables

drop trigger if exists trigger_check_cluster_group on public."user";
drop trigger if exists trigger_delete_shared_album on public.album;
drop trigger if exists trigger_update_linked_album on public.album;
drop trigger if exists trigger_delete_from_album on public.album_asset;
drop trigger if exists trigger_link_new_album on public.album_asset;
drop trigger if exists trigger_delete_linked_asset on public.asset;
drop trigger if exists trigger_update_linked_asset on public.asset;
drop trigger if exists trigger_update_linked_asset_exif on public.asset_exif;
drop trigger if exists trigger_delete_linked_asset_face on public.asset_face;
drop trigger if exists trigger_sync_asset_face on public.asset_face;
drop trigger if exists trigger_check_cluster_group on public.cluster_group_request;
drop trigger if exists trigger_check_shared_person_thumbnail_move on public.move_history;
drop trigger if exists trigger_delete_person_with_shared_thumbnail on public.person;
drop trigger if exists trigger_update_linked_person on public.person;
drop trigger if exists trigger_check_cluster_group on public.person_group;
drop trigger if exists trigger_delete_linked_stack on public.stack;
drop trigger if exists trigger_update_stack_primary_asset on public.stack;
drop trigger if exists trigger_check_storage_template on public.system_metadata;
drop trigger if exists trigger_delete_linked_tag on public.tag;
drop trigger if exists trigger_update_linked_tag on public.tag;
drop trigger if exists trigger_link_new_asset on public.tag_asset;
drop trigger if exists trigger_link_new_tag on public.tag_asset;
drop trigger if exists trigger_protect_clone_linked_tag on public.tag_asset;
drop trigger if exists trigger_tag_helper_func on public.tag_asset;

---- remove obsolete objects from older addon versions

drop trigger if exists trigger_delete_asset_tag on public.tag_asset;
drop trigger if exists trigger_link_asset_face on public.asset_face;
drop trigger if exists trigger_link_new_asset on public.asset_job_status;
drop trigger if exists triger_link_new_asset_exif on linked.asset;
drop trigger if exists triger_link_new_asset_file on linked.asset;
drop trigger if exists triger_link_new_smart_search on linked.asset;
drop table if exists linked.tag_helper;
drop table if exists linked.person;
drop function if exists linked.delete_asset_tag();
drop function if exists linked.link_asset_face();

---- detach only the portraits assigned by the addon that copies still use

DO $$
BEGIN
	IF to_regclass('linked.borrowed_person_thumbnail') is not null THEN
		update public.person as p set "thumbnailPath" = ''
		from linked.borrowed_person_thumbnail as bpt
		where (p."ownerId",p."personGroupId") = (bpt.owner_id,bpt.person_group_id)
			and p."thumbnailPath" = bpt.thumbnail_path;

		-- Release the foreign key before native Immich migrations change person.
		drop table linked.borrowed_person_thumbnail;
	END IF;
END $$;

drop index if exists public.linked_person_thumbnail_path_idx;

-- Restore known owners before the Immich migration removes ownerless albums.
INSERT INTO public.album_user ("albumId","userId",role)
select a.id, a.owner_id, 'owner'
from linked.shared_album as a
where not exists (select 1 from public.album_user as au where au."albumId" = a.id and au.role = 'owner')
on conflict ("albumId","userId") do update set role = excluded.role;

DO $$
DECLARE
	ownerless_albums bigint;
BEGIN
	select count(*) into ownerless_albums
	from public.album as a
	where not exists (select 1 from public.album_user as au where au."albumId" = a.id and au.role = 'owner');
	IF ownerless_albums > 0 THEN
		RAISE WARNING '% album(s) still have no owner and match the Immich upgrade cleanup', ownerless_albums
			USING HINT = 'Review these albums and confirm their owners before upgrading. See Updating the Script in README.MD.';
	END IF;
END $$;

COMMIT;
