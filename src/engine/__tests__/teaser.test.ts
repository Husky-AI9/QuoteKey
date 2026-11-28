import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  findTeaser, teaserMath, balanceAfter, extractOffer, judge, checkScam, DEFAULT_RULES, ruleDrafts, planDrafts,
  templateProblem, explainOffline, explainMessage, teaserFacts, explainKeepsNumbers, draftCounter, badgeFor,
  monthlyPayment, round2, sampleDeals, counterPrompt, explainPrompt,
  type AiRouterLike,
} from '../index';

const [refi] = sampleDeals(new Date('2026-11-21T12:00:00Z'));
const DEMO = 'Hi Alex, Summit Home Loans here. We can refinance you at 3.0% for the first year, then it adjusts with the market. $1,850 in fees.';
const noScam = { score: 0, isScam: false, reasons: [], links: [] };

// ---------- reading a teaser ----------
test('teaser: the demo text is 3% for 12 months, capped by the common 5 points at 8%', () => {
  const t = findTeaser(DEMO)!;
  assert.deepEqual({ r: t.introRate, m: t.introMonths, cap: t.capRate, assumed: t.capAssumed }, { r: 3, m: 12, cap: 8, assumed: true });
  assert.equal(t.period, 'the first year');
});
test('teaser: other ways lenders write it', () => {
  const cases: [string, number, number][] = [
    ['Intro rate of 3.5% for 12 months, after which the rate is variable.', 3.5, 12],
    ['3.99% for the first 2 years then floats with the market. 30 year term.', 3.99, 24],
    ['Starting at 3%, adjusts annually after year one.', 3, 12],
    ['We can do 3.25% for the first year, then 7.5%.', 3.25, 12],
    ['Teaser rate 2.9% for the first 6 months.', 2.9, 6],
    ['3 percent for the first twelve months, then it resets to the index.', 3, 12],
  ];
  for (const [text, rate, months] of cases) {
    const t = findTeaser(text);
    assert.ok(t, text);
    assert.equal(t!.introRate, rate, text);
    assert.equal(t!.introMonths, months, text);
  }
});
test('teaser: caps in the message are used; a stated later rate is kept', () => {
  assert.equal(findTeaser('3% for the first year, then adjusts. Capped at 9%.')!.capRate, 9);
  const pts = findTeaser('Starting at 3%, adjusts annually after year one. Lifetime cap of 5 points.')!;
  assert.equal(pts.capRate, 8);
  assert.equal(pts.capAssumed, false);
  const later = findTeaser('We can do 3.25% for the first year, then 7.5%.')!;
  assert.equal(later.laterRate, 7.5);
});
test('teaser: fixed offers, rate sheets, rate locks and ordinary ARMs are not teasers', () => {
  for (const text of [
    '30-year fixed at 6.25% with $1,200 in fees. Rate lock good for 30 days.',
    'Rate sheet: 30-yr fixed 6.25%, 5/1 ARM 5.5% (adjusts after 5 years).',
    '6.125% fixed for the life of the loan. Your first payment is due in 2 months.',
    "We'll waive the first month's payment. 6.4% fixed, $1,850 fees.",
    "6% fixed. It won't adjust, not even after the first year.",
    '5.875% for the first 7 years, then it adjusts once a year.',
    'Your rate is locked at 6.3% for 45 days. I will follow up after the first week.',
    SAMPLE_FIXED,
  ]) {
    assert.equal(findTeaser(text), null, text);
    assert.equal(extractOffer(text).introMonths, undefined, text);
  }
});
const SAMPLE_FIXED = 'Hi Alex, Dana at Summit Home Loans. We can do 6.40% on a 30-yr fixed, $1,850 in lender fees. Lock ends Friday.';

test('teaser: an intro period is not the loan term', () => {
  const o = extractOffer('3.99% for the first 2 years then floats. 30 year loan.');
  assert.equal(o.termMonths, 360);
  assert.equal(o.introMonths, 24);
  assert.equal(o.rateType, 'arm');
  assert.equal(extractOffer('Intro rate of 3.5% for 12 months, after which the rate is variable.').termMonths, undefined);
});

// ---------- the payment jump ----------
test('teaser math: $350,000 at 3% then 8% for the other 29 years', () => {
  const t = findTeaser(DEMO)!;
  const m = teaserMath(t, 350000, 360)!;
  assert.equal(m.introPayment, round2(monthlyPayment(350000, 3, 360)));
  assert.equal(m.introPayment, 1475.61);
  const bal = balanceAfter(350000, 3, 360, 12);
  assert.ok(bal > 342000 && bal < 343500, String(bal));
  assert.equal(m.capPayment, round2(monthlyPayment(bal, 8, 348)));
  assert.ok(m.capPayment > 2500 && m.capPayment < 2560, String(m.capPayment));
  assert.equal(teaserMath(t, undefined, 360), undefined);
});

// ---------- Check ----------
test('check: a teaser warns, and never says competitive or below the range', () => {
  const o = extractOffer(DEMO);
  const r = judge(DEMO, o, noScam, refi);
  assert.equal(r.kind, 'teaser');
  assert.equal(badgeFor(r.kind).tone, 'warn');
  assert.match(r.headline, /teaser/i);
  assert.match(r.detail, /first year/);
  assert.match(r.detail, /\$1,476\/mo now/);
  assert.match(r.detail, /8\.00%/);
  assert.doesNotMatch(r.detail + r.headline, /competitive|below today/i);
  assert.ok(r.notes.some((n) => /5 points/.test(n)));
  assert.ok(r.notes.some((n) => /30-year fixed/.test(n)));
  assert.equal(r.math?.totalInterest, undefined);
  // The scam rules alone don't call it a scam: a teaser is a real product with a real risk.
  assert.ok(!checkScam(DEMO, DEFAULT_RULES, { knownNames: ['Summit Home Loans'], marketLow: 6.05 }).isScam);
});

// ---------- Counter ----------
test('counter: every reply pushes for a fixed rate, inside the limits', () => {
  const o = extractOffer(DEMO);
  const p = planDrafts(refi, o)!;
  assert.equal(p.alreadyGood, false);
  assert.deepEqual(p.teaser, { period: 'the first year', fixed: '30-year fixed' });
  const drafts = ruleDrafts(refi, o);
  assert.equal(drafts.length, 3);
  for (const d of drafts) {
    assert.match(d.text, /fixed/);
    assert.ok(d.withinLimits, d.text);
    assert.doesNotMatch(d.text, /6\.25/);
  }
  assert.match(drafts[1].text, /6\.15%/);
  assert.match(drafts[1].text, /\$1,200/);
});
test('counter: a model template that drops the fixed-rate ask is replaced', () => {
  const p = planDrafts(refi, extractOffer(DEMO))!;
  assert.equal(templateProblem('firm', "I'm ready to lock today at {ASK_RATE}. Can you do that?", p), 'does not ask for a fixed rate');
  assert.equal(templateProblem('firm', "I'm ready to lock a fixed rate today at {ASK_RATE}.", p), null);
  assert.match(counterPrompt({ message: DEMO, isAuto: false, hasQuote: false, quoteWritten: false, hasFees: true, hasName: true, teaser: p.teaser }), /fixed rate for the whole loan/);
});
test('counter: model drafts without "fixed" fall back to the fixed-rate rule drafts', async () => {
  const ai: AiRouterLike = { runPrivate: async () => ({ text: '{"friendly":"Could you get to {ASK_RATE}?","firm":"Ready to lock at {ASK_RATE}.","final":"{FINAL_RATE} is my last offer."}', source: 'on-device' }) };
  const res = await draftCounter(refi, extractOffer(DEMO), DEMO, { ai });
  for (const d of res.drafts) assert.match(d.text, /fixed/);
});

// ---------- Explain ----------
test('explain offline: the danger of the reset, the payment jump, caps, and a fixed quote', () => {
  const lines = explainOffline(DEMO, extractOffer(DEMO), 350000, 360);
  assert.equal(lines.length, 4);
  assert.match(lines[0], /first year/);
  assert.match(lines[0], /index/);
  assert.match(lines[1], /\$1,476/);
  assert.match(lines[1], /8\.00%/);
  assert.match(lines[2], /cap/i);
  assert.match(lines[3], /30-year fixed/);
});
test('explain with a model: the facts go in the prompt, and changed numbers are not shown', async () => {
  const t = findTeaser(DEMO)!;
  const facts = teaserFacts(t, 350000, 360);
  const prompt = explainPrompt(DEMO, facts);
  assert.match(prompt, /\$1,476/);
  assert.match(prompt, /8\.00%/);
  assert.ok(explainKeepsNumbers(['- The 3.00% lasts a year.', '- It could reach 8.00%, about $2,536 a month.'], facts, DEMO));
  assert.ok(!explainKeepsNumbers(['- It could reach 11%.'], facts, DEMO));
  const bad: AiRouterLike = { runPrivate: async () => ({ text: '- Low for a year.\n- Then it could be 12% and $4,000 a month.', source: 'on-device' }) };
  const res = await explainMessage(DEMO, { ai: bad, deal: refi });
  assert.equal(res.source, 'offline-rules');
  const good: AiRouterLike = { runPrivate: async () => ({ text: '- The 3.00% only lasts the first year.\n- After that it follows the market and could reach 8.00%.\n- Your payment could go from about $1,476 to $2,536 a month.\n- A 30-year fixed never changes, so compare against one.', source: 'on-device' }) };
  const ok = await explainMessage(DEMO, { ai: good, deal: refi });
  assert.equal(ok.source, 'on-device');
  assert.equal(ok.points.length, 4);
});
