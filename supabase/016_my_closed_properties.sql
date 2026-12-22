-- ============================================================
-- 016 — My Closed Properties: editable list, call log, notes, texts, Call this week (Tracy GOAT 12/22/2026)
--   Agents see ONLY their own closings. Broker/admin can look at any agent's list.
--   Closed to agents until app_settings.closed_list_open = 'true' (Tracy flips it when he's ready).
--   Everything here adds to what exists; nothing is deleted.
-- ============================================================

-- Which Bright name belongs to which agent. A hand-checked list, not a guess
-- (norm_name() reads "Robert Adams II" and "Robert Alexander II" as the same person).
create table if not exists agent_bright_names (
  bright_name text primary key,                 -- lower case, exactly as Bright spells it
  agent_id    uuid not null references agents(id) on delete cascade
);
create index if not exists agent_bright_names_agent on agent_bright_names (agent_id);
alter table agent_bright_names enable row level security;
drop policy if exists bright_names_boss on agent_bright_names;
create policy bright_names_boss on agent_bright_names for all to authenticated using (is_boss()) with check (is_boss());

-- Has the agent said this really is the client?
alter table deals add column if not exists client_confirmed_at timestamptz;
alter table deals add column if not exists client_confirmed_by uuid references agents(id);

-- Room on the existing log for call results, text direction, and the closing it belongs to
alter table notes add column if not exists outcome     text;
alter table notes add column if not exists direction   text not null default 'out' check (direction in ('out','in'));
alter table notes add column if not exists via         text;   -- 'agent phone' now; 'office number' once GHL texting is approved
alter table notes add column if not exists ext_id      text unique;
alter table notes add column if not exists property_id uuid references closed_properties(id) on delete set null;

insert into app_settings (key, value) values ('closed_list_open', 'false') on conflict (key) do nothing;

-- ---------- Who may use the page ----------
create or replace function closed_allowed() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select a.role in ('broker','admin')
                       or (a.role = 'agent' and exists (select 1 from app_settings where key = 'closed_list_open' and value = 'true'))
                     from agents a where a.auth_user_id = auth.uid() and a.active limit 1), false)
$$;

-- Which agent owns one side of one closing
create or replace function closed_side_agent(p_property uuid, p_side text) returns uuid
language sql stable security definer set search_path = public as $$
  select m.agent_id from closed_properties p
    join agent_bright_names m on m.bright_name = lower(trim(case p_side when 'listing' then p.list_agent_name else p.selling_agent_name end))
   where p.id = p_property and (p.our_side = 'both' or p.our_side = case p_side when 'listing' then 'listing' else 'buying' end)
$$;

-- May the signed-in person change this side of this closing?
create or replace function closed_can_edit(p_property uuid, p_side text) returns boolean
language sql stable security definer set search_path = public as $$
  select closed_allowed() and p_side in ('buyer','listing') and exists (
    select 1 from closed_properties p where p.id = p_property
       and (p.our_side = 'both' or p.our_side = case p_side when 'listing' then 'listing' else 'buying' end))
     and (is_boss() or coalesce(closed_side_agent(p_property, p_side) = (me()).id, false))
$$;

-- ---------- The list ----------
create or replace function closed_list(p_agent uuid default null, p_former boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare who uuid := (me()).id; boss boolean := is_boss(); wk timestamptz; out jsonb;
begin
  if not closed_allowed() then return jsonb_build_object('ok', false, 'error', 'not open yet'); end if;
  if boss and p_agent is not null then who := p_agent; end if;
  if not boss then p_former := false; end if;
  wk := date_trunc('week', now() at time zone 'America/New_York') at time zone 'America/New_York';  -- Monday
  with sides as (
    select p.*, 'listing' as side, lower(trim(p.list_agent_name)) as nm, p.list_agent_name as bright from closed_properties p where p.our_side in ('listing','both')
    union all
    select p.*, 'buyer', lower(trim(p.selling_agent_name)), p.selling_agent_name from closed_properties p where p.our_side in ('buying','both')
  ), mine as (
    select s.* from sides s left join agent_bright_names m on m.bright_name = s.nm
     where s.close_date > current_date - interval '5 years'
       and coalesce(s.category, '') not in ('RESL','COML')
       and case when p_former then m.agent_id is null else m.agent_id = who end
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', x.id, 'side', x.side, 'mls', x.mls_number, 'address', x.address, 'city', x.city, 'state', x.state,
      'closed', x.close_date, 'price', x.price, 'bright', x.bright, 'clients', cl.j) order by x.close_date desc, x.address), '[]'::jsonb)
    into out
    from mine x
    cross join lateral (
      select coalesce(jsonb_agg(jsonb_build_object(
          'deal', d.id, 'contact', c.id,
          'name', trim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,'')),
          'phone', c.phone, 'email', c.email, 'ok', d.client_confirmed_at is not null,
          'bad_phone', 'bad-phone' = any(c.tags), 'dnc', 'do-not-contact' = any(c.tags),
          'last', (select max(n.created_at) from notes n where n.contact_id = c.id and n.kind <> 'note' and coalesce(n.outcome,'') not in ('No answer','Wrong number')),
          'before', (select max(n.created_at) from notes n where n.contact_id = c.id and n.kind <> 'note' and coalesce(n.outcome,'') not in ('No answer','Wrong number') and n.created_at < wk),
          'week', (select jsonb_build_object('kind', n.kind, 'outcome', n.outcome, 'at', n.created_at) from notes n
                    where n.contact_id = c.id and n.kind in ('call','text') and n.direction = 'out' and n.created_at >= wk order by n.created_at desc limit 1),
          'due', (select min(t.due_at) from tasks t where t.contact_id = c.id and t.status = 'open'),
          'due_week', exists (select 1 from tasks t where t.contact_id = c.id and t.due_at < wk + interval '7 days' and (t.status = 'open' or t.due_at >= wk))
        ) order by d.created_at, d.id), '[]'::jsonb) as j
        from deals d join contacts c on c.id = d.contact_id
       where d.property_id = x.id and d.side = x.side and d.status = 'closed'
    ) cl;
  return jsonb_build_object('ok', true, 'rows', out);
end $$;

-- Broker only: every agent with closings, and how many have a client
create or replace function closed_agents() returns jsonb
language sql stable security definer set search_path = public as $$
  with sides as (
    select id, 'listing' as side, lower(trim(list_agent_name)) as nm, close_date, category from closed_properties where our_side in ('listing','both')
    union all select id, 'buyer', lower(trim(selling_agent_name)), close_date, category from closed_properties where our_side in ('buying','both')
  ), s as (
    select m.agent_id, exists (select 1 from deals d where d.property_id = x.id and d.side = x.side and d.contact_id is not null) as has
      from sides x left join agent_bright_names m on m.bright_name = x.nm
     where x.close_date > current_date - interval '5 years' and coalesce(x.category,'') not in ('RESL','COML')
  ), g as (select agent_id, count(*) n, count(*) filter (where has) h from s group by 1)
  select case when is_boss() then (select coalesce(jsonb_agg(jsonb_build_object('id', g.agent_id, 'name', coalesce(a.full_name, 'Agents no longer here'), 'n', g.n, 'has', g.h)
           order by (g.agent_id is null), a.full_name), '[]'::jsonb) from g left join agents a on a.id = g.agent_id) else '[]'::jsonb end
$$;

-- ---------- Save a client (name, phone, email). A blank argument (null) means "leave it alone" ----------
create or replace function closed_save_client(p_property uuid, p_side text, p_deal uuid default null,
  p_name text default null, p_phone text default null, p_email text default null, p_confirm boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a agents := me(); p closed_properties; d deals; c contacts; own uuid; co uuid; cid uuid;
        nm text := regexp_replace(trim(coalesce(p_name,'')), '\s+', ' ', 'g'); f text; l text; dg text; ph text := p_phone; em text := lower(trim(p_email));
begin
  if not closed_can_edit(p_property, p_side) then return jsonb_build_object('ok', false, 'error', 'That closing is not on your list.'); end if;
  select * into p from closed_properties where id = p_property;
  if p_phone is not null and trim(p_phone) <> '' then
    dg := regexp_replace(p_phone, '\D', '', 'g');
    if length(dg) = 11 and left(dg,1) = '1' then dg := substr(dg,2); end if;
    if length(dg) <> 10 then return jsonb_build_object('ok', false, 'error', 'Phone needs 10 digits.'); end if;
    ph := substr(dg,1,3) || '-' || substr(dg,4,3) || '-' || substr(dg,7);
  end if;
  if em <> '' and em !~ '^\S+@\S+\.\S+$' then return jsonb_build_object('ok', false, 'error', 'That email doesn''t look right.'); end if;
  if length(nm) > 120 or length(coalesce(em,'')) > 200 then return jsonb_build_object('ok', false, 'error', 'That is too long.'); end if;
  if nm <> '' then
    l := case when position(' ' in nm) > 0 then regexp_replace(nm, '^.* ', '') end;
    f := case when l is null then nm else left(nm, length(nm) - length(l) - 1) end;
  end if;

  if p_deal is not null then
    select * into d from deals where id = p_deal and property_id = p_property and side = p_side for update;
    if d.id is null then return jsonb_build_object('ok', false, 'error', 'That client is no longer on this closing.'); end if;
    select * into c from contacts where id = d.contact_id for update;
  end if;
  if c.id is null and nm = '' then return jsonb_build_object('ok', false, 'error', 'Type the client''s name first.'); end if;

  own := coalesce(closed_side_agent(p_property, p_side), d.agent_id, a.id);
  select id into co from companies where name = 'Blue Ribbon Realty';

  -- A different last name means a different person: start a clean record so the old phone and email don't follow
  if c.id is null or (nm <> '' and lower(coalesce(l,'')) <> lower(coalesce(c.last_name,'')) and coalesce(c.last_name,'') <> '') then
    if c.id is not null then update contacts set tags = array_append(array_remove(tags,'not-the-client'),'not-the-client'), updated_at = now() where id = c.id; end if;
    insert into contacts (company_id, owner_agent_id, first_name, last_name, phone, email, stage, source, tags, assigned_at)
      values (co, own, f, l, nullif(ph,''), nullif(em,''), 'closed', 'My Closed Properties', array['past-client'], now()) returning id into cid;
  else
    cid := c.id;
    update contacts set first_name = case when nm <> '' then f else first_name end, last_name = case when nm <> '' then l else last_name end,
       phone = case when p_phone is null then phone else nullif(ph,'') end, email = case when p_email is null then email else nullif(em,'') end,
       tags = case when p_phone is not null then array_remove(tags,'bad-phone') else tags end, updated_at = now() where id = cid;
  end if;

  if d.id is null then   -- reuse an empty slot on this closing before adding another
    select * into d from deals where property_id = p_property and side = p_side and contact_id is null order by created_at limit 1 for update;
  end if;
  if d.id is null then
    insert into deals (company_id, agent_id, contact_id, side, address, price, closing_date, status, mls_number, closed_at, property_id)
      values (co, own, cid, p_side, p.address, p.price, p.close_date, 'closed', p.mls_number, p.close_date::timestamptz, p.id) returning * into d;
  else
    update deals set contact_id = cid, updated_at = now() where id = d.id;
  end if;
  if nm <> '' or p_confirm then update deals set client_confirmed_at = now(), client_confirmed_by = a.id where id = d.id; end if;
  return jsonb_build_object('ok', true, 'deal', d.id);
end $$;

-- "Not my client": takes the name off this closing. The person's record is kept.
create or replace function closed_not_client(p_deal uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d deals;
begin
  select * into d from deals where id = p_deal for update;
  if d.id is null or not closed_can_edit(d.property_id, d.side) then return jsonb_build_object('ok', false, 'error', 'That closing is not on your list.'); end if;
  update deals set contact_id = null, client_confirmed_at = null, client_confirmed_by = null, updated_at = now() where id = d.id;
  update contacts set tags = array_append(array_remove(tags,'not-the-client'),'not-the-client'), updated_at = now() where id = d.contact_id;
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Log a call, text or note ----------
create or replace function closed_log(p_deal uuid, p_kind text, p_body text default null, p_outcome text default null, p_next date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a agents := me(); d deals; c contacts; reached boolean;
begin
  select * into d from deals where id = p_deal;
  if d.id is null or d.contact_id is null or not closed_can_edit(d.property_id, d.side) then return jsonb_build_object('ok', false, 'error', 'That client is not on your list.'); end if;
  if p_kind not in ('call','text','note') then return jsonb_build_object('ok', false, 'error', 'bad kind'); end if;
  if p_kind = 'call' and coalesce(p_outcome,'') not in ('Talked','Left voicemail','No answer','Wrong number','Do not call') then
    return jsonb_build_object('ok', false, 'error', 'Pick what happened on the call.'); end if;
  if p_kind <> 'call' and trim(coalesce(p_body,'')) = '' then return jsonb_build_object('ok', false, 'error', 'Type something first.'); end if;
  if length(coalesce(p_body,'')) > 4000 then return jsonb_build_object('ok', false, 'error', 'That is too long.'); end if;
  select * into c from contacts where id = d.contact_id;
  if p_kind = 'text' and 'do-not-contact' = any(c.tags) then return jsonb_build_object('ok', false, 'error', 'This person asked not to be contacted.'); end if;
  insert into notes (contact_id, agent_id, kind, body, outcome, direction, via, property_id)
    values (c.id, a.id, p_kind, nullif(trim(coalesce(p_body,'')),''), case when p_kind = 'call' then p_outcome end, 'out',
            case when p_kind = 'text' then 'agent phone' end, d.property_id);
  reached := p_kind = 'text' or (p_kind = 'call' and p_outcome in ('Talked','Left voicemail','Do not call'));
  update contacts set last_contacted_at = case when reached then now() else last_contacted_at end,
         first_contacted_at = case when reached then coalesce(first_contacted_at, now()) else first_contacted_at end,
         tags = case when p_outcome = 'Wrong number' and not 'bad-phone' = any(tags) then array_append(tags,'bad-phone')
                     when p_outcome = 'Do not call' and not 'do-not-contact' = any(tags) then array_append(tags,'do-not-contact') else tags end,
         updated_at = now() where id = c.id;
  if p_kind = 'call' and p_outcome in ('Talked','Left voicemail','Do not call') then   -- the call that was due is done
    update tasks set status = 'done' where contact_id = c.id and status = 'open' and title like 'Call %' and due_at < now() + interval '7 days'; end if;
  if p_next is not null and coalesce(p_outcome,'') <> 'Do not call' then
    insert into tasks (contact_id, agent_id, title, due_at, created_by)
      values (c.id, a.id, 'Call ' || trim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,'')), (p_next + time '09:00') at time zone 'America/New_York', 'agent'); end if;
  return jsonb_build_object('ok', true);
end $$;

-- Everything logged for one client, newest first
create or replace function closed_history(p_deal uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare d deals;
begin
  select * into d from deals where id = p_deal;
  if d.id is null or not closed_can_edit(d.property_id, d.side) then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(x order by x.at desc), '[]'::jsonb) from (
    select n.kind, n.body, n.outcome, n.direction, n.via, n.created_at as at, g.full_name as by from notes n left join agents g on g.id = n.agent_id
     where n.contact_id = d.contact_id order by n.created_at desc limit 200) x);
end $$;

revoke all on function closed_allowed(), closed_side_agent(uuid, text), closed_can_edit(uuid, text) from public, anon, authenticated;
revoke all on function closed_list(uuid, boolean), closed_agents(), closed_save_client(uuid, text, uuid, text, text, text, boolean),
  closed_not_client(uuid), closed_log(uuid, text, text, text, date), closed_history(uuid) from public, anon;
grant execute on function closed_list(uuid, boolean), closed_agents(), closed_save_client(uuid, text, uuid, text, text, text, boolean),
  closed_not_client(uuid), closed_log(uuid, text, text, text, date), closed_history(uuid) to authenticated;
