# Postmark: the send-off

The design note behind the send-off and the filing flights. spec/08
specifies them ("Composer" and "Keyboard filing"); this note keeps the
reasoning, the alternatives and what changed along the way.

Sweetbriar exists so that mail leaves from the account you meant. Three
ideas for making that feel like something, then the one that was built.

## Concept 1: Postmark (the send)

**The quality.** research/15 says it plainly: "Nobody re-reads their own
From line." The app answers with color before you send. Then it holds
every message for seven seconds and spends them on a frozen window
reading "Sending in 7 s". Postmark gives those seconds to the one fact
the product protects: which account this is leaving from.

**Before.** The composer as it is: identity strip, Color Wash, "Send as
Work".

**During.** On Send (⇧⌘D) the window's content lifts to 93% of its
size, folds in two (in three when the window is tall) and turns over as
an envelope made of the sending account's own tokens: strip fill for
paper, marker for the stamp, monogram on the stamp. Return address top
left, the first recipient in full, the others named on one line, the
subject along the bottom. A die's shadow closes in and, 0.55 s after
Send (0.67 s when it folds in three), a postmark lands, the account's
name around its ring and the time inside. The envelope dips 3.5 pt and
settles in 260 ms. "Sending in 7 s" and Undo Send sit beneath it.

**After.** When the hold ends the envelope leaves through the top of
the window in 300 ms and the window closes. Undo Send, Esc, ⌘Z, or
pulling the envelope down 60 pt turns it back over and unfolds it into
the editor in under half a second, caret and selection where they
were.

**You have to see this.** The postmark is wet. It dries over exactly
the undo window: the small lettering first, the cancellation lines
next, the heavy ring last. While it is wet the pointer is a lamp: the
ink shines under it and the envelope's shadow falls away from it.

**Every day.** The send takes no longer; the hold already existed. The
countdown is plain text and Undo Send a plain button. The envelope
covers the message, so holding Space shows the letter again, with the
countdown still in view. Reduce Motion gets a 150 ms dissolve, and
VoiceOver hears the account first: "Sending as Work, …".

## Concept 2: Strands (the unified inbox)

**The quality.** A unified inbox is a braid: every row already carries
a 4 pt rail in its account's color. Strands lets you pull the braid
apart with your fingers.

**Before.** The unified list, as today.

**During.** Pinch out over the list, or press a key, and rows slide
sideways into one lane per account. Each row keeps its vertical
position, so time still lines up across lanes, and the rails join into
lane spines headed by the account chip. The pinch is continuous: let go
under 35% and the list springs back; pull one lane past 70% and the
list becomes that account's Inbox.

**After.** Pinch in and the lanes braid again, row by row, staggered
12 ms outward from the row under the pointer.

**You have to see this.** Two messages that reached two accounts in the
same minute sit side by side at the same height, and a long gap in one
lane shows which account went quiet.

**Every day.** Up and Down still move in time order; Left and Right
change lane. Each lane needs 220 pt, so it stops at four accounts and
borrows the reader's width. That is the weakness: a second layout for
the most used view, a gesture keyboard users never find, and a payoff
on curious days rather than busy ones.

## Concept 3: Bundles (filing)

**The quality.** Archive in a unified list sends messages to different
places, each to its own account's Archive, and today that is invisible.
Bundles shows one selection parting to where it belongs.

**Before.** A selection that spans accounts.

**During.** On ⌃⌘A the rows lift 2 pt and gather in 120 ms into one
stack per account, each tied with a paper band in the account's color
that carries a count. Each bundle flies a 220 ms arc to its own Archive
row in the sidebar, which dips 2 pt as it lands. A bundle the core
refuses stops 40% of the way, drops back, and has the reason printed on
its band.

**After.** A stub of the band stays for 10 s and offers Undo.

**You have to see this.** With Move to…, the bundle hangs under the
palette and leans 4° toward whichever folder the arrow keys are aiming
at.

**Every day.** Rows leave the list within 50 ms as they do now; the
flight is a ghost drawn over the window, so nobody waits for it. It is
the most convenient of the three and the least memorable: at filing
speed the flights overlap and go unwatched.

## Committed: Postmark

Strands and Bundles would suit any client with several accounts.
Postmark is this product's identity system made into an object: an
envelope of the account's strip color, stamped with its monogram and
postmarked with its name, shown at the one moment a wrong account
becomes irreversible. It costs nothing, because the seven seconds and
the frozen window were already there. It explains itself in ten
seconds: write, send, fold, stamp, dry, gone; or undo, and it unfolds.
And the seam existed: the send model already has a `held` state with a
countdown, so the prototype runs in the real compose window.

Built: the envelope for every held send; light and dark; all four
compose appearances (Minimal leaves a white envelope with only the
stamp colored); Increase Contrast's outline; Reduce Motion; the Space
peek; four quiet paper sounds that follow the system's interface-sound
setting; and Debug → Send-Off Demo, a real compose window over three
made-up accounts held in memory, so trying it sends nothing. Build with
`scripts/build.sh` and choose it from the menu, or launch the app with
`-sendOffDemo YES`.

I judged it from 60 fps recordings of real clicks, keys and drags, and
it changed. A folding panel showed the letter mirrored, so its back is
now the envelope's paper and folding wraps the letter in its account's
color. The old status row jumped into the letter as it folded. Three
recipients ran into the subject. The ink did not dry in the order I
claimed until a test measured it and the die's outer ring was made its
heaviest stroke. A cancellation in the stamp's own ink struck through
the monogram, so the monogram now lies above the mark with a clearance
around it. A tall window made a taller envelope whose larger postmark
cut the sender's address short, so the stamp and postmark now keep one
size. A reviewer noted that the envelope hid the message for the
whole hold, which the frozen window never did; the Space peek is the
answer.

## Deliberately not done

- No desk, wood grain or sealing wax. The envelope lies on the window's
  own wash, and names are set in the system serif, not a typewriter.
- No added time before the send. The fold runs inside the hold and
  never extends it; only the window's close waits 0.3 s for the
  envelope to leave. The envelope is not a confirmation: it asks
  nothing and blocks nothing.
- No celebration. Sending mail is routine; the envelope leaves and the
  window closes.
- No meaning carried by color alone. The account is named in type and
  on the ring, and accounts differ in the shape of their cancellation
  (waves or bars).
- One hover effect, the lamp. The envelope does not also tilt toward
  the pointer or follow it.
- No help tag on the envelope. Under a pointer left resting there it
  covered the recipient's address on every keyboard send, so Undo
  Send's help carries the hint about Space instead.
- The Out Box, the list and filing are untouched. A postmark on Out Box
  rows was tempting and would have spread the idea thin.

## Before it shipped

The prototype's open items, and what became of them:

- spec/08 "Composer" now describes the send-off, and the Debug menu
  section the demo.
- Right-to-left names. A Hebrew or Arabic name beside an address, a
  "·" or other names let the bidirectional algorithm reorder the line,
  so names are wrapped in first-strong isolates; text without
  right-to-left characters is untouched. The ring's lettering was
  drawn glyph by glyph from characters, which broke Arabic joining and
  reversed Hebrew. It is now shaped as one line first and its glyphs
  are set around the ring in visual order, without tracking between
  joined letters.
- Larger text. The envelope and its lettering grow with the body text
  size, up to 1.5 times. Every layout is checked for overlap: when
  the lines don't fit, the other recipients' line goes before the type
  shrinks, and addresses go last. A test lays out every window size
  and text size and asserts that no line crosses another, the stamp
  or the postmark.
- Retina. Tests draw the envelope at 2x and measure the ink at 2x, but
  this Mac's display is 1x, so nobody has looked at it on a Retina
  screen yet.
- The sounds were measured, and are still unheard by a person.

## Bundles, built later

The owner then asked for all three. Bundles ships as spec/08 "Keyboard
filing" describes it, changed by a review of the draft and by looking:

- Cards are drawn, not snapshots: a row's cell draws no background, so
  a snapshot came out see-through, and taking one spent the rows' 50 ms.
- A bundle leaves when its account's call is answered rather than
  waiting 40% of the way: the calls run one account after another. One
  without an answer after a second fades where it waits.
- A refused bundle carries no reason; the sheet says why.
- Cards lift once the selection is read, a moment after the key: only
  then are the accounts' order and shares known, offscreen rows
  included.
- No hang under the palette: it showed the selection twice and moved
  two things for one choice. Move to… flies when Return files.
- The landing row's dip is a pulse drawn over the window, since the
  sidebar rebuilds its rows as their counts change.
- The toast's stubs carry the monogram as well as the color, and the
  announcement names each account's share.
- The band ties the bundle near its trailing end; the first render put
  it across the sender's name.

## Strands, built later

Strands ships as spec/08 "Separate Accounts" describes it. Against the
concept:

- No pull past 70% into one account's Inbox. It changed the list as a
  side effect of pulling a little too far, and had no keyboard or
  VoiceOver path. Each lane's chip in the header opens that Inbox.
- The key is View → Separate Accounts (⌥⌘S), in the menu and the
  keyboard shortcut reference, so the layout doesn't hide behind a
  gesture. VoiceOver hears the lanes named as they separate.
- The reader lends its width only when you separate, never below its
  minimum, and gets it back when you join unless you moved the divider
  in between. When nothing fits, the menu item is disabled and its
  help tag says why.
- In a lane a row drops its monogram and account label: the chip above
  names the account. Only the row's own lane takes clicks, so empty
  lane space never selects another account's message, and swipes are
  off, since one across lanes would act on a row you aren't over.
- Left and Right go to the message nearest in time in the next lane
  that has one, and beep at the edge.
- The spines are fainter than the rows' rails (stronger under Increase
  Contrast), so a row's own rail stays the strongest mark. Offscreen
  renders found them missing between a lane's rows: a layer-backed
  table never draws its own background, so each row now draws them
  under its content.
- Rows are placed by a display link rather than Core Animation, so
  rows that scroll in during a slide join it where their neighbors are.

Rest and mid-slide frames were rendered offscreen in light, dark and
Increase Contrast. Nobody has yet watched the slide or a pinch in the
running app, because screen capture times out on this Mac.
