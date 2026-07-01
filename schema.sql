-- ════════════════════════════════════════════════════════
-- NicotineManager · Datenbank-Schema v3
-- Jeder Benutzer hat seine eigenen Kunden, Bestellungen, Preise.
-- ════════════════════════════════════════════════════════
-- Bestehende Tabellen zuerst löschen (sauberer Neustart)
drop table if exists bestellungen cascade;
drop table if exists kunden cascade;
drop table if exists preise cascade;
drop table if exists service_log cascade;
drop table if exists service_status cascade;
drop table if exists profiles cascade;
drop function if exists current_role_name() cascade;
drop function if exists create_app_user(text,text,text) cascade;
drop function if exists delete_app_user(uuid) cascade;

-- ── PROFILE ──
create table profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text unique not null,
  role text not null check (role in ('admin','user','service')),
  first_login boolean not null default true,
  created_at timestamptz not null default now()
);

-- ── KUNDEN (pro Benutzer getrennt) ──
create table kunden (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  vorname text not null,
  nachname text not null,
  created_at timestamptz not null default now()
);

-- ── PREISE (pro Benutzer getrennt) ──
create table preise (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  produkt_id text not null,
  preis numeric(10,2) not null default 0,
  unique(user_id, produkt_id)
);

-- ── BESTELLUNGEN (pro Benutzer getrennt) ──
create table bestellungen (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  kunde_id bigint references kunden(id) on delete cascade,
  items jsonb not null,
  subtotal numeric(10,2) not null,
  discount_type text check (discount_type in ('percent','fixed')) default null,
  discount_value numeric(10,2) default 0,
  total numeric(10,2) not null,
  paid boolean not null default false,
  bestelldatum date not null default current_date,
  created_at timestamptz not null default now()
);

-- ── SERVICE-VERLAUF (pro Benutzer getrennt) ──
create table service_log (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  service_date date not null default current_date,
  done_by text not null,
  note text default '',
  created_at timestamptz not null default now()
);

-- ── SERVICE-STATUS (pro Benutzer getrennt) ──
create table service_status (
  user_id uuid primary key references auth.users(id) on delete cascade,
  last_date date,
  next_due date,
  due boolean not null default false
);

-- ════════════════════════════════════════════════════════
-- ROW LEVEL SECURITY
-- ════════════════════════════════════════════════════════
alter table profiles enable row level security;
alter table kunden enable row level security;
alter table preise enable row level security;
alter table bestellungen enable row level security;
alter table service_log enable row level security;
alter table service_status enable row level security;

create or replace function current_role_name()
returns text language sql security definer stable
as $$ select role from profiles where id = auth.uid() $$;

create policy "profiles_select" on profiles for select to authenticated using (true);
create policy "profiles_admin_write" on profiles for all to authenticated
  using (current_role_name() = 'admin') with check (current_role_name() = 'admin');
create policy "profiles_self_update" on profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

create policy "kunden_own" on kunden for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "preise_own" on preise for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "bestellungen_own" on bestellungen for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "service_log_own" on service_log for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "service_status_own" on service_status for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ════════════════════════════════════════════════════════
-- FUNKTIONEN
-- ════════════════════════════════════════════════════════
create extension if not exists pgcrypto;

create or replace function create_app_user(p_username text, p_password text, p_role text)
returns uuid language plpgsql security definer set search_path = public, auth
as $$
declare
  new_id uuid;
  new_email text;
begin
  if current_role_name() <> 'admin' then
    raise exception 'Nur Administratoren dürfen Benutzer anlegen.';
  end if;
  if p_role not in ('admin','user','service') then
    raise exception 'Ungültige Rolle.';
  end if;
  if length(p_password) < 3 then
    raise exception 'Passwort zu kurz.';
  end if;
  new_email := lower(p_username) || '@nicotinemanager.local';
  if exists (select 1 from profiles where username = p_username) then
    raise exception 'Benutzername bereits vergeben.';
  end if;
  new_id := gen_random_uuid();
  insert into auth.users (
    instance_id, id, aud, role, email, encrypted_password,
    email_confirmed_at, recovery_sent_at, last_sign_in_at,
    raw_app_meta_data, raw_user_meta_data,
    created_at, updated_at, confirmation_token, email_change,
    email_change_token_new, recovery_token, is_super_admin
  ) values (
    '00000000-0000-0000-0000-000000000000', new_id, 'authenticated', 'authenticated',
    new_email, crypt(p_password, gen_salt('bf')),
    now(), now(), now(),
    '{"provider":"email","providers":["email"]}', '{}',
    now(), now(), '', '', '', '', false
  );
  insert into auth.identities (id, user_id, identity_data, provider, provider_id, last_sign_in_at, created_at, updated_at)
  values (
    gen_random_uuid(), new_id,
    jsonb_build_object('sub', new_id::text, 'email', new_email),
    'email', new_id::text, now(), now(), now()
  );
  insert into profiles (id, username, role, first_login)
  values (new_id, p_username, p_role, p_role = 'user');
  insert into preise (user_id, produkt_id, preis) values
    (new_id,'pods',5),(new_id,'snus',4),(new_id,'vapes',8),
    (new_id,'einweg',6),(new_id,'schupf',3),(new_id,'ziga',7);
  return new_id;
end;
$$;

create or replace function delete_app_user(p_user_id uuid)
returns void language plpgsql security definer set search_path = public, auth
as $$
begin
  if current_role_name() <> 'admin' then
    raise exception 'Nur Administratoren dürfen Benutzer löschen.';
  end if;
  if p_user_id = auth.uid() then
    raise exception 'Du kannst dich nicht selbst löschen.';
  end if;
  delete from auth.users where id = p_user_id;
end;
$$;

-- ════════════════════════════════════════════════════════
-- STANDARD-BENUTZER
-- ════════════════════════════════════════════════════════
do $$
declare uid1 uuid; uid2 uuid; uid3 uuid;
begin
  if exists (select 1 from profiles limit 1) then
    raise notice 'Profile existieren bereits - nichts verändert.';
    return;
  end if;
  uid1 := gen_random_uuid();
  uid2 := gen_random_uuid();
  uid3 := gen_random_uuid();
  insert into auth.users (
    instance_id, id, aud, role, email, encrypted_password,
    email_confirmed_at, recovery_sent_at, last_sign_in_at,
    raw_app_meta_data, raw_user_meta_data,
    created_at, updated_at, confirmation_token, email_change,
    email_change_token_new, recovery_token, is_super_admin
  ) values
    ('00000000-0000-0000-0000-000000000000',uid1,'authenticated','authenticated',
     'admin@nicotinemanager.local',crypt('1234',gen_salt('bf')),
     now(),now(),now(),'{"provider":"email","providers":["email"]}','{}',
     now(),now(),'','','','',false),
    ('00000000-0000-0000-0000-000000000000',uid2,'authenticated','authenticated',
     'boss@nicotinemanager.local',crypt('geheim',gen_salt('bf')),
     now(),now(),now(),'{"provider":"email","providers":["email"]}','{}',
     now(),now(),'','','','',false),
    ('00000000-0000-0000-0000-000000000000',uid3,'authenticated','authenticated',
     'service@nicotinemanager.local',crypt('service123',gen_salt('bf')),
     now(),now(),now(),'{"provider":"email","providers":["email"]}','{}',
     now(),now(),'','','','',false);
  insert into auth.identities (id,user_id,identity_data,provider,provider_id,last_sign_in_at,created_at,updated_at) values
    (gen_random_uuid(),uid1,jsonb_build_object('sub',uid1::text,'email','admin@nicotinemanager.local'),'email',uid1::text,now(),now(),now()),
    (gen_random_uuid(),uid2,jsonb_build_object('sub',uid2::text,'email','boss@nicotinemanager.local'),'email',uid2::text,now(),now(),now()),
    (gen_random_uuid(),uid3,jsonb_build_object('sub',uid3::text,'email','service@nicotinemanager.local'),'email',uid3::text,now(),now(),now());
  insert into profiles (id,username,role,first_login) values
    (uid1,'admin','admin',false),
    (uid2,'boss','admin',false),
    (uid3,'service','service',false);
  insert into preise (user_id,produkt_id,preis) values
    (uid1,'pods',5),(uid1,'snus',4),(uid1,'vapes',8),(uid1,'einweg',6),(uid1,'schupf',3),(uid1,'ziga',7),
    (uid2,'pods',5),(uid2,'snus',4),(uid2,'vapes',8),(uid2,'einweg',6),(uid2,'schupf',3),(uid2,'ziga',7),
    (uid3,'pods',5),(uid3,'snus',4),(uid3,'vapes',8),(uid3,'einweg',6),(uid3,'schupf',3),(uid3,'ziga',7);
  raise notice 'Standard-Benutzer erfolgreich angelegt.';
end $$;
