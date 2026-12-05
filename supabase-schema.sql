-- Abyss Client social backend — run this entire file in Supabase SQL Editor.
-- Use only the project's anon/publishable key in the browser. Never expose service_role.
create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique check (username ~ '^[A-Za-z0-9_]{3,20}$'),
  last_seen_at timestamptz,
  created_at timestamptz not null default now()
);
create or replace function public.new_abyss_profile()
returns trigger language plpgsql security definer set search_path=public as $$
declare candidate text;
begin
  candidate := 'Player_' || substr(replace(new.id::text,'-',''),1,8);
  insert into public.profiles(id,username) values(new.id,candidate)
  on conflict (id) do nothing;
  return new;
end; $$;
drop trigger if exists abyss_auth_user_created on auth.users;
create trigger abyss_auth_user_created after insert on auth.users
for each row execute procedure public.new_abyss_profile();

create table if not exists public.friend_requests (
  id uuid primary key default gen_random_uuid(),
  sender_id uuid not null references public.profiles(id) on delete cascade,
  receiver_id uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'pending' check(status in ('pending','accepted','declined','cancelled')),
  created_at timestamptz not null default now(),
  unique(sender_id,receiver_id),
  check(sender_id <> receiver_id)
);
create table if not exists public.friendships (
  user_a uuid not null references public.profiles(id) on delete cascade,
  user_b uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key(user_a,user_b),
  check(user_a < user_b)
);
create or replace function public.abyss_friendship_on_accept()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.status='accepted' and old.status is distinct from 'accepted' then
    insert into public.friendships(user_a,user_b)
    values(least(new.sender_id,new.receiver_id),greatest(new.sender_id,new.receiver_id))
    on conflict do nothing;
  end if;
  return new;
end; $$;
drop trigger if exists abyss_friendship_accept on public.friend_requests;
create trigger abyss_friendship_accept after update of status on public.friend_requests
for each row execute procedure public.abyss_friendship_on_accept();

create table if not exists public.conversations (
  id uuid primary key default gen_random_uuid(),
  is_group boolean not null default false,
  title text,
  created_by uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);
create table if not exists public.conversation_members (
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key(conversation_id,user_id)
);
create or replace function public.abyss_is_conversation_member(cid uuid, uid uuid default auth.uid())
returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from public.conversation_members where conversation_id=cid and user_id=uid);
$$;
create or replace function public.abyss_check_conversation_member()
returns trigger language plpgsql security definer set search_path=public as $$
declare creator uuid;
begin
  select created_by into creator from public.conversations where id=new.conversation_id;
  if creator is distinct from auth.uid() then
    raise exception 'Only the conversation creator can add members';
  end if;
  if new.user_id <> auth.uid() and not exists (
    select 1 from public.friendships f
    where (f.user_a=auth.uid() and f.user_b=new.user_id)
       or (f.user_b=auth.uid() and f.user_a=new.user_id)
  ) then raise exception 'You can only start a chat with a friend'; end if;
  return new;
end; $$;
drop trigger if exists abyss_conversation_member_guard on public.conversation_members;
create trigger abyss_conversation_member_guard before insert on public.conversation_members
for each row execute procedure public.abyss_check_conversation_member();

create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  sender_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check(char_length(body) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index if not exists abyss_messages_conversation_created on public.messages(conversation_id,created_at desc);

create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null check(kind in ('friend_request','message','party_invite','system')),
  payload jsonb not null default '{}'::jsonb,
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create table if not exists public.parties (
  id uuid primary key default gen_random_uuid(),
  leader_id uuid not null references public.profiles(id) on delete cascade,
  name text not null default 'Abyss Party' check(char_length(name) between 1 and 40),
  created_at timestamptz not null default now()
);
create table if not exists public.party_members (
  party_id uuid not null references public.parties(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'invited' check(status in ('invited','joined')),
  created_at timestamptz not null default now(),
  primary key(party_id,user_id)
);

alter table public.profiles enable row level security;
alter table public.friend_requests enable row level security;
alter table public.friendships enable row level security;
alter table public.conversations enable row level security;
alter table public.conversation_members enable row level security;
alter table public.messages enable row level security;
alter table public.notifications enable row level security;
alter table public.parties enable row level security;
alter table public.party_members enable row level security;

drop policy if exists "Profiles are searchable by signed-in users" on public.profiles;
create policy "Profiles are searchable by signed-in users" on public.profiles for select to authenticated using(true);
drop policy if exists "Users update their own profile" on public.profiles;
create policy "Users update their own profile" on public.profiles for update to authenticated using(id=auth.uid()) with check(id=auth.uid());

drop policy if exists "Users view their friend requests" on public.friend_requests;
create policy "Users view their friend requests" on public.friend_requests for select to authenticated using(sender_id=auth.uid() or receiver_id=auth.uid());
drop policy if exists "Users send friend requests" on public.friend_requests;
create policy "Users send friend requests" on public.friend_requests for insert to authenticated with check(sender_id=auth.uid() and receiver_id<>auth.uid() and status='pending');
drop policy if exists "Receivers respond to friend requests" on public.friend_requests;
create policy "Receivers respond to friend requests" on public.friend_requests for update to authenticated using(receiver_id=auth.uid() and status='pending') with check(receiver_id=auth.uid() and status in ('accepted','declined'));

drop policy if exists "Friends can see their friendship" on public.friendships;
create policy "Friends can see their friendship" on public.friendships for select to authenticated using(user_a=auth.uid() or user_b=auth.uid());

drop policy if exists "Members view conversations" on public.conversations;
create policy "Members view conversations" on public.conversations for select to authenticated using(public.abyss_is_conversation_member(id));
drop policy if exists "Users create conversations" on public.conversations;
create policy "Users create conversations" on public.conversations for insert to authenticated with check(created_by=auth.uid());
drop policy if exists "Members view conversation members" on public.conversation_members;
create policy "Members view conversation members" on public.conversation_members for select to authenticated using(public.abyss_is_conversation_member(conversation_id));
drop policy if exists "Conversation creator adds members" on public.conversation_members;
create policy "Conversation creator adds members" on public.conversation_members for insert to authenticated with check(exists(select 1 from public.conversations c where c.id=conversation_id and c.created_by=auth.uid()));

drop policy if exists "Members read messages" on public.messages;
create policy "Members read messages" on public.messages for select to authenticated using(public.abyss_is_conversation_member(conversation_id));
drop policy if exists "Members send their own messages" on public.messages;
create policy "Members send their own messages" on public.messages for insert to authenticated with check(sender_id=auth.uid() and public.abyss_is_conversation_member(conversation_id));

drop policy if exists "Users read own notifications" on public.notifications;
create policy "Users read own notifications" on public.notifications for select to authenticated using(user_id=auth.uid());
drop policy if exists "Users mark own notifications read" on public.notifications;
create policy "Users mark own notifications read" on public.notifications for update to authenticated using(user_id=auth.uid()) with check(user_id=auth.uid());

create or replace function public.abyss_is_party_member(pid uuid, uid uuid default auth.uid())
returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from public.party_members where party_id=pid and user_id=uid);
$$;
drop policy if exists "Party members see parties" on public.parties;
create policy "Party members see parties" on public.parties for select to authenticated using(leader_id=auth.uid() or public.abyss_is_party_member(id));
drop policy if exists "Users create parties" on public.parties;
create policy "Users create parties" on public.parties for insert to authenticated with check(leader_id=auth.uid());
drop policy if exists "Party leader invites members" on public.party_members;
create policy "Party leader invites members" on public.party_members for insert to authenticated with check(exists(select 1 from public.parties p where p.id=party_id and p.leader_id=auth.uid()));
drop policy if exists "Party members view membership" on public.party_members;
create policy "Party members view membership" on public.party_members for select to authenticated using(user_id=auth.uid() or exists(select 1 from public.parties p where p.id=party_id and p.leader_id=auth.uid()));
drop policy if exists "Invited users respond to party" on public.party_members;
create policy "Invited users respond to party" on public.party_members for update to authenticated using(user_id=auth.uid()) with check(user_id=auth.uid() and status='joined');

-- Enable realtime for live direct messages and incoming friend requests.
do $$ begin
  alter publication supabase_realtime add table public.messages;
exception when duplicate_object then null; when undefined_object then null; end $$;
do $$ begin
  alter publication supabase_realtime add table public.friend_requests;
exception when duplicate_object then null; when undefined_object then null; end $$;

-- Profile usernames are generated automatically (Player_xxxxxxxx). Users can change them
-- through the Supabase Table Editor or a future in-client profile editor.


-- Public Abyss community server directory. Anyone can read; signed-in users can submit and remove only their own listings.
create table if not exists public.community_servers (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  name text not null check(char_length(name) between 1 and 48),
  address text not null check(char_length(address) between 1 and 255 and address !~ '[[:space:]<>]'),
  platform text not null check(platform in ('Eaglercraft','Java Edition','Both / unsure')),
  description text check(description is null or char_length(description)<=120),
  created_at timestamptz not null default now()
);
create index if not exists abyss_community_servers_created on public.community_servers(created_at desc);
alter table public.community_servers enable row level security;
grant select on public.community_servers to anon, authenticated;
grant insert, delete on public.community_servers to authenticated;
drop policy if exists "Anyone can view community servers" on public.community_servers;
create policy "Anyone can view community servers" on public.community_servers for select to anon, authenticated using(true);
drop policy if exists "Signed-in users share their own servers" on public.community_servers;
create policy "Signed-in users share their own servers" on public.community_servers for insert to authenticated with check(owner_id=auth.uid());
drop policy if exists "Owners remove their own shared servers" on public.community_servers;
create policy "Owners remove their own shared servers" on public.community_servers for delete to authenticated using(owner_id=auth.uid());
do $$ begin
  alter publication supabase_realtime add table public.community_servers;
exception when duplicate_object then null; when undefined_object then null; end $$;

-- WebRTC voice-call signaling. Audio stays peer-to-peer; Supabase stores only
-- short-lived connection setup messages (SDP/ICE), never microphone audio.
create table if not exists public.voice_signals (
  id uuid primary key default gen_random_uuid(),
  from_id uuid not null references public.profiles(id) on delete cascade,
  to_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null check(kind in ('offer','answer','ice','hangup','busy')),
  payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  check(from_id <> to_id)
);
create index if not exists abyss_voice_signals_to_created on public.voice_signals(to_id,created_at desc);
alter table public.voice_signals enable row level security;
grant select,insert on public.voice_signals to authenticated;
drop policy if exists "Call participants read voice signals" on public.voice_signals;
create policy "Call participants read voice signals" on public.voice_signals
for select to authenticated using(from_id=auth.uid() or to_id=auth.uid());
drop policy if exists "Friends exchange voice signals" on public.voice_signals;
create policy "Friends exchange voice signals" on public.voice_signals
for insert to authenticated with check(
  from_id=auth.uid() and exists(
    select 1 from public.friendships f
    where (f.user_a=auth.uid() and f.user_b=to_id)
       or (f.user_b=auth.uid() and f.user_a=to_id)
  )
);
do $$ begin
  alter publication supabase_realtime add table public.voice_signals;
exception when duplicate_object then null; when undefined_object then null; end $$;

-- Explicit API privileges for Abyss Social.
-- RLS policies above still restrict which rows each signed-in player can access.
grant usage on schema public to authenticated;
grant select on public.profiles to authenticated;
grant update on public.profiles to authenticated;
grant select, insert, update on public.friend_requests to authenticated;
grant select on public.friendships to authenticated;
grant select, insert on public.conversations to authenticated;
grant select, insert on public.conversation_members to authenticated;
grant select, insert on public.messages to authenticated;
grant select, insert, update on public.notifications to authenticated;
grant select, insert on public.parties to authenticated;
grant select, insert, update on public.party_members to authenticated;
