-- IdeaHub Phase 2: team workspace, collaborative idea versions, polls.
-- ASSUMED EXISTING SCHEMA (adjust names if yours differ):
--   public.ideas(id uuid pk, owner_id uuid, title text, description text, visibility text in ('public','private','collaborators'))
--   public.projects(id uuid pk, idea_id uuid)
--   public.project_members(project_id uuid, user_id uuid, role text in ('owner','admin','member','viewer'))
-- Run after 001_messaging.sql. Test on staging first.

-- ---------- helpers ----------
create function public.project_role(pid uuid) returns text language sql stable security definer set search_path = public as
$$ select role from project_members where project_id = pid and user_id = auth.uid() $$;
create function public.can_edit_project(pid uuid) returns boolean language sql stable security definer set search_path = public as
$$ select coalesce(public.project_role(pid) in ('owner','admin','member'), false) $$;
create function public.can_manage_project(pid uuid) returns boolean language sql stable security definer set search_path = public as
$$ select coalesce(public.project_role(pid) in ('owner','admin'), false) $$;

create table public.idea_collaborators (
  idea_id uuid not null references public.ideas(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  role text not null default 'commenter' check (role in ('editor','commenter','viewer')),
  invited_by uuid references public.profiles(id),
  created_at timestamptz not null default now(),
  primary key (idea_id, user_id)
);

create function public.can_view_idea(iid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from ideas i where i.id = iid and (
    i.visibility = 'public' or i.owner_id = auth.uid()
    or exists (select 1 from idea_collaborators c where c.idea_id = i.id and c.user_id = auth.uid()))) $$;
create function public.can_edit_idea(iid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from ideas i where i.id = iid and (i.owner_id = auth.uid()
    or exists (select 1 from idea_collaborators c where c.idea_id = i.id and c.user_id = auth.uid() and c.role = 'editor'))) $$;

alter table public.idea_collaborators enable row level security;
create policy collab_select on public.idea_collaborators for select using (user_id = auth.uid() or public.can_edit_idea(idea_id));
create policy collab_manage on public.idea_collaborators for all
  using (exists (select 1 from ideas i where i.id = idea_id and i.owner_id = auth.uid()))
  with check (exists (select 1 from ideas i where i.id = idea_id and i.owner_id = auth.uid()));

-- ---------- idea versions, events, proposals (history is append-only) ----------
create table public.idea_versions (
  id uuid primary key default gen_random_uuid(),
  idea_id uuid not null references public.ideas(id) on delete cascade,
  version_no int not null,
  title text not null,
  body text not null,
  author_id uuid references public.profiles(id),
  note text,
  restored_from int,
  created_at timestamptz not null default now(),
  unique (idea_id, version_no)
);
create table public.idea_events (
  id uuid primary key default gen_random_uuid(),
  idea_id uuid not null references public.ideas(id) on delete cascade,
  actor_id uuid references public.profiles(id),
  type text not null,                         -- created, proposal_accepted, proposal_rejected, version_restored, ...
  payload jsonb not null default '{}',
  created_at timestamptz not null default now()
);
create index on public.idea_events (idea_id, created_at desc);
create table public.idea_proposals (
  id uuid primary key default gen_random_uuid(),
  idea_id uuid not null references public.ideas(id) on delete cascade,
  author_id uuid not null references public.profiles(id),
  base_version int not null,
  proposed_title text check (char_length(proposed_title) <= 120),
  proposed_body text check (char_length(proposed_body) <= 20000),
  rationale text not null check (char_length(rationale) between 5 and 2000),
  section text,                                -- which section the proposal targets
  status text not null default 'pending' check (status in ('pending','accepted','rejected')),
  decided_by uuid references public.profiles(id),
  decided_at timestamptz,
  created_at timestamptz not null default now(),
  check (proposed_title is not null or proposed_body is not null)
);
create index on public.idea_proposals (idea_id, status);

alter table public.idea_versions enable row level security;
alter table public.idea_events enable row level security;
alter table public.idea_proposals enable row level security;
create policy ver_select on public.idea_versions for select using (public.can_view_idea(idea_id));
create policy evt_select on public.idea_events for select using (public.can_view_idea(idea_id));
create policy prop_select on public.idea_proposals for select using (public.can_view_idea(idea_id));
create policy prop_insert on public.idea_proposals for insert with check (author_id = auth.uid() and status = 'pending' and public.can_view_idea(idea_id));
-- no insert/update/delete on versions or events from clients: only the functions below write them

create function public.idea_first_version() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into idea_versions (idea_id, version_no, title, body, author_id, note) values (new.id, 1, new.title, coalesce(new.description,''), new.owner_id, 'Original');
  insert into idea_events (idea_id, actor_id, type) values (new.id, new.owner_id, 'created');
  return new;
end $$;
create trigger trg_idea_first_version after insert on public.ideas for each row execute function public.idea_first_version();

create function public.accept_proposal(pid uuid) returns int language plpgsql security definer set search_path = public as $$
declare p idea_proposals; cur idea_versions; n int;
begin
  select * into p from idea_proposals where id = pid for update;
  if not found or p.status <> 'pending' then raise exception 'not_pending'; end if;
  perform 1 from ideas where id = p.idea_id for update;           -- serialize version numbering
  if not public.can_edit_idea(p.idea_id) then raise exception 'forbidden'; end if;
  select * into cur from idea_versions where idea_id = p.idea_id order by version_no desc limit 1;
  if p.base_version <> cur.version_no then raise exception 'stale_base'; end if;   -- proposer must rebase
  n := cur.version_no + 1;
  insert into idea_versions (idea_id, version_no, title, body, author_id, note)
    values (p.idea_id, n, coalesce(p.proposed_title, cur.title), coalesce(p.proposed_body, cur.body), p.author_id, p.rationale);
  update ideas set title = coalesce(p.proposed_title, title), description = coalesce(p.proposed_body, description) where id = p.idea_id;
  update idea_proposals set status = 'accepted', decided_by = auth.uid(), decided_at = now() where id = pid;
  insert into idea_events (idea_id, actor_id, type, payload) values (p.idea_id, auth.uid(), 'proposal_accepted', jsonb_build_object('proposal', pid, 'version', n, 'author', p.author_id));
  return n;
end $$;

create function public.reject_proposal(pid uuid) returns void language plpgsql security definer set search_path = public as $$
declare p idea_proposals;
begin
  select * into p from idea_proposals where id = pid for update;
  if not found or p.status <> 'pending' then raise exception 'not_pending'; end if;
  if not public.can_edit_idea(p.idea_id) then raise exception 'forbidden'; end if;
  update idea_proposals set status = 'rejected', decided_by = auth.uid(), decided_at = now() where id = pid;
  insert into idea_events (idea_id, actor_id, type, payload) values (p.idea_id, auth.uid(), 'proposal_rejected', jsonb_build_object('proposal', pid));
end $$;

-- Restore = append a new version copying an old one; nothing is overwritten
create function public.restore_version(iid uuid, v int) returns int language plpgsql security definer set search_path = public as $$
declare old idea_versions; n int;
begin
  perform 1 from ideas where id = iid for update;
  if not public.can_edit_idea(iid) then raise exception 'forbidden'; end if;
  select * into old from idea_versions where idea_id = iid and version_no = v;
  if not found then raise exception 'version_not_found'; end if;
  select max(version_no) + 1 into n from idea_versions where idea_id = iid;
  insert into idea_versions (idea_id, version_no, title, body, author_id, note, restored_from) values (iid, n, old.title, old.body, auth.uid(), 'Restored version ' || v, v);
  update ideas set title = old.title, description = old.body where id = iid;
  insert into idea_events (idea_id, actor_id, type, payload) values (iid, auth.uid(), 'version_restored', jsonb_build_object('from', v, 'version', n));
  return n;
end $$;

-- ---------- workspace: tasks, comments, milestones, documents, activity ----------
create table public.project_tasks (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete cascade,
  title text not null check (char_length(title) between 2 and 160),
  description text check (char_length(description) <= 5000),
  status text not null default 'backlog' check (status in ('backlog','todo','in_progress','review','done')),
  priority text not null default 'medium' check (priority in ('low','medium','high','urgent')),
  assignee_id uuid references public.profiles(id) on delete set null,
  due_date date,
  labels text[] not null default '{}',
  position double precision not null default 0,
  milestone_id uuid,
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on public.project_tasks (project_id, status, position);
create index on public.project_tasks (assignee_id);

create table public.project_milestones (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete cascade,
  title text not null check (char_length(title) between 2 and 120),
  due_date date,
  completed_at timestamptz,
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);
alter table public.project_tasks add constraint tasks_milestone_fk foreign key (milestone_id) references public.project_milestones(id) on delete set null;

create table public.task_comments (
  id uuid primary key default gen_random_uuid(),
  task_id uuid not null references public.project_tasks(id) on delete cascade,
  author_id uuid not null references public.profiles(id),
  body text not null check (char_length(body) between 1 and 3000),
  created_at timestamptz not null default now()
);
create index on public.task_comments (task_id, created_at);

create table public.project_documents (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete cascade,
  title text not null,
  file_path text not null,                    -- private bucket 'project-files', first folder = project id
  mime_type text not null,
  file_size integer not null check (file_size between 1 and 20971520),
  uploaded_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);
create table public.project_activity (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete cascade,
  actor_id uuid references public.profiles(id),
  type text not null,
  payload jsonb not null default '{}',
  created_at timestamptz not null default now()
);
create index on public.project_activity (project_id, created_at desc);

alter table public.project_tasks enable row level security;
alter table public.project_milestones enable row level security;
alter table public.task_comments enable row level security;
alter table public.project_documents enable row level security;
alter table public.project_activity enable row level security;

create policy task_select on public.project_tasks for select using (public.project_role(project_id) is not null);   -- viewers can read
create policy task_insert on public.project_tasks for insert with check (created_by = auth.uid() and public.can_edit_project(project_id));
create policy task_update on public.project_tasks for update using (public.can_edit_project(project_id)) with check (public.can_edit_project(project_id));
create policy task_delete on public.project_tasks for delete using (public.can_manage_project(project_id));
create policy ms_select on public.project_milestones for select using (public.project_role(project_id) is not null);
create policy ms_write on public.project_milestones for all using (public.can_manage_project(project_id)) with check (public.can_manage_project(project_id));
create policy tc_select on public.task_comments for select using (exists (select 1 from project_tasks t where t.id = task_id and public.project_role(t.project_id) is not null));
create policy tc_insert on public.task_comments for insert with check (author_id = auth.uid() and exists (select 1 from project_tasks t where t.id = task_id and public.can_edit_project(t.project_id)));
create policy tc_delete on public.task_comments for delete using (author_id = auth.uid());
create policy doc_select on public.project_documents for select using (public.project_role(project_id) is not null);
create policy doc_insert on public.project_documents for insert with check (uploaded_by = auth.uid() and public.can_edit_project(project_id));
create policy doc_delete on public.project_documents for delete using (uploaded_by = auth.uid() or public.can_manage_project(project_id));
create policy act_select on public.project_activity for select using (public.project_role(project_id) is not null);

-- Only owners/admins may assign tasks to other people; members may take a task for themselves
create function public.guard_task() returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.updated_at = now();
  if new.assignee_id is not null and new.assignee_id <> auth.uid()
     and (tg_op = 'INSERT' or new.assignee_id is distinct from old.assignee_id)
     and not public.can_manage_project(new.project_id) then
    raise exception 'assign_forbidden';
  end if;
  if new.assignee_id is not null and not exists (select 1 from project_members where project_id = new.project_id and user_id = new.assignee_id and role <> 'viewer') then
    raise exception 'assignee_not_member';
  end if;
  if tg_op = 'UPDATE' then
    new.project_id = old.project_id; new.created_by = old.created_by;
    if new.status is distinct from old.status then
      insert into project_activity (project_id, actor_id, type, payload) values (new.project_id, auth.uid(), 'task_status', jsonb_build_object('task', new.id, 'from', old.status, 'to', new.status));
    end if;
  else
    insert into project_activity (project_id, actor_id, type, payload) values (new.project_id, auth.uid(), 'task_created', jsonb_build_object('task', new.id));
  end if;
  return new;
end $$;
create trigger trg_guard_task before insert or update on public.project_tasks for each row execute function public.guard_task();

create view public.project_progress with (security_invoker = true) as
  select project_id, count(*) filter (where status = 'done')::float / nullif(count(*), 0) as ratio, count(*) as total
  from public.project_tasks group by project_id;

-- ---------- polls ----------
create table public.polls (
  id uuid primary key default gen_random_uuid(),
  idea_id uuid not null references public.ideas(id) on delete cascade,
  question text not null check (char_length(question) between 5 and 300),
  allow_multiple boolean not null default false,
  is_anonymous boolean not null default false,
  closes_at timestamptz,
  results_published boolean not null default false,
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);
create table public.poll_options (
  id uuid primary key default gen_random_uuid(),
  poll_id uuid not null references public.polls(id) on delete cascade,
  label text not null check (char_length(label) between 1 and 160),
  position int not null default 0
);
create table public.poll_votes (
  id uuid primary key default gen_random_uuid(),
  poll_id uuid not null references public.polls(id) on delete cascade,
  option_id uuid not null references public.poll_options(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (option_id, user_id)                   -- no duplicate vote on the same option
);
create index on public.poll_votes (poll_id);

alter table public.polls enable row level security;
alter table public.poll_options enable row level security;
alter table public.poll_votes enable row level security;
create policy poll_select on public.polls for select using (public.can_view_idea(idea_id));
create policy poll_insert on public.polls for insert with check (created_by = auth.uid() and public.can_edit_idea(idea_id));
create policy poll_update on public.polls for update using (public.can_edit_idea(idea_id)) with check (public.can_edit_idea(idea_id));
create policy opt_select on public.poll_options for select using (exists (select 1 from polls p where p.id = poll_id and public.can_view_idea(p.idea_id)));
create policy opt_write on public.poll_options for all
  using (exists (select 1 from polls p where p.id = poll_id and public.can_edit_idea(p.idea_id)) and not exists (select 1 from poll_votes v where v.poll_id = poll_options.poll_id))
  with check (exists (select 1 from polls p where p.id = poll_id and public.can_edit_idea(p.idea_id)));
create policy vote_select_own on public.poll_votes for select using (user_id = auth.uid());   -- nobody sees other voters
create policy vote_insert on public.poll_votes for insert with check (user_id = auth.uid() and exists (select 1 from polls p where p.id = poll_id and public.can_view_idea(p.idea_id)));
create policy vote_delete_own on public.poll_votes for delete using (user_id = auth.uid() and exists (select 1 from polls p where p.id = poll_id and (p.closes_at is null or p.closes_at > now())));

create function public.guard_vote() returns trigger language plpgsql security definer set search_path = public as $$
declare p polls;
begin
  select * into p from polls where id = new.poll_id;
  if p.closes_at is not null and p.closes_at <= now() then raise exception 'poll_closed'; end if;
  if not exists (select 1 from poll_options where id = new.option_id and poll_id = new.poll_id) then raise exception 'bad_option'; end if;
  if not p.allow_multiple and exists (select 1 from poll_votes where poll_id = new.poll_id and user_id = new.user_id) then raise exception 'already_voted'; end if;
  return new;
end $$;
create trigger trg_guard_vote before insert on public.poll_votes for each row execute function public.guard_vote();

-- Counts only; voters are never exposed. Visible to the owner always, to others once the poll is closed or results are published.
create function public.poll_results(pid uuid) returns table (option_id uuid, label text, votes bigint) language plpgsql stable security definer set search_path = public as $$
declare p polls;
begin
  select * into p from polls where id = pid;
  if not found or not public.can_view_idea(p.idea_id) then raise exception 'forbidden'; end if;
  if not (public.can_edit_idea(p.idea_id) or p.results_published or (p.closes_at is not null and p.closes_at <= now())
          or exists (select 1 from poll_votes where poll_id = pid and user_id = auth.uid())) then raise exception 'results_hidden'; end if;
  return query select o.id, o.label, count(v.id) from poll_options o left join poll_votes v on v.option_id = o.id where o.poll_id = pid group by o.id, o.label, o.position order by o.position;
end $$;

grant execute on function public.accept_proposal, public.reject_proposal, public.restore_version, public.poll_results to authenticated;
alter publication supabase_realtime add table public.project_tasks, public.project_activity;

-- Private bucket for project documents (first path segment = project id)
insert into storage.buckets (id, name, public, file_size_limit) values ('project-files', 'project-files', false, 20971520) on conflict (id) do nothing;
create policy pf_read on storage.objects for select to authenticated using (bucket_id = 'project-files' and public.project_role(((storage.foldername(name))[1])::uuid) is not null);
create policy pf_write on storage.objects for insert to authenticated with check (bucket_id = 'project-files' and public.can_edit_project(((storage.foldername(name))[1])::uuid));

-- Widen base policies now that the helpers exist
drop policy if exists ideas_select on public.ideas;
create policy ideas_select on public.ideas for select using (public.can_view_idea(id));
create policy pm_select_team on public.project_members for select using (public.project_role(project_id) is not null);
