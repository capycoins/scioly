// Copies Scio.ly multiple-choice questions + answer keys into Supabase. Resumable; stops at MAX_REQUESTS.
const { SCIOLY_API_KEY: K, SUPABASE_URL: U, SUPABASE_SERVICE_ROLE_KEY: S } = process.env;
const MAX = +(process.env.MAX_REQUESTS || 100);
let used = 0;

const sb = (path, init = {}) => fetch(`${U}/rest/v1/${path}`, {
  ...init, headers: { apikey: S, Authorization: `Bearer ${S}`, 'Content-Type': 'application/json', ...init.headers },
});
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function sci(path) {
  for (let attempt = 0; attempt < 4; attempt++) {
    if (used++ >= MAX) throw new Error('request budget reached');
    await sleep(1100);   // stay under the 60 requests/minute limit
    const r = await fetch(`https://www.scio.ly${path}`, { headers: { 'X-API-Key': K } });
    console.log(path.split('&after')[0], r.status, 'monthly remaining:', r.headers.get('X-MonthlyLimit-Remaining'));
    if (r.status === 429) {   // rate limited: wait and retry
      const wait = (+r.headers.get('Retry-After') || 30) * 1000;
      console.log(`Rate limited, waiting ${wait / 1000}s`); await sleep(wait); continue;
    }
    if (!r.ok) throw new Error(`${r.status} ${await r.text()}`);
    return (await r.json()).data;
  }
  throw new Error('Still rate limited after 4 tries');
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
      if (qs.length < 200) break;   // last page: no need for an extra empty request
    }
  }
} catch (err) {
  if (err.message !== 'request budget reached') throw err;
  console.log('Stopped: request budget reached. Run again to continue.');
}