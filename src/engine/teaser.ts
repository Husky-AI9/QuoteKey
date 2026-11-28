import { monthlyPayment, round2 } from './loanMath';

// A teaser rate is a low starting rate that lasts a short time and then moves with the market:
// "3% for the first year, then it adjusts". It reads like a great price, but after month 12 it
// is not a price at all. Found with plain patterns, so it works offline and in every keyboard.
// The Android and iPhone keyboards carry the same rules (KRules.teaser, Rules.teaser).

/** CFPB: the lifetime cap on an ARM is most commonly 5 percentage points above the start rate. */
export const COMMON_LIFETIME_CAP = 5;
/** Longer fixed periods (a 5/1 or 7/1 ARM) are ordinary ARMs; they get the ARM note, not this. */
export const TEASER_MAX_MONTHS = 36;

export interface Teaser {
  /** The low starting rate, in percent. */
  introRate: number;
  introMonths: number;
  /** "the first year", "the first 6 months", "the first 2 years". */
  period: string;
  /** A rate the message says it changes to ("then 7.5%"), if it says one. */
  laterRate?: number;
  /** The highest the rate could go: the message's cap, or the start rate plus the common cap. */
  capRate: number;
  capAssumed: boolean;
}

export interface TeaserMath {
  introPayment: number;
  balanceAtReset: number;
  /** Payment after the reset if the rate goes to the cap. */
  capPayment: number;
  /** Payment after the reset at the stated later rate, when the message gives one. */
  laterPayment?: number;
  monthlyJump: number;
}

const WORD_NUM: Record<string, number> = {
  one: 1, two: 2, three: 3, four: 4, five: 5, six: 6, seven: 7, eight: 8, nine: 9, ten: 10,
  eleven: 11, twelve: 12, eighteen: 18, 'twenty-four': 24, 'thirty-six': 36,
};
const N = String.raw`(\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|eighteen|twenty-four|thirty-six)`;

// "for the first year", "the first 12 months", "initial 6 months", "for year one",
// "after the first year", "after 12 months", "for 6 months, then".
const PERIODS: { re: RegExp; months: (m: RegExpExecArray) => number }[] = [
  { re: new RegExp(String.raw`\b(?:first|initial|opening|intro(?:ductory)?)\s+(?:${N}[\s-]+)?(years?|yrs?|months?|mos?)\b`, 'i'), months: (m) => unitMonths(m[1], m[2]) },
  { re: /\b(?:for\s+)?(?:year|yr)\s+(one|1)\b/i, months: () => 12 },
  { re: new RegExp(String.raw`\bafter\s+(?:the\s+)?(?:first\s+)?(?:${N}[\s-]+)?(years?|yrs?|months?|mos?)\b`, 'i'), months: (m) => unitMonths(m[1], m[2]) },
  { re: new RegExp(String.raw`\bfor\s+(?:the\s+next\s+)?${N}[\s-]+(years?|yrs?|months?|mos?)\b(?=[^.]{0,40}\b(?:then|after(?:wards?| that)?|thereafter)\b)`, 'i'), months: (m) => unitMonths(m[1], m[2]) },
];

function unitMonths(n: string | undefined, unit: string): number {
  const count = n === undefined ? 1 : /^\d+$/.test(n) ? parseInt(n, 10) : WORD_NUM[n.toLowerCase()] ?? 1;
  return /^y/i.test(unit) ? count * 12 : count;
}

/** "the first year", "the first 6 months", "the first 2 years". */
export function periodWords(months: number): string {
  if (months === 12) return 'the first year';
  if (months % 12 === 0) return `the first ${months / 12} years`;
  if (months === 1) return 'the first month';
  return `the first ${months} months`;
}

const CHANGE = /\b(adjusts?|adjusting|adjustable|variable|floats?|floating|resets?|re-?prices?|moves? with|changes? with|tied to|indexed|index|market rate|go(?:es)? up|can rise|could rise|may rise|can change|could change|may change|will change|sofr)\b/gi;
const EXPLICIT = /\b(teaser|intro(?:ductory)? rate|starter rate|promo(?:tional)? rate|starting rate)\b/i;
const LIFE_FIXED = /\bfixed (for|over) (the )?(life|whole|full|entire)|\bfixed for (30|15|20|10) years\b|\bnever (adjusts|changes)\b/i;
const NEGATED = /\b(not|never|no|won[’']?t|doesn[’']?t|isn[’']?t|don[’']?t|without)\s+(\w+\s+)?$/i;

const PCT = /(\d{1,2}(?:\.\d{1,3})?)\s?(?:%|percent\b)/gi;

function percentsWithIndex(t: string): { v: number; i: number; end: number }[] {
  const out: { v: number; i: number; end: number }[] = [];
  let m: RegExpExecArray | null;
  PCT.lastIndex = 0;
  while ((m = PCT.exec(t))) {
    const v = parseFloat(m[1]);
    if (v > 0 && v < 30) out.push({ v, i: m.index, end: m.index + m[0].length });
  }
  return out;
}

/** The teaser in a message, if there is one. */
export function findTeaser(text: string): Teaser | null {
  const t = text.replace(/ /g, ' ').replace(/[‐-―]/g, '-');
  if (LIFE_FIXED.test(t) && !EXPLICIT.test(t)) return null;

  let period: { months: number; index: number } | null = null;
  for (const p of PERIODS) {
    const m = p.re.exec(t);
    if (m && (!period || m.index < period.index)) period = { months: p.months(m), index: m.index };
  }
  if (!period || period.months < 1 || period.months > TEASER_MAX_MONTHS) return null;

  const pcts = percentsWithIndex(t);
  if (pcts.length === 0) return null;

  // Cap: "capped at 9%", "never above 9%", "max of 9%" are a ceiling. "a 5% lifetime cap",
  // "cap of 5 points" are points above the start rate.
  let capAbs: number | undefined;
  let capPts: number | undefined;
  const abs = /\b(?:capped at|cap(?:s|ped)? out at|never (?:go(?:es)? )?(?:above|over|higher than)|no higher than|max(?:imum)?(?: rate)?(?: of| is|:)?)\s*(\d{1,2}(?:\.\d{1,3})?)\s?%/i.exec(t);
  if (abs) capAbs = parseFloat(abs[1]);
  const pts =
    /\b(\d(?:\.\d{1,3})?)\s?(?:%|percent|points?|pts?)\s+(?:lifetime\s+)?cap\b/i.exec(t) ||
    /\b(?:lifetime\s+)?cap\s+(?:of|is)\s+(\d(?:\.\d{1,3})?)\s?(?:%|percent|points?|pts?)/i.exec(t);
  if (!capAbs && pts) capPts = parseFloat(pts[1]);

  // The intro rate is the percentage nearest the period phrase, preferring one before it.
  const capIdx = new Set<number>();
  for (const re of [abs, pts]) if (re) capIdx.add(re.index);
  const usable = pcts.filter((p) => ![...capIdx].some((c) => p.i >= c && p.i <= c + 40));
  if (usable.length === 0) return null;
  const before = usable.filter((p) => p.i < period!.index && period!.index - p.end < 90);
  const intro = before.length ? before[before.length - 1] : usable.reduce((a, b) => (Math.abs(a.i - period!.index) <= Math.abs(b.i - period!.index) ? a : b));

  // "then 7.5%", "after that it goes to 7.5%".
  let laterRate: number | undefined;
  const after = usable.find((p) => p.i > period!.index && p.v > intro.v && /\b(then|after|goes? to|rises? to|resets? to|becomes)\b/i.test(t.slice(period!.index, p.i)) && p.i - period!.index < 120);
  if (after) laterRate = after.v;

  // Something has to say the rate changes afterwards, and not "it won't adjust".
  let changes = laterRate !== undefined ? 1 : 0;
  let cm: RegExpExecArray | null;
  CHANGE.lastIndex = 0;
  while ((cm = CHANGE.exec(t))) {
    if (!NEGATED.test(t.slice(Math.max(0, cm.index - 24), cm.index))) changes++;
  }
  if (changes === 0 && !EXPLICIT.test(t)) return null;

  const capAssumed = capAbs === undefined && capPts === undefined;
  let capRate = capAbs ?? intro.v + (capPts ?? COMMON_LIFETIME_CAP);
  if (capRate <= intro.v) capRate = intro.v + COMMON_LIFETIME_CAP;
  if (laterRate !== undefined && laterRate > capRate) capRate = laterRate;

  return {
    introRate: intro.v,
    introMonths: period.months,
    period: periodWords(period.months),
    laterRate,
    capRate: round2(capRate),
    capAssumed,
  };
}

/** What is still owed after `months` payments. */
export function balanceAfter(principal: number, ratePct: number, termMonths: number, months: number): number {
  const r = ratePct / 100 / 12;
  const pmt = monthlyPayment(principal, ratePct, termMonths);
  if (r === 0) return principal - pmt * months;
  const f = Math.pow(1 + r, months);
  return principal * f - (pmt * (f - 1)) / r;
}

/** The payment now, and after the intro ends if the rate goes to the cap. */
export function teaserMath(t: Teaser, amount: number | undefined, termMonths: number | undefined): TeaserMath | undefined {
  if (!amount || !termMonths || termMonths <= t.introMonths) return undefined;
  const introPayment = monthlyPayment(amount, t.introRate, termMonths);
  const balance = balanceAfter(amount, t.introRate, termMonths, t.introMonths);
  const left = termMonths - t.introMonths;
  const capPayment = monthlyPayment(balance, t.capRate, left);
  const laterPayment = t.laterRate !== undefined ? monthlyPayment(balance, t.laterRate, left) : undefined;
  return {
    introPayment: round2(introPayment),
    balanceAtReset: round2(balance),
    capPayment: round2(capPayment),
    laterPayment: laterPayment !== undefined ? round2(laterPayment) : undefined,
    monthlyJump: round2(capPayment - introPayment),
  };
}

/** "30-year fixed" for a 360-month deal, "fixed rate" when the term is not a round number of years. */
export function fixedLabel(termMonths?: number): string {
  if (termMonths && termMonths % 12 === 0 && termMonths >= 120) return `${termMonths / 12}-year fixed`;
  return 'fixed rate';
}
