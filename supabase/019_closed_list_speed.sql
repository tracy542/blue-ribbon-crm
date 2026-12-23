-- 019 — keeps My Closed Properties fast now that all 18,000+ closings are loaded (applied 12/22/2026 as closed_list_speed)
create index if not exists deals_property_side on public.deals (property_id, side);
create index if not exists deals_contact on public.deals (contact_id);
create index if not exists tasks_contact on public.tasks (contact_id);
