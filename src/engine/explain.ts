import type { Offer } from './types';
import { money, pct } from './format';
import { monthlyPayment } from './loanMath';
import { COMMON_LIFETIME_CAP, findTeaser, fixedLabel, teaserMath, type Teaser } from './teaser';

// Plain-words glossary used when no model is available, and to seed the model when one is.

const GLOSSARY: { re: RegExp; term: string; plain: string }[] = [
  { re: /\bapr\b/i, term: 'APR', plain: 'The yearly cost of the loan with most fees folded in. Compare APR to APR, not APR to rate.' },
  { re: /\bpoints?\b/i, term: 'Points', plain: 'A fee paid upfront to get a lower rate. One point is 1% of the loan.' },
  { re: /\block\b/i, term: 'Rate lock', plain: 'A promise to hold this rate until a set date. If it lapses, the rate can change.' },
  { re: /\bfixed\b/i, term: 'Fixed', plain: 'The rate stays the same for the whole loan.' },
  { re: /\barm\b|adjustable/i, term: 'ARM', plain: 'The rate is fixed for a few years, then moves with the market.' },
  { re: /\borigination\b/i, term: 'Origination fee', plain: 'What the lender charges to make the loan. It is negotiable.' },
  { re: /closing costs?/i, term: 'Closing costs', plain: 'All fees due at signing: the lender, title, appraisal and prepaid items.' },
  { re: /\bfees?\b/i, term: 'Fees', plain: 'Ask which fees are the lender\'s own. Those are the ones you can negotiate.' },
  { re: /\bgap\b/i, term: 'GAP insurance', plain: 'Covers the gap if the car is totalled and you owe more than it is worth. Optional, and often cheaper from your insurer.' },
  { re: /protection (package|plan)|extended warranty|service contract/i, term: 'Add-ons', plain: 'Extras sold with the loan. They are optional and raise the amount you finance.' },
  { re: /pre-?approv/i, term: 'Pre-approved', plain: 'A lender has looked at your credit and named terms. A real one never needs a fee to "release" it.' },
  { re: /\bpmi\b|mortgage insurance/i, term: 'PMI', plain: 'Insurance you pay when the down payment is under 20%. It protects the lender, not you.' },
  { re: /\bescrow\b/i, term: 'Escrow', plain: 'An account the lender uses to pay your taxes and insurance from your monthly payment.' },
  { re: /\b(72|84|96)\s?months?\b/i, term: 'Long term', plain: 'A longer loan lowers the payment and raises the total interest you pay.' },
];

/** The numbers a model is given when it explains a teaser. All of them are worked out here. */
export function teaserFacts(t: Teaser, amount?: number, termMonths?: number): string[] {
  const tm = teaserMath(t, amount, termMonths);
  const facts = [`The ${pct(t.introRate)} rate lasts ${t.period} (${t.introMonths} months).`];
  if (tm) facts.push(`Payment now: about ${money(tm.introPayment)} a month.`);
  facts.push(
    t.capAssumed
      ? `The most common lifetime cap is ${COMMON_LIFETIME_CAP} points above the start rate, so the rate could reach ${pct(t.capRate)}.`
      : `The message says the rate can reach ${pct(t.capRate)}.`,
  );
  if (tm) facts.push(`At ${pct(t.capRate)} after ${t.period}, the payment would be about ${money(tm.capPayment)} a month, ${money(tm.monthlyJump)} more.`);
  if (t.laterRate !== undefined && tm?.laterPayment) facts.push(`The message says it moves to ${pct(t.laterRate)}: about ${money(tm.laterPayment)} a month.`);
  return facts;
}

/** True when every rate and dollar figure in a model's explanation was in the facts or the message. */
export function explainKeepsNumbers(points: string[], facts: string[], message: string): boolean {
  const norm = (x: string) => x.replace(/[,$%\s]/g, '').replace(/\.0+$/, '').replace(/(\.\d*?)0+$/, '$1');
  const allowed = new Set<string>();
  const grab = (s: string) => s.match(/\$\s?\d[\d,]*(?:\.\d+)?|\d+(?:\.\d+)?\s?%/g) ?? [];
  for (const s of [...facts, message]) for (const n of grab(s)) allowed.add(norm(n));
  allowed.add(String(COMMON_LIFETIME_CAP));
  return points.every((p) => grab(p).every((n) => allowed.has(norm(n))));
}

function teaserLines(t: Teaser, amount?: number, termMonths?: number): string[] {
  const tm = teaserMath(t, amount, termMonths);
  const out = [`${pct(t.introRate)} lasts only ${t.period}. Then the rate resets to a market index plus the lender's margin, so it can rise.`];
  if (tm) out.push(`Payment now: about ${money(tm.introPayment)}/mo. At ${pct(t.capRate)} it would be about ${money(tm.capPayment)}/mo, ${money(tm.monthlyJump)} more every month.`);
  out.push(
    t.capAssumed
      ? `Caps limit each rise and the total. The most common lifetime cap is ${COMMON_LIFETIME_CAP} points. Ask for this loan's caps in writing.`
      : `The message says the rate can reach ${pct(t.capRate)}. Ask for every cap in writing.`,
  );
  out.push(`A fixed rate starts higher but never changes. Ask for a ${fixedLabel(termMonths)} quote to compare.`);
  return out;
}

export function explainOffline(text: string, offer: Offer, amount?: number, termMonths?: number): string[] {
  const out: string[] = [];
  const rate = offer.rate ?? offer.apr;
  const term = offer.termMonths ?? termMonths;
  const amt = offer.amount ?? amount;
  const teaser = findTeaser(text);
  if (teaser) return teaserLines(teaser, amt, term);
  if (rate !== undefined && amt && term) {
    const p = monthlyPayment(amt, rate, term);
    out.push(`${pct(rate)} on ${money(amt)} over ${term} months is about ${money(p)} a month, and ${money(p * term - amt)} in interest in total.`);
  }
  for (const g of GLOSSARY) {
    if (g.re.test(text) && out.length < 5) out.push(`${g.term}: ${g.plain}`);
  }
  if (out.length === 0) out.push('There are no loan terms in this message to explain yet. Ask for the rate, APR, fees and term in writing.');
  return out;
}

/** Turns a model's free-text answer into at most four short bullets. */
export function parseExplain(text: string): string[] {
  return text
    .split(/\n+/)
    .map((l) => l.replace(/^\s*(?:[-*•]|\d+[.)])\s*/, '').replace(/\*\*/g, '').trim())
    .filter((l) => l.length > 8 && l.length < 320 && !/^\[task:/.test(l))
    .slice(0, 4);
}
