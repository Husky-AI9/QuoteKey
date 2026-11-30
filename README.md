# Quotekey

**The loan negotiator in your keyboard: check the quote, counter it, and never give away your number.**

<sub>Formerly SecondLook. The app ID and Firebase project keep that name.</sub>

Built for [#BuildHybridAI 2026](https://firebasehybridaihackathon.devpost.com/) · Firebase AI Logic hybrid inference · iPhone, Android and Chrome from one codebase

[![Tests](https://github.com/Husky-AI9/QuoteKey/actions/workflows/test.yml/badge.svg)](https://github.com/Husky-AI9/QuoteKey/actions/workflows/test.yml)
[![runs on](https://img.shields.io/badge/runs%20on-iPhone%20%C2%B7%20Android%20%C2%B7%20Chrome-3D4A45)](#testing-it-as-a-judge)
[![AI](https://img.shields.io/badge/AI-Firebase%20AI%20Logic%20hybrid%20inference-FF6B5C)](#where-firebase-ai-logic-is-called)
[![on-device](https://img.shields.io/badge/on--device-Apple%20Foundation%20Models%20%C2%B7%20Gemini%20Nano-2F7A55)](#why-hybrid-inference-is-the-product)
[![Firebase](https://img.shields.io/badge/Firebase-App%20Check%20%C2%B7%20Remote%20Config%20%C2%B7%20Auth%20%C2%B7%20Hosting-F6A623)](#firebase-products-used)
[![price](https://img.shields.io/badge/price-free-2F7A55)](#testing-it-as-a-judge)
[![licence](https://img.shields.io/badge/licence-Apache%202.0-blue)](LICENSE)

[Demo video](#demo-video) · [Live web app](https://secondlook-7b7d5.web.app) · [Chrome extension](extension/README.md) · [Test builds](#testing-it-as-a-judge) · [For judges](#for-judges) · [Where AI Logic is called](#where-firebase-ai-logic-is-called) · [Tests](#tests) · [Honest scope](#honest-scope)

<a href="docs/architecture/secondlook-architecture.svg"><img src="docs/architecture/secondlook-architecture.svg" width="100%" alt="Animated architecture: a lender's text is checked by rules and loan math on the phone, read by an on-device model through Firebase AI Logic, and turned into three replies by code that fills in the numbers and blocks leaks. Only what the phone allows out goes to the cloud model and Google Search for today's range."></a>

<sub>Animated diagram (opens full size): one lender message moving through Quotekey. Green is your phone, blue is the cloud. A static copy is in [docs/architecture](docs/architecture/secondlook-architecture.png).</sub>

**The cloud knows the market. The phone knows you.**

A lender or car dealer texts you a rate. Is it real? Is it a fair price? What do you say back
without giving away the highest rate you would accept? Quotekey reads the message on your
device, checks it against limits you locked with a PIN, and writes three replies that stay
inside those limits. It works where you type: a keyboard on iPhone and Android, and a side
panel in Chrome. You press send. The lender's message and your limits never leave the device.

Quotekey compares numbers and helps you word a reply. It is not a lender or a financial
adviser.

> **Measured** ([details](docs/EVAL.md)). These numbers come from a held-out set written before the November 28 fixes and never used to tune the rules.
>
> | Check (code on the phone, no model) | Before | After |
> |---|---|---|
> | **Leak guard** stops a reply that gives away your walk-away rate, credit or deadline | 13 / 35 | **32 / 35** |
> | Leak guard wrongly stops a safe reply | 0 / 20 | **0 / 20** |
> | **Scam rules** catch a scam text | 14 / 20 | **19 / 20** |
> | Scam rules flag a real lender's text | 0 / 20 | **0 / 20** |
> | **Quote reader** gets rate, APR, fees, term, points and payment right | 9 / 10 | **10 / 10** |
>
> On the larger tuned set, the leak guard now stops **257 of 257** leaks, up from 109. That includes the walk-away rate written as "6.25" with no %, "six and a quarter", "6¼%" or "625 bps", none of which it caught before. It wrongly stops **0 of 104** safe replies.

## For judges

| Criterion | What to look at | Where |
|---|---|---|
| **Technological implementation** | All three Firebase AI Logic inference modes, chosen per prompt by one privacy router. Native adapters for Apple Foundation Models (iOS), Gemini Nano through AICore (Android) and Chrome's built-in Gemini Nano (web). The same panel ships as an iPhone keyboard, an Android keyboard and a Chrome extension. App Check on every platform, Remote Config, Anonymous Auth, Hosting. Four automated test suites in CI. | [Where AI Logic is called](#where-firebase-ai-logic-is-called) · [`src/ai/router.ts`](src/ai/router.ts) · [Tests](#tests) |
| **Design** | One complete loop: check → verdict → counter → leak guard → rounds, with a savings counter. Every answer carries a badge saying where it ran. Light and dark. The panel appears where the negotiation actually happens, not in a separate chatbot. | [Screenshots](#screenshots) · [Where you type](#where-you-type) |
| **Potential impact** | Almost half of mortgage borrowers seriously consider only one lender (CFPB), and similar borrowers' rates differ by about half a point, over $1,000 a year (CFPB, 2023). Quotes arrive by text and people answer them alone, against a deadline. The two costly mistakes are replying with your walk-away number and replying to a scam that looks like an offer. Quotekey catches both before you send. [Measured](docs/EVAL.md): 32 of 35 held-out leaks stopped, 19 of 20 scams caught, no false alarms. | [The problem](#the-problem-and-who-its-for) |
| **Quality of the idea** | Hybrid inference is the privacy promise, not a cost saving: private text only ever reaches an on-device model, models write around placeholders so the walk-away rate is never in any prompt, and the cloud gets either redacted text or five coarse facts you can see. | [Why hybrid inference is the product](#why-hybrid-inference-is-the-product) · [Safety and privacy](#safety-and-privacy) |
| **Submission requirements** | Platforms, App Check, runtime use of Firebase AI Logic, licence, hosted build, video, no secrets in the repo. | [Submission checklist](#submission-checklist) |

## Submission checklist

| Requirement | How Quotekey meets it |
|---|---|
| Gen AI app with Firebase AI Logic and supported Firebase products | Firebase AI Logic hybrid inference, plus App Check, Remote Config, Anonymous Auth and Hosting ([table](#firebase-products-used)). |
| Web (Chrome): Gemini Nano via Firebase AI Logic | [`src/ai/platform.web.ts`](src/ai/platform.web.ts) uses `getGenerativeModel(ai, { mode: InferenceMode… })` with Chrome's built-in Gemini Nano. Hosted at **https://secondlook-7b7d5.web.app**, and packaged as a [Chrome extension](extension/README.md). |
| Android: Gemini Nano 4 via Firebase AI Logic | [`SecondLookAIModule.kt`](modules/secondlook-ai/android/src/main/java/expo/modules/secondlookai/SecondLookAIModule.kt) and the keyboard [`SecondLookKeyboardService.kt`](modules/secondlook-ai/android/src/main/java/expo/modules/secondlookai/SecondLookKeyboardService.kt) use `OnDeviceConfig(mode = InferenceMode…, modelOption = …)`; the default model option is the Gemini Nano 4 preview category. |
| iOS: Apple Foundation Models via Firebase AI Logic | [`SecondLookAIModule.swift`](modules/secondlook-ai/ios/SecondLookAIModule.swift) uses `FirebaseAI.SystemLanguageModel`, `HybridModel(primary:secondary:)` and `generativeModelSession`. |
| App Check (debug tokens accepted) | Enforced for Firebase AI Logic. Web uses reCAPTCHA Enterprise; the iOS and Android test builds use debug tokens injected at build time from GitHub secrets. |
| Firebase AI Logic imported and called at runtime | Every model call goes through [`src/ai/router.ts`](src/ai/router.ts) to the three adapters above (call sites [listed below](#where-firebase-ai-logic-is-called)). |
| Public repo with an open-source licence | [Apache 2.0](LICENSE). |
| Working project for testing | Hosted web app, plus the Android APK, iPhone .ipa and Chrome extension as direct downloads from the [latest release](https://github.com/Husky-AI9/QuoteKey/releases/latest): see [Testing it as a judge](#testing-it-as-a-judge). |
| Demo video (3 minutes or less, English, YouTube) | [Demo video](#demo-video). |
| No production keys, project secrets or personal data in the repo | Firebase config files and App Check tokens come from GitHub secrets at build time and are git-ignored. Every name and number in the samples is made up. |
| What was built during the submission period | [Built during the hackathon](#built-during-the-hackathon). |

## The problem, and who it's for

**The moment.** A mortgage lender or a car dealer texts you a quote: "6.40% on a 30-yr fixed,
$1,850 in fees. Lock ends Friday." You have to decide, usually alone and against a deadline,
whether it is real, whether it is fair, and what to say back.

**Who it's for.** People refinancing a home or financing a car who get quotes by text or email
and negotiate them without a broker.

**Why it matters, in numbers.**
- Almost half of mortgage borrowers seriously consider only one lender or broker, and 77% apply
  with just one ([CFPB](https://www.consumerfinance.gov/about-us/blog/nearly-half-of-mortgage-borrowers-dont-shop-around-when-they-buy-a-home/)).
- Lenders' rates for similar borrowers differ by about half a percentage point. A 0.5-point
  difference costs over $1,000 a year on a typical mortgage
  ([CFPB, 2023](https://www.consumerfinance.gov/about-us/blog/mortgage-data-shows-borrowers-could-save-100-month-choosing-cheaper-lenders)).
- Even in 2026, borrowers with nearly identical credit lock rates an average of 0.38 points
  apart, about $76 a month on a $300,000 loan
  ([ICE Mortgage Monitor via MPA, Aug 2026](https://www.mpamag.com/us/mortgage-industry/industry-trends/rate-dispersion-persists-for-identical-borrowers-research-shows/585680)).
- Shopping pays most when rates are high: about $600–$1,200 a year
  ([Freddie Mac, 2023](https://www.freddiemac.com//research/insight/20230216-when-rates-are-higher-borrowers-who-shop-around-save)).
- Quotekey makes the second quote and the counter-offer a two-tap job, in the app where the
  quote arrived.

**What goes wrong today.**
- Pasting the quote into a chatbot sends your situation, your lender's name and your limits to
  a server.
- One honest sentence ("the highest I can go is 6.25%") hands the lender your walk-away rate,
  and that is usually the rate you end up paying.
- "Pre-approved, pay the $250 processing fee to release your funds" texts look like real offers.

**What Quotekey does instead.**
- A verdict in one tap: scam, needs more detail, overpriced or competitive, with the money first.
- Three replies (friendly, firm, final offer) that stay inside the limits you locked, each
  labelled with what it reveals.
- A leak guard that stops a reply naming your walk-away rate and offers a safer version.
- A scam gate run by code: no reply is offered, and the message goes nowhere.

## Why hybrid inference is the product

Most hybrid demos use on-device as a cheaper copy of the cloud. Here the two do different
jobs, and the split is the privacy promise:

| What happens | Where it runs | Firebase AI Logic mode | Why |
|---|---|---|---|
| Read the lender's message, decode rate, fees, term | On-device model | `ONLY_ON_DEVICE` | The message contains names and your situation. The SDK itself refuses the cloud. |
| Write three counter-offers | On-device model | `ONLY_ON_DEVICE` | Same. The model writes words around placeholders; code fills in your numbers, so the walk-away rate is never in any prompt. |
| Check your own wording for leaks | Code, then on-device model | `ONLY_ON_DEVICE` | Your own words never go to the cloud. |
| Same steps when the device has no model | Cloud, **redacted** text | `PREFER_ON_DEVICE` | Names, phone numbers, links and licence numbers are removed first. The answer is labelled "Cloud · redacted". Can be turned off in Settings. |
| Today's market range, with sources | Cloud + Grounding with Google Search | `ONLY_IN_CLOUD` | The device cannot know the market. Only coarse facts are sent (product, amount band, credit band, state), shown to you as "What the cloud will see". Only when you ask. |
| Loan math, limit checks, scam rules | Plain code | none | Arithmetic and safety checks should not depend on a model. Works in airplane mode. |

Every result carries a badge that says where it ran: **On-device**, **Cloud**,
**Cloud · redacted** or **Offline rules**.

## Testing it as a judge

**Fastest: one click, no install.** Open
**[secondlook-7b7d5.web.app/?judge=1](https://secondlook-7b7d5.web.app/?judge=1)** in desktop
Chrome. Judge mode loads two made-up deals and locks their limits with PIN **2468**, shown
on Home, so every feature works at once.
1. Open the **Keyboard** tab, tap the lender's message to copy it, then tap **Check**,
   **Counter** and **Explain**.
2. Type "the highest I can go is six and a quarter" in the message box and tap **Check**:
   the leak guard stops it.
3. Settings → **Where answers run** shows whether Chrome's built-in Gemini Nano is ready on
   your computer.

Without judge mode: Home → **Load sample deals**, then the **Limits** tab → any 4-digit PIN →
**Lock limits**. Replies are only written once limits are locked.

**Quotekey for Chrome (the web keyboard).** Download
[Quotekey-chrome-extension.zip](https://github.com/Husky-AI9/QuoteKey/releases/latest/download/Quotekey-chrome-extension.zip) and unzip it, open
`chrome://extensions`, turn on Developer mode, click **Load unpacked** and pick the unzipped
folder (the same files as the [`extension`](extension/README.md) folder here). On any page, select a lender's message →
right-click → **Quotekey: check their message**. Tap a reply in the side panel and it is
typed into the page's reply box. The panel keeps its own data, so load the sample deals and
lock the limits inside the panel first (see "Without judge mode" above).

**Test builds**: direct downloads from the [latest release](https://github.com/Husky-AI9/QuoteKey/releases/latest), no GitHub sign-in needed.

| Platform | Download | Notes |
|---|---|---|
| Android | [Quotekey-android.apk](https://github.com/Husky-AI9/QuoteKey/releases/latest/download/Quotekey-android.apk) | Keyboard tab → **Turn on the keyboard**, then switch to Quotekey in any app. On-device needs a phone with Gemini Nano; otherwise the redacted cloud fallback runs. |
| iPhone | [Quotekey-iphone-unsigned.ipa](https://github.com/Husky-AI9/QuoteKey/releases/latest/download/Quotekey-iphone-unsigned.ipa) | Install with Sideloadly ([SETUP.md §5](SETUP.md#5-iphone)). On-device needs an iPhone 15 Pro or newer with Apple Intelligence on. If the keyboard asks for your limits, tap **Copy pack code** on the app's Keyboard tab, then open the keyboard again (a sideloaded build can't share the keychain: [T4](docs/T1-T4.md#results-on-a-real-iphone)). |
| Chrome | [Quotekey-chrome-extension.zip](https://github.com/Husky-AI9/QuoteKey/releases/latest/download/Quotekey-chrome-extension.zip) | Unzip, then **Load unpacked** (see above). |

The APK and the .ipa are built by GitHub Actions ([Android APK](https://github.com/Husky-AI9/QuoteKey/actions/workflows/android-apk.yml),
[iOS unsigned .ipa](https://github.com/Husky-AI9/QuoteKey/actions/workflows/ios-unsigned.yml));
the release notes link the exact runs. Both include an App Check debug token (accepted by the
hackathon rules), added at build time from a GitHub secret.

## Demo video

**YouTube (2:59):** https://www.youtube.com/watch?v=VR6eS89UXAQ

1. **0:00** The hook: a "3% for the first year" text, and how far the payment can climb when it resets.
2. **0:12** A real iPhone in Airplane Mode. Copy the lender's text and switch to the Quotekey keyboard. Check flags the teaser rate, Explain runs Apple's on-device model, and Counter writes three replies that each ask for a fixed rate. Send, and the lender replies.
3. **1:04** The web and Chrome: today's range from a live Google Search, an emailed quote → right-click → Counter typed into the reply, and the leak guard.
4. **1:39** The Android keyboard in any app: Check, Counter, the leak guard (also "six and a quarter"), Explain through Firebase AI Logic in the cloud with names removed, and a scam text.
5. **2:16** Under the hood: one privacy router, all three Firebase AI Logic modes, App Check, Remote Config, Auth and Hosting, and the measured results.

## Screenshots

**iPhone keyboard** (a real iPhone, iOS 26, Airplane Mode on; frames from the unedited
[screen recording](docs/evidence/ios/iphone-keyboard-airplane-mode.mp4), more in
[docs/evidence/ios](docs/evidence/ios)):

| ![Airplane Mode on](docs/evidence/ios/1-airplane-mode-on.jpg) | ![Check: teaser rate](docs/evidence/ios/2-check-teaser-rate.jpg) | ![Explain on-device in Airplane Mode](docs/evidence/ios/3-explain-on-device-airplane-mode.jpg) | ![Counter: three fixed-rate replies](docs/evidence/ios/4-counter-fixed-rate-replies.jpg) | ![Sent, and the lender replies](docs/evidence/ios/5-sent-lender-replies.jpg) |
|:-:|:-:|:-:|:-:|:-:|
| Airplane Mode on | Check: teaser rate | Explain: **On-device**, ✈ in the status bar | Counter: three fixed-rate replies | Sent; the lender replies |

**Android keyboard** (from the [emulator test](#tests), Android 14):

| ![Check](docs/screenshots/android-keyboard-check.jpg) | ![Counter](docs/screenshots/android-keyboard-counter.jpg) | ![Leak guard](docs/screenshots/android-keyboard-leak-guard.jpg) | ![Explain](docs/screenshots/android-keyboard-explain.jpg) |
|:-:|:-:|:-:|:-:|
| Check: over your limit | Counter: three replies | Leak guard + safer version | Explain, Cloud · redacted |

**Today's range, live** (the hosted app, Nov 26, 2026: Firebase AI Logic in the cloud with Grounding with Google Search):

<img src="docs/screenshots/web-live-range.jpg" width="300" alt="Verdict for a 6.40% quote: today's range 6.88–7.38% from a live Google Search, Cloud · 6 sources, with Google's search suggestions and the source links listed">

**Quotekey for Chrome** (from the [extension test](#tests), Chromium):

| ![Verdict in the side panel](docs/screenshots/chrome-panel-verdict.jpg) | ![Three replies](docs/screenshots/chrome-panel-replies.jpg) | ![Reply typed into the page](docs/screenshots/chrome-reply-typed.jpg) | ![Leak guard](docs/screenshots/chrome-panel-leak-guard.jpg) |
|:-:|:-:|:-:|:-:|
| Right-click → verdict | Counter | Reply typed into the page | Your own draft → leak guard |

**The app** (rendered by the browser test harness with sample data):

| ![Verdict](docs/screenshots/a03-verdict.png) | ![Cloud redacted](docs/screenshots/b01-verdict-cloud-redacted.png) | ![Drafts](docs/screenshots/a04-drafts.png) | ![Rounds](docs/screenshots/a05-rounds.png) |
|:-:|:-:|:-:|:-:|
| Verdict, on-device | Verdict, cloud · redacted | Pick your reply | Rounds and savings |

| ![Home dark](docs/screenshots/d01-home-dark.png) | ![Panel](docs/screenshots/k02-counter.png) | ![Scam](docs/screenshots/f01-scam.png) |
|:-:|:-:|:-:|
| Home, dark | Keyboard panel in the app | Scam verdict |

## What it does

- **Check:** a verdict in one tap. Scam, needs more detail, overpriced or competitive, with the
  money first ("About $23/mo above the top of today's range").
- **Counter:** three replies (friendly, firm, final offer). Each shows "Within your limits" and
  "Reveals: …" before you pick it.
- **Explain:** the offer in plain words, with one question worth asking.
- **Leak guard:** blocks a reply that names your walk-away rate, agrees to more than your
  limits, cites a quote you do not hold, or mentions your credit score or deadline when you
  said not to. Offers a safer version.
- **Scam gate:** fee-before-funds, pressure, unknown links and similar patterns. No reply is
  offered for a scam, and the message is never sent to any model.
- **Rounds:** a timeline of offers and counters with what you have won so far.

### Where you type

The same Check · Counter · Explain panel on every platform:

| Platform | How you reach it | Lives in |
|---|---|---|
| iPhone | **Quotekey keyboard**: switch with the globe key in any app. Also "Check copied text"; Send reopens Messages with the reply filled in. | [`targets/keyboard`](targets/keyboard) |
| Android | **Quotekey keyboard**, an Android keyboard: turn it on from the Keyboard tab. Also highlight text in any app → "Quotekey" next to Copy and Share. | [`SecondLookKeyboardService.kt`](modules/secondlook-ai/android/src/main/java/expo/modules/secondlookai/SecondLookKeyboardService.kt) |
| Web / Chrome | **Quotekey for Chrome**: select a lender's message on any site → right-click → Quotekey. The side panel shows the verdict and types the reply you pick into the page. A website cannot install a keyboard, so this is the web's equivalent. | [`extension/`](extension/README.md) |

In every case you press send yourself, and the walk-away rate is never typed or sent.

## Where Firebase AI Logic is called

| Platform | File | What to look for |
|---|---|---|
| All | [`src/ai/router.ts`](src/ai/router.ts) | The privacy router: the one place that decides which mode a prompt gets. |
| Web (Chrome, Gemini Nano) | [`src/ai/platform.web.ts`](src/ai/platform.web.ts) | `getAI`, `getGenerativeModel(ai, { mode: InferenceMode… })`, `response.inferenceSource` |
| iOS (Apple Foundation Models) | [`modules/secondlook-ai/ios/SecondLookAIModule.swift`](modules/secondlook-ai/ios/SecondLookAIModule.swift) | `FirebaseAI.firebaseAI`, `SystemLanguageModel`, `HybridModel(primary:secondary:)`, `generativeModelSession` |
| Android (Gemini Nano) | [`SecondLookAIModule.kt`](modules/secondlook-ai/android/src/main/java/expo/modules/secondlookai/SecondLookAIModule.kt) | `Firebase.ai(...).generativeModel(onDeviceConfig = OnDeviceConfig(mode = …))` |
| Android keyboard | [`SecondLookKeyboardService.kt`](modules/secondlook-ai/android/src/main/java/expo/modules/secondlookai/SecondLookKeyboardService.kt) | `explain()`: `ONLY_ON_DEVICE` with Gemini Nano, else the redacted text to the cloud |
| Chrome extension | [`extension/panel.html`](extension/panel.html) | The side panel hosts the web app in a frame with `allow="language-model"`, so the web adapter above can use Chrome's Gemini Nano |

### Firebase products used

| Product | Used for | Where |
|---|---|---|
| Firebase AI Logic | On-device, redacted cloud and grounded cloud generation | [Above](#where-firebase-ai-logic-is-called) |
| App Check | Required for AI Logic: reCAPTCHA Enterprise on the web, debug provider in the test builds | [`platform.web.ts`](src/ai/platform.web.ts), [`SecondLookShared.kt`](modules/secondlook-ai/android/src/main/java/expo/modules/secondlookai/SecondLookShared.kt), [`SecondLookAIModule.swift`](modules/secondlook-ai/ios/SecondLookAIModule.swift) |
| Remote Config | Model names, the market-range switch and extra scam rules, changeable without a release | `cloud_model`, `benchmark_model`, `benchmark_enabled`, `scam_rules` |
| Anonymous Auth | Signs in the web app before cloud calls | [`platform.web.ts`](src/ai/platform.web.ts) |
| Hosting | The web app and the Chrome extension's panel | https://secondlook-7b7d5.web.app |

## Architecture

The animated diagram at the top shows one message end to end:

1. **Their text** is copied from the chat (or selected on a web page).
2. **Rules + math** run first, in code: the scam check and the loan math. A scam stops here.
3. **Firebase AI Logic** routes the prompt. Private text goes to the **on-device model**
   (Apple Foundation Models or Gemini Nano). Only what the device allows out reaches the
   **cloud model**, and only the market range uses **Google Search**.
4. **Locked limits** (behind a PIN) never enter a prompt. The model returns words with
   placeholders; **fill + guard** puts the numbers in and blocks anything that leaks.
5. **Your reply**: three drafts, and you press send.

```
┌──────────────────────── Expo app (TypeScript) ─────────────────────────┐
│  Screens: Home · Deal File · Limits + PIN · Verdict · Drafts · Rounds  │
│  Engine (src/engine, pure TS): scam rules · redactor · loan math ·     │
│          leak guard · drafts · pack. 48 unit tests, no model needed.   │
│  AI router (src/ai/router.ts): private → on-device only,               │
│          redacted → hybrid, market range → cloud + Search grounding    │
└──────┬───────────────────────────┬──────────────────────────┬──────────┘
       │ Expo module (Swift/Kotlin) │ Firebase JS SDK (web)     │ limits pack
       ▼                            ▼                           ▼
 Firebase AI Logic hybrid inference                   Keyboards / extension
   on-device: Apple Foundation Models ·                 iPhone keyboard (Swift)
              Gemini Nano (AICore) · Gemini Nano (Chrome) Android keyboard (Kotlin)
   cloud:     Gemini (+ Grounding with Google Search)    Chrome side panel
```

## Safety and privacy

- Limits, PIN and Deal File stay on the device (Keychain / Keystore; browser storage on the
  web). There is no account and no server copy. "Erase everything" removes them.
- A private prompt is only ever given to an on-device model.
- The cloud sees either redacted text (only when there is no on-device model, and only if the
  setting is on) or the coarse facts for the market range (only when you ask).
- Scam messages are judged by code and go nowhere.
- The keyboards and the extension never send anything: they type a reply you picked, and you
  press send.
- The Chrome extension can only act on the tab you right-clicked in, and the web app accepts
  messages only from the extension's fixed id.

## Tests

| Suite | What it proves | Where |
|---|---|---|
| Engine unit tests (56) | Loan math to the cent, extraction, scam rules, redaction, leak guard, drafts, pipeline, and the published eval numbers | `npm test` |
| Measured eval ([EVAL.md](docs/EVAL.md)) | Leak guard 257 + 35 held-out leaks and 124 safe replies; scam rules 70 scams and 70 lender texts; quote reader 40 quotes | `npx tsx tools/eval/run.ts` |
| Browser scenarios (20) | Full negotiation, cloud fallback, offline, scam, PIN, erase, judge mode, in headless Chrome | `npm run preview:test` · [Tests workflow](.github/workflows/test.yml) |
| Android emulator (23 steps) | The APK on Android 14: select text → Quotekey, the keyboard panel, and the Android keyboard end to end, including a live Firebase AI Logic call from inside the keyboard | [`android-emulator.yml`](.github/workflows/android-emulator.yml) |
| Chrome extension (8 checks) | Right-click → verdict → reply typed into the page; leak guard and safer version | [`extension-test.yml`](.github/workflows/extension-test.yml) |
| Native builds | iOS app + keyboard extension and Android APK compile on every run | [`ios-unsigned.yml`](.github/workflows/ios-unsigned.yml) · [`android-apk.yml`](.github/workflows/android-apk.yml) |

## Honest scope

| Part | State |
|---|---|
| Web app and Chrome's Gemini Nano | Live; on-device message check confirmed in desktop Chrome. |
| Android app and keyboard | Passes 23/23 emulator steps. Emulators have no Gemini Nano, so on-device on Android still needs a supported phone. |
| Chrome extension | Passes 10/10 checks in Chromium against a local build, including a quote that arrives by email. |
| iPhone app and keyboard | Tested on a real iPhone (iOS 26, Apple Intelligence on, installed with Sideloadly), in Airplane Mode: Check, Explain on Apple's on-device model and Counter all ran in the keyboard inside Messages ([screenshots and an unedited clip](docs/evidence/ios)). [T1–T4 results](docs/T1-T4.md#results-on-a-real-iphone): T1 passes. T2: Apple's model answered inside the keyboard with no network; the planned 8-tap, 5-minute endurance run was not done. T3 is not used: the keyboard calls Apple's model directly, and Firebase AI Logic runs in the app. T4 fails in a sideloaded build (keychain code -34018), so the limits reach the keyboard through a pasteboard handoff or a pack code. |
| Today's market range | Live on the hosted app (Blaze plan): Grounding with Google Search returns the range with its sources and Google's search suggestions, for example 6.88–7.38% from 6 sources for a 30-yr refinance on Nov 26, 2026. Gemini 3 and newer need a paid (Blaze) project for grounding. If an answer arrives without sources, the app retries once and otherwise labels it "estimate, no sources". |
| Leak guard and scam rules | Measured on made-up messages, all in English, written by the same author ([EVAL.md](docs/EVAL.md)). Three held-out leaks and one held-out scam still get through; they are listed there. |
| Hybrid APIs | Marked Experimental by Firebase. |

## Run it locally

**You need:** Node 22.13 or newer. For native builds, Android Studio (Android) or a Mac with
Xcode (iOS); on Windows, the iOS build runs on GitHub Actions.

1. Install and run the engine tests.
   ```bash
   npm install            # if a version is rejected: npm run setup:deps
   npx expo install --fix # aligns versions with the installed Expo SDK
   npm test               # 48 engine tests
   ```
2. Start the web app. With no Firebase configuration it still runs on the built-in rules and
   shows "Offline rules" badges.
   ```bash
   npm run web
   ```
3. Turn on the models: follow [SETUP.md](SETUP.md) (Firebase project, App Check, Remote
   Config; about 30 minutes of console work), then copy `.env.example` to `.env`.
4. Native builds use Expo development builds (not Expo Go), because of the native module.
   ```bash
   npx expo run:android   # Android emulator or device
   npx expo run:ios       # on a Mac
   ```
5. Load the Chrome extension from [`extension/`](extension/README.md).

**Try it without a real quote:** Home → "Load sample deals" adds two made-up deals. The
Keyboard tab is a practice chat with a made-up lender, dealer and scam message.

## Built during the hackathon

Everything in this repository was created during the submission period (Nov 11–30, 2026):

- The TypeScript engine (scam rules, redactor, loan math, leak guard, drafts) and its tests.
- The Expo app for iPhone, Android and the web, following the original app concept (made under the working name SecondLook).
- The privacy router and the three Firebase AI Logic adapters (Swift, Kotlin, web).
- The iPhone keyboard extension, the Android keyboard and the Chrome extension.
- Firebase setup: AI Logic, App Check on every platform, Remote Config, Anonymous Auth, Hosting.
- CI: unit and browser tests, iOS and Android builds, the Android emulator test, the
  Chromium extension test, and the animated architecture diagram.

Third-party pieces: Expo / React Native, the Firebase SDKs, the DM Sans typeface (SIL Open Font
License), and in CI Playwright and the Android emulator runner. An AI coding assistant
(Claude) was used to write code, tests and documentation.

## License

[Apache 2.0](LICENSE).
