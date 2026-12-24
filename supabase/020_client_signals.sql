-- ============================================================
-- 020 — "Please call Bill" alerts for past clients (Tracy GOAT 12/24/2026)
--   A signal comes in (Zillow "Likely to List", later others) ->
--     1) dated note on the client's card
--     2) "Call ..." reminder, which puts them on Call this week
--     3) email to the agent from Tracy's Outlook (existing Make bot LEAD-001, retries 3 times)
--   One alert per client every 30 days. No call logged in 48 hours -> one email to Tracy.
--   TEST MODE: while app_settings.signal_mode = 'test', every message goes to Tracy, never to an agent.
--   Texts: the words are saved but NOT sent (GHL numbers are not carrier-registered, error 30034).
--   Voicemail: not built yet (needs Tracy's recording).
-- private.settings needs: signal_secret (made below, never in the repo)
-- ============================================================
insert into app_settings (key, value) values ('signal_mode', 'test') on conflict (key) do nothing;
insert into private.settings (key, value)
  values ('signal_secret', encode(extensions.gen_random_bytes(24), 'hex')) on conflict (key) do nothing;

create table if not exists client_signals (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  source text not null, kind text not null, ext_id text,
  contact_id uuid references contacts(id) on delete cascade,
  agent_id uuid references agents(id) on delete set null,
  result text not null,              -- alerted / quiet_30_days / do_not_contact / no_match
  text_body text,                    -- the text we would send once texting works
  raw jsonb,
  followup_at timestamptz,
  unique (source, ext_id)
);
create index if not exists client_signals_contact on client_signals (contact_id, created_at desc);
alter table client_signals enable row level security;
drop policy if exists signals_boss on client_signals;
create policy signals_boss on client_signals for select to authenticated using (is_boss());
revoke all on client_signals from anon, authenticated;
grant select on client_signals to authenticated;

alter table email_outbox drop constraint if exists email_outbox_kind_check;
alter table email_outbox add constraint email_outbox_kind_check
  check (kind in ('morning','plan','new_lead','signal','signal_followup'));

create or replace function private.esc(t text) returns text language sql immutable as $$
  select replace(replace(replace(coalesce(t,''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;') $$;

create or replace function client_signal_in(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, private as $$
declare c contacts; d deals; a agents; boss agents; sid uuid; oid uuid;
  src text := left(coalesce(nullif(trim(p->>'source'),''),'zillow'),40);
  knd text := p->>'kind'; ext text := nullif(left(p->>'ext_id',200),'');
  em text := lower(trim(coalesce(p->>'email',''))); ph text := right(regexp_replace(coalesce(p->>'phone',''),'\D','','g'),10);
  fub bigint := case when p->>'fub_person_id' ~ '^\d{1,18}$' then (p->>'fub_person_id')::bigint end;
  nm text; fst text; place text; what text; past text; body text; res text; txt text; test boolean; send_to text;
begin
  if coalesce(p->>'secret','') = '' or p->>'secret' is distinct from private.setting('signal_secret') then
    return jsonb_build_object('ok', false, 'error', 'not allowed'); end if;
  if knd is null or knd not in ('likely_to_list','active','active_likely') then return jsonb_build_object('ok', false, 'error', 'bad kind'); end if;
  if ext is not null and exists (select 1 from client_signals where source = src and ext_id = ext) then
    return jsonb_build_object('ok', true, 'result', 'already_seen'); end if;
  select * into boss from agents where lower(email) = 'tracy@blueribbonrealty.com';
  test := coalesce((select value from app_settings where key = 'signal_mode'), 'test') <> 'live';

  -- Find the past client: Follow Up Boss id, then email, then phone. Home they bought beats home they sold; newest first.
  select dd.* into d from deals dd join contacts cc on cc.id = dd.contact_id
   where dd.status = 'closed' and dd.property_id is not null
     and ((fub is not null and cc.fub_person_id = fub) or (em <> '' and lower(cc.email) = em)
       or (length(ph) = 10 and right(regexp_replace(coalesce(cc.phone,''),'\D','','g'),10) = ph))
   order by (fub is not null and cc.fub_person_id = fub) desc nulls last, (em <> '' and lower(cc.email) = em) desc nulls last,
            (dd.side = 'buyer') desc, dd.closing_date desc nulls last limit 1;
  if d.id is null then
    insert into client_signals (source, kind, ext_id, result, raw) values (src, knd, ext, 'no_match', p - 'secret');
    return jsonb_build_object('ok', true, 'result', 'no_match'); end if;
  select * into c from contacts where id = d.contact_id for update;   -- two signals at once can't both alert
  select * into a from agents where id = d.agent_id and active;
  if a.id is null then a := boss; end if;                             -- agent left: Tracy gets it

  res := case when 'do-not-contact' = any(c.tags) then 'do_not_contact'
    when exists (select 1 from client_signals s where s.contact_id = c.id and s.result = 'alerted' and s.created_at > now() - interval '30 days') then 'quiet_30_days'
    else 'alerted' end;
  nm := trim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,'')); fst := coalesce(nullif(c.first_name,''), nm);
  place := split_part(d.address, ',', 1);
  what := case knd when 'active' then 'is active on Zillow' when 'active_likely' then 'is active on Zillow and may be getting ready to sell' else 'may be getting ready to sell' end;
  txt := nm || ', ' || place || ', ' || what || '. Please call today: ' || coalesce(nullif(c.phone,''), 'no phone on file, see your email') || '. Tracy';
  insert into client_signals (source, kind, ext_id, contact_id, agent_id, result, text_body, raw)
    values (src, knd, ext, c.id, a.id, res, case when res = 'alerted' then txt end, p - 'secret') returning id into sid;
  if res = 'do_not_contact' then return jsonb_build_object('ok', true, 'result', res); end if;

  insert into notes (contact_id, agent_id, kind, body, property_id) values (c.id, null, 'note',
    'Signal: ' || nm || ' ' || what || '.' || case when res = 'alerted' then ' Alert emailed to ' || a.full_name || case when test and a.id <> boss.id then ' (test: sent to Tracy instead)' else '' end || '.'
      else ' No new alert, because one went out in the last 30 days.' end, d.property_id);
  if res <> 'alerted' then return jsonb_build_object('ok', true, 'result', res); end if;

  if not exists (select 1 from tasks where contact_id = c.id and status = 'open' and title like 'Call %' and due_at < now() + interval '1 day') then
    insert into tasks (contact_id, agent_id, title, due_at, created_by) values (c.id, a.id, 'Call ' || nm, now(), 'system'); end if;

  past := case when d.side = 'buyer' then 'You helped ' || fst || ' buy ' || place else 'You sold ' || fst || '''s home at ' || place end
       || coalesce(' in ' || to_char(d.closing_date, 'FMMonth YYYY'), '');
  body := '<p>' || private.esc(nm || ' ' || what || '. ' || past || ', so you should be the first call ' || fst || ' gets.') || '</p><ul>'
    || '<li><b>Phone:</b> ' || private.esc(coalesce(nullif(c.phone,''), 'none on file')) || '</li>'
    || case when coalesce(c.email,'') <> '' then '<li><b>Email:</b> ' || private.esc(c.email) || '</li>' else '' end
    || '<li><b>A good reason to call:</b> offer an updated value on the home</li>'
    || '<li><b>Don''t mention Zillow:</b> just check in like you normally would</li></ul>'
    || '<p>When you''ve talked, log the call on <a href="https://blue-ribbon-crm.vercel.app/#/closed">' || private.esc(fst) || '''s card in My Closed Properties</a>. If you need help, email me.</p><p>Tracy</p>';
  send_to := case when test then boss.email else a.email end;
  insert into email_outbox (kind, to_email, to_name, subject, body, contact_id, agent_id, status)
    values ('signal', send_to, case when test then boss.full_name else a.full_name end,
            case when test then '[TEST] ' else '' end || 'Please call ' || nm || ' today', body, c.id, a.id, 'queued') returning id into oid;
  perform lead_alert_send(oid);
  return jsonb_build_object('ok', true, 'result', res, 'agent', a.full_name, 'emailed', send_to);
end $$;
revoke all on function client_signal_in(jsonb) from public;
grant execute on function client_signal_in(jsonb) to anon, authenticated;   -- useless without the secret

-- Hourly: 48 hours, nothing logged -> tell Tracy once
create or replace function client_signal_followup() returns int
language plpgsql security definer set search_path = public, private as $$
declare s record; oid uuid; n int := 0;
begin
  for s in select g.id, g.contact_id, g.agent_id, g.created_at, trim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,'')) nm, c.phone, a.full_name ag
      from client_signals g join contacts c on c.id = g.contact_id left join agents a on a.id = g.agent_id
     where g.result = 'alerted' and g.followup_at is null and g.created_at < now() - interval '48 hours'
     for update of g skip locked loop
    if not exists (select 1 from notes n2 where n2.contact_id = s.contact_id and n2.kind in ('call','text') and n2.direction = 'out' and n2.created_at >= s.created_at) then
      insert into email_outbox (kind, to_email, to_name, subject, body, contact_id, agent_id, status)
        values ('signal_followup', 'tracy@blueribbonrealty.com', 'Tracy Adams', 'No call logged yet: ' || s.nm,
          '<p>' || private.esc(coalesce(s.ag,'The agent') || ' got an alert to call ' || s.nm || ' on ' || to_char(s.created_at at time zone 'America/New_York','FMMonth FMDD') || '. Nothing has been logged since.') || '</p><p><b>Phone:</b> '
          || private.esc(coalesce(nullif(s.phone,''),'none on file')) || '</p>', s.contact_id, s.agent_id, 'queued') returning id into oid;
      perform lead_alert_send(oid); n := n + 1;
    end if;
    update client_signals set followup_at = now() where id = s.id;
  end loop;
  return n;
end $$;
revoke all on function client_signal_followup() from public, anon, authenticated;
select cron.unschedule(jobid) from cron.job where jobname = 'signal-followup';
select cron.schedule('signal-followup', '20 * * * *', $$select public.client_signal_followup()$$);

-- Same minute-by-minute send check and retry as before, now for signal emails too
create or replace function lead_alert_collect() returns int
language plpgsql security definer set search_path = public, net as $$
declare r record; body jsonb; n int := 0;
begin
  for r in select m.id, m.tries, m.created_at, h.status_code, h.content, h.created
             from email_outbox m left join net._http_response h on h.id = m.request_id
            where m.kind in ('new_lead','signal','signal_followup') and m.status = 'queued' and m.request_id is not null loop
    begin body := r.content::jsonb; exception when others then body := null; end;
    if r.created is null then
      if r.created_at < now() - make_interval(mins => 3 * r.tries) then
        if r.tries >= 3 then update email_outbox set status = 'failed', error = 'No answer from LEAD-001' where id = r.id;
        else perform lead_alert_send(r.id); end if;
      end if;
    elsif r.status_code = 200 and body ->> 'ok' = 'true' then
      update email_outbox set status = 'sent', sent_at = now(), error = null where id = r.id; n := n + 1;
    elsif r.tries >= 3 then
      update email_outbox set status = 'failed', error = left(coalesce(body ->> 'error', 'HTTP ' || r.status_code), 300) where id = r.id;
    else
      perform lead_alert_send(r.id);
    end if;
  end loop;
  return n;
end $$;
revoke all on function lead_alert_collect() from public, anon, authenticated;
