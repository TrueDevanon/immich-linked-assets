BEGIN;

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
drop trigger if exists trigger_link_asset_face on public.asset_face;
drop trigger if exists trigger_sync_asset_face on public.asset_face;
drop trigger if exists trigger_link_new_asset on public.asset_job_status;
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
drop trigger if exists trigger_delete_asset_tag on public.tag_asset;
drop trigger if exists trigger_link_new_asset on public.tag_asset;
drop trigger if exists trigger_link_new_tag on public.tag_asset;
drop trigger if exists trigger_protect_clone_linked_tag on public.tag_asset;
drop trigger if exists trigger_tag_helper_func on public.tag_asset;

---- drop addon functions used by Immich triggers

drop function if exists linked.check_cluster_group();
drop function if exists linked.check_shared_person_thumbnail_move();
drop function if exists linked.check_storage_template();
drop function if exists linked.delete_from_album();
drop function if exists linked.delete_linked_asset();
drop function if exists linked.delete_linked_asset_face();
drop function if exists linked.delete_linked_stack();
drop function if exists linked.delete_linked_tag();
drop function if exists linked.delete_person_with_shared_thumbnail();
drop function if exists linked.delete_shared_album();
drop function if exists linked.link_new_album();
drop function if exists linked.link_new_asset();
drop function if exists linked.link_new_tag();
drop function if exists linked.protect_clone_linked_tag();
drop function if exists linked.sync_asset_face();
drop function if exists linked.tag_helper_func();
drop function if exists linked.update_linked_album();
drop function if exists linked.update_linked_asset();
drop function if exists linked.update_linked_asset_exif();
drop function if exists linked.update_linked_person();
drop function if exists linked.update_linked_tag();
drop function if exists linked.update_stack_primary_asset();

---- delete cloned assets, stacks, tags and albums

DO $$
BEGIN
	IF to_regnamespace('linked') is null THEN
		RETURN;
	END IF;

	-- Detach only the portraits assigned by the addon that copies still use.
	IF to_regclass('linked.borrowed_person_thumbnail') is not null THEN
		update public.person as p set "thumbnailPath" = ''
		from linked.borrowed_person_thumbnail as bpt
		where (p."ownerId",p."personGroupId") = (bpt.owner_id,bpt.person_group_id)
			and p."thumbnailPath" = bpt.thumbnail_path;
	END IF;

	delete from public.stack s
	using linked.stack ls
	where s.id = ls.id and ls.base_owner is false;
	DELETE FROM public.asset a
	USING linked.asset la
	WHERE a.id = la.id AND la.base_owner is false;
	delete from public.asset_file as a
	where exists (select 1 from linked.asset_file where id = a.id and base_owner is false);
	delete from public.asset_face as a
	where exists (select 1 from linked.asset_face where id = a.id and base_owner is false);
	delete from public.asset_exif as a
	where exists (select 1 from linked.asset where id = a."assetId" and base_owner is false);
	delete from public.smart_search as a
	where exists (select 1 from linked.asset where id = a."assetId" and base_owner is false);
	delete from public.face_search as a
	where exists (select 1 from linked.asset_face where id = a."faceId" and base_owner is false);

	delete from public.tag as a
	where exists (select 1 from linked.tag where id = a.id and base_owner is false);

	delete from public.album as a
	where exists (select 1 from linked.shared_album where id = a.id and base_owner is false);

	-- Drop linked tables, their triggers and the functions still referenced by those triggers.
	drop schema linked cascade;
END $$;

drop index if exists public.linked_person_thumbnail_path_idx;

COMMIT;
