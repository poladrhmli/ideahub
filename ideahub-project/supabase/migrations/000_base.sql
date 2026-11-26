-- IdeaHub base schema so 001/002 run on a blank Supabase project. Skip or merge if you already have these tables.
-- Email and verification status are NOT copied into profiles: auth.users is the source of truth
-- (email, email_confirmed_at), and profiles stay safe to expose to other users.
create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text,
  username text unique,
  avatar_url text,
  preferred_language text not null default 'en' check (preferred_language in ('en','az','tr','ru')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.profiles enable row level security;
create policy profiles_read on public.profiles for select using (true);
create policy profiles_update_own on public.profiles for update using (id = auth.uid()) with check (id = auth.uid());

create function public.handle_new_user() returns trigger language plpgsql security definer set search_path = public as $$
declare lang text := new.raw_user_meta_data->>'preferred_language';
begin
  insert into public.profiles (id, full_name, username, avatar_url, preferred_language)
  values (new.id,
          coalesce(new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name'),
          lower(regexp_replace(split_part(new.email,'@',1), '[^a-zA-Z0-9]', '', 'g')) || substr(md5(random()::text),1,4),
          new.raw_user_meta_data->>'avatar_url',
          case when lang in ('en','az','tr','ru') then lang else 'en' end);
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_user();

create table public.ideas (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles(id) on delete cascade,
  title text not null check (char_length(title) between 5 and 120),
  description text not null default '',
  category text,
  visibility text not null default 'public' check (visibility in ('public','private','collaborators')),
  created_at timestamptz not null default now()
);
alter table public.ideas enable row level security;
create policy ideas_select on public.ideas for select using (visibility = 'public' or owner_id = auth.uid());
create policy ideas_insert on public.ideas for insert with check (owner_id = auth.uid());
create policy ideas_update on public.ideas for update using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy ideas_delete on public.ideas for delete using (owner_id = auth.uid());

create table public.projects (
  id uuid primary key default gen_random_uuid(),
  idea_id uuid not null references public.ideas(id) on delete cascade,
  name text not null,
  status text not null default 'idea' check (status in ('idea','research','planning','prototype','development','launch')),
  created_at timestamptz not null default now()
);
create table public.project_members (
  project_id uuid not null references public.projects(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  role text not null default 'member' check (role in ('owner','admin','member','viewer')),
  joined_at timestamptz not null default now(),
  primary key (project_id, user_id)
);
alter table public.projects enable row level security;
alter table public.project_members enable row level security;
create policy projects_select on public.projects for select using (
  exists (select 1 from public.ideas i where i.id = idea_id and i.visibility = 'public')
  or exists (select 1 from public.project_members m where m.project_id = id and m.user_id = auth.uid()));
create policy projects_insert on public.projects for insert with check (exists (select 1 from public.ideas i where i.id = idea_id and i.owner_id = auth.uid()));
create policy pm_select_self on public.project_members for select using (user_id = auth.uid());
-- membership changes go through secure functions (not included yet)

create function public.add_project_owner() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.project_members (project_id, user_id, role) select new.id, i.owner_id, 'owner' from public.ideas i where i.id = new.idea_id;
  return new;
end $$;
create trigger trg_project_owner after insert on public.projects for each row execute function public.add_project_owner();
