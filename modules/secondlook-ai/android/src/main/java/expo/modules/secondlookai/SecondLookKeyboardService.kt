// Quotekey keyboard for Android: Check · Counter · Explain, in any app.
//
// The Android twin of the iPhone keyboard (targets/keyboard). It follows the same rules from
// implementation.md:
//   - a panel, not a typing keyboard; the globe key goes back to the normal keyboard
//   - it does no setup of its own: it reads the pack the app wrote (locked limits, Deal File
//     facts, cached market range) from app-private storage
//   - Check and Counter use the same rules and reply wording as the iPhone keyboard, so they
//     answer instantly and never put the walk-away rate in a reply
//   - Explain uses Firebase AI Logic: Gemini Nano on the phone when it is there (the message
//     never leaves the phone), otherwise the message with names, numbers that identify people
//     and links removed goes to the cloud, if the user allows that in Settings
//   - one model call per tap; nothing is sent automatically; the user presses send

package expo.modules.secondlookai

import android.content.ClipboardManager
import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.inputmethodservice.InputMethodService
import android.os.Build
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.google.firebase.Firebase
import com.google.firebase.ai.InferenceMode
import com.google.firebase.ai.OnDeviceConfig
import com.google.firebase.ai.ai
import com.google.firebase.ai.ondevice.FirebaseAIOnDevice
import com.google.firebase.ai.ondevice.OnDeviceModelStatus
import com.google.firebase.ai.type.GenerativeBackend
import com.google.firebase.ai.type.PublicPreviewAPI
import com.google.firebase.remoteconfig.remoteConfig
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import java.text.NumberFormat
import java.util.Locale
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.min

// ---------------------------------------------------------------- pack (src/engine/pack.ts)

internal data class KLimits(val maxRate: Double, val maxFees: Double, val targetRate: Double)

internal data class KDeal(
  val id: String,
  val label: String,
  val lender: String,
  val contact: String?,
  val limits: KLimits?,
  val revealQuote: Boolean,
  val quoteRate: Double?,
  val quoteWritten: Boolean,
  val rangeLow: Double?,
  val rangeHigh: Double?,
  val loanType: String = "",
  val amount: Double? = null,
  val termMonths: Double? = null,
)

internal data class KPack(val activeId: String?, val deals: List<KDeal>, val cloudFallback: Boolean) {
  val deal: KDeal? get() = deals.firstOrNull { it.id == activeId } ?: deals.firstOrNull()

  companion object {
    fun parse(json: String?): KPack? {
      if (json.isNullOrBlank()) return null
      return try {
        val o = JSONObject(json)
        val arr = o.optJSONArray("deals") ?: return null
        val deals = (0 until arr.length()).mapNotNull { i ->
          val d = arr.optJSONObject(i) ?: return@mapNotNull null
          val l = d.optJSONObject("limits")
          val q = d.optJSONObject("quote")
          val r = d.optJSONObject("range")
          val rev = d.optJSONObject("reveal")
          KDeal(
            id = d.optString("id"),
            label = d.optString("label"),
            lender = d.optString("lender"),
            contact = d.optString("contact").takeIf { it.isNotBlank() && d.has("contact") },
            limits = l?.let { KLimits(it.optDouble("maxRate"), it.optDouble("maxFees"), it.optDouble("targetRate")) }
              ?.takeIf { !it.maxRate.isNaN() && !it.targetRate.isNaN() },
            revealQuote = rev?.optBoolean("competingQuote") ?: false,
            quoteRate = q?.optDouble("rate")?.takeIf { !it.isNaN() },
            quoteWritten = q?.optBoolean("written") ?: false,
            rangeLow = r?.optDouble("low")?.takeIf { !it.isNaN() },
            rangeHigh = r?.optDouble("high")?.takeIf { !it.isNaN() },
            loanType = d.optString("loanType"),
            amount = d.optDouble("amount").takeIf { !it.isNaN() && it > 0 },
            termMonths = d.optDouble("termMonths").takeIf { !it.isNaN() && it > 0 },
          )
        }
        KPack(o.optString("activeId").takeIf { it.isNotBlank() }, deals, o.optBoolean("cloudFallback", true))
      } catch (e: Exception) {
        null
      }
    }
  }
}

// ---------------------------------------------------------------- rules (same as the iPhone keyboard)

internal object KRules {
  private val RATE = Regex("""(\d{1,2}(?:\.\d{1,3})?)\s?%""")
  private val FEES = Regex(
    """\$\s?(\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?\s?(?:in )?(?:total )?(?:lender |closing )?(?:fees?|closing costs?)""",
    RegexOption.IGNORE_CASE,
  )

  private val FEES_AFTER = Regex(
    """(?:lender |closing |origination )?(?:fees?|closing costs?)\s*(?:of|are|is|total|:)?\s*\$\s?(\d{1,3}(?:,\d{3})+|\d+)""",
    RegexOption.IGNORE_CASE,
  )
  // Emails mention other percentages before the offer ("your current rate is 7.125%",
  // "20% down", "75% LTV"). Same skips as src/engine/extract.ts.
  private val SKIP_BEFORE = Regex(
    """\b(current(ly)?|existing|old|previous|prior|average|paying( about)?)( (interest )?rate| loan| mortgage| apr)?( is| was| of| at| sits at|:)?( (about|around|roughly))?\s*$|(down payment|ltv|loan[- ]to[- ]value)( of| is| at|:)?\s*$""",
    RegexOption.IGNORE_CASE,
  )
  private val SKIP_AFTER = Regex("""^\s*(down|ltv|loan[- ]to[- ]value|of (the )?(home|purchase|price|value)|equity|cash back|off)\b""", RegexOption.IGNORE_CASE)
  private val APR_AFTER = Regex("""^\s*(apr|a\.p\.r\.)""", RegexOption.IGNORE_CASE)
  private val APR_BEFORE = Regex("""apr( of| is| at)?\s*$""", RegexOption.IGNORE_CASE)

  /** The offered note rate; the APR only if no note rate is given. */
  fun rate(text: String): Double? {
    var apr: Double? = null
    for (m in RATE.findAll(text)) {
      val v = m.groupValues[1].toDoubleOrNull() ?: continue
      if (v <= 0.0 || v >= 40.0) continue
      val start = m.range.first
      val end = m.range.last + 1
      val line = text.substring(maxOf(0, start - 40), start).substringAfterLast('\n')
      val after = text.substring(end, minOf(text.length, end + 24))
      if (SKIP_BEFORE.containsMatchIn(line) || SKIP_AFTER.containsMatchIn(after)) continue
      val before = text.substring(maxOf(0, start - 12), start)
      if (APR_AFTER.containsMatchIn(after) || APR_BEFORE.containsMatchIn(before)) {
        if (apr == null) apr = v
        continue
      }
      return v
    }
    return apr
  }
  fun fees(text: String): Double? =
    (FEES.find(text) ?: FEES_AFTER.find(text))?.groupValues?.get(1)?.replace(",", "")?.toDoubleOrNull()
  fun percents(text: String): List<Double> = RATE.findAll(text).mapNotNull { it.groupValues[1].toDoubleOrNull() }.toList()

  // ---- scam rules: the same rules and weights as src/engine/scamRules.ts
  private val SCAM_OPTS = setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)
  private val SCAM_SIGNS = listOf(
    Triple(
      """(pay|send|wire|deposit|remit|purchase|buy|need|requires?|required)\b.{0,50}\b(?<!appraisal |credit report )(fee|deposit|insurance|bond|tax|charge)s?\b.{0,70}\b(release|unlock|receive|claim|activate|proceed|process|fund|funding|hold|before|to get|first)""" +
        """|\b(processing|advance|insurance|release|activation|verification|transfer|reservation|enrollment)\s+fee\b.{0,50}\b(today|now|first|before|release|upfront|up front)""" +
        """|\b(fee|deposit)s?\b.{0,20}\b(is |are )?(due|required|needed)\b.{0,30}\b(before|to (release|unlock|fund|lock|receive))""" +
        """|\b(pay|send|wire|deposit)\s+(a |the |an )?\$\s?\d[\d,]*.{0,40}\bto (activate|release|unlock|receive|get|claim)\b""" +
        """|upfront (fee|payment)|up-front (fee|payment)|payments? in advance""",
      "Asks for a fee before any money is paid out", 4,
    ),
    Triple(
      """\b(pay|send|act|respond|claim|confirm|click)\b.{0,40}\b(today|now|immediately|right away|within \d+ ?(hours?|hrs?|minutes?|mins?))|expires in \d+ ?(min|hour)|before it expires|expires (soon|today|tonight)|(today|tonight|this week) only|limited (time|spots)|last chance|final notice|act fast|urgent""",
      "Pressure to pay today", 2,
    ),
    Triple("""https?://|www\.|\b[a-z0-9-]+\.(com|net|org|io|co|info|biz|us|loans?|finance|xyz|top|site|online|click|link|example|app)\b""", "Link goes to a site that isn't a known lender", 2),
    Triple("""guaranteed approval|no credit check|100% approv|approval guaranteed|bad credit ok|everyone (is )?approved""", "Promises approval with no credit check", 3),
    Triple("""gift ?cards?|bitcoin|\bcrypto|\busdt\b|western union|moneygram|\bzelle\b|cash ?app|wire transfer|\b(by|via) wire\b|prepaid (debit )?card""", "Wants payment by gift card, crypto or wire", 4),
    Triple(
      """(send|reply with|text|confirm|verify|provide|share|enter|need|give us|what is|what's|photo of)\b.{0,40}\b(ssn|social security|bank (login|password|username)|(username|login) and password|online banking|routing number|account number|debit card|\bpin\b|one[- ]time (code|passcode)|verification code|\botp\b)""",
      "Asks for your SSN, PIN or bank login by text", 4,
    ),
    Triple(
      """(stop|save|prevent) (your )?foreclosure|payments? to us instead|instead of (paying )?your (lender|bank|servicer)|stop (making |paying )?your (mortgage |bank )?payments|stop paying your (bank|lender|mortgage)""",
      "Offers to stop a foreclosure if you pay them instead", 4,
    ),
    Triple("""\bCONGRAT|\bWINNER\b|YOU('| HA)VE WON|you(’|'| ha)ve been selected|you (were|are) selected|pre-?approved.{0,40}(claim|click|release)""", "Prize-style language", 1),
  ).map { (p, label, w) -> Triple(Regex(p, SCAM_OPTS), label, w) }
  private val LICENCE = Regex("""\bnmls\b|licen[cs]e\s*(no\.?|number|#)?\s*:?\s*\d{3,}""", RegexOption.IGNORE_CASE)
  private val ZERO_APR = Regex("""\b0(?:\.0+)?\s?%\s*(apr|interest|financing)\b""", RegexOption.IGNORE_CASE)
  private val NEGATION = Regex("""\b(never|not|no one|nobody|won'?t|don'?t|doesn'?t)\b""", RegexOption.IGNORE_CASE)

  /** "We will never ask for a gift card" is a warning, not a request. */
  private fun matchesNotNegated(re: Regex, text: String): Boolean = re.findAll(text).any { m ->
    val before = text.substring(maxOf(0, m.range.first - 40), m.range.first).split(Regex("[.!?\n]")).last()
    !NEGATION.containsMatchIn(before)
  }

  /** Same scoring as src/engine/scamRules.ts, including "too good": a rate far below the market. */
  fun scamReasons(text: String, marketLow: Double? = null, knownNames: List<String> = emptyList()): List<String> {
    val strong = mutableListOf<Pair<String, Int>>()
    for ((re, label, weight) in SCAM_SIGNS) if (matchesNotNegated(re, text)) strong.add(label to weight)
    val r = rate(text)
    val floor = if (marketLow != null) minOf(TOO_GOOD_APR, marketLow - 2) else TOO_GOOD_APR
    if ((r != null && r <= floor) || ZERO_APR.containsMatchIn(text)) strong.add("Rate is far below anything on the market" to 2)
    if (strong.isEmpty()) return emptyList()
    // "No licence number" alone is normal for a text from a loan officer: it only counts with another sign.
    val lower = text.lowercase()
    val fromKnown = knownNames.any { it.length >= 3 && lower.contains(it.lowercase()) }
    val all = if (!LICENCE.containsMatchIn(text) && !fromKnown) strong + ("No lender name or licence number" to 1) else strong
    return if (all.sumOf { it.second } >= 5) all.map { it.first } else emptyList()
  }
  private const val TOO_GOOD_APR = 3.5

  // ---- rate mentions (port of src/engine/rates.ts): the walk-away rate however it is typed:
  // "6.25%", "6.25", "six and a quarter", "six point two five", "6¼%", "6 1/4%", "625 bps".
  private val ONES = mapOf(
    "one" to 1, "two" to 2, "three" to 3, "four" to 4, "five" to 5, "six" to 6, "seven" to 7, "eight" to 8, "nine" to 9, "ten" to 10,
    "eleven" to 11, "twelve" to 12, "thirteen" to 13, "fourteen" to 14, "fifteen" to 15, "sixteen" to 16, "seventeen" to 17,
    "eighteen" to 18, "nineteen" to 19, "twenty" to 20,
  )
  private val DIGIT_WORDS = mapOf("zero" to 0, "oh" to 0, "one" to 1, "two" to 2, "three" to 3, "four" to 4, "five" to 5, "six" to 6, "seven" to 7, "eight" to 8, "nine" to 9)
  private val FRACTION_WORDS = mapOf(
    "a quarter" to 0.25, "one quarter" to 0.25, "a half" to 0.5, "one half" to 0.5, "three quarters" to 0.75,
    "an eighth" to 0.125, "one eighth" to 0.125, "three eighths" to 0.375, "five eighths" to 0.625, "seven eighths" to 0.875,
  )
  private val FRACTION_CHARS = mapOf('¼' to 0.25, '½' to 0.5, '¾' to 0.75, '⅛' to 0.125, '⅜' to 0.375, '⅝' to 0.625, '⅞' to 0.875)
  private const val FRACTION_RE = "a quarter|one quarter|a half|one half|three[- ]quarters|an eighth|one[- ]eighth|three[- ]eighths|five[- ]eighths|seven[- ]eighths"
  private const val PERCENT = """\s?(?:%|percent\b|per cent\b)"""
  private val NOT_RATE_AFTER = Regex("""^\s?(?:k\b|dollars?|bucks|a month|per month|/\s?mo|months?|mos?\b|years?|yrs?|points?|pts?\b|square|sq\b|miles?|hours?|hrs?|days?|weeks?|minutes?|mins?|am\b|pm\b|o'?clock)""", RegexOption.IGNORE_CASE)
  private val FRAC_CHAR_RE = Regex("""(\d{1,2})\s?([¼½¾⅛⅜⅝⅞])""")
  private val TYPED_FRAC_RE = Regex("""(?<![\d/])(\d{1,2})\s+(?:and\s+)?([1357])/([248])(?![\d/])""")
  private val BPS_RE = Regex("""(?<![\d.,$])(\d{3,4})\s?(?:basis points?|bps|bp)\b""", RegexOption.IGNORE_CASE)
  private val WORDS_RE = Regex(
    "\\b(" + ONES.keys.joinToString("|") + ")(?:\\s+and\\s+(" + FRACTION_RE + ")|\\s+point\\s+((?:" + DIGIT_WORDS.keys.joinToString("|") +
      ")(?:[\\s-]+(?:" + DIGIT_WORDS.keys.joinToString("|") + ")){0,2}))?(" + PERCENT + ")?",
    RegexOption.IGNORE_CASE,
  )
  private val DIGITS_RE = Regex("""(?<![\d.,$/])(\d{1,2}(?:\.\d{1,3})?)(?![\d¼½¾⅛⅜⅝⅞]|\s?/)(""" + PERCENT + """)?""", RegexOption.IGNORE_CASE)

  fun rateMentions(text: String): List<Double> {
    val t = text.replace(Regex("[‐-―]"), "-")
    val out = mutableListOf<Double>()
    fun add(n: Double) { if (n > 0 && n < 30) out.add(Math.round(n * 1000) / 1000.0) }
    FRAC_CHAR_RE.findAll(t).forEach { add(it.groupValues[1].toInt() + (FRACTION_CHARS[it.groupValues[2][0]] ?: 0.0)) }
    TYPED_FRAC_RE.findAll(t).forEach { add(it.groupValues[1].toInt() + it.groupValues[2].toDouble() / it.groupValues[3].toDouble()) }
    BPS_RE.findAll(t).forEach { add(it.groupValues[1].toInt() / 100.0) }
    WORDS_RE.findAll(t).forEach { m ->
      val whole = ONES[m.groupValues[1].lowercase()] ?: return@forEach
      val frac = m.groupValues[2]
      val point = m.groupValues[3]
      when {
        frac.isNotEmpty() -> add(whole + (FRACTION_WORDS[frac.lowercase().replace('-', ' ')] ?: 0.0))
        point.isNotEmpty() -> add(whole + ("0." + point.lowercase().split(Regex("[\\s-]+")).joinToString("") { (DIGIT_WORDS[it] ?: 0).toString() }).toDouble())
        m.groupValues[4].isNotEmpty() -> add(whole.toDouble())
      }
    }
    DIGITS_RE.findAll(t).forEach { m ->
      val hasPct = m.groupValues[2].isNotEmpty()
      if (!hasPct && !m.groupValues[1].contains('.')) return@forEach
      if (!hasPct && NOT_RATE_AFTER.containsMatchIn(t.substring(m.range.last + 1))) return@forEach
      m.groupValues[1].toDoubleOrNull()?.let { add(it) }
    }
    return out
  }

  /** One sentence comparing their rate with today's range, as the web verdict says it. */
  fun rangeLine(rate: Double, low: Double, high: Double): String = when {
    rate > high + 0.0005 -> "Above today's ${pct(low)}–${pct(high)}."
    rate < low - 0.0005 -> "Below today's ${pct(low)}–${pct(high)}. Check the fees and points."
    else -> "Inside today's ${pct(low)}–${pct(high)}."
  }

  // Mortgage rates come in eighths: 6.375% stays 6.375%.
  fun pct(v: Double): String =
    String.format(Locale.US, if (Math.round(v * 1000) % 10 != 0L) "%.3f%%" else "%.2f%%", v)
  fun money(v: Double): String = "$" + NumberFormat.getIntegerInstance(Locale.US).format(Math.round(v))

  /** Midpoint of target and walk-away, rounded down to 0.05, always below the walk-away. */
  fun finalRate(l: KLimits): Double {
    if (l.maxRate <= l.targetRate) return l.targetRate
    val mid = floor(((l.targetRate + l.maxRate) / 2) * 20 + 1e-9) / 20
    return if (mid >= l.maxRate || mid < l.targetRate) l.targetRate else mid
  }

  data class Reply(val tone: String, val text: String, val reveals: String)

  fun replies(deal: KDeal, theirFees: Double?, teaser: Teaser? = null): List<Reply> {
    val l = deal.limits ?: return emptyList()
    val name = deal.contact?.split(" ")?.firstOrNull()?.takeIf { it.isNotBlank() }
    val thanks = name?.let { "Thanks $it!" } ?: "Thanks!"
    val fees = theirFees?.let { money(min(it, l.maxFees)) }
    val useQuote = deal.revealQuote && (deal.quoteRate ?: 99.0) <= l.targetRate + 0.0005
    val ask = if (useQuote && deal.quoteRate != null) min(deal.quoteRate, l.targetRate) else l.targetRate
    val nothing = "Reveals: nothing private"
    // A teaser's low number is not a price: every reply asks for a fixed rate instead.
    if (teaser != null && deal.loanType != "auto") {
      val fixed = fixedLabel(deal.termMonths)
      val withFees = fees?.let { " with $it in fees" } ?: ""
      return listOf(
        Reply("FRIENDLY", "$thanks That rate only lasts ${teaser.period}, and I'm only looking at a $fixed. Could you do ${pct(ask)} fixed$withFees?", nothing),
        Reply("FIRM", "I'm not taking a rate that resets after ${teaser.period}. I'm ready to lock a $fixed today at ${pct(ask)}$withFees. Can you do that?", nothing),
        Reply("FINAL OFFER", "${pct(finalRate(l))} on a $fixed$withFees is as far as I can go. A rate that can reset doesn't work for me.", nothing),
      )
    }
    val feePart = fees?.let { " and bring fees to $it" } ?: ""
    val friendly = if (useQuote && deal.quoteRate != null) {
      "$thanks I have a ${if (deal.quoteWritten) "written " else ""}${pct(deal.quoteRate)} elsewhere. Can you match it$feePart?"
    } else {
      "$thanks Could you get to ${pct(ask)}$feePart?"
    }
    val firm = fees?.let { "I'm ready to lock today at ${pct(ask)} with $it in fees. Can you do that?" }
      ?: "I'm ready to lock today at ${pct(ask)}. Can you do that?"
    val last = fees?.let { "${pct(finalRate(l))} with $it in fees is as far as I can go. If that works, send the lock." }
      ?: "${pct(finalRate(l))} is as far as I can go. If that works, send the lock."
    return listOf(
      Reply("FRIENDLY", friendly, if (useQuote) "Reveals: your competing quote" else nothing),
      Reply("FIRM", firm, nothing),
      Reply("FINAL OFFER", last, nothing),
    )
  }

  // ---------------------------------------------------------------- teaser rates (port of src/engine/teaser.ts)

  data class Teaser(val introRate: Double, val introMonths: Int, val period: String, val laterRate: Double?, val capRate: Double, val capAssumed: Boolean)
  data class TeaserMath(val intro: Double, val cap: Double, val later: Double?, val jump: Double)

  /** CFPB: the lifetime cap on an ARM is most commonly 5 percentage points above the start rate. */
  const val COMMON_CAP = 5.0
  private const val TEASER_MAX_MONTHS = 36
  private val NUM_WORD = mapOf(
    "one" to 1, "two" to 2, "three" to 3, "four" to 4, "five" to 5, "six" to 6, "seven" to 7, "eight" to 8, "nine" to 9, "ten" to 10,
    "eleven" to 11, "twelve" to 12, "eighteen" to 18, "twenty-four" to 24, "thirty-six" to 36,
  )
  private const val N = """(\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|eighteen|twenty-four|thirty-six)"""
  private const val UNIT = """(years?|yrs?|months?|mos?)\b"""
  private val IC = RegexOption.IGNORE_CASE
  private val PERIODS: List<Pair<Regex, Boolean>> = listOf(
    Regex("""\b(?:first|initial|opening|intro(?:ductory)?)\s+(?:$N[\s-]+)?$UNIT""", IC) to false,
    Regex("""\b(?:for\s+)?(?:year|yr)\s+(one|1)\b""", IC) to true,
    Regex("""\bafter\s+(?:the\s+)?(?:first\s+)?(?:$N[\s-]+)?$UNIT""", IC) to false,
    Regex("""\bfor\s+(?:the\s+next\s+)?$N[\s-]+$UNIT(?=[^.]{0,40}\b(?:then|after(?:wards?| that)?|thereafter)\b)""", IC) to false,
  )
  private val CHANGE = Regex("""\b(adjusts?|adjusting|adjustable|variable|floats?|floating|resets?|re-?prices?|moves? with|changes? with|tied to|indexed|index|market rate|go(?:es)? up|can rise|could rise|may rise|can change|could change|may change|will change|sofr)\b""", IC)
  private val EXPLICIT = Regex("""\b(teaser|intro(?:ductory)? rate|starter rate|promo(?:tional)? rate|starting rate)\b""", IC)
  private val LIFE_FIXED = Regex("""\bfixed (for|over) (the )?(life|whole|full|entire)|\bfixed for (30|15|20|10) years\b|\bnever (adjusts|changes)\b""", IC)
  private val NEGATED = Regex("""\b(not|never|no|won[’']?t|doesn[’']?t|isn[’']?t|don[’']?t|without)\s+(\w+\s+)?$""", IC)
  private val PCT = Regex("""(\d{1,2}(?:\.\d{1,3})?)\s?(?:%|percent\b)""", IC)
  private val CAP_ABS = Regex("""\b(?:capped at|cap(?:s|ped)? out at|never (?:go(?:es)? )?(?:above|over|higher than)|no higher than|max(?:imum)?(?: rate)?(?: of| is|:)?)\s*(\d{1,2}(?:\.\d{1,3})?)\s?%""", IC)
  private val CAP_PTS1 = Regex("""\b(\d(?:\.\d{1,3})?)\s?(?:%|percent|points?|pts?)\s+(?:lifetime\s+)?cap\b""", IC)
  private val CAP_PTS2 = Regex("""\b(?:lifetime\s+)?cap\s+(?:of|is)\s+(\d(?:\.\d{1,3})?)\s?(?:%|percent|points?|pts?)""", IC)
  private val LATER = Regex("""\b(then|after|goes? to|rises? to|resets? to|becomes)\b""", IC)

  private fun unitMonths(n: String, unit: String): Int {
    val count = if (n.isEmpty()) 1 else n.toIntOrNull() ?: NUM_WORD[n.lowercase()] ?: 1
    return if (unit.lowercase().startsWith("y")) count * 12 else count
  }

  fun periodWords(m: Int): String = when {
    m == 12 -> "the first year"
    m % 12 == 0 -> "the first ${m / 12} years"
    m == 1 -> "the first month"
    else -> "the first $m months"
  }

  fun fixedLabel(term: Double?): String =
    if (term != null && term >= 120 && term.toInt() % 12 == 0) "${term.toInt() / 12}-year fixed" else "fixed rate"

  /** "3% for the first year, then it adjusts": a low rate that lasts a short time, then moves. */
  fun teaser(raw: String): Teaser? {
    val t = raw.replace('\u00A0', ' ').replace(Regex("[\u2010-\u2015]"), "-")
    val explicit = EXPLICIT.containsMatchIn(t)
    if (LIFE_FIXED.containsMatchIn(t) && !explicit) return null
    var period: Pair<Int, Int>? = null // months, where the phrase starts
    for ((re, yearOne) in PERIODS) {
      val m = re.find(t) ?: continue
      val months = if (yearOne) 12 else unitMonths(m.groupValues[1], m.groupValues[2])
      val p = period
      if (p == null || m.range.first < p.second) period = months to m.range.first
    }
    val per = period ?: return null
    if (per.first < 1 || per.first > TEASER_MAX_MONTHS) return null

    val pcts = PCT.findAll(t).mapNotNull { m ->
      val v = m.groupValues[1].toDoubleOrNull()
      if (v != null && v > 0 && v < 30) Triple(v, m.range.first, m.range.last + 1) else null
    }.toList()
    if (pcts.isEmpty()) return null

    // "capped at 9%" is a ceiling; "a 5-point lifetime cap" is points above the start rate.
    val absHit = CAP_ABS.find(t)
    val ptsHit = CAP_PTS1.find(t) ?: CAP_PTS2.find(t)
    val capAbs = absHit?.groupValues?.get(1)?.toDoubleOrNull()
    val capPts = if (capAbs == null) ptsHit?.groupValues?.get(1)?.toDoubleOrNull() else null
    val capLocs = listOfNotNull(absHit?.range?.first, ptsHit?.range?.first)
    val usable = pcts.filter { p -> capLocs.none { c -> p.second >= c && p.second <= c + 40 } }
    if (usable.isEmpty()) return null

    // The intro rate is the percentage nearest the period phrase, preferring one before it.
    val before = usable.filter { it.second < per.second && per.second - it.third < 90 }
    val intro = before.lastOrNull() ?: usable.minByOrNull { abs(it.second - per.second) } ?: return null

    // "then 7.5%", "after that it goes to 7.5%".
    var later: Double? = null
    for (p in usable) {
      if (p.second > per.second && p.first > intro.first && p.second - per.second < 120 && LATER.containsMatchIn(t.substring(per.second, p.second))) {
        later = p.first
        break
      }
    }

    // Something has to say the rate changes afterwards, and not "it won't adjust".
    var changes = if (later != null) 1 else 0
    for (m in CHANGE.findAll(t)) {
      val lead = t.substring(maxOf(0, m.range.first - 24), m.range.first)
      if (!NEGATED.containsMatchIn(lead)) changes++
    }
    if (changes == 0 && !explicit) return null

    val assumed = capAbs == null && capPts == null
    var cap = capAbs ?: (intro.first + (capPts ?: COMMON_CAP))
    if (cap <= intro.first) cap = intro.first + COMMON_CAP
    val lr = later
    if (lr != null && lr > cap) cap = lr
    return Teaser(intro.first, per.first, periodWords(per.first), lr, Math.round(cap * 100) / 100.0, assumed)
  }

  fun payment(principal: Double, ratePct: Double, months: Double): Double {
    if (principal <= 0 || months <= 0) return 0.0
    val r = ratePct / 100 / 12
    if (r == 0.0) return principal / months
    val f = Math.pow(1 + r, months)
    return principal * r * f / (f - 1)
  }

  fun balanceAfter(principal: Double, ratePct: Double, months: Double, paid: Double): Double {
    val r = ratePct / 100 / 12
    val pmt = payment(principal, ratePct, months)
    if (r == 0.0) return principal - pmt * paid
    val f = Math.pow(1 + r, paid)
    return principal * f - pmt * (f - 1) / r
  }

  fun teaserMath(t: Teaser, amount: Double?, term: Double?): TeaserMath? {
    if (amount == null || amount <= 0 || term == null || term <= t.introMonths) return null
    val k = t.introMonths.toDouble()
    val intro = payment(amount, t.introRate, term)
    val balance = balanceAfter(amount, t.introRate, term, k)
    val cap = payment(balance, t.capRate, term - k)
    val later = t.laterRate?.let { payment(balance, it, term - k) }
    return TeaserMath(intro, cap, later, cap - intro)
  }

  /** The Check result for a teaser: a warning with the payment now and after the reset. */
  fun teaserCheck(t: Teaser, d: KDeal?): String {
    val m = teaserMath(t, d?.amount, d?.termMonths)
    val lines = mutableListOf("${pct(t.introRate)} · Teaser rate: low now, higher later")
    var detail = "${pct(t.introRate)} lasts only ${t.period}. After that the rate moves with the market."
    if (m != null) detail += " About ${money(m.intro)}/mo now, up to about ${money(m.cap)}/mo if it rises to ${pct(t.capRate)}."
    lines.add(detail)
    lines.add(
      if (t.capAssumed) "• ${pct(t.capRate)} is the start rate plus 5 points, the most common lifetime cap. Ask for this loan's caps in writing."
      else "• The message gives ${pct(t.capRate)} as the most it can reach.",
    )
    val fixed = fixedLabel(d?.termMonths)
    lines.add(
      if (d?.rangeLow != null && d.rangeHigh != null) "• Compare it with a $fixed quote. Today's range is ${pct(d.rangeLow)}–${pct(d.rangeHigh)}, and a fixed rate never changes."
      else "• Ask for a $fixed quote to compare. It starts higher and never changes.",
    )
    return lines.joinToString("\n")
  }

  fun teaserFacts(t: Teaser, d: KDeal?): List<String> {
    val m = teaserMath(t, d?.amount, d?.termMonths)
    val f = mutableListOf("The ${pct(t.introRate)} rate lasts ${t.period} (${t.introMonths} months).")
    if (m != null) f.add("Payment now: about ${money(m.intro)} a month.")
    f.add(
      if (t.capAssumed) "The most common lifetime cap is 5 points above the start rate, so the rate could reach ${pct(t.capRate)}."
      else "The message says the rate can reach ${pct(t.capRate)}.",
    )
    if (m != null) f.add("At ${pct(t.capRate)} after ${t.period}, the payment would be about ${money(m.cap)} a month, ${money(m.jump)} more.")
    val lp = m?.later
    if (t.laterRate != null && lp != null) f.add("The message says it moves to ${pct(t.laterRate)}: about ${money(lp)} a month.")
    return f
  }

  fun teaserLines(t: Teaser, d: KDeal?): List<String> {
    val m = teaserMath(t, d?.amount, d?.termMonths)
    val out = mutableListOf("${pct(t.introRate)} lasts only ${t.period}. Then the rate resets to a market index plus the lender's margin, so it can rise.")
    if (m != null) out.add("Payment now: about ${money(m.intro)}/mo. At ${pct(t.capRate)} it would be about ${money(m.cap)}/mo, ${money(m.jump)} more every month.")
    out.add(
      if (t.capAssumed) "Caps limit each rise and the total. The most common lifetime cap is 5 points. Ask for this loan's caps in writing."
      else "The message says the rate can reach ${pct(t.capRate)}. Ask for every cap in writing.",
    )
    out.add("A fixed rate starts higher but never changes. Ask for a ${fixedLabel(d?.termMonths)} quote to compare.")
    return out
  }

  private val NUMBER = Regex("""\$\s?\d[\d,]*(?:\.\d+)?|\d+(?:\.\d+)?\s?%""")
  private fun numberTokens(s: String): List<String> = NUMBER.findAll(s).map { m ->
    var x = m.value.replace(Regex("""[,$%\s]"""), "")
    if (x.contains('.')) x = x.trimEnd('0').trimEnd('.')
    x
  }.toList()

  /** True when every rate and dollar figure in a model's answer was in the facts or the message. */
  fun keepsNumbers(answer: String, facts: List<String>, message: String): Boolean {
    val allowed = mutableSetOf("5")
    for (s in facts + message) allowed.addAll(numberTokens(s))
    return numberTokens(answer).all { it in allowed }
  }

  /** The number check from the leak guard: does this text name the walk-away rate? */
  fun leaksWalkAway(text: String, l: KLimits): Boolean {
    if (abs(l.maxRate - l.targetRate) <= 0.0005) return false
    return rateMentions(text).any { abs(it - l.maxRate) < 0.0005 }
  }

  /** What to say instead of the walk-away rate: the target, which reveals nothing. */
  fun safer(l: KLimits): String =
    "I'm looking for ${pct(l.targetRate)} with ${money(l.maxFees)} in fees. Can you get there?"
}

// ---------------------------------------------------------------- redaction (port of src/engine/redact.ts)

internal object KRedact {
  private val NAME_STOP = setOf("home", "loans", "loan", "auto", "bank", "mortgage", "credit", "union", "finance", "financial", "lending", "the", "and", "group", "desk", "capital", "first", "national")
  private val KEEP = ("monday tuesday wednesday thursday friday saturday sunday january february march april may june july august " +
    "september october november december loan estimate rate lock closing disclosure fixed points apr arm gap fha va usda pmi vin " +
    "nmls ok okay yes no hi hello hey thanks thank dear congrats").split(" ").toSet()

  fun redact(text: String, names: List<String?>): String {
    var t = text
    fun sub(re: Regex, to: String) { t = re.replace(t, to) }
    sub(Regex("""\b[\w.+-]+@[\w-]+(?:\.[\w-]+)+\b"""), "[email]")
    sub(Regex("""\b(?:https?://|www\.)[^\s)]+""", RegexOption.IGNORE_CASE), "[link]")
    sub(Regex("""\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:com|net|org|io|co|info|biz|us|loans?|finance|xyz|top|site|online|click|link|example|app)\b(?:/[^\s)]*)?""", RegexOption.IGNORE_CASE), "[link]")
    sub(Regex("""\b\d{3}-\d{2}-\d{4}\b"""), "[id number]")
    sub(Regex("""\bnmls\s*(?:id|no\.?|number)?\s*#?\s*:?\s*\d{3,}""", RegexOption.IGNORE_CASE), "[licence]")
    sub(Regex("""(?:\+?1[\s.-]?)?\(?\b\d{3}\)?[\s.-]\d{3}[\s.-]\d{4}\b"""), "[phone]")
    sub(Regex("""\b\d{1,5}\s+(?:[A-Z][a-z]+\s){1,3}(?:St|Street|Ave|Avenue|Rd|Road|Blvd|Boulevard|Dr|Drive|Ln|Lane|Way|Ct|Court|Pl|Place)\b\.?"""), "[address]")
    sub(Regex("""(?<![$\d.,])\b\d{8,}\b"""), "[number]")
    val full = names.filterNotNull().map { it.trim() }.filter { it.length >= 2 }
    for (n in full) sub(Regex("""\b${Regex.escape(n)}\b""", RegexOption.IGNORE_CASE), "[name]")
    for (n in full) for (w in n.split(Regex("""\s+"""))) {
      if (w.length < 3 || w.lowercase() in NAME_STOP) continue
      sub(Regex("""\b${Regex.escape(w)}\b""", RegexOption.IGNORE_CASE), "[name]")
    }
    // Email signatures: the name on the line after "Best," / "Thanks," / "Regards," and so on.
    sub(Regex("""((?:^|\n)[ \t]*(?:[Bb]est(?: [Rr]egards| [Ww]ishes)?|[Kk]ind [Rr]egards|[Ww]arm [Rr]egards|[Rr]egards|[Tt]hanks|[Tt]hank [Yy]ou|[Ss]incerely|[Cc]heers|[Ww]armly|[Tt]alk [Ss]oon)[ \t]*[,.!]?[ \t]*\n[ \t]*)[A-Z][a-z'-]+(?:[ \t]+[A-Z][a-z'-]+){0,2}(?=[ \t]*(?:\n|$))"""), "\$1[name]")
    sub(Regex("""\b([Hh]i|[Hh]ello|[Hh]ey|[Dd]ear|[Tt]hanks|[Tt]hank you)[ ,]+(?!\[)([A-Z][a-z]{1,15})(?=[\s,.!])"""), "\$1 [name]")
    sub(Regex("""\b([Tt]his is|[Ii]t's|[Ii]ts|[Ii] am|[Ii]'m)\s+(?!\[)([A-Z][a-z]{1,15})(\s+(?:from|at|with)\b)"""), "\$1 [name]\$3")
    sub(Regex("""\b(from|at|with)\s+(?!\[)((?:[A-Z][A-Za-z&]+\s){1,3}(?:Bank|Loans|Lending|Mortgage|Auto|Motors|Credit Union|Financial|Finance|Capital|Home Loans))\b"""), "\$1 [name]")
    // Any other capitalised word in the middle of a sentence is treated as a name or place.
    val whole = t
    t = Regex("""\b[A-Z][a-z]{1,15}\b""").replace(whole) { m ->
      val word = m.value
      if (word.lowercase() in KEEP) return@replace word
      val before = whole.substring(0, m.range.first)
      if (before.isBlank() || Regex("""([.!?:]\s+|\n\s*|]\s*)$""").containsMatchIn(before)) word else "[name]"
    }
    return t.replace(Regex("""(\[name])(\s+\[name])+"""), "[name]")
  }
}

// ---------------------------------------------------------------- the keyboard

@OptIn(PublicPreviewAPI::class)
class SecondLookKeyboardService : InputMethodService() {
  private enum class Tone { NEUTRAL, OK, WARN, DANGER, SCAM }

  private class Palette(dark: Boolean) {
    val panel = if (dark) 0xFF1B1D1B.toInt() else 0xFFD9D6CE.toInt()
    val card = if (dark) 0xFF3B403C.toInt() else 0xFFF8F7F3.toInt()
    val text = if (dark) 0xFFF1EFE9.toInt() else 0xFF232926.toInt()
    val muted = if (dark) 0xFFA9AEA8.toInt() else 0xFF555B57.toInt()
    val coral = 0xFFFF6B5C.toInt()
    val onCoral = 0xFF1F2422.toInt()
    val okBg = if (dark) 0xFF23382C.toInt() else 0xFFD9E8DC.toInt()
    val okText = if (dark) 0xFF7FD8A6.toInt() else 0xFF1F6B45.toInt()
    val warnBg = if (dark) 0xFF3D3216.toInt() else 0xFFF6E7C1.toInt()
    val warnText = if (dark) 0xFFF2C866.toInt() else 0xFF7F5200.toInt()
    val dangerBg = if (dark) 0xFF47201C.toInt() else 0xFFF8D9D4.toInt()
    val dangerText = if (dark) 0xFFFF9C90.toInt() else 0xFFA82A1E.toInt()
    val cloudBg = if (dark) 0xFF173540.toInt() else 0xFFD6ECF5.toInt()
    val cloudText = if (dark) 0xFF7FD3EE.toInt() else 0xFF0F5E7A.toInt()
    val scam = 0xFFC8301F.toInt()
  }

  private val scope = MainScope()
  private lateinit var c: Palette
  private lateinit var dealChip: TextView
  private lateinit var badge: TextView
  private lateinit var body: TextView
  private lateinit var replies: LinearLayout
  private lateinit var scroll: ScrollView
  private var pack: KPack? = null
  private var busy = false
  private var lastInserted: String? = null

  private val deal: KDeal? get() = pack?.deal

  override fun onCreate() {
    super.onCreate()
    try {
      SecondLookShared.ensureFirebase(this)
    } catch (e: Exception) {
      // The keyboard still works on its rules without Firebase.
    }
  }

  override fun onDestroy() {
    scope.cancel()
    super.onDestroy()
  }

  // A small panel, never the full-screen editor.
  override fun onEvaluateFullscreenMode(): Boolean = false

  private fun dp(v: Int): Int = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), resources.displayMetrics).toInt()

  private fun rounded(color: Int, radius: Int, stroke: Int? = null): GradientDrawable = GradientDrawable().apply {
    setColor(color)
    cornerRadius = dp(radius).toFloat()
    if (stroke != null) setStroke(dp(2), stroke)
  }

  private fun label(size: Float, bold: Boolean, color: Int): TextView = TextView(this).apply {
    setTextSize(TypedValue.COMPLEX_UNIT_SP, size)
    setTextColor(color)
    if (bold) typeface = Typeface.DEFAULT_BOLD
  }

  private fun key(text: String, desc: String, hot: Boolean, onTap: () -> Unit): TextView = label(15f, true, if (hot) c.onCoral else c.text).apply {
    this.text = text
    contentDescription = desc
    gravity = Gravity.CENTER
    background = rounded(if (hot) c.coral else c.card, 12)
    isClickable = true
    setOnClickListener { onTap() }
  }

  override fun onCreateInputView(): View {
    val dark = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
    c = Palette(dark)
    val root = LinearLayout(this).apply {
      orientation = LinearLayout.VERTICAL
      setBackgroundColor(c.panel)
      setPadding(dp(10), dp(10), dp(10), dp(12))
      layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
    }

    val header = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
    dealChip = label(12f, true, c.text).apply {
      background = rounded(c.card, 14)
      setPadding(dp(10), dp(5), dp(10), dp(5))
    }
    badge = label(12f, true, c.muted).apply { setPadding(dp(10), dp(5), dp(10), dp(5)) }
    header.addView(dealChip)
    header.addView(View(this), LinearLayout.LayoutParams(0, 1, 1f))
    header.addView(badge)
    root.addView(header)

    val content = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    body = label(14f, false, c.text).apply {
      setLineSpacing(0f, 1.2f)
      setPadding(dp(12), dp(10), dp(12), dp(10))
      background = rounded(c.card, 14)
    }
    content.addView(body)
    replies = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    content.addView(replies)
    scroll = ScrollView(this).apply { addView(content) }
    root.addView(scroll, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(200)).apply { topMargin = dp(8) })

    val keys = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
    val globe = key("🌐", "Switch keyboard", false) { nextKeyboard() }
    globe.setOnLongClickListener { picker(); true }
    keys.addView(globe, LinearLayout.LayoutParams(dp(46), dp(46)))
    for ((text, hot, action) in listOf(
      Triple("Check", false, { tapCheck() }),
      Triple("Counter", true, { tapCounter() }),
      Triple("Explain", false, { tapExplain() }),
    )) {
      keys.addView(key(text, text, hot, action), LinearLayout.LayoutParams(0, dp(46), 1f).apply { marginStart = dp(8) })
    }
    root.addView(keys, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(10) })
    return root
  }

  override fun onStartInputView(info: EditorInfo?, restarting: Boolean) {
    super.onStartInputView(info, restarting)
    pack = KPack.parse(SecondLookShared.readKeyboard(this, SecondLookShared.PACK_KEY))
    if (!restarting) lastInserted = null
    if (!busy) showReady()
  }

  // ---------------------------------------------------------------- display

  private fun show(text: String, source: String, tone: Tone = Tone.NEUTRAL) {
    replies.removeAllViews()
    body.text = text
    val (bg, fg) = when (tone) {
      Tone.OK -> c.okBg to c.okText
      Tone.WARN -> c.warnBg to c.warnText
      Tone.DANGER -> c.dangerBg to c.dangerText
      Tone.SCAM -> c.scam to Color.WHITE
      Tone.NEUTRAL -> c.card to c.text
    }
    body.background = rounded(bg, 14)
    body.setTextColor(fg)
    badge.text = source
    val (bbg, bfg) = when {
      source.startsWith("Cloud") -> c.cloudBg to c.cloudText
      source.startsWith("On-device") -> c.okBg to c.okText
      source.isEmpty() -> Color.TRANSPARENT to c.muted
      else -> c.card to c.muted
    }
    badge.background = rounded(bbg, 14)
    badge.setTextColor(bfg)
    dealChip.text = deal?.let { "🔒 ${it.label}" } ?: "No deal selected"
    scroll.scrollTo(0, 0)
  }

  private fun addReply(r: KRules.Reply, hot: Boolean, onTap: (String) -> Unit) {
    val card = LinearLayout(this).apply {
      orientation = LinearLayout.VERTICAL
      setPadding(dp(12), dp(8), dp(12), dp(8))
      background = rounded(c.card, 14, if (hot) c.coral else null)
      isClickable = true
      contentDescription = "${r.tone}. ${r.text}. ${r.reveals}. Tap to put it in the message box."
      setOnClickListener { onTap(r.text) }
    }
    card.addView(label(11f, true, if (hot) c.dangerText else c.muted).apply { text = r.tone })
    card.addView(label(13f, false, c.text).apply { text = r.text; setLineSpacing(0f, 1.15f) })
    card.addView(label(11f, false, c.muted).apply { text = r.reveals })
    replies.addView(card, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(6) })
  }

  private fun showReady() {
    if (deal == null) {
      return show("Set your limits in the Quotekey app. They are shared with this keyboard so it can keep replies inside them.", "")
    }
    show("Copy their message, then pick one.", "")
  }

  // ---------------------------------------------------------------- the text around it

  private fun copied(): String? {
    val clip = (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).primaryClip
    val text = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()?.trim()
    if (text.isNullOrEmpty() || text.startsWith("SL1.")) {
      show("Copy their message first. Press and hold it in the chat, tap Copy, then come back here.", "")
      return null
    }
    return text
  }

  private fun fieldText(): String {
    val ic = currentInputConnection ?: return ""
    val before = ic.getTextBeforeCursor(4000, 0) ?: ""
    val after = ic.getTextAfterCursor(4000, 0) ?: ""
    return "$before$after"
  }

  /** Replaces whatever is in the message box. Nothing is sent: the user presses send. */
  private fun replaceField(text: String) {
    val ic = currentInputConnection ?: return
    ic.beginBatchEdit()
    val before = ic.getTextBeforeCursor(4000, 0)?.length ?: 0
    val after = ic.getTextAfterCursor(4000, 0)?.length ?: 0
    ic.deleteSurroundingText(before, after)
    ic.commitText(text, 1)
    ic.endBatchEdit()
    lastInserted = text
  }

  // ---------------------------------------------------------------- keys

  private fun nextKeyboard() {
    val switched = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) switchToNextInputMethod(false) else false
    if (!switched) picker()
  }

  private fun picker() {
    (getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager).showInputMethodPicker()
  }

  private fun tapCheck() {
    if (busy) return
    // Text the user typed in the box is their own reply: run the leak guard on it.
    val own = fieldText().trim()
    if (own.isNotEmpty() && own != lastInserted?.trim()) {
      val l = deal?.limits ?: return show("Set your limits in the Quotekey app so your replies can be checked against them.", "")
      if (KRules.leaksWalkAway(own, l)) {
        show(
          "Hold on before you send\nThis gives away your walk-away rate. Once a lender knows the highest number you'll accept, that is usually the number you get.",
          "Offline rules",
          Tone.DANGER,
        )
        addReply(KRules.Reply("SAFER VERSION", KRules.safer(l), "Reveals: nothing private"), true) { insert(it) }
        return
      }
      return show("Your reply doesn't give away your walk-away rate. Read it, then press send.", "Offline rules", Tone.OK)
    }
    val text = copied() ?: return
    val scam = KRules.scamReasons(text, deal?.rangeLow, listOfNotNull(deal?.lender, deal?.contact))
    if (scam.isNotEmpty()) {
      return show("Likely a scam. Don't reply.\n• " + scam.joinToString("\n• "), "Offline rules", Tone.SCAM)
    }
    val rate = KRules.rate(text)
      ?: return show("Not enough to judge yet\nNo rate in this message. Ask for the rate, APR, fees and term in writing.", "Offline rules")
    // A teaser rate is judged on what it can become, never on the low number.
    KRules.teaser(text)?.let { return show(KRules.teaserCheck(it, deal), "Offline rules", Tone.WARN) }
    val parts = mutableListOf<String>()
    val d = deal
    if (d?.rangeLow != null && d.rangeHigh != null) {
      parts.add(KRules.rangeLine(rate, d.rangeLow, d.rangeHigh))
    }
    d?.limits?.let { l ->
      if (rate > l.maxRate + 0.0005) parts.add("The rate is over your limit.")
      KRules.fees(text)?.let { f -> if (f > l.maxFees) parts.add("Fees are ${KRules.money(f - l.maxFees)} over your limit.") }
    }
    val over = parts.any { it.startsWith("Above") || it.contains("over your limit") }
    val headline = if (over) "Real offer, but overpriced" else if (parts.isEmpty()) "Real offer, not compared yet" else "Competitive offer"
    show("${KRules.pct(rate)} · $headline\n${parts.joinToString(" ")}".trim(), "Offline rules", if (over) Tone.WARN else Tone.OK)
  }

  private fun tapCounter() {
    if (busy) return
    val text = copied() ?: return
    if (KRules.scamReasons(text, deal?.rangeLow, listOfNotNull(deal?.lender, deal?.contact)).isNotEmpty()) {
      return show("Likely a scam. Don't reply.\nNo reply is offered for scam messages. Don't tap the link.", "Offline rules", Tone.SCAM)
    }
    val d = deal
    if (d?.limits == null) return show("Set your limits in the Quotekey app first. Replies are written to stay inside them.", "")
    val tz = KRules.teaser(text)
    val list = KRules.replies(d, KRules.fees(text), tz)
    if (tz != null) {
      show("Their low rate resets after ${tz.period}, so every reply asks for a fixed rate inside your limits. Tap one to put it in the message box. You press send.", "Offline rules", Tone.WARN)
    } else {
      show("Tap a reply to put it in the message box. You press send.", "Offline rules")
    }
    list.forEachIndexed { i, r -> addReply(r, i == 0) { insert(it) } }
  }

  private fun insert(text: String) {
    // Final gate: nothing that names the walk-away rate is ever typed for the user.
    val l = deal?.limits
    if (l != null && KRules.leaksWalkAway(text, l)) return
    replaceField(text)
    show("Filled in by Quotekey. Read it, then press send.", badge.text?.toString() ?: "", Tone.OK)
  }

  private fun tapExplain() {
    if (busy) return
    val text = copied() ?: return
    busy = true
    val tz = KRules.teaser(text)
    val facts = tz?.let { KRules.teaserFacts(it, deal) }
    val tone = if (tz != null) Tone.WARN else Tone.NEUTRAL
    show("Putting it in plain words…", "")
    scope.launch {
      val result = try {
        withTimeoutOrNull(30_000) { explain(text, facts) }
      } catch (e: Exception) {
        null
      }
      busy = false
      // A model that changed the worked-out numbers is not shown; the rule lines are.
      if (result != null && (facts == null || KRules.keepsNumbers(result.first, facts, text))) {
        show(result.first, result.second, tone)
      } else if (tz != null) {
        show("• " + KRules.teaserLines(tz, deal).joinToString("\n• "), "Offline rules", tone)
      } else {
        show(
          "APR is the yearly cost with most fees folded in. Fees are what you pay at signing; ask which are the lender's own. A rate lock holds the rate until a set date.",
          "Offline rules",
        )
      }
    }
  }

  /** Same as src/engine/prompts.ts explainPrompt. `facts` are numbers worked out on the phone. */
  private fun explainPrompt(message: String, facts: List<String>?): String {
    val lines = mutableListOf("[task:explain]", "Explain this loan message to someone with no finance background.")
    if (!facts.isNullOrEmpty()) {
      lines.add("This offer has a low starting rate that only lasts a short time, then the rate changes with the market.")
      lines.add("Write four short lines, each under 25 words, each starting with \"- \":")
      lines.add("when the low rate ends; that the new rate is a market index plus the lender's margin, so it can rise;")
      lines.add("how much the payment could go up, using the facts below; and why a fixed rate is safer to compare against.")
      lines.add("Facts worked out on the phone. Use these numbers exactly and do not add others:")
      facts.forEach { lines.add("* $it") }
    } else {
      lines.add("Write three or four short lines, each under 25 words, each starting with \"- \".")
      lines.add("Say what is being offered, what each term means, and one question worth asking.")
    }
    lines.add("Do not say whether to accept it.")
    lines.add("-----")
    lines.add(message.take(1800))
    lines.add("-----")
    return lines.joinToString("\n")
  }

  private fun tidy(answer: String): String =
    answer.lines().map { it.trim() }.filter { it.isNotEmpty() }.joinToString("\n") { if (it.startsWith("- ")) "• " + it.substring(2) else it }

  /** Gemini Nano on the phone with the real message; otherwise the redacted message in the cloud. */
  private suspend fun explain(text: String, facts: List<String>?): Pair<String, String>? {
    if (!SecondLookShared.ensureFirebase(this)) return null
    val ai = Firebase.ai(backend = GenerativeBackend.googleAI())
    val cloudModel = try {
      Firebase.remoteConfig.getString("cloud_model")
    } catch (e: Exception) {
      ""
    }.ifEmpty { "gemini-3.5-flash-lite" }

    val onDevice = try {
      FirebaseAIOnDevice.checkStatus() == OnDeviceModelStatus.AVAILABLE
    } catch (e: Exception) {
      false
    }
    if (onDevice) {
      try {
        val model = ai.generativeModel(
          modelName = cloudModel,
          onDeviceConfig = OnDeviceConfig(mode = InferenceMode.ONLY_ON_DEVICE, modelOption = SecondLookShared.modelOption(this)),
        )
        val answer = model.generateContent(explainPrompt(text, facts)).text
        if (!answer.isNullOrBlank()) return tidy(answer) to "On-device"
      } catch (e: Exception) {
        // fall through to the redacted cloud path, if allowed
      }
    }
    if (pack?.cloudFallback == false) return null
    val d = deal
    val redacted = KRedact.redact(text, listOf(d?.lender, d?.contact))
    val answer = ai.generativeModel(modelName = cloudModel).generateContent(explainPrompt(redacted, facts)).text
    return if (answer.isNullOrBlank()) null else tidy(answer) to "Cloud · redacted"
  }
}
