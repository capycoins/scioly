// Copies Scio.ly multiple-choice questions + answer keys into Supabase. Resumable; stops at MAX_REQUESTS.
const { SCIOLY_API_KEY: K, SUPABASE_URL: U, SUPABASE_SERVICE_ROLE_KEY: S } = process.env;
const MAX = +(process.env.MAX_REQUESTS || 100);
let used = 0;

const sb = (path, init = {}) => fetch(`${U}/rest/v1/${path}`, {
  ...init, headers: { apikey: S, Authorization: `Bearer ${S}`, 'Content-Type': 'application/json', ...init.headers },
});
async function sci(path) {
  if (used++ >= MAX) throw new Error('request budget reached');
  const r = await fetch(`https://www.scio.ly${path}`, { headers: { 'X-API-Key': K } });
  console.log(path.split('&after')[0], r.status, 'monthly remaining:', r.headers.get('X-MonthlyLimit-Remaining'));
  if (!r.ok) throw new Error(`${r.status} ${await r.text()}`);
  return (await r.json()).data;
}
async function upsert(table, rows) {
  const r = await sb(`${table}?on_conflict=id`, { method: 'POST', headers: { Prefer: 'resolution=merge-duplicates' }, body: JSON.stringify(rows) });
  if (!r.ok) throw new Error(await r.text());
}

try {
  const want = (process.env.EVENTS || '').split(',').map(x => x.trim().toLowerCase()).filter(Boolean);
  const all = await sci('/api/meta/events');
  const events = want.length ? all.filter(e => want.some(w => e.toLowerCase().includes(w))) : all;
  if (want.length && !events.length) throw new Error(`No event matched. Available: ${all.join(', ')}`);
  console.log('Importing:', events.join(', '));
  for (const event of events) {
    const e = encodeURIComponent(event);
    const [last] = await (await sb(`practice_questions?select=id&event=eq.${e}&order=id.desc&limit=1`)).json();
    let after = last?.id;
    while (true) {
      const qs = await sci(`/api/questions?event=${e}&question_type=mcq&order=id&limit=200&light=1${after ? `&after=${after}` : ''}`);
      if (!qs.length) break;
      const ok = qs.filter(q => q.options?.length && q.answers?.length);
      await upsert('practice_questions', ok.map(({ id, event, division, difficulty, question, options, subtopics, tournament, base52 }) =>
        ({ id, event, division, difficulty, question, options, subtopics, tournament, base52 })));
      await upsert('practice_answers', ok.map(q => ({ id: q.id, answers: q.answers })));
      after = qs.at(-1).id;
    }
  }
} catch (err) {
  if (err.message !== 'request budget reached') throw err;
  console.log('Stopped: request budget reached. Run again to continue.');
}