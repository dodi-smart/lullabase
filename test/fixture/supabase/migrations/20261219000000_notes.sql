create table public.notes (id int primary key, body text not null);
alter table public.notes enable row level security;
create policy "anyone reads notes" on public.notes for select using (true);
grant select on public.notes to anon, authenticated;

create table public.private_notes (id int primary key, body text not null);
alter table public.private_notes enable row level security;
grant select on public.private_notes to service_role;
