-- ============================================================
-- 018 — Sign in with the 7-digit agent code plus a 6-digit PIN the person picks (Tracy GOAT 12/22/2026)
--   The code alone never signs anyone in: it is on the roster and the CDA form.
--   PINs are stored scrambled (bcrypt) where the website can't read them.
--   5 wrong tries lock the code: 15 minutes, then 30, 60 ... up to a day. The email link always still works.
-- ============================================================
create table if not exists private.agent_pins (
  agent_id     uuid primary key references public.agents(id) on delete cascade,
  pin_hash     text not null,
  fails        int  not null default 0,
  locked_until timestamptz,
  updated_at   timestamptz not null default now()
);
alter table private.agent_pins enable row level security;   -- no rules on purpose: only the functions below touch it

-- Signed-in person picks or changes their own PIN
create or replace function pin_set(p_pin text) returns jsonb
language plpgsql security definer set search_path = public, private, extensions as $$
declare a agents := me();
begin
  if a.id is null or not a.active then return jsonb_build_object('ok', false, 'error', 'Sign in first.'); end if;
  if a.agent_number is null then return jsonb_build_object('ok', false, 'error', 'You don''t have an agent code yet. Email Tracy.'); end if;
  if coalesce(p_pin,'') !~ '^\d{6}$' then return jsonb_build_object('ok', false, 'error', 'Your PIN needs to be 6 numbers.'); end if;
  if p_pin ~ '^(\d)\1{5}$' or p_pin ~ '^(\d\d)\1\1$' or p_pin ~ '^(\d\d\d)\1$' or position(p_pin in '01234567890') > 0 or position(p_pin in '09876543210') > 0
     or position(p_pin in a.agent_number) > 0 then
    return jsonb_build_object('ok', false, 'error', 'That one is too easy to guess. Pick another.'); end if;
  insert into private.agent_pins (agent_id, pin_hash) values (a.id, crypt(p_pin, gen_salt('bf', 10)))
    on conflict (agent_id) do update set pin_hash = excluded.pin_hash, fails = 0, locked_until = null, updated_at = now();
  return jsonb_build_object('ok', true);
end $$;

-- Does the signed-in person have a PIN yet, and what is their code?
create or replace function pin_status() returns jsonb
language sql stable security definer set search_path = public, private as $$
  select jsonb_build_object('code', (me()).agent_number, 'has', exists (select 1 from private.agent_pins where agent_id = (me()).id))
$$;

-- Checks a code and PIN. Only the pin-login server function may call this.
create or replace function pin_check(p_code text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, private, extensions as $$
declare p private.agent_pins; v_email text;
begin
  select k.* into p from private.agent_pins k join agents a on a.id = k.agent_id where a.agent_number = p_code and a.active for update of k;
  if p.agent_id is null then
    perform crypt(coalesce(p_pin,''), gen_salt('bf', 10));   -- take the same time as a real check
    return jsonb_build_object('ok', false, 'error', 'wrong'); end if;
  if p.locked_until > now() then
    return jsonb_build_object('ok', false, 'error', 'locked', 'minutes', ceil(extract(epoch from p.locked_until - now()) / 60)); end if;
  if crypt(coalesce(p_pin,''), p.pin_hash) <> p.pin_hash then
    update private.agent_pins set fails = fails + 1,
      locked_until = case when (fails + 1) % 5 = 0 then now() + least(interval '1 day', interval '15 minutes' * power(2, least((fails + 1) / 5 - 1, 10))) end where agent_id = p.agent_id;
    if (p.fails + 1) % 5 = 0 then return jsonb_build_object('ok', false, 'error', 'locked', 'minutes', least(1440, 15 * power(2, least((p.fails + 1) / 5 - 1, 10)))::int); end if;
    return jsonb_build_object('ok', false, 'error', 'wrong'); end if;
  select u.email into v_email from agents a join auth.users u on u.id = a.auth_user_id where a.id = p.agent_id;
  if v_email is null then return jsonb_build_object('ok', false, 'error', 'wrong'); end if;
  update private.agent_pins set fails = 0, locked_until = null where agent_id = p.agent_id;
  return jsonb_build_object('ok', true, 'email', v_email);
end $$;

revoke all on function pin_set(text), pin_status() from public, anon;
grant execute on function pin_set(text), pin_status() to authenticated;
revoke all on function pin_check(text, text) from public, anon, authenticated;
grant execute on function pin_check(text, text) to service_role;
