begin;
create extension if not exists pgtap with schema extensions;
set local search_path=extensions,public;
select plan(42);

select ok(has_function_privilege('authenticated','public.is_platform_admin()','EXECUTE'),'authenticated sessions can check the server-side admin allowlist');
select ok(not has_function_privilege('anon','public.is_platform_admin()','EXECUTE'),'anonymous sessions cannot inspect the admin allowlist');
select ok((select relrowsecurity from pg_class where oid='public.platform_admins'::regclass),'admin allowlist has RLS enabled');
select ok((select relrowsecurity from pg_class where oid='public.event_review_history'::regclass),'review history has RLS enabled');
select ok((select prosecdef from pg_proc where oid='public.is_platform_admin()'::regprocedure),'admin check is SECURITY DEFINER');
select ok((select proconfig @> array['search_path=""'] from pg_proc where oid='public.is_platform_admin()'::regprocedure),'admin check has an empty search_path');
select ok((select prosecdef from pg_proc where oid='public.submit_event_for_review(uuid,boolean)'::regprocedure),'submission RPC is SECURITY DEFINER');
select ok((select prosecdef from pg_proc where oid='public.review_event_submission(uuid,text,text)'::regprocedure),'review RPC is SECURITY DEFINER');
select ok(not has_function_privilege('anon','public.submit_event_for_review(uuid,boolean)','EXECUTE'),'anon cannot submit events');
select ok(not has_function_privilege('anon','public.review_event_submission(uuid,text,text)','EXECUTE'),'anon cannot review events');
select ok(not has_table_privilege('authenticated','public.platform_admins','INSERT'),'authenticated users cannot grant admin access');
select ok(not has_table_privilege('authenticated','public.event_review_history','UPDATE'),'organisers cannot modify audit history');
select ok(not has_table_privilege('anon','public.event_review_history','SELECT'),'anonymous users cannot read audit history');
select ok(has_column_privilege('authenticated','public.events','source_url','UPDATE'),'organisers retain source URL editing permission');
select ok(has_column_privilege('authenticated','public.events','registration_url','UPDATE'),'organisers retain registration URL editing permission');
select ok(not has_column_privilege('authenticated','public.events','review_status','UPDATE'),'organisers cannot modify review status directly');

insert into auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
values
 ('b2300000-0000-4000-8000-000000000001','authenticated','authenticated','approval-owner@example.invalid','',now(),'{}','{"full_name":"Event Organiser"}',now(),now()),
 ('b2300000-0000-4000-8000-000000000002','authenticated','authenticated','approval-admin@example.invalid','',now(),'{}','{"full_name":"Platform Admin"}',now(),now());
insert into public.platform_admins(user_id) values ('b2300000-0000-4000-8000-000000000002');
select is((select count(*)::integer from public.profiles where id in ('b2300000-0000-4000-8000-000000000001','b2300000-0000-4000-8000-000000000002')),2,'auth signup trigger creates the test profiles');

set local role authenticated;
select set_config('request.jwt.claim.sub','b2300000-0000-4000-8000-000000000001',true);
select set_config('request.jwt.claims','{"sub":"b2300000-0000-4000-8000-000000000001","role":"authenticated"}',true);
insert into public.events(id,organizer_id,title,slug,description,category,location,country,start_date,status)
values ('b2310000-0000-4000-8000-000000000001','b2300000-0000-4000-8000-000000000001','Approval test event','approval-test-event','A test event for review.','Technology','Lagos','Nigeria',now()+interval '10 days','published');
select is((select status from public.events where id='b2310000-0000-4000-8000-000000000001'),'draft','organiser cannot publish directly on insert');
select is_null((select review_status from public.events where id='b2310000-0000-4000-8000-000000000001'),'organiser cannot assign review status on insert');
select throws_ok($$select public.submit_event_for_review('b2310000-0000-4000-8000-000000000001',null)$$,'22023','resubmission flag is required','null resubmission flag is rejected');
select public.submit_event_for_review('b2310000-0000-4000-8000-000000000001',false);
select is((select review_status from public.events where id='b2310000-0000-4000-8000-000000000001'),'pending_review','organiser submission enters the review queue');
select is((select status from public.events where id='b2310000-0000-4000-8000-000000000001'),'draft','submitted event remains unpublished');
select throws_ok($$update public.events set status='published' where id='b2310000-0000-4000-8000-000000000001'$$,'42501','submit for administrator review before publishing','organiser cannot publish an existing event directly');
select throws_ok($$select public.submit_event_for_review('b2310000-0000-4000-8000-000000000001',false)$$,'23505','event is already awaiting review','duplicate submission is rejected');
select throws_ok($$select public.review_event_submission('b2310000-0000-4000-8000-000000000001','approve',null)$$,'42501','administrator access required','organiser cannot approve submissions');
insert into public.events(id,organizer_id,title,slug,description,category,location,country,start_date,status)
values ('b2310000-0000-4000-8000-000000000004','b2300000-0000-4000-8000-000000000001','Cancelled pending event','cancelled-pending-event','Cancelled before review.','Technology','Lagos','Nigeria',now()+interval '10 days','draft');
select public.submit_event_for_review('b2310000-0000-4000-8000-000000000004',false);
update public.events set status='cancelled' where id='b2310000-0000-4000-8000-000000000004';
select is((select status from public.events where id='b2310000-0000-4000-8000-000000000004'),'cancelled','organiser can cancel a pending submission');
reset role;

set local role anon;
select set_config('request.jwt.claim.sub','',true);
select set_config('request.jwt.claims','{"role":"anon"}',true);
select is((select count(*)::integer from public.events where id='b2310000-0000-4000-8000-000000000001'),0,'pending event is not publicly readable');
reset role;

set local role authenticated;
select set_config('request.jwt.claim.sub','b2300000-0000-4000-8000-000000000002',true);
select set_config('request.jwt.claims','{"sub":"b2300000-0000-4000-8000-000000000002","role":"authenticated"}',true);
select ok(public.is_platform_admin(),'explicitly allowlisted account is recognised as admin');
insert into public.events(id,organizer_id,title,slug,description,category,location,country,start_date,status)
values ('b2310000-0000-4000-8000-000000000002','b2300000-0000-4000-8000-000000000002','Admin own event','admin-own-event','A test event for self-review protection.','Technology','Lagos','Nigeria',now()+interval '10 days','draft');
select public.submit_event_for_review('b2310000-0000-4000-8000-000000000002',false);
select throws_ok($$select public.review_event_submission('b2310000-0000-4000-8000-000000000002','approve',null)$$,'42501','administrators cannot review their own event','administrator cannot approve their own event');
select throws_ok($$update public.events set review_status='approved' where id='b2310000-0000-4000-8000-000000000002'$$,'42501',null,'even an admin cannot modify review fields directly');
select throws_ok($$select public.review_event_submission('b2310000-0000-4000-8000-000000000001',null,null)$$,'22023','invalid review decision','null review decision is rejected');
select throws_ok($$select public.review_event_submission('b2310000-0000-4000-8000-000000000004','approve',null)$$,'22023','cancelled or completed events cannot be approved','cancelled pending event cannot be republished by approval');
select public.review_event_submission('b2310000-0000-4000-8000-000000000001','approve',null);
select is((select review_status from public.events where id='b2310000-0000-4000-8000-000000000001'),'approved','administrator approval updates review status');
select is((select status from public.events where id='b2310000-0000-4000-8000-000000000001'),'published','approval publishes atomically');
reset role;

set local role anon;
select set_config('request.jwt.claim.sub','',true);
select set_config('request.jwt.claims','{"role":"anon"}',true);
select is((select count(*)::integer from public.events where id='b2310000-0000-4000-8000-000000000001'),1,'approved event is publicly readable');
reset role;

set local role authenticated;
select set_config('request.jwt.claim.sub','b2300000-0000-4000-8000-000000000002',true);
select set_config('request.jwt.claims','{"sub":"b2300000-0000-4000-8000-000000000002","role":"authenticated"}',true);
insert into public.events(id,organizer_id,title,slug,description,category,location,country,start_date,status)
values ('b2310000-0000-4000-8000-000000000003','b2300000-0000-4000-8000-000000000002','Decline test event','decline-test-event','A test event for decline.','Technology','Lagos','Nigeria',now()+interval '10 days','draft');
select public.submit_event_for_review('b2310000-0000-4000-8000-000000000003',false);
select throws_ok($$select public.review_event_submission('b2310000-0000-4000-8000-000000000003','decline',null)$$,'22023','reason required','decline requires a reason');
select throws_ok($$select public.review_event_submission('b2310000-0000-4000-8000-000000000003','decline',repeat('x',2001))$$,'22023','reason is too long','review reason length is bounded server-side');
select public.review_event_submission('b2310000-0000-4000-8000-000000000003','decline','Missing venue confirmation');
select is((select review_status from public.events where id='b2310000-0000-4000-8000-000000000003'),'declined','decline status is persisted');
select is((select status from public.events where id='b2310000-0000-4000-8000-000000000003'),'draft','declined event remains unpublished');
reset role;
set local role anon;
select set_config('request.jwt.claim.sub','',true);
select set_config('request.jwt.claims','{"role":"anon"}',true);
select is((select count(*)::integer from public.events where id='b2310000-0000-4000-8000-000000000003'),0,'declined event is not publicly readable');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','b2300000-0000-4000-8000-000000000001',true);
select set_config('request.jwt.claims','{"sub":"b2300000-0000-4000-8000-000000000001","role":"authenticated"}',true);
select public.submit_event_for_review('b2310000-0000-4000-8000-000000000003',true);
select is((select review_status from public.events where id='b2310000-0000-4000-8000-000000000003'),'pending_review','declined event can be explicitly resubmitted');
select is((select count(*)::integer from public.event_review_history where event_id='b2310000-0000-4000-8000-000000000003'),3,'submission, decline and resubmission are audited');

reset role;
select * from finish();
rollback;
