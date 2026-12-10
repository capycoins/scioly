-- Capybara Science Olympiad: run once in the Supabase SQL editor (project: capycoins).
-- Adds new practice_* tables and functions. Reuses your existing profiles.total_cents and partner_credits.

create table public.practice_questions (
  id uuid primary key, event text not null, division text, difficulty real,
  question text not null, options jsonb not null, subtopics text[] default '{}',
  tournament text, base52 text
);
create index practice_questions_event_idx on public.practice_questions (event);
create table public.practice_answers (id uuid primary key references public.practice_questions(id) on delete cascade, answers jsonb not null);
create table public.practice_attempts (
  user_id uuid references auth.users(id) on delete cascade,
  question_id uuid references public.practice_questions(id) on delete cascade,
  correct boolean not null, created_at timestamptz not null default now(),
  primary key (user_id, question_id)
);
create table public.practice_admins (user_id uuid primary key references auth.users(id) on delete cascade);
create table public.practice_settings (
  id int primary key default 1 check (id = 1), rewards_enabled boolean not null default true,
  user_daily_cap_cents bigint not null default 50000,
  easy_cents bigint not null default 500, medium_cents bigint not null default 1000, hard_cents bigint not null default 1500
);
insert into public.practice_settings default values;

alter table public.practice_questions enable row level security;
alter table public.practice_answers enable row level security;    -- no policies: the browser can never read these
alter table public.practice_attempts enable row level security;
alter table public.practice_admins enable row level security;
alter table public.practice_settings enable row level security;
create policy "read practice questions" on public.practice_questions for select using (true);
create policy "read own practice attempts" on public.practice_attempts for select using (auth.uid() = user_id);
revoke all on public.practice_answers, public.practice_admins, public.practice_settings from anon, authenticated;
revoke insert, update, delete on public.practice_questions, public.practice_attempts from anon, authenticated;

-- A private "Capy Practice" partner site: gives practice payouts their own daily cap and audit trail.
-- Its key hash is random and unknown, so nobody can use it as a partner key.
insert into public.partner_sites (name, key_hash, max_per_call_cents, max_per_day_cents, enabled)
select 'Capy Practice', encode(extensions.digest(extensions.gen_random_bytes(32)::text, 'sha256'), 'hex'), 2000, 500000, true
where not exists (select 1 from public.partner_sites where name = 'Capy Practice');

create function public.list_events() returns table (event text, n bigint)
language sql stable as $$ select q.event, count(*) from public.practice_questions q group by q.event order by q.event $$;

create function public.get_questions(p_event text, p_limit int default 10, p_band text default null)
returns table (id uuid, question text, options jsonb, difficulty real, division text, subtopics text[])
language sql stable as $$
  select q.id, q.question, q.options, q.difficulty, q.division, q.subtopics from public.practice_questions q
  where q.event = p_event
    and (p_band is null or (p_band = 'easy' and q.difficulty < .45) or (p_band = 'medium' and q.difficulty >= .45 and q.difficulty < .65) or (p_band = 'hard' and q.difficulty >= .65))
  order by random() limit least(p_limit, 25) $$;

create function public.is_admin() returns boolean language sql stable security definer set search_path = public as
$$ select exists (select 1 from public.practice_admins where user_id = auth.uid()) $$;

create function public.submit_answer(p_question uuid, p_selected int[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid(); s public.partner_sites%rowtype; cfg public.practice_settings%rowtype;
  ans jsonb; d real; ok boolean; fresh boolean; reward bigint := 0; capped boolean := false;
  site_used bigint; user_used bigint; bal bigint;
begin
  if uid is null then raise exception 'Sign in required'; end if;
  select * into s from public.partner_sites where name = 'Capy Practice' and enabled for update;  -- serialises daily-limit checks
  select * into cfg from public.practice_settings;
  select a.answers, q.difficulty into ans, d
    from public.practice_answers a join public.practice_questions q on q.id = a.id where a.id = p_question;
  if ans is null then raise exception 'Unknown question'; end if;

  ok := (select coalesce(array_agg(x::int order by x::int), '{}'::int[]) from jsonb_array_elements_text(ans) x)
      = (select coalesce(array_agg(v order by v), '{}'::int[]) from unnest(p_selected) v);
  insert into public.practice_attempts (user_id, question_id, correct) values (uid, p_question, ok) on conflict do nothing;
  fresh := found;   -- only a question's first attempt can earn

  if ok and fresh and s.id is not null and cfg.rewards_enabled then
    reward := case when d < 0.45 then cfg.easy_cents when d < 0.65 then cfg.medium_cents else cfg.hard_cents end;
    select coalesce(sum(amount_cents), 0) into site_used from public.partner_credits
      where site_id = s.id and created_at > now() - interval '24 hours';
    select coalesce(sum(amount_cents), 0) into user_used from public.partner_credits
      where site_id = s.id and user_id = uid and created_at > now() - interval '24 hours';
    if reward <= 0 then
      reward := 0;
    elsif site_used + reward > s.max_per_day_cents or user_used + reward > cfg.user_daily_cap_cents then
      capped := true; reward := 0;
    else
      insert into public.partner_credits (site_id, user_id, amount_cents, idempotency_key, reason)
      values (s.id, uid, reward, 'practice:' || uid || ':' || p_question, 'Practice question')
      on conflict (site_id, idempotency_key) do nothing;
      if found then
        insert into public.profiles (id) values (uid) on conflict (id) do nothing;
        update public.profiles set total_cents = total_cents + reward, updated_at = now() where id = uid;
      else reward := 0; end if;
    end if;
  end if;

  select total_cents into bal from public.profiles where id = uid;
  return jsonb_build_object('correct', ok, 'answers', ans, 'reward', reward / 100.0, 'capped', capped, 'balance', coalesce(bal, 0) / 100.0);
end $$;

create function public.my_stats() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare uid uuid := auth.uid(); cfg public.practice_settings%rowtype;
begin
  if uid is null then raise exception 'Sign in required'; end if;
  select * into cfg from public.practice_settings;
  return jsonb_build_object(
    'username', (select username from public.profiles where id = uid),
    'balance', coalesce((select total_cents from public.profiles where id = uid), 0) / 100.0,
    'answered', (select count(*) from public.practice_attempts where user_id = uid),
    'correct', (select count(*) from public.practice_attempts where user_id = uid and correct),
    'earned_today', coalesce((select sum(c.amount_cents) from public.partner_credits c join public.partner_sites s on s.id = c.site_id
        where s.name = 'Capy Practice' and c.user_id = uid and c.created_at > now() - interval '24 hours'), 0) / 100.0,
    'cap', cfg.user_daily_cap_cents / 100.0, 'rewards_enabled', cfg.rewards_enabled);
end $$;

create function public.admin_overview() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare sid uuid; res jsonb;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select id into sid from public.partner_sites where name = 'Capy Practice';
  select jsonb_build_object(
    'settings', (select to_jsonb(t) from public.practice_settings t),
    'site_cap_cents', (select max_per_day_cents from public.partner_sites where id = sid),
    'questions', (select count(*) from public.practice_questions),
    'attempts', (select count(*) from public.practice_attempts),
    'correct', (select count(*) from public.practice_attempts where correct),
    'players_24h', (select count(distinct user_id) from public.practice_attempts where created_at > now() - interval '24 hours'),
    'paid_24h', coalesce((select sum(amount_cents) from public.partner_credits where site_id = sid and created_at > now() - interval '24 hours'), 0),
    'paid_total', coalesce((select sum(amount_cents) from public.partner_credits where site_id = sid), 0),
    'daily', coalesce((select jsonb_agg(jsonb_build_object('day', d, 'cents', c) order by d)
        from (select created_at::date d, sum(amount_cents) c from public.partner_credits
              where site_id = sid and created_at > now() - interval '14 days' group by 1) x), '[]'::jsonb),
    'events', coalesce((select jsonb_agg(jsonb_build_object('event', e, 'questions', n, 'attempts', a, 'correct', k) order by a desc, e)
        from (select q.event e, count(distinct q.id) n, count(t.question_id) a, count(t.question_id) filter (where t.correct) k
              from public.practice_questions q left join public.practice_attempts t on t.question_id = q.id group by q.event) y), '[]'::jsonb),
    'recent', coalesce((select jsonb_agg(jsonb_build_object('who', coalesce(p.username, 'unknown'), 'cents', r.amount_cents, 'at', r.created_at) order by r.created_at desc)
        from (select * from public.partner_credits where site_id = sid order by created_at desc limit 12) r
        left join public.profiles p on p.id = r.user_id), '[]'::jsonb)
  ) into res;
  return res;
end $$;

create function public.admin_save_settings(p jsonb) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  update public.practice_settings set
    rewards_enabled = coalesce((p->>'rewards_enabled')::boolean, rewards_enabled),
    user_daily_cap_cents = least(greatest(coalesce((p->>'user_daily_cap_cents')::bigint, user_daily_cap_cents), 0), 10000000),
    easy_cents = least(greatest(coalesce((p->>'easy_cents')::bigint, easy_cents), 0), 100000),
    medium_cents = least(greatest(coalesce((p->>'medium_cents')::bigint, medium_cents), 0), 100000),
    hard_cents = least(greatest(coalesce((p->>'hard_cents')::bigint, hard_cents), 0), 100000);
  if p ? 'site_cap_cents' then
    update public.partner_sites set max_per_day_cents = least(greatest((p->>'site_cap_cents')::bigint, 0), 100000000) where name = 'Capy Practice';
  end if;
end $$;

revoke all on function public.submit_answer(uuid, int[]), public.my_stats(), public.is_admin(), public.admin_overview(), public.admin_save_settings(jsonb) from public, anon;
grant execute on function public.submit_answer(uuid, int[]), public.my_stats(), public.is_admin(), public.admin_overview(), public.admin_save_settings(jsonb) to authenticated;

-- Make yourself an admin (change the email, run this separately after the above):
-- insert into public.practice_admins select id from auth.users where email = 'YOUR-EMAIL@example.com';
