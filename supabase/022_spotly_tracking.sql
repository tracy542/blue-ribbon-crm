-- Applied 12/24/2026 as migration "spotly_lead_tracking".
-- 1) Remembers where a lead came from (an ad, Facebook, Google ...) on the lead and on each event.
-- 2) Spotly only: someone already in the CRM who fills out a Spotly form now sends Tracy an email
--    (before, it was saved but nobody was told). Other sites work exactly as before.
alter table contacts add column if not exists came_from text;
alter table events   add column if not exists came_from text;
alter table events   add column if not exists source text;

create or replace function public.ingest_idx_event(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare cid uuid; co uuid; pond uuid; is_new boolean := false;
        em text := lower(nullif(trim(p->>'email'),''));
        z text := substring(coalesce(p->>'address','') from '([0-9]{5})(?:-[0-9]{4})?\s*$');
        cf text := nullif(left(trim(regexp_replace(coalesce(p->>'came_from',''), '[<>&]', '', 'g')), 120), '');
begin
  if em is null then return jsonb_build_object('ok', false, 'error', 'no email'); end if;
  if coalesce(p->>'kind','') not in ('viewed','saved_home','saved_search','showing_request','registered') then
    return jsonb_build_object('ok', false, 'error', 'bad kind'); end if;
  select id into co from companies where name = 'Blue Ribbon Realty';
  select id into cid from contacts where company_id = co and lower(email) = em;
  if cid is null then
    select p2.id into pond from ponds p2 join offices o on o.id = p2.office_id where o.name = 'Martinsburg';
    insert into contacts (company_id, pond_id, email, first_name, last_name, phone, source, idx_lead_id, zip, came_from)
    values (co, pond, em, p->>'first_name', p->>'last_name', p->>'phone', coalesce(p->>'source','Website'), p->>'idx_lead_id', z, cf)
    returning id into cid;
    is_new := true;
  end if;
  if is_new then perform route_new_lead(cid); end if;
  insert into events (contact_id, kind, mls_number, address, price_cents, occurred_at, source_event_id, source, came_from)
  values (cid, p->>'kind', p->>'mls_number', p->>'address',
          case when coalesce(p->>'price','') ~ '^[0-9]+$' then (p->>'price')::bigint * 100 end,
          coalesce((p->>'at')::timestamptz, now()), p->>'source_event_id', left(p->>'source', 60), cf)
  on conflict (source_event_id) do nothing;
  return jsonb_build_object('ok', true);
end $function$;

create or replace function public.lead_alert_on_event() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
declare c contacts; a agents; nm text; what text; place text; price text; body text; subj text; oid uuid; back boolean := false;
begin
  if coalesce((select value from app_settings where key = 'lead_alerts_enabled'), 'false') <> 'true' then return new; end if;
  select * into c from contacts where id = new.contact_id;

  -- Spotly form from someone already in the CRM: tell Tracy
  back := coalesce(new.source = 'Spotly' and new.kind in ('saved_search','showing_request') and c.created_at < now(), false);
  if back then
    select * into a from agents where agent_number = '1100511';
  else
    if c.owner_agent_id is null or c.assigned_at is null or c.assigned_at < now() - interval '10 minutes' then return new; end if;
    if exists (select 1 from email_outbox where kind = 'new_lead' and contact_id = c.id and agent_id = c.owner_agent_id) then return new; end if;
    select * into a from agents where id = c.owner_agent_id;
  end if;
  if a.email is null then return new; end if;

  nm    := coalesce(nullif(trim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,'')), ''), c.email);
  what  := case new.kind when 'saved_home' then 'saved' when 'showing_request' then 'asked to see' when 'saved_search' then 'wants'
                         when 'registered' then 'made' else 'looked at' end;
  place := case when new.kind = 'registered' then 'an account' else coalesce(nullif(trim(new.address), ''), 'a home on the site') end;
  price := case when new.price_cents is not null then ' — $' || to_char(new.price_cents / 100, 'FM999,999,999') else '' end;
  subj  := left(case when back then 'Spotly: ' else 'New lead: ' end || nm || ' — ' || what || ' ' || split_part(place, ',', 1), 200);
  body  := case when back
             then '<p>' || nm || ' is already in the CRM and just filled out a form on Spotly.</p><ul>'
             else '<p>' || nm || ' just signed up on ' || case when c.source = 'Spotly' then 'Spotly' else 'blueribbon.homes' end || ' and was assigned to you.</p><ul>' end
        || '<li>' || upper(left(what, 1)) || substr(what, 2) || ': ' || place || price || '</li>'
        || '<li>Email: ' || coalesce(c.email, '—') || '</li>'
        || '<li>Phone: ' || coalesce(nullif(c.phone, ''), '—') || '</li>'
        || case when new.came_from is not null then '<li>Came from: ' || new.came_from || '</li>' else '' end || '</ul>'
        || case when back then '' else '<p>Reach out today. If nobody makes contact within 48 hours, the lead goes back to the office pond.</p>' end
        || '<p><a href="https://blue-ribbon-crm.vercel.app/#/p/' || c.id || '">Open the lead</a></p>';

  insert into email_outbox (kind, to_email, to_name, subject, body, contact_id, agent_id, status)
  values ('new_lead', a.email, a.full_name, subj, body, c.id, a.id, 'queued') returning id into oid;
  perform lead_alert_send(oid);
  return new;
end $function$;
