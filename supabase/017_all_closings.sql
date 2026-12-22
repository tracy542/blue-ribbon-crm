-- ============================================================
-- 017 — My Closed Properties shows every closing: all years, sales and rentals (Tracy 12/22/2026: "I want all of them in")
--   Only the two list functions change. Who can see what stays the same.
-- ============================================================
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
     where case when p_former then m.agent_id is null else m.agent_id = who end
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', x.id, 'side', x.side, 'mls', x.mls_number, 'address', x.address, 'city', x.city, 'state', x.state,
      'closed', x.close_date, 'price', x.price, 'rental', coalesce(x.category, '') in ('RESL','COML'), 'bright', x.bright, 'clients', cl.j) order by x.close_date desc, x.address), '[]'::jsonb)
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
  ), g as (select agent_id, count(*) n, count(*) filter (where has) h from s group by 1)
  select case when is_boss() then (select coalesce(jsonb_agg(jsonb_build_object('id', g.agent_id, 'name', coalesce(a.full_name, 'Agents no longer here'), 'n', g.n, 'has', g.h)
           order by (g.agent_id is null), a.full_name), '[]'::jsonb) from g left join agents a on a.id = g.agent_id) else '[]'::jsonb end
$$;
