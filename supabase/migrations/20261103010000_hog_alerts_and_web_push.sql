-- Durable hog detection, automatic HD requests, and standards-based Web Push.

alter table deerid.gate1b_predictions
  add column hog_present text not null default 'unknown'
    check (hog_present in ('yes','no','unknown'));

create table deerid.hog_alert_policy (
  singleton boolean primary key default true check (singleton),
  enabled_at timestamptz not null default now()
);
insert into deerid.hog_alert_policy(singleton) values(true) on conflict(singleton) do nothing;
alter table deerid.hog_alert_policy enable row level security;
grant select on deerid.hog_alert_policy to service_role;
revoke insert, update, delete, truncate on deerid.hog_alert_policy from service_role;

create table deerid.hog_alerts (
  id bigint generated always as identity primary key,
  prediction_id bigint not null references deerid.gate1b_predictions(id) on delete restrict,
  media_id uuid not null references deerid.media(id) on delete restrict,
  camera_id uuid references deerid.cameras(id) on delete restrict,
  captured_at timestamptz not null,
  camera_name text,
  location_name text,
  push_eligible boolean not null default false,
  created_at timestamptz not null default now(),
  unique (prediction_id),
  unique (media_id)
);
create index hog_alerts_created_idx on deerid.hog_alerts(created_at desc,id desc);
alter table deerid.hog_alerts enable row level security;
grant select, insert on deerid.hog_alerts to service_role;
grant usage, select on sequence deerid.hog_alerts_id_seq to service_role;
revoke update, delete, truncate on deerid.hog_alerts from service_role;
create trigger hog_alerts_append_only before update or delete on deerid.hog_alerts
for each row execute function deerid.reject_gate1b_mutation();

create table deerid.web_push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  endpoint text not null unique check(length(endpoint) between 20 and 2048 and endpoint like 'https://%'),
  p256dh text not null check(length(p256dh) between 40 and 256),
  auth text not null check(length(auth) between 8 and 128),
  user_agent text check(user_agent is null or length(user_agent)<=300),
  active boolean not null default true,
  subscribed_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table deerid.web_push_subscriptions enable row level security;
grant select, insert, update on deerid.web_push_subscriptions to service_role;
revoke delete, truncate on deerid.web_push_subscriptions from service_role;

create table deerid.hog_alert_deliveries (
  id bigint generated always as identity primary key,
  hog_alert_id bigint not null references deerid.hog_alerts(id) on delete restrict,
  subscription_id uuid not null references deerid.web_push_subscriptions(id) on delete restrict,
  status text not null default 'pending' check(status in ('pending','sending','sent','failed','permanent_failure')),
  attempt_count integer not null default 0 check(attempt_count between 0 and 20),
  claim_token uuid,
  leased_until timestamptz,
  last_error text check(last_error is null or length(last_error)<=120),
  sent_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (hog_alert_id, subscription_id)
);
create index hog_alert_deliveries_pending_idx on deerid.hog_alert_deliveries(status,leased_until,created_at);
alter table deerid.hog_alert_deliveries enable row level security;
grant select, insert, update on deerid.hog_alert_deliveries to service_role;
grant usage, select on sequence deerid.hog_alert_deliveries_id_seq to service_role;
revoke delete, truncate on deerid.hog_alert_deliveries from service_role;

create or replace function public.deerid_record_gate1b_batch(
  p_model_name text,p_model_version text,p_results jsonb
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public,deerid,pg_temp as $$
declare item jsonb; inserted_count integer:=0;
begin
 if p_model_name is null or length(p_model_name) not between 1 and 120
  or p_model_version is null or length(p_model_version) not between 1 and 160
  or jsonb_typeof(p_results)<>'array' or jsonb_array_length(p_results)>60 then raise exception 'invalid Gate 1B batch'; end if;
 for item in select value from jsonb_array_elements(p_results) loop
  if item->>'hog_present' not in ('yes','no','unknown') then raise exception 'invalid hog evidence'; end if;
  if (item->>'triage_class')='female_candidate' and (
   item->>'species_label' not in ('whitetail','axis') or item->>'visible_antler'<>'no'
   or item->>'probable_male'<>'no' or item->>'head_visibility'<>'full'
   or coalesce((item->>'all_animals_assessed')::boolean,false) is not true
  ) then raise exception 'unsafe female candidate'; end if;
  insert into deerid.gate1b_predictions(
   media_id,gate1_assessment_id,event_key,model_name,model_version,species_label,
   visible_antler,probable_male,head_visibility,lighting,animal_count,mixed_group,
   all_animals_assessed,hog_present,triage_class,hd_recommended,model_failure,reason,raw_output
  ) values(
   (item->>'media_id')::uuid,(item->>'gate1_assessment_id')::bigint,item->>'event_key',p_model_name,p_model_version,
   item->>'species_label',item->>'visible_antler',item->>'probable_male',item->>'head_visibility',item->>'lighting',
   (item->>'animal_count')::integer,(item->>'mixed_group')::boolean,(item->>'all_animals_assessed')::boolean,
   item->>'hog_present',item->>'triage_class',coalesce((item->>'hd_recommended')::boolean,false),
   coalesce((item->>'model_failure')::boolean,false),item->>'reason',coalesce(item->'raw_output','{}'::jsonb)
  ) on conflict(gate1_assessment_id,model_name,model_version) do nothing;
  if found then inserted_count:=inserted_count+1; end if;
 end loop;
 return jsonb_build_object('ok',true,'inserted',inserted_count);
end $$;
revoke all on function public.deerid_record_gate1b_batch(text,text,jsonb) from public,anon,authenticated;
grant execute on function public.deerid_record_gate1b_batch(text,text,jsonb) to service_role;

create or replace function deerid.assign_gate1b_hd_priority()
returns trigger language plpgsql set search_path=pg_catalog,deerid,pg_temp as $$
declare prediction deerid.gate1b_predictions%rowtype;
begin
 select gp.* into prediction from deerid.gate1b_predictions gp
 cross join deerid.gate1b_policy policy
 where gp.media_id=new.media_id and policy.singleton
  and gp.model_name=policy.model_name and gp.model_version=policy.model_version
 order by gp.created_at desc,gp.id desc limit 1;
 if prediction.hog_present='yes' then new.priority:=100;new.priority_reason:='gate1b_automatic_hog';
 elsif prediction.triage_class='likely_male' then new.priority:=100;new.priority_reason:='gate1b_likely_male';
 elsif prediction.triage_class='female_candidate' then new.priority:=10;new.priority_reason:='gate1b_female_candidate';
 else new.priority:=50;new.priority_reason:='gate1b_uncertain_or_pending'; end if;
 return new;
end $$;
revoke all on function deerid.assign_gate1b_hd_priority() from public,anon,authenticated;

create or replace function deerid.apply_gate1b_automation_prediction(p_prediction_id bigint)
returns void language plpgsql security definer set search_path=pg_catalog,public,deerid,pg_temp as $$
declare pol deerid.gate1b_policy%rowtype;prediction deerid.gate1b_predictions%rowtype;chosen_action text;media_row deerid.media%rowtype;camera_row deerid.cameras%rowtype;enabled_at timestamptz;
begin
 select * into prediction from deerid.gate1b_predictions where id=p_prediction_id;
 if prediction.id is null then return;end if;
 select * into pol from deerid.gate1b_policy where singleton for update;
 if pol.operating_mode<>'model_operational' or prediction.model_name<>pol.model_name or prediction.model_version<>pol.model_version then return;end if;
 if prediction.hog_present='yes' then
  chosen_action:='auto_request_hd';
  select * into media_row from deerid.media where id=prediction.media_id;
  select * into camera_row from deerid.cameras where id=media_row.camera_id;
  select h.enabled_at into enabled_at from deerid.hog_alert_policy h where h.singleton;
  insert into deerid.hog_alerts(prediction_id,media_id,camera_id,captured_at,camera_name,location_name,push_eligible)
  values(prediction.id,prediction.media_id,media_row.camera_id,media_row.captured_at,camera_row.name,camera_row.location_name,media_row.ingested_at>=enabled_at)
  on conflict(media_id) do nothing;
  insert into deerid.hd_requests(media_id,gate1_assessment_id,priority,priority_reason)
  values(prediction.media_id,prediction.gate1_assessment_id,100,'gate1b_automatic_hog') on conflict(media_id) do nothing;
 elsif prediction.triage_class='likely_male' and pol.automatic_hd_enabled then
  chosen_action:='auto_request_hd';
  insert into deerid.hd_requests(media_id,gate1_assessment_id,priority,priority_reason)
  values(prediction.media_id,prediction.gate1_assessment_id,100,'gate1b_automatic_likely_male') on conflict(media_id) do nothing;
 elsif prediction.triage_class='female_candidate' and pol.suppression_enabled=true then chosen_action:='auto_suppress_female';
 else return;end if;
 insert into deerid.gate1b_automation_events(prediction_id,media_id,gate1_assessment_id,action,policy_version,model_name,model_version)
 values(prediction.id,prediction.media_id,prediction.gate1_assessment_id,chosen_action,pol.policy_version,prediction.model_name,prediction.model_version)
 on conflict(prediction_id) do nothing;
 insert into deerid.gate1_review_state(gate1_assessment_id,version,resolved,pending_hd,updated_at)
 values(prediction.gate1_assessment_id,1,true,chosen_action='auto_request_hd',now())
 on conflict(gate1_assessment_id) do update set version=deerid.gate1_review_state.version+1,resolved=true,
 pending_hd=chosen_action='auto_request_hd',updated_at=now() where not deerid.gate1_review_state.resolved;
end $$;
revoke all on function deerid.apply_gate1b_automation_prediction(bigint) from public,anon,authenticated;

create or replace function public.deerid_complete_hd_request(p_request_token uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,deerid,pg_temp as $$
declare request_row deerid.hd_requests%rowtype;decision_id bigint;advanced_id bigint;
begin
 select * into request_row from deerid.hd_requests where request_token=p_request_token and status='requesting' for update;
 if request_row.id is null then raise exception 'stale HD request token';end if;
 if request_row.review_version is null and request_row.priority_reason in
  ('gate1b_likely_male','gate1b_automatic_likely_male','gate1b_audit_correction','gate1b_automatic_hog') then decision_id:=request_row.requested_by_decision_id;
 elsif request_row.requested_by_decision_id is null then
  update deerid.gate1_review_state set pending_hd=false,resolved=true,version=version+1,updated_at=now()
  where gate1_assessment_id=request_row.gate1_assessment_id and version=request_row.review_version and not resolved and pending_hd returning gate1_assessment_id into advanced_id;
  if advanced_id is null then raise exception 'stale HD review capability';end if;
  insert into deerid.review_decisions(media_id,gate1_assessment_id,review_version,action,note)
  values(request_row.media_id,request_row.gate1_assessment_id,request_row.review_version,'request_hd',request_row.pending_note) returning id into decision_id;
 else decision_id:=request_row.requested_by_decision_id;end if;
 update deerid.hd_requests set status='submitted',requested_by_decision_id=decision_id,attempts=attempts+1,submitted_at=now(),updated_at=now(),request_token=null,request_started_at=null,last_error=null where id=request_row.id;
 return jsonb_build_object('ok',true,'status','submitted','request_id',request_row.id);
end $$;
revoke all on function public.deerid_complete_hd_request(uuid) from public,anon,authenticated;
grant execute on function public.deerid_complete_hd_request(uuid) to service_role;

create or replace function public.deerid_hog_alerts(p_limit integer default 30)
returns jsonb language sql stable security definer set search_path=pg_catalog,public,deerid,pg_temp as $$
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',a.id,'media_id',a.media_id,'captured_at',a.captured_at,'camera_name',a.camera_name,
  'location_name',a.location_name,'created_at',a.created_at,'hd_request_status',coalesce(h.status,'queued')
 ) order by a.created_at desc,a.id desc),'[]'::jsonb)
 from (select * from deerid.hog_alerts order by created_at desc,id desc limit greatest(1,least(coalesce(p_limit,30),60))) a
 left join deerid.hd_requests h on h.media_id=a.media_id;
$$;
revoke all on function public.deerid_hog_alerts(integer) from public,anon,authenticated;
grant execute on function public.deerid_hog_alerts(integer) to service_role;

create or replace function public.deerid_upsert_web_push_subscription(p_endpoint text,p_p256dh text,p_auth text,p_user_agent text default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,deerid,pg_temp as $$
declare subscription_id uuid;
begin
 if p_endpoint not like 'https://%' or length(p_endpoint) not between 20 and 2048 or length(p_p256dh) not between 40 and 256 or length(p_auth) not between 8 and 128 or length(coalesce(p_user_agent,''))>300 then raise exception 'invalid push subscription';end if;
 insert into deerid.web_push_subscriptions(endpoint,p256dh,auth,user_agent)
 values(p_endpoint,p_p256dh,p_auth,nullif(left(coalesce(p_user_agent,''),300),''))
 on conflict(endpoint) do update set p256dh=excluded.p256dh,auth=excluded.auth,user_agent=excluded.user_agent,active=true,updated_at=now()
 returning id into subscription_id;
 return jsonb_build_object('ok',true,'subscription_id',subscription_id);
end $$;
revoke all on function public.deerid_upsert_web_push_subscription(text,text,text,text) from public,anon,authenticated;
grant execute on function public.deerid_upsert_web_push_subscription(text,text,text,text) to service_role;

create or replace function public.deerid_disable_web_push_subscription(p_endpoint text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,deerid,pg_temp as $$
begin
 update deerid.web_push_subscriptions set active=false,updated_at=now() where endpoint=p_endpoint;
 return jsonb_build_object('ok',true,'disabled',found);
end $$;
revoke all on function public.deerid_disable_web_push_subscription(text) from public,anon,authenticated;
grant execute on function public.deerid_disable_web_push_subscription(text) to service_role;

create or replace function public.deerid_claim_hog_push_batch(p_limit integer default 20)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,deerid,pg_temp as $$
declare token uuid:=gen_random_uuid();items jsonb;
begin
 insert into deerid.hog_alert_deliveries(hog_alert_id,subscription_id)
 select a.id,s.id from deerid.hog_alerts a cross join deerid.web_push_subscriptions s
 where a.push_eligible and s.active and s.subscribed_at<=a.created_at
  and not exists(select 1 from deerid.hog_alert_deliveries d where d.hog_alert_id=a.id and d.subscription_id=s.id)
 on conflict(hog_alert_id,subscription_id) do nothing;
 with chosen as (
  select d.id from deerid.hog_alert_deliveries d
  where (d.status in ('pending','failed') or (d.status='sending' and d.leased_until<now())) and d.attempt_count<5
  order by d.created_at,d.id for update skip locked limit greatest(1,least(coalesce(p_limit,20),50))
 ), leased as (
  update deerid.hog_alert_deliveries d set status='sending',claim_token=token,leased_until=now()+interval '5 minutes',attempt_count=attempt_count+1,updated_at=now()
  from chosen where d.id=chosen.id returning d.*
 )
 select coalesce(jsonb_agg(jsonb_build_object('delivery_id',l.id,'endpoint',s.endpoint,'p256dh',s.p256dh,'auth',s.auth,
  'alert_id',a.id,'captured_at',a.captured_at,'camera_name',a.camera_name,'location_name',a.location_name) order by l.id),'[]'::jsonb)
 into items from leased l join deerid.web_push_subscriptions s on s.id=l.subscription_id join deerid.hog_alerts a on a.id=l.hog_alert_id;
 return jsonb_build_object('ok',true,'empty',jsonb_array_length(items)=0,'claim_token',token,'items',items);
end $$;
revoke all on function public.deerid_claim_hog_push_batch(integer) from public,anon,authenticated;
grant execute on function public.deerid_claim_hog_push_batch(integer) to service_role;

create or replace function public.deerid_complete_hog_push_delivery(p_claim_token uuid,p_delivery_id bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,deerid,pg_temp as $$
begin
 update deerid.hog_alert_deliveries set status='sent',sent_at=now(),claim_token=null,leased_until=null,last_error=null,updated_at=now()
 where id=p_delivery_id and claim_token=p_claim_token and status='sending';
 if not found then raise exception 'stale push delivery claim';end if;return jsonb_build_object('ok',true);
end $$;
create or replace function public.deerid_fail_hog_push_delivery(p_claim_token uuid,p_delivery_id bigint,p_error text,p_permanent boolean default false)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public,deerid,pg_temp as $$
begin
 update deerid.hog_alert_deliveries set status=case when p_permanent then 'permanent_failure' else 'failed' end,claim_token=null,leased_until=null,last_error=left(coalesce(p_error,'failed'),120),updated_at=now()
 where id=p_delivery_id and claim_token=p_claim_token and status='sending';
 if not found then raise exception 'stale push delivery claim';end if;return jsonb_build_object('ok',true);
end $$;
revoke all on function public.deerid_complete_hog_push_delivery(uuid,bigint) from public,anon,authenticated;
revoke all on function public.deerid_fail_hog_push_delivery(uuid,bigint,text,boolean) from public,anon,authenticated;
grant execute on function public.deerid_complete_hog_push_delivery(uuid,bigint) to service_role;
grant execute on function public.deerid_fail_hog_push_delivery(uuid,bigint,text,boolean) to service_role;

update deerid.gate1b_policy set model_name='OpenAI-GPT-4o-mini-Vision',
 model_version='gpt-4o-mini-2024-07-18@prompt-2026-11-03.1',automatic_hd_enabled=true,
 operating_mode='model_operational',policy_version='gate1b-hog-alerts-2026-11-03.1',updated_at=now() where singleton;
