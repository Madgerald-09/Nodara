begin;
set local search_path=extensions,public;
select plan(22);
select ok(not has_table_privilege('authenticated','public.event_revisions','INSERT'),'clients cannot directly create event revisions');
select ok(not has_table_privilege('authenticated','public.event_review_history','DELETE'),'clients cannot delete review history');
select ok(not has_function_privilege('anon','public.review_event_revision(uuid,text,text)','EXECUTE'),'anonymous users cannot execute revision review');

insert into auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
values
 ('b2400000-0000-4000-8000-000000000001','authenticated','authenticated','revision-owner@example.invalid','',now(),'{}','{"full_name":"Revision Owner"}',now(),now()),
 ('b2400000-0000-4000-8000-000000000002','authenticated','authenticated','revision-admin@example.invalid','',now(),'{}','{"full_name":"Revision Admin"}',now(),now());
insert into public.platform_admins(user_id) values ('b2400000-0000-4000-8000-000000000002');

set local role authenticated;
select set_config('request.jwt.claim.sub','b2400000-0000-4000-8000-000000000001',true);
select set_config('request.jwt.claims','{"sub":"b2400000-0000-4000-8000-000000000001","role":"authenticated"}',true);
insert into public.events(id,organizer_id,title,slug,description,category,location,country,start_date,end_date,status)
values ('b2410000-0000-4000-8000-000000000001','b2400000-0000-4000-8000-000000000001','Public version','public-version','Approved event description.','Technology','Lagos','Nigeria',now()+interval '10 days',now()+interval '10 days 2 hours','draft');
select public.submit_event_for_review('b2410000-0000-4000-8000-000000000001',false);
select throws_ok($$select public.get_admin_event_overview()$$,'42501','administrator access required','ordinary organisers cannot retrieve admin aggregates');
insert into public.events(id,organizer_id,title,slug,description,category,location,country,start_date,end_date,status)
values ('b2410000-0000-4000-8000-000000000002','b2400000-0000-4000-8000-000000000001','Pending booking guard','pending-booking-guard','Pending event.','Technology','Lagos','Nigeria',now()+interval '10 days',now()+interval '10 days 2 hours','draft');
select public.submit_event_for_review('b2410000-0000-4000-8000-000000000002',false);
insert into public.events(id,organizer_id,title,slug,description,category,location,country,start_date,end_date,status)
values ('b2410000-0000-4000-8000-000000000004','b2400000-0000-4000-8000-000000000001','Declined booking guard','declined-booking-guard','Declined event.','Technology','Lagos','Nigeria',now()+interval '10 days',now()+interval '10 days 2 hours','draft');
select public.submit_event_for_review('b2410000-0000-4000-8000-000000000004',false);
select is((select status from public.events where id='b2410000-0000-4000-8000-000000000001'),'draft','submission remains private');

reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','b2400000-0000-4000-8000-000000000002',true);
select set_config('request.jwt.claims','{"sub":"b2400000-0000-4000-8000-000000000002","role":"authenticated"}',true);
select public.review_event_submission('b2410000-0000-4000-8000-000000000001','approve',null);
select public.review_event_submission('b2410000-0000-4000-8000-000000000004','decline','Test decline');
select is((select review_status from public.events where id='b2410000-0000-4000-8000-000000000004'),'declined','declined event has a declined review status');
select is((select review_status from public.events where id='b2410000-0000-4000-8000-000000000001'),'approved','initial approval records approved state');

reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','b2400000-0000-4000-8000-000000000001',true);
select set_config('request.jwt.claims','{"sub":"b2400000-0000-4000-8000-000000000001","role":"authenticated"}',true);
select public.save_event_revision('b2410000-0000-4000-8000-000000000001',
  '{"title":"Revision one","short_description":"Updated summary","description":"Reviewed revision description.","category":"Technology","location":"Lagos","country":"Nigeria","start_date":"2030-01-10T10:00:00Z","end_date":"2030-01-10T12:00:00Z","price":0,"currency":"NGN","capacity":100,"cover_image":null,"source_url":null,"registration_url":null,"address":null,"venue":null}',true);
select is((select title from public.events where id='b2410000-0000-4000-8000-000000000001'),'Public version','unreviewed revision does not replace public content');
select is((select status from public.events where id='b2410000-0000-4000-8000-000000000001'),'published','public event remains published during revision review');
select is((select count(*)::integer from public.event_revisions where event_id='b2410000-0000-4000-8000-000000000001' and status='pending_review'),1,'revision enters its own review queue');
select throws_ok($$update public.events set title='Unreviewed direct update' where id='b2410000-0000-4000-8000-000000000001'$$,'42501',null,'organiser cannot alter approved public fields directly');

reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','b2400000-0000-4000-8000-000000000002',true);
select set_config('request.jwt.claims','{"sub":"b2400000-0000-4000-8000-000000000002","role":"authenticated"}',true);
select public.review_event_revision((select id from public.event_revisions where event_id='b2410000-0000-4000-8000-000000000001' and status='pending_review'),'decline','Please correct the venue details');
select is((select title from public.events where id='b2410000-0000-4000-8000-000000000001'),'Public version','declined revision preserves approved version');

reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','b2400000-0000-4000-8000-000000000001',true);
select set_config('request.jwt.claims','{"sub":"b2400000-0000-4000-8000-000000000001","role":"authenticated"}',true);
select public.save_event_revision('b2410000-0000-4000-8000-000000000001',
  '{"title":"Revision two","short_description":"Corrected summary","description":"Corrected reviewed revision.","category":"Technology","location":"Lagos","country":"Nigeria","start_date":"2030-01-10T10:00:00Z","end_date":"2030-01-10T12:00:00Z","price":0,"currency":"NGN","capacity":100,"cover_image":null,"source_url":null,"registration_url":null,"address":null,"venue":"Updated venue"}',true);
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','b2400000-0000-4000-8000-000000000002',true);
select set_config('request.jwt.claims','{"sub":"b2400000-0000-4000-8000-000000000002","role":"authenticated"}',true);
select public.review_event_revision((select id from public.event_revisions where event_id='b2410000-0000-4000-8000-000000000001' and status='pending_review'),'approve',null);
select is((select title from public.events where id='b2410000-0000-4000-8000-000000000001'),'Revision two','approval atomically publishes reviewed revision');
select is((select count(*)::integer from public.event_review_history where revision_id is not null and event_id='b2410000-0000-4000-8000-000000000001'),4,'revision submit and decisions are audit-linked');

reset role;
set local role anon;
select set_config('request.jwt.claim.sub','',true);
select set_config('request.jwt.claims','{"role":"anon"}',true);
select ok((select count(*)>0 from public.get_event_ticket_types('b2410000-0000-4000-8000-000000000001')),'approved event inventory remains available');
select is((select count(*)::integer from public.get_event_ticket_types('b2410000-0000-4000-8000-000000000002')),0,'pending event inventory is hidden');
select is((select count(*)::integer from public.get_event_ticket_types('b2410000-0000-4000-8000-000000000004')),0,'declined event inventory is hidden');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','b2400000-0000-4000-8000-000000000001',true);
select set_config('request.jwt.claims','{"sub":"b2400000-0000-4000-8000-000000000001","role":"authenticated"}',true);
select throws_ok($$select public.create_booking('b2410000-0000-4000-8000-000000000002',jsonb_build_array(jsonb_build_object('ticket_type_id',(select id::text from public.ticket_types where event_id='b2410000-0000-4000-8000-000000000002' limit 1),'quantity',1)))$$,'P0001','Event is not available for booking','pending event cannot be booked');
select throws_ok($$select public.create_booking('b2410000-0000-4000-8000-000000000004',jsonb_build_array(jsonb_build_object('ticket_type_id',(select id::text from public.ticket_types where event_id='b2410000-0000-4000-8000-000000000004' limit 1),'quantity',1)))$$,'P0001','Event is not available for booking','declined event cannot be booked');
reset role;
select pg_catalog.set_config('nodara.event_review_rpc','on',true);
insert into public.events(id,organizer_id,title,slug,description,category,location,country,start_date,end_date,status,review_status)
values ('b2410000-0000-4000-8000-000000000003','b2400000-0000-4000-8000-000000000001','Legacy public event','legacy-public-event','Legacy event.','Technology','Lagos','Nigeria',now()+interval '10 days',now()+interval '10 days 2 hours','published',null);
select pg_catalog.set_config('nodara.event_review_rpc','off',true);
set local role authenticated;
select set_config('request.jwt.claim.sub','b2400000-0000-4000-8000-000000000001',true);
select set_config('request.jwt.claims','{"sub":"b2400000-0000-4000-8000-000000000001","role":"authenticated"}',true);
select throws_ok($$update public.events set title='Legacy unreviewed edit' where id='b2410000-0000-4000-8000-000000000003'$$,'42501','save approved event changes as a revision for administrator review','legacy public content cannot be changed without review');
reset role;
set local role anon;
select set_config('request.jwt.claim.sub','',true);
select set_config('request.jwt.claims','{"role":"anon"}',true);
select ok((select count(*)>0 from public.get_event_ticket_types('b2410000-0000-4000-8000-000000000003')),'published legacy event remains bookable');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','b2400000-0000-4000-8000-000000000002',true);
select set_config('request.jwt.claims','{"sub":"b2400000-0000-4000-8000-000000000002","role":"authenticated"}',true);
select public.review_event_submission('b2410000-0000-4000-8000-000000000001','unpublish','Test unpublish');
reset role;
set local role anon;
select set_config('request.jwt.claim.sub','',true);
select set_config('request.jwt.claims','{"role":"anon"}',true);
select is((select count(*)::integer from public.get_event_ticket_types('b2410000-0000-4000-8000-000000000001')),0,'unpublished event inventory is hidden');
reset role;
select * from finish();
rollback;
