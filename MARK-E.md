# mark-e

mark-e is Evan's own build of [Trio](https://github.com/nightscout/Trio), an open-source
automated insulin delivery app for iOS. It is the same app Trio is, with one addition of its
own: **WHOOP**. It installs alongside a stock Trio rather than replacing it, with its own
bundle identifier, app group and URL scheme, so his live therapy app is untouched.

It is built from this repository's `dev` branch, signed and delivered through TestFlight by the
"4. Build Trio" workflow, which is started by hand.

## The WHOOP experiment

Resistance training makes Evan more sensitive to insulin for a few hours afterwards. mark-e reads
his heart rate from the WHOOP strap, notices a workout, and reduces insulin for a while once it
ends.

**Heart rate arrives over Bluetooth**, from the strap's standard Heart Rate Broadcast, read
on the phone. It does not use WHOOP's cloud API: that API publishes no continuous heart rate,
its workout summaries can arrive up to 20 minutes late, and its terms forbid using it to support
a medical device. Heart Rate Broadcast has to be switched on in the WHOOP app, and a WHOOP update
can switch it back off.

**How big the cut is, is learned from Evan's own history, not chosen by hand.** After each
workout the app asks a question that needs no feedback: how much of the insulin that actually
acted in the hours afterwards would have had to go, to keep the lowest reading at 80 mg/dL. That
is zero whenever nothing went low. The cut follows the 60th percentile of the last 40 workouts.
Replayed on 119 held-out workouts, that took lows after a workout from 40% to 23%.

An earlier rule that nudged the cut up after a low and down after a high was removed: replayed on
296 real workouts it ran to its 30% ceiling and stayed there for 74% of the time. On a simulated
pump a cut can never be seen working, so any rule that reacts to outcomes runs to a limit.

**Not every workout earns the same cut.** Comparing each workout's following hours against the
same clock time on a matched day without one, the extra risk of going low came mostly from
sessions clustered together, not from every session:

| Session | Cut |
|---|---|
| A second session within 6 hours, of any kind (one dismissed as not a workout does not count as the first) | the full learned cut |
| Lifting on its own | half |
| A walk on its own | none; isolated walks showed no extra risk |
| Cardio, or anything unlabelled | half, and the screen says it is untested |

Re-running that replay with a matched baseline taken only from the six hours *before* each window,
split at the point where his daily insulin total rose, sharpened this. In the later, higher-insulin
period a session with nothing else near it barely raised the chance of going low at all, while
back-to-back sessions still doubled the severe lows in both periods. So clustering is what earns the
whole cut, and a lone session is halved whatever kind it was.

**Both dynamic ISF formulas work, and both teach it.** Sigmoid gets the cut as a percentage and
Logarithmic gets it as a temp target, because that is the form each one can deliver. WHOOP never
changes which formula is chosen. A cut too small to send as a target changes no insulin, but the
workout is still learned from. Without that, a cut learned down to a few percent would stay there.

**What it refuses to learn from.** A workout needs six hours of glucose and of loop records. Late
glucose is waited for, up to six more hours. Missed loops never arrive, and would make the insulin
look smaller and the cut look bigger than it was, so a gap of more than 30 minutes means no lesson.
A session dismissed as not a workout teaches nothing, and takes back what it taught if it was
already learned from, unless it is put back. Two workouts close together are both learned from,
oldest first. A loop that leaves the running rate alone stores none, so the insulin is counted from
the last rate set until it runs out, then from the basal schedule. Loops the pump refused do not
count as records, so a suspended or empty pump teaches nothing. Neither does Open Loop, where
nothing is delivered: learning needs Closed Loop on the Pump Simulator.

**Settings → WHOOP → Insulin and learning** says so plainly when the loop is open, rather than leaving it to a note six
hours later about an incomplete insulin record. It also shows the cut, how many workouts it came
from, each kind of workout and how many went under 80, and how sure it is. "Still learning" gives the range the very next workout could
move the cut to. "Settled" needs at least ten workouts and a next step of three points or less.

## The gates and caps

Every one of these is in the code tree and covered by tests that run in CI on each push.

- **Never a real pump.** WHOOP changes nothing unless the pump is the Pump Simulator.
- **Never with Nightscout upload on**, because another Trio on the same Nightscout could import
  a temp target and run it on a real pump.
- **Re-checked at the last moment.** Both of the above are asked again immediately before a dose
  is enacted, not only when the cut started, because settings can change mid-loop.
- **Capped at 30%**, and the algorithm clamps anything stored outside 70–100% back into range.
- **Expires on its own.** The cut holds at full strength for 90 minutes, then fades to nothing by
  3 hours after the workout. On Logarithmic it is one flat temp target that stops at the same moment,
  counted from the workout and not from when the app noticed it, and a workout noticed later than that
  gets no cut. A second workout's cut replaces the first's and runs until 3 hours after the second.
  A Gym target, or one set by hand, is left alone. A temp target carries its own duration, so it still ends if the app never runs again.
- **Fails safe.** Stale heart rate (older than 2 minutes), a disconnected strap, implausible
  readings, or settings that cannot be read all mean no adjustment. No change is always the
  default; the app returns to normal insulin rather than carrying on with an old number.
- **Asleep unless confirmed.** The algorithm runs where it cannot read the pump or settings, so
  it trusts nothing by itself: without a fresh confirmation from the app, within 11 minutes, it
  uses normal insulin. A stored cut survives a restart but stays asleep until confirmed again.
- **Audited.** Every adjustment, block, cancellation and failure is recorded with its signal,
  size, start, end and reason, viewable in the app.
- **Direction is tested.** Under Trio's logarithmic dynamic ISF a percentage cut raises insulin
  instead of lowering it, so that route is refused there and a high temp target is used instead.
  A test runs the real algorithm on that mode and fails if any target mark-e can choose increases
  the insulin requirement. Cuts under 3% are refused, because a target 1 mg/dL above normal was
  measured raising insulin.

## Overnight recovery, which changes nothing

Each morning the app asks Evan's own Mac for WHOOP's numbers: Recovery score, heart rate
variability, resting heart rate, breathing rate, blood oxygen, skin temperature and time asleep,
each compared with his usual over the last month. **This morning**, in **Settings → WHOOP → Recovery and sleep**,
gives the short version: the score, one plain sentence, and the last week as a small chart.
Every number, with where it came from, is under **Last night** on the same page. The short WHOOP page that opens from Home shows only heart
rate, whether insulin is being held back, and last night's score and sleep, plus a waiting question or
a problem with its fix.

**"Not like your usual"** appears only when at least three of four signals (resting heart rate, HRV,
skin temperature, breathing rate) are off in the rough direction on the same morning. It is meant to
be rare. It names what is off, never an illness, and changes nothing. It and the chart come from the
Mac only, so the Apple Health backup shows neither.

If the Mac cannot be reached, or WHOOP has not scored the night yet, the app shows what the WHOOP
app wrote to Apple Health instead (resting heart rate, breathing rate, blood oxygen, time asleep),
labels it as the backup, and asks the Mac again every ten minutes.

**None of it touches insulin.** `WhoopRecovery.approvedForDosing` is `false`, and `percent` has no
curve to apply, so every input returns 100 (no change). Two reasons it stays that way:

- The direction, size and cap of any recovery factor are dosing numbers, and those are Evan's
  call, not the code's.
- mark-e's own W4 report measured recovery making glucose prediction *worse* over 140 days:
  26.2 against 24.5 mean absolute error. There is no evidence yet that a factor in either
  direction would help.

The fail-safes around it are live and tested even though the factor is not. A reading counts only
if it was taken today and describes a night that ended today; an implausible value (resting heart
rate of 0, blood oxygen given as 96 instead of 0.96, 30 hours of sleep) is dropped rather than
clamped; and if nothing fresh has arrived by noon local time the screen says so instead of
showing yesterday's night as if it were last night.

The app itself never signs in to WHOOP and holds no WHOOP secret. Either Evan's Mac mini or his
own private Cloudflare Worker relay (`DeveloperDocs/WHOOP-CLOUD-RELAY.md`) talks to WHOOP and holds
the encrypted WHOOP OAuth credentials. Only the Worker address and private relay key (stored in the
phone's Keychain, never in this repository) are entered on the WHOOP screen. Left unconfigured, the
app uses Apple Health alone. Workouts are not read from Health for insulin either: WHOOP logs one up
to 20 minutes late, so it would arrive after the cut it was meant to trigger was needed. Workouts
come over Bluetooth instead, live.

A separate **Workout review** screen (under **Settings → WHOOP → Workouts**) can pull 90-day WHOOP workouts and
current day strain from the private relay (or optional Mac / Apple Health / imported CSV) to compare
against local Bluetooth detections without touching insulin or the learner.

## Habit journal

Settings > Journal asks yes-or-no questions about a day and compares time in range on yes days with
no days. It opens by itself once each morning, about yesterday, unless the last reading is under 80 or
more than 15 minutes old, an alarm is showing, or another screen is open.

- A day runs 6 AM to 6 AM and counts once it is over and has 70% of its readings.
- An impact needs 5 yes and 5 no days, says "Early" until 15 of each, and is called Significant only
  when the gap is 2.6 times its standard error and at least 3 points.
- "Slept under 7 hours" and "Worked out" fill in from WHOOP. A CSV or Apple Health list never counts as
  proof that there was no workout.
- Answers are kept in one file, `mark-e-journal.json`, locked with the phone and included in backups.
  They are not uploaded, logged or exported. Days on the Glucose Simulator are left out.

**It changes no insulin.** Nothing that doses reads the journal. The rules are in `HabitJournal.swift`
and the habit list is in `HabitLibrary.swift`.

## Meal photo estimates

For food with no barcode, **Estimate Meal from Photo** on the meal screen opens the camera, takes an
optional note, and turns the photo into editable carbs, fat and protein. It needs iOS 27 and a phone that
can run Apple Intelligence.

- **Gemini first, phone second.** With a free Gemini key, Google's `gemini-3.8-flash` names and weighs each
  food. With no key, no connection or no free requests left, Apple's on-device model does it instead. The
  screen says which one answered.
- **What leaves the phone.** Google gets the photo, without its location or camera details, and the typed
  note. On the free plan Google can use both to improve its products and people may see them. USDA gets food
  names only. Neither is given glucose, insulin or WHOOP data.
- **Nutrition from USDA.** Each food is looked up in FoodData Central. A match needs every word of the name
  and numbers close to the AI's, otherwise the AI's own numbers are kept and marked as a guess.
- **Keys.** The key button on the screen saves both in the phone's Keychain. Leave billing off on the Gemini
  key so it cannot charge. The USDA key is free too. USDA's shared one stops after about 10 foods.
- **Total carbs.** Fiber is included until "Subtract Fiber" is tapped, which shows the math.
- **At most one question.** Gemini may offer sizes to tap, only when the answer could change a macro by 10 g.
- **Same as last time.** Correcting a meal saves its numbers and food names on the phone, never the photo.
  A similar meal later offers them as one tap.
- **Always reviewed.** Nothing is added until "Add to Meal" is tapped, and it never starts a bolus.
- **Unknown stays blank.** A food with no weight, or a macro unknown for one food, leaves that total blank,
  never low. More macros than food is refused.
- **Pump Simulator only.** It is refused with any other pump, or none, and checked again when adding.

**Accuracy is not established yet.** Treat every number as a guess until it passes 10 meals with known
macros: carbs within 10 g or 20% on at least 8, never more than 20 g too high, and fat and protein each
within 10 g or 30% on at least 7. `scripts/meal_photo_eval.swift` scores this on a Mac with the app's own
prompt and rules. The plate-versus-serving rule and the visual clues are ideas from
[iAPS](https://github.com/Artificial-Pancreas/iAPS).

## How to turn it off

**Settings → WHOOP → "Let WHOOP change insulin".** Turning it off returns insulin to normal
straight away: it throws away any cut in progress and cancels a running WHOOP Gym target, and the
algorithm itself checks the switch, so insulin returns to normal even if that cleanup fails or
the app is killed. Nothing WHOOP does is permanent, and no WHOOP state can outlive the switch.

To stop it more bluntly, "Forget this WHOOP" on the WHOOP screen unpairs the strap. Turning on
Nightscout upload, or selecting a real pump, also stops every adjustment by itself.

## Running the tests

```
swift test --package-path AlgorithmPackage
```

`AlgorithmPackage` symlinks `Trio/Sources` and `TrioTests/OpenAPSSwiftTests`, so this compiles
and tests the same WHOOP code the app ships, with no simulator. CI runs it on every push to
`dev` as the "mark-e tests" workflow.

The app target needs the workspace, not the bare project: `Trio.xcodeproj` on its own is missing
the `ASN1` and `BigInt` package pins, so it fails to resolve.

```
xcodebuild build-for-testing -workspace Trio.xcworkspace -scheme Trio \
  -destination 'platform=iOS Simulator,name=iPhone 17' CODE_SIGNING_ALLOWED=NO
```

## Building for the phone

Evan runs **"4. Build Trio"** himself from the Actions tab. Nothing here triggers it: that
workflow has no push trigger, and `SCHEDULED_SYNC` is `false`, so a build never syncs upstream or
moves the branch before building what you pushed.

A build that waits about 15 minutes on the `xcode-27` queue and then cancels with no runner is
GitHub's hosted-Mac capacity, not this code. Retry it.
