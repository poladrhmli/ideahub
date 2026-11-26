-- IdeaHub Phase 1: direct + group messaging. Assumes public.profiles(id uuid pk -> auth.users).
-- Run in the Supabase SQL editor or as a migration. Review before applying to production.

create table public.user_blocks (
  blocker_id uuid not null references public.profiles(id) on delete cascade,
  blocked_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);

create table public.conversations (
  id uuid primary key default gen_random_uuid(),
  type text not null check (type in ('direct','group')),
  title text check (char_length(title) <= 80),
  description text check (char_length(description) <= 500),
  avatar_url text,
  direct_key text unique,                       -- 'smallerUuid:largerUuid', blocks duplicate DMs
  project_id uuid,                              -- optional link to projects(id)
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((type = 'direct') = (direct_key is not null))
);

create table public.conversation_members (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  role text not null default 'member' check (role in ('member','admin')),
  joined_at timestamptz not null default now(),
  last_read_at timestamptz not null default now(),   -- unread is per member
  is_muted boolean not null default false,
  is_archived boolean not null default false,
  deleted_at timestamptz,                             -- "hide for me"
  unique (conversation_id, user_id)
);
create index on public.conversation_members (user_id);

create table public.messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  sender_id uuid not null references public.profiles(id),
  content text not null default '' check (char_length(content) <= 4000),
  message_type text not null default 'text' check (message_type in ('text','attachment','idea_card','project_card','system')),
  reply_to_message_id uuid references public.messages(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);
create index on public.messages (conversation_id, created_at desc);
create index on public.messages using gin (to_tsvector('simple', content));  -- in-chat search

create table public.message_attachments (
  id uuid primary key default gen_random_uuid(),
  message_id uuid not null references public.messages(id) on delete cascade,
  file_name text not null,
  file_path text not null,                      -- path inside private bucket: {conversation_id}/{uuid}-{name}
  mime_type text not null check (mime_type in ('image/png','image/jpeg','image/webp','image/gif','application/pdf','text/plain','text/markdown','application/json')),
  file_size integer not null check (file_size between 1 and 10485760),
  created_at timestamptz not null default now()
);
create index on public.message_attachments (message_id);

create table public.message_reactions (
  id uuid primary key default gen_random_uuid(),
  message_id uuid not null references public.messages(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  emoji text not null check (char_length(emoji) <= 16),
  created_at timestamptz not null default now(),
  unique (message_id, user_id, emoji)
);

create table public.message_reports (
  id uuid primary key default gen_random_uuid(),
  message_id uuid not null references public.messages(id) on delete cascade,
  reporter_id uuid not null references public.profiles(id) on delete cascade,
  reason text not null check (char_length(reason) between 3 and 1000),
  created_at timestamptz not null default now(),
  unique (message_id, reporter_id)
);

-- Helpers (security definer so policies don't recurse)
create function public.is_member(cid uuid) returns boolean language sql stable security definer set search_path = public as
$$ select exists (select 1 from conversation_members where conversation_id = cid and user_id = auth.uid()) $$;

create function public.is_group_admin(cid uuid) returns boolean language sql stable security definer set search_path = public as
$$ select exists (select 1 from conversation_members m join conversations c on c.id = m.conversation_id
   where m.conversation_id = cid and m.user_id = auth.uid() and m.role = 'admin' and c.type = 'group') $$;

-- Row Level Security
alter table public.user_blocks enable row level security;
alter table public.conversations enable row level security;
alter table public.conversation_members enable row level security;
alter table public.messages enable row level security;
alter table public.message_attachments enable row level security;
alter table public.message_reactions enable row level security;
alter table public.message_reports enable row level security;

create policy blocks_own on public.user_blocks for all using (blocker_id = auth.uid()) with check (blocker_id = auth.uid());

create policy conv_select on public.conversations for select using (public.is_member(id));
create policy conv_update on public.conversations for update using (public.is_group_admin(id)) with check (public.is_group_admin(id));
-- no insert/delete policy: conversations are created only through the functions below

create policy mem_select on public.conversation_members for select using (public.is_member(conversation_id));
create policy mem_update_self on public.conversation_members for update using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy mem_add on public.conversation_members for insert with check (public.is_group_admin(conversation_id));
create policy mem_remove on public.conversation_members for delete using (user_id = auth.uid() or public.is_group_admin(conversation_id));
revoke update on public.conversation_members from authenticated;
grant update (last_read_at, is_muted, is_archived, deleted_at) on public.conversation_members to authenticated;  -- role changes go through set_member_role()

create policy msg_select on public.messages for select using (public.is_member(conversation_id));
create policy msg_insert on public.messages for insert with check (sender_id = auth.uid() and public.is_member(conversation_id));
create policy msg_update_own on public.messages for update using (sender_id = auth.uid() and deleted_at is null) with check (sender_id = auth.uid());
revoke update on public.messages from authenticated;
grant update (content, deleted_at, updated_at) on public.messages to authenticated;   -- edit or soft-delete own messages only

create policy att_select on public.message_attachments for select using (exists (select 1 from messages m where m.id = message_id and public.is_member(m.conversation_id)));
create policy att_insert on public.message_attachments for insert with check (exists (select 1 from messages m where m.id = message_id and m.sender_id = auth.uid()));

create policy rx_select on public.message_reactions for select using (exists (select 1 from messages m where m.id = message_id and public.is_member(m.conversation_id)));
create policy rx_insert on public.message_reactions for insert with check (user_id = auth.uid() and exists (select 1 from messages m where m.id = message_id and public.is_member(m.conversation_id)));
create policy rx_delete on public.message_reactions for delete using (user_id = auth.uid());

create policy rep_insert on public.message_reports for insert with check (reporter_id = auth.uid() and exists (select 1 from messages m where m.id = message_id and public.is_member(m.conversation_id)));
create policy rep_select_own on public.message_reports for select using (reporter_id = auth.uid());

-- Send guard: block check, edit window, rate limit, bump conversation
create function public.guard_message() returns trigger language plpgsql security definer set search_path = public as $$
declare other uuid; ctype text;
begin
  if tg_op = 'INSERT' then
    select type into ctype from conversations where id = new.conversation_id;
    if ctype = 'direct' then
      select user_id into other from conversation_members where conversation_id = new.conversation_id and user_id <> new.sender_id;
      if exists (select 1 from user_blocks where (blocker_id = other and blocked_id = new.sender_id) or (blocker_id = new.sender_id and blocked_id = other)) then
        raise exception 'messaging_blocked';
      end if;
    end if;
    if (select count(*) from messages where sender_id = new.sender_id and created_at > now() - interval '10 seconds') >= 8 then
      raise exception 'rate_limited';
    end if;
    update conversations set updated_at = now() where id = new.conversation_id;
    -- a new message revives the conversation for members who hid it
    update conversation_members set deleted_at = null where conversation_id = new.conversation_id and deleted_at is not null;
  else
    new.updated_at = now();
  end if;
  return new;
end $$;
create trigger trg_guard_message before insert or update on public.messages for each row execute function public.guard_message();

-- Start (or reuse) a direct conversation
create function public.start_direct_conversation(other uuid) returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); key text; cid uuid;
begin
  if me is null or other is null or other = me then raise exception 'invalid_user'; end if;
  if exists (select 1 from user_blocks where (blocker_id = other and blocked_id = me) or (blocker_id = me and blocked_id = other)) then raise exception 'messaging_blocked'; end if;
  key := least(me::text, other::text) || ':' || greatest(me::text, other::text);
  select id into cid from conversations where direct_key = key;
  if cid is null then
    insert into conversations (type, direct_key, created_by) values ('direct', key, me) on conflict (direct_key) do nothing returning id into cid;
    if cid is null then select id into cid from conversations where direct_key = key; end if;
    insert into conversation_members (conversation_id, user_id) values (cid, me), (cid, other) on conflict do nothing;
  else
    update conversation_members set deleted_at = null where conversation_id = cid and user_id = me;
  end if;
  return cid;
end $$;

-- Create a group; caller becomes admin
create function public.create_group(p_title text, p_members uuid[], p_project uuid default null) returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); cid uuid; u uuid;
begin
  if me is null or coalesce(char_length(trim(p_title)),0) < 2 then raise exception 'invalid_group'; end if;
  insert into conversations (type, title, created_by, project_id) values ('group', trim(p_title), me, p_project) returning id into cid;
  insert into conversation_members (conversation_id, user_id, role) values (cid, me, 'admin');
  foreach u in array coalesce(p_members, '{}') loop
    if u <> me and not exists (select 1 from user_blocks where (blocker_id = u and blocked_id = me) or (blocker_id = me and blocked_id = u)) then
      insert into conversation_members (conversation_id, user_id) values (cid, u) on conflict do nothing;
    end if;
  end loop;
  return cid;
end $$;

create function public.set_member_role(cid uuid, uid uuid, new_role text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_group_admin(cid) or new_role not in ('member','admin') then raise exception 'forbidden'; end if;
  update conversation_members set role = new_role where conversation_id = cid and user_id = uid;
end $$;

-- Per-member unread counts (own messages never count)
create function public.unread_counts() returns table (conversation_id uuid, unread bigint) language sql stable security invoker as $$
  select m.conversation_id, count(msg.id)
  from conversation_members m
  left join messages msg on msg.conversation_id = m.conversation_id and msg.created_at > m.last_read_at and msg.sender_id <> m.user_id and msg.deleted_at is null
  where m.user_id = auth.uid() and m.deleted_at is null
  group by m.conversation_id
$$;

grant execute on function public.start_direct_conversation, public.create_group, public.set_member_role, public.unread_counts to authenticated;

-- Realtime (typing and online presence use Realtime presence/broadcast channels, no tables needed)
alter publication supabase_realtime add table public.messages, public.message_reactions, public.conversation_members;

-- Private attachment bucket: first path segment must be the conversation id
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('message-attachments', 'message-attachments', false, 10485760,
  array['image/png','image/jpeg','image/webp','image/gif','application/pdf','text/plain','text/markdown','application/json'])
on conflict (id) do nothing;

create policy att_obj_read on storage.objects for select to authenticated
  using (bucket_id = 'message-attachments' and public.is_member(((storage.foldername(name))[1])::uuid));
create policy att_obj_write on storage.objects for insert to authenticated
  with check (bucket_id = 'message-attachments' and public.is_member(((storage.foldername(name))[1])::uuid));
-- Serve files with supabase.storage.from('message-attachments').createSignedUrl(path, 60); never getPublicUrl.
