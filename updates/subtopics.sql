-- Subtopic support. Run once in the Supabase SQL Editor, after schema.sql. No re-import needed: subtopics are already stored.

create table public.practice_hidden_subtopics (
  event text not null, subtopic text not null, primary key (event, subtopic)
);
alter table public.practice_hidden_subtopics enable row level security;   -- no policies: only the functions below touch it
revoke all on public.practice_hidden_subtopics from anon, authenticated;
grant all on public.practice_hidden_subtopics to service_role;

-- A question counts as "visible" when none of its subtopics has been hidden by an admin.
drop function if exists public.get_questions(text, int, text);
create function public.get_questions(p_event text, p_limit int default 10, p_band text default null, p_subtopics text[] default null)
returns table (id uuid, question text, options jsonb, difficulty real, division text, subtopics text[])
language sql stable security definer set search_path = public as $$
  select q.id, q.question, q.options, q.difficulty, q.division, q.subtopics from public.practice_questions q
  where q.event = p_event
    and (p_band is null or (p_band = 'easy' and q.difficulty < .45) or (p_band = 'medium' and q.difficulty >= .45 and q.difficulty < .65) or (p_band = 'hard' and q.difficulty >= .65))
    and (p_subtopics is null or q.subtopics && p_subtopics)
    and not (q.subtopics && array(select h.subtopic from public.practice_hidden_subtopics h where h.event = q.event))
  order by random() limit least(p_limit, 25) $$;

create or replace function public.list_events() returns table (event text, n bigint)
language sql stable security definer set search_path = public as $$
  select q.event, count(*) from public.practice_questions q
  where not (q.subtopics && array(select h.subtopic from public.practice_hidden_subtopics h where h.event = q.event))
  group by q.event order by q.event $$;

create function public.list_subtopics(p_event text) returns table (subtopic text, n bigint)
language sql stable security definer set search_path = public as $$
  select st, count(*) from public.practice_questions q, unnest(q.subtopics) st
  where q.event = p_event and st <> 'unknown'
    and not (q.subtopics && array(select h.subtopic from public.practice_hidden_subtopics h where h.event = p_event))
  group by st having count(*) >= 5 order by count(*) desc, st $$;

create function public.admin_subtopics(p_event text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('subtopic', st, 'n', n,
      'hidden', exists (select 1 from public.practice_hidden_subtopics h where h.event = p_event and h.subtopic = st)) order by n desc, st)
    from (select st, count(*) n from public.practice_questions q, unnest(q.subtopics) st where q.event = p_event group by st) x), '[]'::jsonb);
end $$;

create function public.admin_set_subtopic(p_event text, p_subtopic text, p_hidden boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_hidden then insert into public.practice_hidden_subtopics values (p_event, p_subtopic) on conflict do nothing;
  else delete from public.practice_hidden_subtopics where event = p_event and subtopic = p_subtopic; end if;
end $$;

revoke all on function public.admin_subtopics(text), public.admin_set_subtopic(text, text, boolean) from public, anon;
grant execute on function public.admin_subtopics(text), public.admin_set_subtopic(text, text, boolean) to authenticated;
grant execute on function public.get_questions(text, int, text, text[]), public.list_events(), public.list_subtopics(text) to authenticated;