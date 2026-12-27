{-# OPTIONS --safe --without-K #-}
module Protocol where
open import Runtime public

-- Byte classes are the output of decoding ASCII. Invalid characters,
-- including non-ASCII in model and tool names, are not silently dropped.
data Glyph : Set where
  hex letter underscore dash invalidGlyph : Glyph

nameChars : List Glyph → Bool
nameChars [] = true
nameChars (invalidGlyph ∷ _) = false
nameChars (_ ∷ rest) = nameChars rest

count : ∀ {A : Set} → List A → Nat
count [] = zero
count (_ ∷ rest) = suc (count rest)

identifier : Nat → List Glyph → Bool
identifier max [] = false
identifier max (dash ∷ _) = false
identifier max xs = nameOK max (count xs) false (nameChars xs)

uuid : Nat → List Glyph → Bool
uuid n [] = n == 36
uuid n (g ∷ gs) with member n (8 ∷ 13 ∷ 18 ∷ 23 ∷ [])
... | true with g
...   | dash = uuid (suc n) gs
...   | _ = false
uuid n (g ∷ gs) | false with g
... | hex = uuid (suc n) gs
... | _ = false

variant : Listener → Nat
variant plainHTTP = 8
variant secureHTTP = 9
variant socketOnly = 10

belongs : Listener → Nat → Bool
belongs a digit = variant a == digit

variant-isolated : ∀ a b → belongs a (variant b) ≡ true → a ≡ b
variant-isolated plainHTTP plainHTTP refl = refl
variant-isolated secureHTTP secureHTTP refl = refl
variant-isolated socketOnly socketOnly refl = refl

data Location : Set where
  explicit xdg home absent : Location

configFile : Bool → Bool → Bool → Location
configFile true _ _ = explicit
configFile false true _ = xdg
configFile false false true = home
configFile false false false = absent

fileOK : Location → Bool → Bool → Bool
fileOK explicit exists regular = exists and regular
fileOK _ exists regular = choose exists regular true

data Setting : Set where
  timeout : Waiting → Unit → Nat → Setting
  capacity port : Nat → Setting
  filePath : Bool → Bool → Nat → Setting
  badSetting : Setting

settingOK : Setting → Bool
settingOK (timeout phase unit n) = validWait phase (duration unit n)
settingOK (capacity n) = (0 < n) and (n < 257)
settingOK (port n) = n < 65536
settingOK (filePath mustBeAbsolute absolute n) =
  choose mustBeAbsolute absolute true and (0 < n) and (n < 4096)
settingOK badSetting = false

acceptSettings : List Setting → Bool
acceptSettings [] = true
acceptSettings (s ∷ ss) = settingOK s and acceptSettings ss

data StartResult : Set where
  usageError listenFailure started : StartResult

launchService : Bool → Resolution → Bool → Bool → Bool → StartResult
launchService false _ _ _ _ = usageError
launchService true rejectPath _ _ _ = usageError
launchService true searchPath false _ _ = usageError
launchService true _ _ false _ = usageError
launchService true _ _ true bound = choose bound started listenFailure

-- A read timer is consumed by dispatch. Progress can only renew a
-- running request. A stale event cannot take the new timer's place.
data TimerEvent : Set where
  dispatchTurn progress : Nat → TimerEvent
  fire : Nat → TimerEvent
  detach : TimerEvent

tick : Deadline → TimerEvent → Deadline
tick d (fire n) = choose (due d n) disarmed d
tick (armed reading _) (dispatchTurn n) = armed generating n
tick (armed generating _) (progress n) = armed generating n
tick d detach = disarmed
tick d _ = d

stale-inert : ∀ p t n → (t == n) ≡ false →
  tick (armed p t) (fire n) ≡ armed p t
stale-inert p t n diff rewrite diff = refl

-- Each block retains its byte fragments in reverse arrival order.
-- A signature replaces the previous signature. Tool fragments are
-- decoded as one JSON object on close. Tool names are schema scoped.
record Fragment : Set where
  constructor fragment
  field pieces : List Nat
        signed : Maybe Nat

appendPiece : Fragment → Delta → Nat → Fragment
appendPiece (fragment bs _) signature n = fragment bs (just n)
appendPiece (fragment bs s) _ n = fragment (n ∷ bs) s

signature-preserves-content : ∀ f n →
  Fragment.pieces (appendPiece f signature n) ≡ Fragment.pieces f
signature-preserves-content (fragment bs s) n = refl

finishPiece : Piece → Bool → Bool → Bool
finishPiece tool hasBytes object = choose hasBytes object true
finishPiece _ _ _ = true

-- Each identifier has its own two-sided mailbox, consumed on delivery.
data Mail : Set where
  missing : Mail
  cli client : Nat → Mail

data RelayAction : Set where
  send : Nat → Nat → RelayAction
  save : Mail → RelayAction
  deny : RelayAction

join : Mail → Mail → RelayAction
join (cli n) (client r) = send n r
join (client r) (cli n) = send n r
join (cli _) (cli _) = deny
join m missing = save m
join _ x = save x

Mailboxes : Set
Mailboxes = Nat → Mail

remaining : Mail → RelayAction → Mail
remaining _ (send _ _) = missing
remaining _ (save m) = m
remaining m deny = m

deliver : Mailboxes → Nat → Mail → Mailboxes
deliver boxes i msg j = choose (i == j)
  (remaining (boxes i) (join (boxes i) msg)) (boxes j)

other-mail : ∀ boxes i j msg → (i == j) ≡ false →
  deliver boxes i msg j ≡ boxes j
other-mail boxes i j msg diff rewrite diff = refl

paired : ∀ boxes i n r → boxes i ≡ missing →
  join (deliver boxes i (client r) i) (cli n) ≡ send n r
paired boxes i n r eq rewrite same-owner i | eq = refl

delivered-once : ∀ boxes i n r → boxes i ≡ cli n →
  deliver boxes i (client r) i ≡ missing
delivered-once boxes i n r eq rewrite same-owner i | eq = refl

-- One process invocation per turn. The client supplies tools via the
-- SDK. Legacy arguments use an existing ID only when resuming.
data Invocation : Set where
  newCLI resumeCLI : Nat → Invocation
  streamCLI : Nat → Nat → Bool → Invocation

command : Mode → Nat → Invocation
command fresh = newCLI
command resume = resumeCLI

workerCommand : Nat → Nat → List Nat → Choice → Invocation
workerCommand model cap names choice =
  streamCLI model cap (0 < count (schemas names choice))

no-tools : ∀ m n names → workerCommand m n names disable ≡ streamCLI m n false
no-tools m n names = refl

-- Buffer complete records; do not consume an unterminated suffix.
data Byte : Set where
  lf : Byte
  octet : Nat → Byte

record Lines : Set where
  constructor lines
  field completedLines : List (List Nat)
        reversedTail : List Nat

split : Lines → Byte → Lines
split (lines xs []) lf = lines xs []
split (lines xs (n ∷ ns)) lf = lines ((n ∷ ns) ∷ xs) []
split (lines xs ns) (octet n) = lines xs (n ∷ ns)

no-partial-line : ∀ state n →
  Lines.completedLines (split state (octet n)) ≡ Lines.completedLines state
no-partial-line (lines xs []) n = refl
no-partial-line (lines xs (x ∷ ns)) n = refl

-- Observable result of a two-sided tool exchange.
delivered : RelayAction → Bool
delivered (send _ _) = true
delivered _ = false

exchange : Bool → Nat → Nat → RelayAction
exchange true n r = join (cli n) (client r)
exchange false n r = join (client r) (cli n)

exact-reply : ∀ order n r → exchange order n r ≡ send n r
exact-reply true n r = refl
exact-reply false n r = refl

-- Worker capacity is checked only after searching all idle candidates.
allocationCode : Allocation → Nat
allocationCode offline = 0
allocationCode saturated = 503
allocationCode _ = 200

all-busy : ∀ used cap k results → (used < cap) ≡ false →
  allocate false used cap [] k results ≡ saturated
all-busy used cap k results full rewrite full = refl
