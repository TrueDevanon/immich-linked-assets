BEGIN;

-- Immich version must be 3.0.0 or higher
DO $$ DECLARE val bool; BEGIN SELECT (substring(value->>'releaseVersion' FROM '^v?([0-9]+)')::int >= 3) into val
FROM public.system_metadata WHERE key = 'version-check-state'; ASSERT val is true, 'Immich version must be 3.0.0 or higher'; END $$;

---- check Immich schema before installing

DO $$
BEGIN
	IF NOT EXISTS (select 1 from pg_attribute where attrelid = 'public.asset_face'::regclass
		and attname = 'personGroupId' and not attisdropped) THEN
		RAISE EXCEPTION 'Immich database must be migrated to personGroupId before installing Linked Assets'
			USING HINT = 'Finish the Immich upgrade before installing Linked Assets. See the tested version in README.MD.';
	END IF;
END $$;

---- asserts

DO $$ DECLARE val bool; BEGIN select (value -> 'storageTemplate' -> 'enabled')::bool into val 
	from public.system_metadata where key = 'system-config'; ASSERT val is false or val is null, 
	'Storage Template is not compatible'; END $$;
DO $$ DECLARE val bool; BEGIN select true into val from public.album where "albumName" = 'linked album'; 
	ASSERT val is true, 'linked album do not exists'; END $$;
DO $$ DECLARE val bool; BEGIN select true into val from public.album where "albumName" = 'linked album' 
	and description is not null; ASSERT val is true, 'linked album has no description'; END $$;
DO $$ DECLARE val bool; BEGIN select true into val from public.album inner join tag on album.description = tag.value 
	where "albumName" = 'linked album'; ASSERT val is true, 'linked tag not match in linked album description or not exists'; END $$;
DO $$ DECLARE val bool; BEGIN
with base as (
	select "userId" as owner_id,description,id from public.album
	left join public.album_user on "albumId" = id
	WHERE "albumName"::text = 'linked album'::text)
select true into val from base as b
left join public.tag as t on t.value = b.description::text and t."userId" = b.owner_id
where t.id is null;
ASSERT val is null, 'you must create a linked tag for each participant with the name mentioned in the linked album description'; END $$;

---- require separate Immich cluster groups for linked users

DO $$
DECLARE
	participant_ids uuid[];
BEGIN
	select array_agg(distinct au."userId") into participant_ids
	from public.album as a
	join public.album_user as au on au."albumId" = a.id
	where a."albumName" = 'linked album'
		and exists (select 1 from public.album_user as owner where owner."albumId" = a.id and owner.role = 'owner');

	IF EXISTS (
		select 1 from public."user" as u
		join public."user" as uu on uu."clusterGroupId" = u."clusterGroupId" and uu.id != u.id
		where u.id = any(participant_ids)
	) THEN
		RAISE EXCEPTION 'Linked asset users must have separate Immich cluster groups';
	END IF;
	IF EXISTS (
		select 1 from public."user" as u
		join public.cluster_group_request as cgr on cgr."userId" = u.id or cgr."clusterGroupId" = u."clusterGroupId"
		where u.id = any(participant_ids)
	) THEN
		RAISE EXCEPTION 'Resolve pending Immich cluster group invitations for linked asset users before installing';
	END IF;
END $$;

---- create schema

CREATE SCHEMA linked;

----- create tables

CREATE TABLE linked.album (
	album_cluster uuid NOT NULL,
	owner_id uuid NOT NULL,
	base_owner bool DEFAULT false NOT NULL,
	description text NOT NULL,
	tag_id uuid,
	id uuid NOT NULL,
	CONSTRAINT linked_album_pk PRIMARY KEY (id)
);

CREATE TABLE linked.stack (
	stack_cluster uuid NOT NULL,
	owner_id uuid NOT NULL,
	base_owner bool DEFAULT false NOT NULL,
	id uuid NOT NULL,
	CONSTRAINT linked_stack_pk PRIMARY KEY (id)
);

CREATE TABLE linked.tag (
	tag_cluster uuid NOT NULL,
	owner_id uuid NOT NULL,
	base_owner bool DEFAULT false NOT NULL,
	parent_updated bool DEFAULT false NOT NULL,
	value text not null,
	id uuid NOT NULL,
	CONSTRAINT linked_tag_pk PRIMARY KEY (id)
);

CREATE TABLE linked.shared_album (
	album_name text NOT NULL,
	shared_album_cluster uuid NOT NULL,
	owner_id uuid not null,
	base_owner bool DEFAULT false NOT NULL,
	id uuid NOT NULL,
	CONSTRAINT linked_shared_album_pk PRIMARY KEY (id)
);

CREATE TABLE linked.asset (
	album_cluster uuid NOT NULL,
	asset_cluster uuid NOT NULL,
	owner_id uuid NOT NULL,
	base_owner bool DEFAULT false NOT NULL,
	id uuid NOT null,
	CONSTRAINT linked_asset_pk PRIMARY KEY (id)
);

CREATE TABLE linked.asset_file (
	asset_cluster uuid NOT NULL,
	files_cluster uuid NOT NULL,
	owner_id uuid NOT NULL,
	base_owner bool DEFAULT false NOT NULL,
	asset_id uuid NOT NULL,
	id uuid NOT NULL,
	CONSTRAINT linked_asset_file_pk PRIMARY KEY (id)
);

CREATE TABLE linked.asset_face (
	asset_cluster uuid NOT NULL,
	face_cluster uuid NOT NULL,
	owner_id uuid NOT NULL,
	base_owner bool DEFAULT false NOT NULL,
	asset_id uuid NOT NULL,
	person_id uuid NULL,
	id uuid NOT NULL,
	CONSTRAINT linked_asset_face_pk PRIMARY KEY (id)
);

---- record the thumbnail paths assigned when the addon creates a person copy

CREATE TABLE linked.borrowed_person_thumbnail (
	owner_id uuid NOT NULL,
	person_group_id uuid NOT NULL,
	thumbnail_path text NOT NULL,
	PRIMARY KEY (owner_id,person_group_id),
	FOREIGN KEY (owner_id,person_group_id) REFERENCES public.person ("ownerId","personGroupId") ON UPDATE CASCADE ON DELETE CASCADE
);

---- queue unlink until the transaction finishes

CREATE TABLE linked.pending_unlink (
	asset_id uuid NOT NULL,
	tag_id uuid NOT NULL,
	live_photo_id uuid,
	stack_cluster uuid,
	PRIMARY KEY (asset_id,tag_id)
);


---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------
----------------------------------------create base tables-----------------------------------------------
---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------


---- create linked.album

insert into linked.album (album_cluster,owner_id,base_owner,description,id)
with base as (
	select uuid_generate_v4() as album_cluster, "userId" as owner_id, true as base_owner, description, id from public.album
	left join public.album_user on "albumId" = id
	WHERE "albumName"::text = 'linked album'::text and role = 'owner')
select album_cluster, owner_id, base_owner, description, id from base
union
select a.album_cluster, b."userId", false, a.description, uuid_generate_v4() from base as a
inner join public.album_user as b on a.id = b."albumId" and b.role != 'owner'
on CONFLICT (id) do nothing;

---- update linked_tag_id

update linked.album as a
set tag_id = t.id
from (select t.id, b.album_cluster, b.owner_id from linked.album as b
	left join public.tag as t on t.value = b.description::text and t."userId" = b.owner_id) as t
where a.album_cluster = t.album_cluster and a.owner_id = t.owner_id;

---- create linked.asset

-- Include the Live Photo video even if only the still image was tagged.
with tagged_asset as (
	select la.album_cluster, pa."ownerId" as owner_id, pa.id, pa."livePhotoVideoId"
	from linked.album as la
	join public.tag_asset as ta on ta."tagId" = la.tag_id
	join public.asset as pa on pa.id = ta."assetId" and pa."ownerId" = la.owner_id
	where pa.visibility != 'locked'
		and not exists (
			select 1 from public.asset as still
			where still."livePhotoVideoId" = pa.id and still."ownerId" = pa."ownerId" and still.visibility = 'locked'
		)),
source_asset as (
	select id, owner_id, album_cluster from tagged_asset
	union all
	select motion.id, ta.owner_id, ta.album_cluster
	from tagged_asset as ta
	join public.asset as motion on motion.id = ta."livePhotoVideoId"
		and motion."ownerId" = ta.owner_id and motion.visibility != 'locked'),
asset_filter as (
	-- A video can be both tagged directly and referenced by a Live Photo.
	select distinct on (id) id, owner_id, album_cluster, uuid_generate_v4() as asset_cluster
	from source_asset
	order by id, album_cluster)
insert into linked.asset (album_cluster,asset_cluster,owner_id,base_owner,id)
select af.album_cluster, af.asset_cluster, la.owner_id, la.owner_id = af.owner_id,
	case when la.owner_id = af.owner_id then af.id else uuid_generate_v4() end
from asset_filter as af
join linked.album as la using (album_cluster);

---- create linked.stack

-- Prefer the original primary asset if it is linked.
with asset_filter as (
	select distinct on (pa."stackId") la.album_cluster, la.asset_cluster as stack_cluster,
		la.owner_id, pa."stackId" as id
	from public.asset as pa
	inner join linked.asset as la using (id)
	inner join public.stack as ps on ps.id = pa."stackId"
	order by pa."stackId", (pa.id = ps."primaryAssetId") desc)
insert into linked.stack (stack_cluster,owner_id,base_owner,id)
select af.stack_cluster, la.owner_id, la.owner_id = af.owner_id,
	case when la.owner_id = af.owner_id then af.id else uuid_generate_v4() end
from asset_filter as af
join linked.album as la using (album_cluster);

---- create linked_asset_file

with base as (select la.asset_cluster, af.files_cluster, la.owner_id, la.base_owner, la.id as asset_id, 
		af.id from (select *,uuid_generate_v4() as files_cluster from public.asset_file) as af
	inner join linked.asset as la on af."assetId" = la.id where la.base_owner is true)
insert into linked.asset_file (asset_cluster,files_cluster,owner_id,base_owner,asset_id,id)
select asset_cluster, files_cluster, owner_id, base_owner, asset_id, id from base
union
select b.asset_cluster, b.files_cluster, ls.owner_id, false, ls.id, uuid_generate_v4() from base as b
left join linked.asset as ls using (asset_cluster)
where ls.base_owner is false
on CONFLICT (id) do nothing;

---- linked_asset_face

insert into linked.asset_face (asset_cluster,face_cluster,owner_id,base_owner,asset_id,person_id,id)
with base as (select la.asset_cluster, uuid_generate_v4() as face_cluster, la.owner_id, la.base_owner,
		la.id as asset_id, af."personGroupId" as person_id, af.id
	from public.asset_face as af
	inner join linked.asset as la on la.id = af."assetId" where la.base_owner is true),
person_base as (
	select b.person_id, la.owner_id, uuid_generate_v4() as person
	from base as b
	inner join public.person as p on p."ownerId" = b.owner_id and p."personGroupId" = b.person_id
	inner join linked.asset as la using (asset_cluster)
	where la.base_owner is false
	group by b.person_id, la.owner_id)
select b.asset_cluster, b.face_cluster, la.owner_id, la.base_owner, la.id,
	case when la.base_owner then b.person_id else pb.person end,
	case when la.base_owner then b.id else uuid_generate_v4() end
from base as b
inner join linked.asset as la using (asset_cluster)
left join person_base as pb on b.person_id = pb.person_id and la.owner_id = pb.owner_id;

---- create linked.shared_album

with album_member as (
	select distinct aa."albumId", au."userId" as album_owner_id,
		case when la_copy.base_owner then au."userId" else la_copy.owner_id end as owner_id
	from public.album_asset as aa
	inner join linked.asset as la on la.id = aa."assetId" and la.base_owner is true
	inner join linked.asset as la_copy using (asset_cluster)
	inner join public.album_user as au on au."albumId" = aa."albumId" and au.role = 'owner'),
album_cluster as (
	select pa.id, pa."albumName", uuid_generate_v4() as shared_album_cluster
	from public.album as pa
	where exists (select 1 from album_member as am where am."albumId" = pa.id))
insert into linked.shared_album (album_name,shared_album_cluster,owner_id,base_owner,id)
select ac."albumName", ac.shared_album_cluster, am.owner_id, am.owner_id = am.album_owner_id,
	case when am.owner_id = am.album_owner_id then ac.id else uuid_generate_v4() end
from album_cluster as ac inner join album_member as am on am."albumId" = ac.id;

---- generate tags

insert into public.tag ("userId",value)
select u.id, u.name from public."user" as u
where exists (select 1 from linked.album as la where la.owner_id = u.id)
on CONFLICT ("userId",value) do nothing;

---- insert generated tags

insert into public.tag_asset ("assetId","tagId")
select a.id, t.id from linked.asset as a
left join public.tag as t on t."userId" = a.owner_id
left join public.user as u on u.id = a.owner_id
where a.base_owner is true and u.name = t.value
on CONFLICT ("assetId","tagId") do nothing;

---- create linked.tag

with base as (select distinct on (ta."tagId") (first_value(tag_cluster) OVER (PARTITION BY t.value)) as tag_cluster, 
		la.asset_cluster, la.owner_id, la.base_owner, true as parent_updated, t.value, ta."tagId" as id from public.tag_asset as ta
	inner join linked.asset as la on ta."assetId" = la.id
	left join (select *, uuid_generate_v4() as tag_cluster from public.tag) as t on ta."tagId" = t.id
	where la.base_owner is true)
insert into linked.tag (tag_cluster,owner_id,base_owner,parent_updated,value,id)
select tag_cluster, owner_id, base_owner, parent_updated, value, id from base
union
select distinct on (ls.owner_id,b.value) b.tag_cluster, ls.owner_id, t.id is not null, false, b.value, coalesce(t.id,uuid_generate_v4()) from base as b
left join linked.asset as ls using (asset_cluster)
left join public.tag as t on ls.owner_id = t."userId" and t.value = b.value
where ls.base_owner is false and not exists (select 1 from base where id = t.id)
on CONFLICT (id) do nothing;

---- insert account name in linked.tag

with base as (select uuid_generate_v4() as tag_cluster, la.album_cluster, la.owner_id, true as base_owner, 
		true as parent_updated, t.value, t.id from public.tag as t
	left join public.user as u on u.id = t."userId"
	inner join linked.album as la on u.id = la.owner_id
	where u.name = t.value and not exists (select 1 from linked.tag where id = t.id))
insert into linked.tag (tag_cluster,owner_id,base_owner,parent_updated,value,id)
select tag_cluster, owner_id, base_owner, parent_updated, value, id from base
union
select b.tag_cluster, ls.owner_id, t.id is not null, false, b.value, coalesce(t.id,uuid_generate_v4()) from base as b
left join linked.album as ls using (album_cluster)
left join public.tag as t on ls.owner_id = t."userId" and t.value = b.value
where ls.base_owner is false --and not exists (select 1 from base where id = t.id)
on CONFLICT (id) do nothing;


---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------
----------------------------------------update real tables-----------------------------------------------
---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------


---- insert asset

WITH base_linked as (SELECT m.asset_cluster, t."livePhotoVideoId", to_jsonb(t) AS data FROM linked.asset m
    inner join public.asset t ON t.id = m.id
	where m.base_owner is true),
joined AS (SELECT
	n.id as new_id,
    n.owner_id,
    lpa.id as livephoto_id,
    m.data
  	FROM base_linked as m
  	inner join linked.asset as n ON m.asset_cluster = n.asset_cluster
	left join linked.asset as lp on lp.id = m."livePhotoVideoId"
	left join linked.asset as lpa on lp.asset_cluster = lpa.asset_cluster and lpa.owner_id = n.owner_id
  	where n.base_owner is false)
INSERT INTO public.asset
SELECT (jsonb_populate_record(NULL::public.asset, data || jsonb_build_object('id', to_jsonb(new_id),
						'stackId', null, 'duplicateId', null, 'livePhotoVideoId', to_jsonb(livephoto_id),
						'ownerId', to_jsonb(owner_id)))).* FROM joined
ON CONFLICT (id) DO NOTHING;

---- insert stack

WITH base_linked as (SELECT m.stack_cluster, to_jsonb(t) AS data from linked.stack as m
	inner join public.stack as t on t.id = m.id 
	where m.base_owner is true),
joined AS (SELECT
    n.id as new_id,
    n.owner_id,
	la.id as primary_asset_id,
    m.data
  	FROM base_linked as m
  	inner join linked.stack n ON m.stack_cluster = n.stack_cluster
	inner join linked.asset as la on la.asset_cluster = n.stack_cluster and n.owner_id = la.owner_id 
  	where n.base_owner is false)
INSERT INTO public.stack
SELECT (jsonb_populate_record(NULL::public.stack, data || jsonb_build_object('id', to_jsonb(new_id),
							'primaryAssetId', to_jsonb(primary_asset_id),
  							'ownerId', to_jsonb(owner_id)))).* FROM joined
on CONFLICT (id) do nothing;

---- update stack in asset

with base as (select la.asset_cluster, a."stackId" FROM public.asset as a 
	inner join linked.asset as la using (id) 
	where a."stackId" is not null)
update public.asset as a
set "stackId" = lss.id
FROM base as b
inner join linked.asset as la using (asset_cluster)
inner join linked.stack as ls on b."stackId" = ls.id
inner join linked.stack as lss on ls.stack_cluster = lss.stack_cluster and la.owner_id = lss.owner_id
where la.base_owner is false and a.id = la.id;

---- insert shared_album

WITH base_linked as (SELECT m.shared_album_cluster, to_jsonb(t) AS data from linked.shared_album as m
	inner join public.album as t on t.id = m.id 
	where m.base_owner is true),
joined AS (SELECT
    n.id as new_id,
    n.owner_id,
    m.data
  	FROM base_linked as m
  	inner JOIN linked.shared_album as n ON m.shared_album_cluster = n.shared_album_cluster
	where n.base_owner is false),
insert_album as (
	INSERT INTO public.album
	SELECT (jsonb_populate_record(NULL::public.album, data || jsonb_build_object('id',new_id))).*
	from joined
	RETURNING id)
INSERT INTO public.album_user ("albumId","userId",role)
select ia.id, j.owner_id, 'owner'
from insert_album as ia inner join joined as j on j.new_id = ia.id;

---- inset shared_album_asset

INSERT INTO public.album_asset ("albumId","assetId")
select al.id, a.id from (
	select a.id as asset_id, a.asset_cluster, al.id as album_id, al.shared_album_cluster from public.album_asset as aaa
	inner join linked.asset as a on a.id = aaa."assetId"
	inner join linked.shared_album as al on aaa."albumId" = al.id) as b
left join linked.asset as a using (asset_cluster)
left join linked.shared_album as al using (shared_album_cluster,owner_id)
where a.base_owner is false and al.id is not null
on CONFLICT ("albumId","assetId") do nothing;

---- insert tag

with base_linked as (SELECT m.id, m.tag_cluster, t."parentId", to_jsonb(t) AS data from linked.tag as m
	inner join public.tag as t on t.id = m.id 
	where m.base_owner is true),
link as (select n.id, n.owner_id, "parentId", m.data from base_linked as m
	left JOIN linked.tag as n ON m.tag_cluster = n.tag_cluster
	where n.base_owner is false),
joined AS (SELECT
    n.id as new_id,
    n.owner_id,
    l.id as parent_id,
    n.data
  	from link as n
	left join linked.tag as lt on lt.id = n."parentId"
	left join linked.tag as l on lt.tag_cluster = l.tag_cluster and l.owner_id = n.owner_id),
parent_updated as (update linked.tag set parent_updated = true where id in (select id from link) RETURNING 1)
INSERT INTO public.tag
SELECT (jsonb_populate_record(NULL::public.tag, data || jsonb_build_object('id', to_jsonb(new_id),
  							'parentId', to_jsonb(parent_id),
  							'userId', to_jsonb(owner_id)))).* FROM joined
on CONFLICT (id) do nothing;

---- inset into tag asset

INSERT INTO public.tag_asset ("assetId","tagId")
select a.id, lt.id from (
	select a.id as asset_id, a.asset_cluster, lt.id as tag_id, lt.tag_cluster from public.tag_asset as ta
	inner join linked.asset as a on a.id = ta."assetId"
	inner join linked.tag as lt on ta."tagId" = lt.id) as b
left join linked.tag as lt using (tag_cluster)
left join linked.asset as a using (asset_cluster,owner_id)
where a.id is not null
on CONFLICT ("assetId","tagId") do nothing;

---- insert into tag_closure

-- Keep Immich's ancestor-to-descendant entries for the linked tags.
with recursive tag_path as (
	select lt.id as id_ancestor, lt.id as id_descendant
	from linked.tag as lt
	union
	select t."parentId", tp.id_descendant
	from tag_path as tp
	inner join public.tag as t on t.id = tp.id_ancestor
	where t."parentId" is not null)
INSERT INTO public.tag_closure (id_ancestor,id_descendant)
select id_ancestor, id_descendant from tag_path
on CONFLICT (id_ancestor,id_descendant) do nothing;

---- insert asset_file

with base_linked as (SELECT m.id as source_id, m.files_cluster, m.asset_cluster, to_jsonb(t) AS data from linked.asset_file as m
	inner join public.asset_file as t on t.id = m.id 
	where m.base_owner is true),
joined AS (SELECT
    n.id as new_id,
    n.owner_id,
    n.asset_id,
    m.data
  	FROM base_linked as m
	left JOIN linked.asset_file as n using (asset_cluster,files_cluster)
  	where n.base_owner is false)
INSERT INTO public.asset_file
SELECT (jsonb_populate_record(NULL::public.asset_file, data || jsonb_build_object('id', to_jsonb(new_id),
  								'ownerId', to_jsonb(owner_id),
  								'assetId', to_jsonb(asset_id)))).* FROM joined
on CONFLICT (id) do nothing;

---- insert recipient groups, faces and people

-- Copy the source portrait path when creating the recipient person.
with copied_person as (
	select distinct on (laf_copy.person_id) laf_copy.person_id, laf_copy.owner_id, laf_copy.id as face_id,
		u."clusterGroupId", source_person."thumbnailPath", source_person.name, source_person."isHidden",
		source_person."isFavorite", source_person."birthDate", source_person.color
	from linked.asset_face as laf
	inner join public.person as source_person on (source_person."ownerId",source_person."personGroupId") = (laf.owner_id,laf.person_id)
	inner join linked.asset_face as laf_copy using (face_cluster)
	inner join public."user" as u on u.id = laf_copy.owner_id
	where laf.base_owner is true and laf_copy.base_owner is false and laf_copy.person_id is not null
	order by laf_copy.person_id, (laf.id = source_person."faceAssetId") desc nulls last),
insert_group as (
	INSERT INTO public.person_group (id,"clusterGroupId")
	select person_id, "clusterGroupId" from copied_person
	RETURNING id),
insert_face as (
	-- Set the group on insert. Immich fills the asset state from the recipient asset.
	INSERT INTO public.asset_face (id,"assetId","personGroupId","imageWidth","imageHeight","boundingBoxX1","boundingBoxY1",
		"boundingBoxX2","boundingBoxY2","sourceType","deletedAt","updatedAt","updateId","isVisible")
	select laf_copy.id, laf_copy.asset_id, ig.id, af."imageWidth", af."imageHeight", af."boundingBoxX1", af."boundingBoxY1",
		af."boundingBoxX2", af."boundingBoxY2", af."sourceType", af."deletedAt", af."updatedAt", af."updateId", af."isVisible"
	from linked.asset_face as laf
	inner join public.asset_face as af on af.id = laf.id
	inner join linked.asset_face as laf_copy using (asset_cluster,face_cluster)
	left join insert_group as ig on ig.id = laf_copy.person_id
	where laf.base_owner is true and laf_copy.base_owner is false
	RETURNING id),
insert_person as (
	INSERT INTO public.person ("ownerId","personGroupId","faceAssetId","thumbnailPath",name,"isHidden","isFavorite","birthDate",color)
	select cp.owner_id, cp.person_id, cp.face_id, cp."thumbnailPath", cp.name, cp."isHidden", cp."isFavorite", cp."birthDate", cp.color
	from copied_person as cp inner join insert_face as f on f.id = cp.face_id
	RETURNING "ownerId","personGroupId","thumbnailPath")
insert into linked.borrowed_person_thumbnail (owner_id,person_group_id,thumbnail_path)
select ip."ownerId", ip."personGroupId", ip."thumbnailPath" from insert_person as ip
where ip."thumbnailPath" <> '';

---- insert asset_exif

with base_linked as (SELECT m.asset_cluster, to_jsonb(t) AS data from linked.asset as m
	inner join public.asset_exif as t on t."assetId" = m.id 
	where m.base_owner is true),
joined AS (SELECT
    n.id as new_id,
    m.data
  	FROM base_linked as m
  	inner JOIN linked.asset as n ON m.asset_cluster = n.asset_cluster
  	where n.base_owner is false)
INSERT INTO public.asset_exif
SELECT (jsonb_populate_record(NULL::public.asset_exif, data || jsonb_build_object('assetId', to_jsonb(new_id)))).* FROM joined
on CONFLICT ("assetId") do nothing;

---- insert smart_search

INSERT INTO public.smart_search
SELECT n.id, t.embedding
FROM linked.asset m
inner JOIN public.smart_search t ON t."assetId" = m.id
inner JOIN linked.asset n ON m.asset_cluster = n.asset_cluster
where m.base_owner is true and n.base_owner is false
on CONFLICT ("assetId") do nothing;

---- insert asset_ocr

with base_linked as (SELECT m.asset_cluster, to_jsonb(t) AS data from linked.asset as m
	inner join public.asset_ocr as t on t."assetId" = m.id 
	where m.base_owner is true),
joined AS (SELECT
    n.id as new_id,
	uuid_generate_v4() as generated_id,
    m.data
  	FROM base_linked as m
  	inner JOIN linked.asset as n ON m.asset_cluster = n.asset_cluster
	where n.base_owner is false)
INSERT INTO public.asset_ocr
SELECT (jsonb_populate_record(NULL::public.asset_ocr, data || jsonb_build_object('assetId', to_jsonb(new_id), 
	'id', to_jsonb(generated_id)))).* FROM joined
on CONFLICT (id) do nothing;

---- insert ocr_search

INSERT INTO public.ocr_search
SELECT n.id, t."text"
FROM linked.asset m
inner JOIN public.ocr_search t ON t."assetId" = m.id
inner JOIN linked.asset n ON m.asset_cluster = n.asset_cluster
where m.base_owner is true and n.base_owner is false
on CONFLICT ("assetId") do nothing;

---- insert face_search

INSERT INTO public.face_search
SELECT n.id, t.embedding
FROM linked.asset_face m
inner JOIN public.face_search t ON t."faceId" = m.id
inner JOIN linked.asset_face n ON m.face_cluster = n.face_cluster
where m.base_owner is true and n.base_owner is false
on CONFLICT ("faceId") do nothing;

---- update linked_tag_id one more time

update linked.album as a
set tag_id = t.id
from (select t.id, b.album_cluster, b.owner_id from linked.album as b
	left join public.tag as t on t.value = b.description::text and owner_id = t."userId") as t
where a.album_cluster = t.album_cluster and a.owner_id = t.owner_id;

---- tag main assets

INSERT INTO public.tag_asset
select a.id,al.tag_id from linked.asset as a
left join linked.album al using (album_cluster,owner_id)
where not exists (select 1 from public.tag_asset where "assetId" = a.id and al.tag_id = "tagId")
on CONFLICT ("assetId","tagId") do nothing;

---- insert asset edits

INSERT INTO public.asset_edit
SELECT (jsonb_populate_record(NULL::public.asset_edit, to_jsonb(ae) ||
	jsonb_build_object('id',uuid_generate_v4(),'assetId',la_copy.id))).*
from linked.asset as la
inner join public.asset_edit as ae on ae."assetId" = la.id
inner join linked.asset as la_copy using (asset_cluster)
where la.base_owner is true and la_copy.base_owner is false;

---- insert asset_audio

INSERT INTO public.asset_audio
SELECT (jsonb_populate_record(NULL::public.asset_audio, to_jsonb(aa) || jsonb_build_object('assetId',la_copy.id))).*
from linked.asset as la
inner join public.asset_audio as aa on aa."assetId" = la.id
inner join linked.asset as la_copy using (asset_cluster)
where la.base_owner is true and la_copy.base_owner is false;

---- insert asset_video

INSERT INTO public.asset_video
SELECT (jsonb_populate_record(NULL::public.asset_video, to_jsonb(av) || jsonb_build_object('assetId',la_copy.id))).*
from linked.asset as la
inner join public.asset_video as av on av."assetId" = la.id
inner join linked.asset as la_copy using (asset_cluster)
where la.base_owner is true and la_copy.base_owner is false;

---- insert asset_keyframe

INSERT INTO public.asset_keyframe
SELECT (jsonb_populate_record(NULL::public.asset_keyframe, to_jsonb(ak) || jsonb_build_object('assetId',la_copy.id))).*
from linked.asset as la
inner join public.asset_keyframe as ak on ak."assetId" = la.id
inner join linked.asset as la_copy using (asset_cluster)
where la.base_owner is true and la_copy.base_owner is false;


---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------
----------------------------------------dependences------------------------------------------------------
---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------


ALTER TABLE linked.asset_file ADD CONSTRAINT asset_file_asset_fk FOREIGN KEY (asset_id) REFERENCES linked.asset(id) ON DELETE CASCADE;
ALTER TABLE linked.asset_face ADD CONSTRAINT asset_face_asset_fk FOREIGN KEY (asset_id) REFERENCES linked.asset(id) ON DELETE CASCADE;
ALTER TABLE linked.shared_album ADD CONSTRAINT album_shared_album_fk FOREIGN KEY (id) REFERENCES public.album(id) ON DELETE CASCADE;
ALTER TABLE linked.tag ADD CONSTRAINT tag_tag_fk FOREIGN KEY (id) REFERENCES public.tag(id) ON DELETE CASCADE;
ALTER TABLE linked.stack ADD CONSTRAINT stack_stack_fk FOREIGN KEY (id) REFERENCES public.stack(id) ON DELETE CASCADE;


---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------
----------------------------------------indexes----------------------------------------------------------
---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------


CREATE INDEX asset_file_asset_cluster_file_fluster_idx ON linked.asset_file (asset_cluster,files_cluster);
CREATE INDEX asset_asset_cluster_idx ON linked.asset (asset_cluster);
CREATE INDEX asset_asset_cluster_owner_id_idx ON linked.asset (asset_cluster,owner_id);
CREATE INDEX stack_stack_cluster_owner_id_idx ON linked.stack (stack_cluster,owner_id);
CREATE INDEX stack_stack_cluster_idx ON linked.stack (stack_cluster);
CREATE INDEX asset_face_asset_cluster_face_cluster_idx ON linked.asset_face (asset_cluster,face_cluster);
CREATE INDEX asset_face_face_cluster_person_idx ON linked.asset_face (face_cluster,person_id);
CREATE INDEX asset_face_owner_id_face_cluster_idx ON linked.asset_face (owner_id,face_cluster);
CREATE INDEX asset_face_person_idx ON linked.asset_face (person_id);
CREATE INDEX shared_album_shared_album_cluster_idx ON linked.shared_album (shared_album_cluster);
CREATE INDEX shared_album_shared_album_cluster_owner_id_idx ON linked.shared_album (shared_album_cluster,owner_id);
CREATE INDEX tag_tag_cluster_idx ON linked.tag (tag_cluster);
CREATE INDEX tag_tag_cluster_owner_id_idx ON linked.tag (tag_cluster,owner_id);
CREATE INDEX tag_owner_id_idx ON linked.tag (owner_id);
CREATE INDEX tag_owner_id_value_idx ON linked.tag (owner_id,value);
CREATE INDEX album_tag_id_idx ON linked.album (tag_id);
CREATE INDEX album_album_cluster_idx ON linked.album (album_cluster);
CREATE INDEX album_album_cluster_owner_id_idx ON linked.album (album_cluster,owner_id);
CREATE INDEX album_owner_id_idx ON linked.album (owner_id);
-- Find live references before deleting or moving a portrait.
CREATE INDEX linked_person_thumbnail_path_idx ON public.person ("thumbnailPath")
WHERE "thumbnailPath" <> '';


---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------
----------------------------------------delete triggers--------------------------------------------------
---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------

-- Keep these runtime definitions in sync with immich_update_linked_trigger.sql.

---- find the linked motion video that can be removed with a photo

CREATE OR REPLACE FUNCTION linked.removable_motion_cluster(a_motion_id uuid, a_photo_cluster uuid)
RETURNS uuid AS $$
DECLARE
	motion_cluster uuid;
BEGIN
	IF a_motion_id is null THEN
		RETURN NULL;
	END IF;

	-- Serialize removal with linking another photo to the same video.
	perform 1 from public.asset where id = a_motion_id for no key update;
	select lm.asset_cluster into motion_cluster
	from linked.asset as lm
	where lm.id = a_motion_id and lm.base_owner is true
		and not exists (
			select 1 from linked.asset as motion
			join public.asset as photo on photo."livePhotoVideoId" = motion.id
			left join linked.asset as link on link.id = photo.id
			where motion.asset_cluster = lm.asset_cluster
				and link.asset_cluster is distinct from a_photo_cluster
		);
	RETURN motion_cluster;
END;
$$ LANGUAGE plpgsql;

---- delete asset recursive

CREATE OR REPLACE FUNCTION linked.delete_linked_asset()
RETURNS TRIGGER AS $$
DECLARE
	a_cluster uuid;
	lp_asset_cluster uuid;
	a_base_owner bool;
BEGIN
	select asset_cluster, base_owner into a_cluster, a_base_owner from linked.asset where id = old.id;
	IF a_base_owner is true THEN
		lp_asset_cluster := linked.removable_motion_cluster(old."livePhotoVideoId",a_cluster);
		delete from public.asset
		where id in (select id from linked.asset where asset_cluster in (a_cluster,lp_asset_cluster));
		delete from linked.asset where asset_cluster in (a_cluster,lp_asset_cluster);
	ELSIF a_base_owner is false THEN
		delete from linked.asset where id = old.id;
	END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- trigger for delete_asset_recursive

create OR REPLACE trigger trigger_delete_linked_asset after delete
on public.asset for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.delete_linked_asset();

---- remove mappings for deleted faces

CREATE OR REPLACE FUNCTION linked.delete_linked_asset_face()
RETURNS TRIGGER AS $$
BEGIN
	-- Immich 3.4.x issues this statement before rebuilding the Face Detection queue.
	IF pg_trigger_depth() = 1 AND current_query() = 'delete from "asset_face" where "asset_face"."sourceType" = $1'
		AND EXISTS (select 1 from linked.asset_face as laf join old_faces as af on af.id = laf.id)
	THEN
		RAISE EXCEPTION 'Face Detection Reset would delete faces managed by Linked Assets'
			USING HINT = 'Run the Missing face detection job instead.';
	END IF;
	delete from linked.asset_face as laf using old_faces as af where laf.id = af.id;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_delete_linked_asset_face

-- Remove all mappings from this DELETE in one query.
create OR REPLACE trigger trigger_delete_linked_asset_face after delete
on public.asset_face referencing old table as old_faces for each statement
execute function linked.delete_linked_asset_face();

---- delete a person without returning a thumbnail another person still uses

CREATE OR REPLACE FUNCTION linked.delete_person_with_shared_thumbnail()
RETURNS TRIGGER AS $$
BEGIN
	-- Serialize concurrent deletes of people who reference the same JPEG.
	perform pg_advisory_xact_lock(hashtextextended('linked.person.thumbnail:' || old."thumbnailPath", 0));
	IF NOT EXISTS (
		select 1 from public.person as p
		where p."thumbnailPath" <> '' and p."thumbnailPath" = old."thumbnailPath"
			and (p."ownerId",p."personGroupId") <> (old."ownerId",old."personGroupId")
	) THEN
		RETURN OLD;
	END IF;

	delete from public.person where ("ownerId","personGroupId") = (old."ownerId",old."personGroupId");
	-- Immich unlinks only the paths returned by its outer DELETE.
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- intercept the outer DELETE only, so the nested DELETE can run native triggers

create OR REPLACE trigger trigger_delete_person_with_shared_thumbnail before delete
on public.person for each row
WHEN (pg_trigger_depth() = 0 and old."thumbnailPath" <> '')
execute function linked.delete_person_with_shared_thumbnail();

---- protect shared person thumbnails from Immich's File Migration job

CREATE OR REPLACE FUNCTION linked.check_shared_person_thumbnail_move()
RETURNS TRIGGER AS $$
BEGIN
	-- Cloning locks the source person while it records the borrowed path.
	perform 1 from public.person as p
	where p."thumbnailPath" <> '' and p."thumbnailPath" = new."oldPath"
	for no key update;
	-- Re-read the references after the lock so completed clones are visible.
	IF (
		select count(*) from public.person as p
		where p."thumbnailPath" <> '' and p."thumbnailPath" = new."oldPath"
	) > 1 THEN
		RAISE EXCEPTION 'Immich cannot move a thumbnail used by multiple people: %', new."oldPath";
	END IF;
	RETURN NEW;
END;
$$ LANGUAGE plpgsql;

---- check the move record before Immich renames or resumes moving the file

create OR REPLACE trigger trigger_check_shared_person_thumbnail_move before insert or update
on public.move_history for each row
WHEN (new."pathType" = 'face' and new."oldPath" <> new."newPath")
execute function linked.check_shared_person_thumbnail_move();

-- delete asset from album

CREATE OR REPLACE FUNCTION linked.delete_from_album()
RETURNS TRIGGER AS $$
DECLARE
    a_asset_cluster UUID;
	a_album_cluster UUID;
BEGIN
	select asset_cluster into a_asset_cluster from linked.asset where id = old."assetId" and base_owner is true;
	IF NOT FOUND THEN
		RETURN NULL;
	END IF;

	select shared_album_cluster into a_album_cluster from linked.shared_album where id = old."albumId";
	IF FOUND THEN
		delete from public.album_asset
		where "assetId" in (select id from linked.asset where asset_cluster = a_asset_cluster)
		and "albumId" in (select id from linked.shared_album where shared_album_cluster = a_album_cluster);
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger for shared album asset

create OR REPLACE trigger trigger_delete_from_album after delete
on public.album_asset for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.delete_from_album();

-- delete tag recursive

CREATE OR REPLACE FUNCTION linked.delete_linked_tag()
RETURNS TRIGGER AS $$
DECLARE
    t_cluster UUID;
BEGIN
    IF EXISTS (SELECT 1 FROM linked.tag WHERE id = old.id and base_owner is true) THEN
		SELECT tag_cluster INTO t_cluster FROM linked.tag WHERE id = old.id;
		delete from public.tag
		where id in (select id from linked.tag where tag_cluster = t_cluster);
	ELSIF EXISTS (select 1 from linked.album where tag_id = old.id) THEN
		RETURN NULL;
	else
		delete from public.tag where id = old.id;
	END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- trigger for delete_tag_recursive

create OR REPLACE trigger trigger_delete_linked_tag before delete
on public.tag for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.delete_linked_tag();

---- remove recipient copies and repair their stacks

CREATE OR REPLACE FUNCTION linked.remove_asset_copies(a_source_id uuid, saved_live_photo_video_id uuid, saved_stack_cluster uuid)
RETURNS void AS $$
DECLARE
	a_asset_cluster uuid;
	lp_asset_cluster uuid;
	source_motion_id uuid;
	source_asset_id uuid;
	source_stack_id uuid;
	source_stack_cluster uuid;
	remaining_asset_cluster uuid;
BEGIN
	-- Use the original's current Live Photo reference while the asset exists, including NULL.
	select la.asset_cluster, case when pa.id is null then saved_live_photo_video_id else pa."livePhotoVideoId" end,
		pa.id, pa."stackId"
	into a_asset_cluster, source_motion_id, source_asset_id, source_stack_id
	from linked.asset as la
	left join public.asset as pa on pa.id = la.id
	where la.id = a_source_id and la.base_owner is true;
	IF NOT FOUND THEN
		RETURN;
	END IF;
	lp_asset_cluster := linked.removable_motion_cluster(source_motion_id,a_asset_cluster);

	-- A cascade can remove the original before this deferred trigger runs.
	IF source_asset_id is null THEN
		select id into source_stack_id from linked.stack where stack_cluster = saved_stack_cluster and base_owner is true;
	END IF;
	IF source_stack_id is not null THEN
		-- Serialize primary asset selection when unlinking members of the same stack.
		perform 1 from public.stack where id = source_stack_id for no key update;
		-- Read the mapping after any preceding unlink releases the lock.
		select stack_cluster into source_stack_cluster from linked.stack where id = source_stack_id;
	ELSIF source_asset_id is null THEN
		source_stack_cluster := saved_stack_cluster;
	END IF;

	-- Repair the copied stacks before deleting the asset that may be their primary.
	IF source_stack_cluster is not null THEN
		select la.asset_cluster into remaining_asset_cluster
		from linked.asset as la
		join public.asset as pa using (id)
		join linked.stack as ls on pa."stackId" = ls.id
		where ls.stack_cluster = source_stack_cluster and la.asset_cluster != a_asset_cluster
			and la.asset_cluster is distinct from lp_asset_cluster and la.base_owner is true LIMIT 1;
		-- Each copied stack needs a primary asset owned by its recipient.
		IF remaining_asset_cluster is not null THEN
			update public.stack as ps
			set "primaryAssetId" = (select id from linked.asset where asset_cluster = remaining_asset_cluster
				and owner_id = ps."ownerId")
			where ps.id in (select id from linked.stack where stack_cluster = source_stack_cluster and base_owner is false);
		ELSE
			-- After the last linked member leaves, remove the copied stacks and their mappings.
			delete from public.stack
			where id in (select id from linked.stack where stack_cluster = source_stack_cluster and base_owner is false);
			delete from linked.stack where stack_cluster = source_stack_cluster;
		END IF;
	END IF;
	delete from public.asset
	where id in (select id from linked.asset where asset_cluster in (a_asset_cluster,lp_asset_cluster) and base_owner is false);
	delete from linked.asset where asset_cluster in (a_asset_cluster,lp_asset_cluster);
END;
$$ LANGUAGE plpgsql;

---- unlink asset after tag changes

CREATE OR REPLACE FUNCTION linked.unlink_asset()
RETURNS TRIGGER AS $$
DECLARE
	saved_live_photo_video_id uuid;
	saved_stack_cluster uuid;
BEGIN
	-- Consume the queued row and read its latest fallback values.
	delete from linked.pending_unlink where asset_id = new.asset_id and tag_id = new.tag_id
	returning live_photo_id, stack_cluster into saved_live_photo_video_id, saved_stack_cluster;

	-- Immich can delete and reinsert the same tag in one transaction.
	IF NOT EXISTS (select 1 from public.tag_asset where "assetId" = new.asset_id and "tagId" = new.tag_id) THEN
		perform linked.remove_asset_copies(new.asset_id,saved_live_photo_video_id,saved_stack_cluster);
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create deferred trigger_unlink_asset

-- Check whether Immich re-added the tag when the transaction finishes.
-- PostgreSQL requires DROP and CREATE to replace a constraint trigger.
create constraint trigger trigger_unlink_asset after insert
on linked.pending_unlink deferrable initially deferred
for each row execute function linked.unlink_asset();

---- protect the linked tag on a copy

CREATE OR REPLACE FUNCTION linked.protect_clone_linked_tag()
RETURNS TRIGGER AS $$
BEGIN
	-- Keep the service tag in Immich's next write to the shared XMP.
	IF EXISTS (
		select 1 from linked.asset as la
		join linked.album as al using (album_cluster,owner_id)
		where la.id = old."assetId" and la.base_owner is false and al.tag_id = old."tagId"
	) THEN
		RETURN NULL;
	END IF;
	RETURN OLD;
END;
$$ LANGUAGE plpgsql;

---- create trigger_protect_clone_linked_tag

create OR REPLACE trigger trigger_protect_clone_linked_tag before delete
on public.tag_asset for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.protect_clone_linked_tag();

---- sync tag removal

CREATE OR REPLACE FUNCTION linked.tag_helper_func()
RETURNS TRIGGER AS $$
DECLARE
	a_asset_cluster UUID;
	a_tag_cluster UUID;
	a_base_owner bool;
BEGIN
	select base_owner, asset_cluster into a_base_owner, a_asset_cluster
	from linked.asset where id = old."assetId";
	IF NOT FOUND THEN
		RETURN NULL;
	END IF;
	IF EXISTS (select 1 from linked.album where tag_id = old."tagId") THEN
		IF a_base_owner is true THEN
			insert into linked.pending_unlink (asset_id,tag_id,live_photo_id,stack_cluster)
			select pa.id, old."tagId", pa."livePhotoVideoId", ls.stack_cluster
			from public.asset as pa
			left join linked.stack as ls on ls.id = pa."stackId"
			where pa.id = old."assetId"
				-- Refresh the fallback values if the tag is restored and removed again.
			on conflict (asset_id,tag_id) do update
			set live_photo_id = excluded.live_photo_id, stack_cluster = excluded.stack_cluster;
		END IF;
		RETURN NULL;
	END IF;

	select tag_cluster into a_tag_cluster from linked.tag where id = old."tagId";
	IF NOT FOUND THEN
		RETURN NULL;
	END IF;
	delete from public.tag_asset
	where "tagId" in (select id from linked.tag where tag_cluster = a_tag_cluster)
	and "assetId" in (select id from linked.asset where asset_cluster = a_asset_cluster);
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_tag_helper_func

create OR REPLACE trigger trigger_tag_helper_func after delete
on public.tag_asset for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.tag_helper_func();

---- delete shared album recursive

CREATE OR REPLACE FUNCTION linked.delete_shared_album()
RETURNS TRIGGER AS $$
DECLARE
    a_cluster UUID;
BEGIN
    IF EXISTS (SELECT 1 FROM linked.shared_album WHERE id = old.id and base_owner is true) THEN
		SELECT shared_album_cluster INTO a_cluster FROM linked.shared_album WHERE id = old.id;
		delete from public.album
		where id in (select id from linked.shared_album where shared_album_cluster = a_cluster);
	else
		delete from public.album where id = old.id;
	END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- trigger for delete shared album recursive

create OR REPLACE trigger trigger_delete_shared_album before delete
on public.album for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.delete_shared_album();

---- delete linked stack

CREATE OR REPLACE FUNCTION linked.delete_linked_stack()
RETURNS TRIGGER AS $$
DECLARE
    s_cluster UUID;
BEGIN
    IF EXISTS (SELECT 1 FROM linked.stack WHERE id = old.id and base_owner is true) THEN
		SELECT stack_cluster INTO s_cluster FROM linked.stack WHERE id = old.id;
		delete from public.stack
		where id in (select id from linked.stack where stack_cluster = s_cluster);
	else
		delete from public.stack where id = old.id;
	END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- trigger for delete linked stack

create OR REPLACE trigger trigger_delete_linked_stack before delete
on public.stack for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.delete_linked_stack();


---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------
----------------------------------------update triggers--------------------------------------------------
---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------


---- create update tag recursive

CREATE OR REPLACE FUNCTION linked.update_linked_tag()
RETURNS trigger
AS $$
DECLARE
    t_cluster UUID;
BEGIN
    IF EXISTS (SELECT 1 FROM linked.tag WHERE id = new.id and base_owner is true) THEN
		SELECT tag_cluster INTO t_cluster FROM linked.tag WHERE id = new.id;
		update public.tag
		set color = new.color
		where id in (select id from linked.tag WHERE tag_cluster = t_cluster and id != new.id);
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- trigger for update tag recursive

create OR REPLACE trigger trigger_update_linked_tag after update
on public.tag for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.update_linked_tag();

---- create update stack primary asset

CREATE OR REPLACE FUNCTION linked.update_stack_primary_asset()
RETURNS trigger
AS $$
DECLARE
    s_cluster UUID;
	a_cluster UUID;
BEGIN
    IF EXISTS (SELECT 1 FROM linked.stack WHERE id = new.id and base_owner is true) THEN
		SELECT asset_cluster INTO a_cluster FROM linked.asset WHERE id = new."primaryAssetId" and base_owner is true;
		IF a_cluster is not null then
			SELECT stack_cluster INTO s_cluster FROM linked.stack WHERE id = new.id;
			update public.stack as s
			set "primaryAssetId" = a.id
			from linked.asset as a
			where a.asset_cluster = a_cluster and a.owner_id = s."ownerId"
			and s.id in (select id from linked.stack WHERE stack_cluster = s_cluster and id != new.id);
		END IF;
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- trigger for update stack primary asset

create OR REPLACE trigger trigger_update_stack_primary_asset after update
on public.stack for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.update_stack_primary_asset();

---- create update albums

CREATE OR REPLACE FUNCTION linked.update_linked_album()
RETURNS trigger
AS $$
DECLARE
    a_cluster UUID;
BEGIN
	IF NOT EXISTS (SELECT 1 FROM linked.shared_album WHERE id = new.id) THEN
		IF new.description = 'create linked album' THEN
			--- new linked album
			with base as (select a."albumName" as album_name, uuid_generate_v4() as shared_album_cluster, 
					la.album_cluster, au."userId" as owner_id, true as base_owner, a.id from public.album as a
				left join public.album_user as au on a.id = au."albumId" and au.role = 'owner'
				left join linked.album as la on au."userId" = la.owner_id
				where a.id = new.id),
			final_album as (
				select album_name, shared_album_cluster, owner_id, base_owner, id from base
				union all
				select b.album_name, b.shared_album_cluster, ls.owner_id, false, uuid_generate_v4() from base as b
				left join linked.album as ls using (album_cluster)
				where ls.owner_id != b.owner_id),
			--- into album
			joined AS (SELECT 
				n.id as new_id,
				n.owner_id,
				to_jsonb(t) AS data
				FROM final_album as m
				left JOIN public.album as t ON t.id = m.id
				inner JOIN final_album as n ON m.shared_album_cluster = n.shared_album_cluster
				where m.id = new.id and n.id != new.id),
			insert_album as (
				INSERT INTO public.album
				SELECT (jsonb_populate_record(NULL::public.album, data || jsonb_build_object('id', to_jsonb(new_id), 
										'description', to_jsonb(''::text)))).*
				FROM joined
				ON CONFLICT (id) DO NOTHING
				RETURNING 1),
			insert_album_user as (INSERT INTO public.album_user ("albumId","userId","role")
				select new_id, owner_id, 'owner' from joined
				ON CONFLICT ("albumId","userId") DO NOTHING
				RETURNING 1)
			--- into linked.shared_album
			insert into linked.shared_album (album_name,shared_album_cluster,owner_id,base_owner,id)
			select album_name, shared_album_cluster, owner_id, base_owner, id from final_album
			on conflict (id) do nothing;
			INSERT INTO public.album_asset ("albumId","assetId")
			with base as (select a.id, a.asset_cluster, sa.shared_album_cluster from public.album_asset as ta
				left join linked.asset as a on a.id = ta."assetId"
				left join linked.shared_album as sa on sa.id = ta."albumId"
				where ta."albumId" = new.id)
			select lt.id, a.id from base as b
			inner join linked.asset as a using (asset_cluster)
			inner join linked.shared_album as lt using (shared_album_cluster,owner_id)
			where lt.id != new.id 
			on conflict ("albumId","assetId") do nothing;
			update public.album set description = '' where id = new.id;
		END IF;
	ELSIF EXISTS (SELECT 1 FROM linked.shared_album WHERE id = new.id and base_owner is true) THEN
		IF new.description = 'delete linked album' THEN
			--- delete linked album
			SELECT shared_album_cluster INTO a_cluster FROM linked.shared_album WHERE id = new.id;
			delete from public.album
			where id in (select id from linked.shared_album where shared_album_cluster = a_cluster and id != new.id);
			delete from linked.shared_album where id = new.id;
			update public.album set description = '' where id = new.id;
	    ELSE
			SELECT shared_album_cluster INTO a_cluster FROM linked.shared_album WHERE id = new.id;
			update public.album
			set "albumName" = new."albumName",
			description = new.description,
			"order" = new."order",
			"isActivityEnabled" = new."isActivityEnabled"
			where id in (select id from linked.shared_album WHERE shared_album_cluster = a_cluster and id != new.id);
		END IF;
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- trigger for update albums

create OR REPLACE trigger trigger_update_linked_album after update
on public.album for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.update_linked_album();

---- create update asset

CREATE OR REPLACE FUNCTION linked.update_linked_asset()
RETURNS trigger
AS $$
DECLARE
    a_cluster UUID;
	a_base_owner bool;
	s_cluster UUID;
	a_album_cluster uuid;
BEGIN
	select asset_cluster, base_owner into a_cluster, a_base_owner from linked.asset where id = new.id;
	IF new.visibility = 'locked' AND a_base_owner is true THEN
		perform linked.remove_asset_copies(new.id,null,null);
		RETURN NULL;
	END IF;

	IF old.visibility = 'locked' AND new.visibility != 'locked' AND a_base_owner is distinct from false THEN
		select la.album_cluster into a_album_cluster
		from linked.album as la
		join public.tag_asset as ta on ta."tagId" = la.tag_id
		where ta."assetId" = new.id and la.owner_id = new."ownerId"
		order by (la.album_cluster = (select album_cluster from linked.asset where id = new.id)) desc nulls last,
			la.album_cluster
		limit 1;
		IF FOUND THEN
			-- Older versions left mappings for removed copies behind when locking.
			IF a_base_owner is true AND NOT EXISTS (
				select 1 from linked.asset as la join public.asset as pa on pa.id = la.id
				where la.asset_cluster = a_cluster and la.base_owner is false
			) THEN
				perform linked.remove_asset_copies(new.id,null,null);
			END IF;
			perform linked.clone_asset(new.id,a_album_cluster);
		END IF;
		RETURN NULL;
	END IF;

	IF a_base_owner is true THEN
		IF new.status = 'trashed' THEN
			update public.asset as a
			set visibility = 'archive', status = 'active', "deletedAt" = null
			where id in (select id from linked.asset where asset_cluster = a_cluster and id != new.id);
		ELSIF old.status = 'trashed' and new.status = 'active' THEN
			update public.asset as a
			set visibility = 'timeline', status = 'active', "deletedAt" = null
			where id in (select id from linked.asset where asset_cluster = a_cluster and id != new.id);
		ELSIF new.visibility = 'archive' THEN
			update public.asset as a
			set visibility = 'archive', "deletedAt" = null
			where id in (select id from linked.asset where asset_cluster = a_cluster and id != new.id);
		ELSE
			IF new."stackId" is not null THEN
				SELECT stack_cluster INTO s_cluster FROM linked.stack WHERE id = new."stackId";
			END IF;
			IF old."stackId" is null and new."stackId" is not null and s_cluster is null THEN
				with base as (select coalesce(a.asset_cluster,a_cluster) as asset_cluster from public.stack as s
					left join linked.asset as a on a.id = s."primaryAssetId"
					where s.id = new."stackId"),
				final_table as (select distinct on (id) a.asset_cluster as stack_cluster, a.id as asset_id, a.owner_id, 
						a.base_owner, coalesce(pa."stackId",uuid_generate_v4()) as id from linked.asset as a
					left join linked.asset as aa on aa.asset_cluster = a_cluster and aa.owner_id = a.owner_id
					left join public.asset as pa on pa.id = aa.id
					where a.asset_cluster in (select asset_cluster from base)),
				insert_stack as (INSERT INTO public.stack (id,"primaryAssetId","ownerId")
					select id,asset_id,owner_id from final_table where base_owner is false
					ON CONFLICT (id) DO update set "primaryAssetId"=EXCLUDED."primaryAssetId"
					RETURNING 1)
				insert into linked.stack (stack_cluster,owner_id,base_owner,id)
				select stack_cluster, owner_id, base_owner, id from final_table
				ON CONFLICT (id) DO update set stack_cluster=EXCLUDED.stack_cluster;
				SELECT stack_cluster INTO s_cluster FROM linked.stack WHERE id = new."stackId";
			END IF;
			update public.asset as a
			set "fileModifiedAt" = NEW."fileModifiedAt",
			"fileCreatedAt" = NEW."fileCreatedAt",
			"isOffline" = NEW."isOffline",
			"localDateTime" = NEW."localDateTime",
			"stackId" = ls.id
			from linked.asset as la
			left join linked.stack as ls on ls.stack_cluster = s_cluster and ls.owner_id = la.owner_id
			where a.id = la.id and la.asset_cluster = a_cluster and la.id != new.id
				and (s_cluster is null or ls.id is not null)
				and (a."fileModifiedAt",a."fileCreatedAt",a."isOffline",a."localDateTime",a."stackId")
					is distinct from (new."fileModifiedAt",new."fileCreatedAt",new."isOffline",new."localDateTime",ls.id);
		END IF;
	ELSIF a_base_owner is false and new.status = 'trashed' THEN
		update public.asset as a
		set visibility = 'archive', status = 'active', "deletedAt" = null
		where id = new.id;
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- trigger for update asset

create OR REPLACE trigger trigger_update_linked_asset after update
on public.asset for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.update_linked_asset();

---- create update person metadata

CREATE OR REPLACE FUNCTION linked.update_linked_person()
RETURNS trigger
AS $$
BEGIN
	update public.person as p
	set "name" = new."name",
		"isHidden" = new."isHidden",
		"birthDate" = new."birthDate",
		color = new.color
	from linked.asset_face as laf
	join linked.asset_face as laf_copy on laf_copy.face_cluster = laf.face_cluster and laf_copy.base_owner is false
	where laf.person_id = new."personGroupId" and laf.owner_id = new."ownerId" and laf.base_owner is true
		and p."ownerId" = laf_copy.owner_id and p."personGroupId" = laf_copy.person_id;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_update_linked_person

-- Sync only when at least one of the selected fields changes.
create OR REPLACE trigger trigger_update_linked_person after update of "name","isHidden","birthDate",color
on public.person for each row
WHEN (pg_trigger_depth() = 0 and (old."name",old."isHidden",old."birthDate",old.color)
	is distinct from (new."name",new."isHidden",new."birthDate",new.color))
execute function linked.update_linked_person();

---- create update asset_face

CREATE OR REPLACE FUNCTION linked.sync_asset_face()
RETURNS trigger
AS $$
BEGIN
	update linked.asset_face
	set person_id = new."personGroupId"
	where id = new.id and person_id is distinct from new."personGroupId";
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- sync native face reassignments, including the FK clearing a deleted group

create OR REPLACE trigger trigger_sync_asset_face after update of "personGroupId"
on public.asset_face for each row
WHEN (old."personGroupId" is distinct from new."personGroupId")
execute function linked.sync_asset_face();

---- create update asset metadata

CREATE OR REPLACE FUNCTION linked.update_linked_asset_exif()
RETURNS trigger
AS $$
DECLARE
    a_cluster UUID;
BEGIN
	select asset_cluster into a_cluster from linked.asset where id = new."assetId";
	IF FOUND THEN
		-- A metadata refresh or a tag-only XMP edit can leave the shared EXIF fields identical.
		update public.asset_exif as ae
		set orientation = NEW.orientation,
		"dateTimeOriginal" = new."dateTimeOriginal",
		"modifyDate" = NEW."modifyDate",
		latitude = NEW.latitude,
		longitude = NEW.longitude,
		city = NEW.city,
		state = NEW.state,
		country = NEW.country,
		description = NEW.description,
		"timeZone" = NEW."timeZone",
		rating = NEW.rating
		where ae."assetId" in (select id from linked.asset WHERE asset_cluster = a_cluster and id != new."assetId")
			and (ae.orientation,ae."dateTimeOriginal",ae."modifyDate",ae.latitude,ae.longitude,ae.city,ae.state,
				ae.country,ae.description,ae."timeZone",ae.rating)
			is distinct from (new.orientation,new."dateTimeOriginal",new."modifyDate",new.latitude,new.longitude,
				new.city,new.state,new.country,new.description,new."timeZone",new.rating);
		-- Keep the file date until Immich extracts the EXIF date.
		IF new."dateTimeOriginal" is not null THEN
			update public.asset
			set "fileCreatedAt" = new."dateTimeOriginal"
			where id in (select id from linked.asset WHERE asset_cluster = a_cluster and id != new."assetId")
				and "fileCreatedAt" is distinct from new."dateTimeOriginal";
		END IF;
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_update_linked_asset_exif

create OR REPLACE trigger trigger_update_linked_asset_exif after update
on public.asset_exif for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.update_linked_asset_exif();

---- reuse or create a person group for each recipient

CREATE OR REPLACE FUNCTION linked.insert_linked_person()
RETURNS trigger
AS $$
DECLARE
	source_person public.person%ROWTYPE;
BEGIN
	-- Serialize new recipient groups for the same source person.
	select p.* into source_person
	from public.person as p
	where p."ownerId" = new.owner_id and p."personGroupId" = new.person_id
	for no key update;
	IF NOT FOUND THEN
		RETURN NULL;
	END IF;
	-- Reuse the group mapped by another face only while it still belongs to this recipient.
	with final_person as (
		select laf.id as face_id, laf.owner_id, u."clusterGroupId",
			coalesce(existing.person_id, uuid_generate_v4()) as person_id, existing.person_id is null as create_person
		from linked.asset_face as laf
		join public."user" as u on u.id = laf.owner_id
		left join lateral (
			select laf_copy.person_id
			from linked.asset_face as laf_source
			join linked.asset_face as laf_copy on laf_copy.face_cluster = laf_source.face_cluster and laf_copy.owner_id = laf.owner_id
			join public.asset_face as af on af.id = laf_copy.id and af."personGroupId" = laf_copy.person_id
			join public.person as p on p."ownerId" = laf_copy.owner_id and p."personGroupId" = laf_copy.person_id
			join public.person_group as pg on pg.id = laf_copy.person_id and pg."clusterGroupId" = u."clusterGroupId"
			where laf_source.owner_id = new.owner_id and laf_source.person_id = new.person_id
				and laf_source.face_cluster != new.face_cluster
			order by laf_copy.id limit 1
		) as existing on true
		where laf.face_cluster = new.face_cluster and laf.base_owner is false),
	-- Pass the created group and person through RETURNING before assigning the face.
	insert_group as (
		INSERT INTO public.person_group (id,"clusterGroupId")
		select person_id, "clusterGroupId" from final_person where create_person
		RETURNING id),
	insert_person as (
		INSERT INTO public.person ("ownerId","personGroupId","faceAssetId","thumbnailPath",name,"isHidden","isFavorite","birthDate",color)
		select fp.owner_id, fp.person_id, fp.face_id,
			case when exists (select 1 from public.move_history as mh
				where mh."pathType" = 'face' and mh."oldPath" = source_person."thumbnailPath") then ''
				else source_person."thumbnailPath" end,
			source_person.name, source_person."isHidden", source_person."isFavorite", source_person."birthDate", source_person.color
		from final_person as fp join insert_group as ig on ig.id = fp.person_id
		RETURNING "ownerId","personGroupId","thumbnailPath"),
	borrow_thumbnail as (
		insert into linked.borrowed_person_thumbnail (owner_id,person_group_id,thumbnail_path)
		select ip."ownerId", ip."personGroupId", ip."thumbnailPath" from insert_person as ip
		where ip."thumbnailPath" <> ''),
	update_linked_face as (
		update linked.asset_face as laf
		set person_id = fp.person_id
		from final_person as fp
		where laf.id = fp.face_id and (not fp.create_person or exists (
			select 1 from insert_person as ip where ip."ownerId" = fp.owner_id and ip."personGroupId" = fp.person_id))
		RETURNING laf.id,laf.person_id)
	update public.asset_face as af
	set "personGroupId" = ulf.person_id
	from update_linked_face as ulf
	where af.id = ulf.id;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_insert_linked_person

create OR REPLACE trigger trigger_insert_linked_person after insert
on linked.asset_face for each row
WHEN (pg_trigger_depth() = 2 and new.base_owner is true and new.person_id is not null)
execute function linked.insert_linked_person();


---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------
----------------------------------------insert triggers--------------------------------------------------
---------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------------


---- check storage template

CREATE OR REPLACE FUNCTION linked.check_storage_template()
RETURNS TRIGGER AS $$
BEGIN
	IF (new.value -> 'storageTemplate' -> 'enabled')::bool THEN
		raise 'The linked asset doesn`t support the storage template';
	else
		insert into public.system_metadata (key,value)
		select new.key, new.value
		on conflict (key) do update set value = new.value;
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_check_storage_template

create OR REPLACE trigger trigger_check_storage_template before insert 
on public.system_metadata for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.check_storage_template();

---- create new asset to albums

CREATE OR REPLACE FUNCTION linked.link_new_album()
RETURNS TRIGGER AS $$
BEGIN
	IF EXISTS (SELECT 1 FROM linked.shared_album WHERE id = new."albumId") THEN
		IF EXISTS (SELECT 1 FROM linked.asset WHERE id = new."assetId") THEN
			--- insert new asset
			INSERT INTO public.album_asset ("albumId","assetId")
			with base as (select ta."assetId", a.asset_cluster, lt.shared_album_cluster from public.album_asset as ta
				left join linked.asset as a on a.id = ta."assetId"
				left join linked.shared_album as lt on ta."albumId" = lt.id
				where "albumId" = new."albumId" and "assetId" = new."assetId")
			select lt.id, a.id from base as b
			inner join linked.asset as a using (asset_cluster)
			inner join linked.shared_album as lt using (shared_album_cluster,owner_id)
			where a.id != "assetId" and lt.id != new."albumId"
			on conflict ("albumId","assetId") do nothing;
		END IF;	
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_link_new_album

create OR REPLACE trigger trigger_link_new_album after insert
on public.album_asset for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.link_new_album();

---- create new tag

CREATE OR REPLACE FUNCTION linked.link_new_tag()
RETURNS TRIGGER AS $$
BEGIN
	IF NOT EXISTS (SELECT 1 FROM linked.album WHERE tag_id = new."tagId") THEN
		IF EXISTS (SELECT 1 FROM linked.asset WHERE id = new."assetId") THEN
			IF NOT EXISTS (SELECT 1 FROM linked.tag WHERE id = new."tagId") THEN
				--- new linked tag
				with base as (select uuid_generate_v4() as tag_cluster, la.asset_cluster, la.owner_id, la.base_owner, 
						false as parent_updated, t.value, ta."tagId" as id from public.tag_asset as ta
					left join linked.asset as la on ta."assetId" = la.id
					left join public.tag as t on ta."tagId" = t.id
					where ta."tagId" = new."tagId" and ta."assetId" = new."assetId"),
				final_tag as (
					select tag_cluster, owner_id, base_owner, parent_updated, value, id from base
					union all
					select b.tag_cluster, ls.owner_id, (case when t.id is not null then true else false end), false, 
						b.value, coalesce(t.id,uuid_generate_v4()) from base as b
					left join linked.asset as ls using (asset_cluster)
					left join public.tag as t on b.value = t.value and ls.owner_id = t."userId"
					where ls.owner_id != b.owner_id),
				joined AS (SELECT
				    n.id as new_id,
				    n.owner_id,
				    null as parent_id,
				    to_jsonb(t) AS data
					FROM final_tag as m
				  	left JOIN public.tag as t ON t.id = m.id
				  	inner JOIN final_tag as n ON m.tag_cluster = n.tag_cluster
					where m.id = new."tagId" and n.id != new."tagId"),
				insert_tag as (
					INSERT INTO public.tag
					SELECT (jsonb_populate_record(NULL::public.tag, data || jsonb_build_object('id', to_jsonb(new_id),
				  							'parentId', to_jsonb(parent_id),
				  							'userId', to_jsonb(owner_id)))).* FROM joined
					ON CONFLICT (id) DO NOTHING
					RETURNING 1),
				--- into linked.tag
				insert_linked_tag as (
					insert into linked.tag (tag_cluster,owner_id,base_owner,parent_updated,value,id)
					select tag_cluster, owner_id, base_owner, parent_updated, value, id from final_tag
					on conflict (id) do nothing
					RETURNING 1)
				--- insert into tag_closure
				INSERT INTO public.tag_closure (id_ancestor,id_descendant)
				select id, id from final_tag
				on conflict (id_ancestor,id_descendant) do nothing;
			END IF;
			--- insert new asset
			INSERT INTO public.tag_asset ("assetId","tagId")
			with base as (select a.asset_cluster, lt.tag_cluster from public.tag_asset as ta
				left join linked.asset as a on a.id = ta."assetId"
				left join linked.tag as lt on ta."tagId" = lt.id
				where "tagId" = new."tagId" and "assetId" = new."assetId")
			select a.id, lt.id from base as b
			inner join linked.asset as a using (asset_cluster)
			inner join public.asset as pa on pa.id = a.id
			inner join linked.tag as lt on lt.tag_cluster = b.tag_cluster and a.owner_id = lt.owner_id
			where a.id != new."assetId" and lt.id != new."tagId"
			on conflict ("assetId","tagId") do nothing;
			IF exists (select 1 from linked.tag where id = new."tagId" and parent_updated is false) then
				WITH RECURSIVE parents AS (
					SELECT id, "parentId" FROM public.tag WHERE id = new."tagId"
					UNION ALL
					SELECT t.id, t."parentId" FROM public.tag t
					JOIN parents d ON t.id = d."parentId"
					where t."parentId" is not null),
				base as (SELECT ltc.id, ltpc.id as parent_id FROM parents as p
					left join linked.tag as lt on p.id = lt.id
					left join linked.tag as ltc on lt.tag_cluster = ltc.tag_cluster
					left join linked.tag as ltp on p."parentId" = ltp.id
					left join linked.tag as ltpc on ltp.tag_cluster = ltpc.tag_cluster and ltc.owner_id = ltpc.owner_id
					where p."parentId" is not null and ltc.id is not null and not exists (select 1 from parents where ltc.id = id)),
				insert_closure as (INSERT INTO public.tag_closure (id_ancestor,id_descendant)
					select id, case when parent_id is null then id else parent_id end from base
					on conflict (id_ancestor,id_descendant) do nothing
					RETURNING 1),
				parent_updated as (update linked.tag set parent_updated = true where id in (select id from base) RETURNING 1)
				update tag as t
				set "parentId" = parent_id
				from base as b
				where t.id = b.id;
			END IF;
		END IF;
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_link_new_tag

create OR REPLACE trigger trigger_link_new_tag after insert
on public.tag_asset for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.link_new_tag();

---- create a linked copy from an original asset

CREATE OR REPLACE FUNCTION linked.clone_asset(a_source_id uuid, a_album_cluster uuid)
RETURNS void AS $$
DECLARE
	a_stack_id uuid;
	a_stack_cluster uuid;
	a_livephoto_id uuid;
	a_livephoto_cluster uuid;
	a_shared_album_cluster uuid;
BEGIN
	-- Serialize sharing with visibility changes on the original.
	select pa."stackId", ls.stack_cluster, motion.id
	into a_stack_id, a_stack_cluster, a_livephoto_id from public.asset as pa
	left join linked.stack as ls on ls.id = pa."stackId"
	left join public.asset as motion on motion.id = pa."livePhotoVideoId"
		and motion."ownerId" = pa."ownerId" and motion.visibility != 'locked'
	where pa.id = a_source_id and pa.visibility != 'locked'
		and not exists (
			select 1 from public.asset as still
			where still."livePhotoVideoId" = pa.id and still."ownerId" = pa."ownerId" and still.visibility = 'locked'
		)
	for no key update of pa;
	IF NOT FOUND OR EXISTS (select 1 from linked.asset where id = a_source_id) THEN
		RETURN;
	END IF;
	IF a_livephoto_id is not null THEN
		-- Check again after any other photo has finished sharing this video.
		select id into a_livephoto_id from public.asset
		where id = a_livephoto_id and visibility != 'locked' for no key update;
		select asset_cluster into a_livephoto_cluster from linked.asset where id = a_livephoto_id;
	END IF;
	--
	select shared_album_cluster into a_shared_album_cluster from public.album_asset as aa
	inner join linked.shared_album as a on aa."albumId" = a.id
	where aa."assetId" = a_source_id;
	---
	with existing_motion_copy as (
		select la.id, la.owner_id
		from linked.asset as la
		join public.asset as pa on pa.id = la.id and pa."ownerId" = la.owner_id and pa.visibility != 'locked'
		where la.asset_cluster = a_livephoto_cluster),
	asset_filter as (select a_album_cluster as album_cluster, uuid_generate_v4() as asset_cluster,
		a."ownerId" as owner_id, true as base_owner, "stackId", a.id,
		(case when id = a_livephoto_id then true else false end) as livephoto
			from public.asset as a
			where a.id = a_source_id or (a.id = a_livephoto_id and a_livephoto_cluster is null)),
	final_table as (select b.album_cluster, a.asset_cluster, b.owner_id,
		coalesce(aa.base_owner,false) as base_owner,
		(case when a."stackId" is null then null else coalesce(aa."stackId",ls.id,uuid_generate_v4()) end) as stack_id,
		coalesce(aa.id,uuid_generate_v4()) as id, a.livephoto from asset_filter as a
		left join linked.album as b on b.album_cluster = a.album_cluster
		left join linked.stack as ls on ls.stack_cluster = a_stack_cluster and ls.owner_id = b.owner_id
		left join asset_filter as aa on b.owner_id = aa.owner_id and aa.asset_cluster = a.asset_cluster),
	joined AS (SELECT
		m.id as source_id,
		n.id as new_id,
		n.owner_id,
		coalesce(lp.id, em.id) as livephoto_id
	    FROM final_table m
	    left JOIN final_table n ON m.asset_cluster = n.asset_cluster
		left join final_table lp on lp.owner_id = n.owner_id and lp.livephoto is true and n.livephoto is false
		left join existing_motion_copy as em on em.owner_id = n.owner_id and n.livephoto is false
	    where m.base_owner is true and n.base_owner is false),
	insert_asset as (INSERT INTO public.asset
		SELECT (jsonb_populate_record(NULL::public.asset, to_jsonb(t) || jsonb_build_object('id', to_jsonb(new_id),
								'stackId', null,
								'livePhotoVideoId', to_jsonb(livephoto_id),
								'duplicateId', null,
								'ownerId', to_jsonb(owner_id)))).* FROM public.asset as t
								inner join joined as j on t.id = j.source_id
		ON CONFLICT (id) DO NOTHING
		RETURNING 1),
	insert_keyframe as (INSERT INTO public.asset_keyframe
		SELECT (jsonb_populate_record(NULL::public.asset_keyframe, to_jsonb(ak) || jsonb_build_object('assetId',j.new_id))).*
		FROM public.asset_keyframe as ak
		inner join joined as j on ak."assetId" = j.source_id
		ON CONFLICT ("assetId") DO NOTHING
		RETURNING 1),
	insert_audio as (INSERT INTO public.asset_audio
		SELECT (jsonb_populate_record(NULL::public.asset_audio, to_jsonb(aa) || jsonb_build_object('assetId',j.new_id))).*
		FROM public.asset_audio as aa
		inner join joined as j on aa."assetId" = j.source_id
		ON CONFLICT ("assetId") DO NOTHING
		RETURNING 1),
	insert_video as (INSERT INTO public.asset_video
		SELECT (jsonb_populate_record(NULL::public.asset_video, to_jsonb(av) || jsonb_build_object('assetId',j.new_id))).*
		FROM public.asset_video as av
		inner join joined as j on av."assetId" = j.source_id
		ON CONFLICT ("assetId") DO NOTHING
		RETURNING 1),
	--- insert into linked
	insert_linked_asset as (insert into linked.asset (album_cluster,asset_cluster,owner_id,base_owner,id)
		select album_cluster, asset_cluster, owner_id, base_owner, id from final_table
		on conflict (id) do nothing
		RETURNING 1),
	insert_stack as (insert into public.stack (id,"primaryAssetId","ownerId")
		with aaa as (select la.asset_cluster from final_table as ft
			inner join public.stack as s on ft.stack_id = s.id
			inner join linked.asset as la on s."primaryAssetId" = la.id
			where ft.base_owner is true)
		select ft.stack_id, coalesce(a.id,ft.id), ft.owner_id from final_table as ft
		left join linked.asset as a on a.asset_cluster = (select asset_cluster from aaa) and ft.owner_id = a.owner_id
		where ft.base_owner is false and ft.stack_id is not null
		on conflict (id) do update set "primaryAssetId" = EXCLUDED."primaryAssetId"
		RETURNING 1),
	insert_linked_stack as (insert into linked.stack (stack_cluster,owner_id,base_owner,id)
		select asset_cluster, owner_id, base_owner, stack_id from final_table
		where stack_id is not null
		on conflict (id) do nothing
		RETURNING 1),
	insert_album_asset as (INSERT INTO public.album_asset ("albumId","assetId")
		select sa.id, ft.id from linked.shared_album as sa
		inner join final_table as ft using(owner_id)
		where ft.base_owner is false and sa.shared_album_cluster = a_shared_album_cluster and sa.id is not null
		on conflict ("albumId","assetId") do nothing
		RETURNING 1),
	joined_asset_edit as (SELECT
		uuid_generate_v4() as new_id,
		n.id as asset_id,
	    to_jsonb(t) AS data
	    FROM final_table m
	    left JOIN public.asset_edit t ON t."assetId" = m.id
	    left JOIN final_table n ON m.asset_cluster = n.asset_cluster
	    where m.base_owner is true and n.base_owner is false and t.id is not null),
	insert_asset_edit as (INSERT INTO public.asset_edit
		SELECT (jsonb_populate_record(NULL::public.asset_edit, data || jsonb_build_object('id', to_jsonb(new_id),
								'assetId', to_jsonb(asset_id)))).* FROM joined_asset_edit
		ON conflict ("assetId","sequence") do nothing
		RETURNING 1)
	--- insert new tag_asset
	INSERT INTO public.tag_asset ("assetId","tagId")
	with base as (select lt.tag_cluster from final_table as ft
		left join public.user as u on ft.owner_id = u.id
		left join linked.tag as lt on ft.owner_id = lt.owner_id and u.name = lt.value
		where ft.base_owner is true )
	select ft.id, t.id from final_table as ft
	left join linked.tag as t on t.tag_cluster in (select tag_cluster from base) and ft.owner_id = t.owner_id
	where t.id is not null
	union all
	select ft.id,al.tag_id from final_table as ft
	left join linked.album al using (album_cluster,owner_id)
	on conflict ("assetId","tagId") do nothing;

	-- Assign each clone to its owner's stack once both rows are visible.
	IF a_stack_id is not null or a_livephoto_id is not null THEN
		update public.asset as pa_copy
		set "stackId" = ls_copy.id
		from linked.asset as la
		join linked.asset as la_copy using (asset_cluster)
		join public.asset as pa on pa.id = la.id
		join linked.stack as ls on ls.id = pa."stackId"
		join linked.stack as ls_copy on ls_copy.stack_cluster = ls.stack_cluster
			and ls_copy.owner_id = la_copy.owner_id
		where la.id in (a_source_id,a_livephoto_id) and la_copy.base_owner is false
			and pa_copy.id = la_copy.id;
	END IF;
END;
$$ LANGUAGE plpgsql;

---- link an asset when its sharing tag is added

-- Translate the tag event into a clone request. Leaving Locked Folder also calls clone_asset.
CREATE OR REPLACE FUNCTION linked.link_new_asset()
RETURNS TRIGGER AS $$
DECLARE
	a_album_cluster uuid;
BEGIN
	select album_cluster into a_album_cluster from linked.album where tag_id = new."tagId";
	IF FOUND THEN
		perform linked.clone_asset(new."assetId",a_album_cluster);
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_link_new_asset

create OR REPLACE trigger trigger_link_new_asset after insert
on public.tag_asset for each row
WHEN (pg_trigger_depth() = 0)
execute function linked.link_new_asset();

---- create new link to files

-- Dependent rows are copied only when the original asset is linked.

CREATE OR REPLACE FUNCTION linked.link_new_asset_file()
RETURNS TRIGGER AS $$
BEGIN
	with base as (select la.asset_cluster, uuid_generate_v4() as files_cluster, la.owner_id, la.base_owner,
			la.id as asset_id, af.id from public.asset_file as af
		inner join linked.asset as la on af."assetId" = la.id
		where af."assetId" = new.id),
	final_asset_file as (
		select asset_cluster, files_cluster, owner_id, base_owner, asset_id, id from base
		union all
		select b.asset_cluster, b.files_cluster, ls.owner_id, false, ls.id, uuid_generate_v4() from base as b
		left join linked.asset as ls using (asset_cluster)
		where ls.base_owner is false),
	--- insert into main
	joined AS (SELECT
		n.id as new_id,
		n.owner_id,
		n.asset_id,
		to_jsonb(t) AS data
		FROM final_asset_file m
		left JOIN public.asset_file t ON t.id = m.id
		left JOIN final_asset_file n ON m.asset_cluster = n.asset_cluster and m.files_cluster = n.files_cluster
		where m.base_owner is true and n.base_owner is false),
	insert_asset_file as (
		INSERT INTO public.asset_file
		SELECT (jsonb_populate_record(NULL::public.asset_file, data || jsonb_build_object('id', to_jsonb(new_id),
									'ownerId', to_jsonb(owner_id),
									'assetId', to_jsonb(asset_id)))).* FROM joined
		ON CONFLICT (id) DO NOTHING
		RETURNING 1)
	--- insert into linked.asset_file
	insert into linked.asset_file (asset_cluster,files_cluster,owner_id,base_owner,asset_id,id)
	select asset_cluster, files_cluster, owner_id, base_owner, asset_id, id from final_asset_file
	on conflict (id) do nothing;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_link_new_asset_file

create OR REPLACE trigger trigger_link_new_asset_file after insert
on linked.asset for each row
WHEN (pg_trigger_depth() = 1 and new.base_owner is true)
execute function linked.link_new_asset_file();

---- create new face to asset

CREATE OR REPLACE FUNCTION linked.insert_linked_asset_face()
RETURNS trigger
AS $$
BEGIN
	IF exists (select 1 from public.asset_face where "assetId" = new.id) THEN
		with base as (select la.asset_cluster, uuid_generate_v4() as face_cluster, la.owner_id, la.base_owner, 
				la.id as asset_id, af."personGroupId" as person_id, af.id
			from linked.asset as la
			left join public.asset_face as af on la.id = af."assetId"
			where la.id = new.id),
		final_asset_face as (
			select asset_cluster, face_cluster, owner_id, base_owner, asset_id, person_id, id from base
			union all
			select b.asset_cluster, b.face_cluster, ls.owner_id, ls.base_owner, ls.id as asset_id, null as person_id, 
				uuid_generate_v4() as id from base as b
			left join linked.asset as ls using (asset_cluster)
			where ls.base_owner is false),
		--- insert to linked.asset_face
		insert_linked_asset_face as (
			insert into linked.asset_face (asset_cluster,face_cluster,owner_id,base_owner,asset_id,person_id,id)
			select asset_cluster, face_cluster, owner_id, base_owner, asset_id, person_id, id from final_asset_face
			on conflict (id) do nothing
			RETURNING 1),
		--- insert new rows to asset_face
		joined AS (SELECT
			n.id as new_id,
			n.asset_id,
			n.person_id,
			to_jsonb(t) AS data
			FROM final_asset_face m
			inner JOIN public.asset_face t ON t.id = m.id
			inner JOIN final_asset_face n ON m.asset_cluster = n.asset_cluster and m.face_cluster = n.face_cluster
			where m.base_owner is true and n.base_owner is false),
		insert_asset_face as (INSERT INTO public.asset_face
			SELECT (jsonb_populate_record(NULL::public.asset_face, data || jsonb_build_object('id', to_jsonb(new_id),
											'personGroupId', to_jsonb(person_id),
			  								'assetId', to_jsonb(asset_id)))).* FROM joined
			ON CONFLICT (id) DO NOTHING
			RETURNING 1)
		--- face search
		INSERT INTO public.face_search ("faceId", embedding)
		SELECT n.id, t.embedding
		FROM final_asset_face as m
		inner JOIN public.face_search as t ON t."faceId" = m.id
		inner JOIN final_asset_face as n ON m.asset_cluster = n.asset_cluster and m.face_cluster = n.face_cluster
		where m.base_owner is true and n.base_owner is false
		ON CONFLICT ("faceId") DO NOTHING;
	END IF;
	RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_insert_linked_asset_face

create OR REPLACE trigger trigger_insert_linked_asset_face after insert
on linked.asset for each row
WHEN (pg_trigger_depth() = 1 and new.base_owner is true)
execute function linked.insert_linked_asset_face();

---- create new asset metadata

CREATE OR REPLACE FUNCTION linked.link_new_asset_exif()
RETURNS TRIGGER AS $$
BEGIN
	INSERT INTO public.asset_exif
	SELECT (jsonb_populate_record(NULL::public.asset_exif, to_jsonb(ae) || jsonb_build_object('assetId',la.id))).*
	from public.asset_exif as ae
	join linked.asset as la on la.asset_cluster = new.asset_cluster
	where ae."assetId" = new.id and la.base_owner is false
	ON CONFLICT ("assetId") DO NOTHING;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_link_new_asset_exif

create OR REPLACE trigger trigger_link_new_asset_exif after insert
on linked.asset for each row
WHEN (pg_trigger_depth() = 1 and new.base_owner is true)
execute function linked.link_new_asset_exif();

---- create new smart search

CREATE OR REPLACE FUNCTION linked.link_new_smart_search()
RETURNS TRIGGER AS $$
BEGIN
	INSERT INTO public.smart_search ("assetId",embedding)
	SELECT n.id, t.embedding
	FROM public.smart_search as t
	join linked.asset as n on n.asset_cluster = new.asset_cluster
	where t."assetId" = new.id and n.base_owner is false
	ON CONFLICT ("assetId") DO NOTHING;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_link_new_smart_search

create OR REPLACE trigger trigger_link_new_smart_search after insert
on linked.asset for each row
WHEN (pg_trigger_depth() = 1 and new.base_owner is true)
execute function linked.link_new_smart_search();

---- create new asset ocr

CREATE OR REPLACE FUNCTION linked.link_new_asset_ocr()
RETURNS TRIGGER AS $$
BEGIN
	WITH joined AS (SELECT
	    n.id as new_id,
		uuid_generate_v4() as generated_id,
	    to_jsonb(t) AS data
		FROM linked.asset m
		inner JOIN public.asset_ocr t ON t."assetId" = m.id
		inner JOIN linked.asset n ON m.asset_cluster = n.asset_cluster
		where m.base_owner is true and n.base_owner is false and m.id = new.id)
	INSERT INTO public.asset_ocr
	SELECT (jsonb_populate_record(NULL::public.asset_ocr, data || jsonb_build_object('assetId',
		to_jsonb(new_id), 'id', to_jsonb(generated_id)))).* FROM joined
	ON CONFLICT (id) DO NOTHING;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_link_new_asset_ocr

create OR REPLACE trigger trigger_link_new_asset_ocr after insert
on linked.asset for each row
WHEN (pg_trigger_depth() = 1 and new.base_owner is true)
execute function linked.link_new_asset_ocr();

---- create new ocr search

CREATE OR REPLACE FUNCTION linked.link_new_ocr_search()
RETURNS TRIGGER AS $$
BEGIN
	INSERT INTO public.ocr_search ("assetId","text")
	SELECT n.id, t."text"
	FROM public.ocr_search as t
	join linked.asset as n on n.asset_cluster = new.asset_cluster
	where t."assetId" = new.id and n.base_owner is false
	ON CONFLICT ("assetId") DO NOTHING;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

---- create trigger_link_new_ocr_search

create OR REPLACE trigger trigger_link_new_ocr_search after insert
on linked.asset for each row
WHEN (pg_trigger_depth() = 1 and new.base_owner is true)
execute function linked.link_new_ocr_search();

---- keep separate Immich cluster groups for linked users

CREATE OR REPLACE FUNCTION linked.check_cluster_group()
RETURNS TRIGGER AS $$
DECLARE
	old_cluster uuid;
	member_id uuid;
BEGIN
	IF TG_TABLE_NAME = 'cluster_group_request' THEN
		member_id := new."userId";
	ELSE
		old_cluster := old."clusterGroupId";
		IF TG_TABLE_NAME = 'user' THEN
			member_id := new.id;
		END IF;
	END IF;
	IF EXISTS (
		select 1 from linked.album as la
		join public."user" as u on u.id = la.owner_id
		where u.id = member_id or u."clusterGroupId" in (old_cluster,new."clusterGroupId")
	) THEN
		RAISE EXCEPTION 'Immich cluster groups must stay separate for linked asset users';
	END IF;
	RETURN NEW;
END;
$$ LANGUAGE plpgsql;

---- block cluster group invitations for linked users

create OR REPLACE trigger trigger_check_cluster_group before insert or update
on public.cluster_group_request for each row execute function linked.check_cluster_group();

---- block person group moves involving linked users

-- Immich 3.4.2 moves person groups before updating the user's membership.
create OR REPLACE trigger trigger_check_cluster_group before update of "clusterGroupId"
on public.person_group for each row
WHEN (old."clusterGroupId" is distinct from new."clusterGroupId")
execute function linked.check_cluster_group();

---- block cluster group membership changes involving linked users

create OR REPLACE trigger trigger_check_cluster_group before update of "clusterGroupId"
on public."user" for each row
WHEN (old."clusterGroupId" is distinct from new."clusterGroupId")
execute function linked.check_cluster_group();

COMMIT;
