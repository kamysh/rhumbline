{-# OPTIONS --safe --without-K #-}
module Messages where

open import Admission public

-- IDs are interned strings. Invalid JSON shapes map to badBlock.
member : Nat → List Nat → Bool
member i [] = false
member i (j ∷ js) = choose (i == j) true (member i js)

remove : Nat → List Nat → List Nat
remove i [] = []
remove i (j ∷ js) = choose (i == j) js (j ∷ remove i js)

distinct : List Nat → Bool
distinct [] = true
distinct (i ∷ is) = not (member i is) and distinct is

data Choice : Set where
  auto disable any : Choice
  named : Nat → Choice

allowed : List Nat → Choice → Bool
allowed [] any = false
allowed names (named n) = member n names
allowed _ _ = true

schemas : List Nat → Choice → List Nat
schemas names disable = []
schemas names _ = names

nameOK : Nat → Nat → Bool → Bool → Bool
nameOK max n hyphen chars = (0 < n) and not (max < n) and not hyphen and chars

options : Nat → Nat → Nat → List Nat → Choice → Bool
options limit systemBytes toolsBytes names policy =
  (0 < limit) and (systemBytes < 100001) and (toolsBytes < 100001) and
  distinct names and allowed names policy

data Role : Set where
  user assistant : Role

data Block : Set where
  plain thought redacted badBlock : Block
  invoke answer : Nat → Block

blocks : Role → List Nat → List Block → Maybe (List Nat)
blocks role ids [] = just ids
blocks role ids (plain ∷ bs) = blocks role ids bs
blocks assistant ids (thought ∷ bs) = blocks assistant ids bs
blocks assistant ids (redacted ∷ bs) = blocks assistant ids bs
blocks assistant ids (invoke i ∷ bs) with member i ids
... | true = nothing
... | false = blocks assistant (i ∷ ids) bs
blocks user ids (answer i ∷ bs) with member i ids
... | true = blocks user (remove i ids) bs
... | false = nothing
blocks _ _ _ = nothing

data Message : Set where
  say : Role → List Block → Message

history : List Nat → Role → List Message → Bool
history ids r [] = finished ids r
  where
  finished : List Nat → Role → Bool
  finished [] user = true
  finished _ _ = false
history _ _ (say _ [] ∷ _) = false
history ids _ (say user bs ∷ ms) with blocks user ids bs
... | just [] = history [] user ms
... | _ = false
history (_ ∷ _) _ (say assistant _ ∷ _) = false
history [] _ (say assistant bs ∷ ms) with blocks assistant [] bs
... | nothing = false
... | just ids = history ids assistant ms

valid : List Message → Bool
valid = history [] assistant

duplicate-refused : ∀ i ids bs →
  blocks assistant (i ∷ ids) (invoke i ∷ bs) ≡ nothing
duplicate-refused i ids bs rewrite same-owner i = refl

no-orphan : ∀ i ids bs → member i ids ≡ false →
  blocks user ids (answer i ∷ bs) ≡ nothing
no-orphan i ids bs eq rewrite eq = refl

-- Every accepted suffix ends in a user message with no call outstanding.
data Complete : List Nat → Role → List Message → Set where
  end : Complete [] user []
  asked : ∀ {r b bs ms ids} → blocks assistant [] (b ∷ bs) ≡ just ids →
    Complete ids assistant ms → Complete [] r (say assistant (b ∷ bs) ∷ ms)
  answered : ∀ {r b bs ms ids} → blocks user ids (b ∷ bs) ≡ just [] →
    Complete [] user ms → Complete ids r (say user (b ∷ bs) ∷ ms)

absurd : ∀ {A : Set} → false ≡ true → A
absurd ()

sound : ∀ ids r ms → history ids r ms ≡ true → Complete ids r ms
sound [] user [] ok = end
sound [] assistant [] ()
sound (_ ∷ _) r [] ()
sound [] r (say assistant [] ∷ ms) ()
sound (_ ∷ _) r (say assistant [] ∷ ms) ()
sound (_ ∷ _) r (say assistant (_ ∷ _) ∷ ms) ()
sound ids r (say user [] ∷ ms) ()
sound [] r (say assistant (b ∷ bs) ∷ ms) ok with blocks assistant [] (b ∷ bs) in stepEq
... | just ids = asked stepEq (sound ids assistant ms ok)
... | nothing = absurd ok
sound ids r (say user (b ∷ bs) ∷ ms) ok with blocks user ids (b ∷ bs) in stepEq
... | just [] = answered stepEq (sound [] user ms ok)
... | just (_ ∷ _) = absurd ok
... | nothing = absurd ok

-- Relay state is indexed by tool-use ID, independent of arrival order.
data Half : Set where
  vacant haveCall haveResult : Half
data Delivery : Set where
  store : Half → Delivery
  reply reject : Delivery

relay : Half → Bool → Delivery
relay vacant true = store haveCall
relay vacant false = store haveResult
relay haveCall true = reject
relay haveCall false = reply
relay haveResult true = reply
relay haveResult false = store haveResult

pair : Bool → Delivery
pair first with relay vacant first
... | store h = relay h (not first)
... | x = x

order-independent : ∀ first → pair first ≡ reply
order-independent true = refl
order-independent false = refl

data Control : Set where
  permission : Bool → Bool → Control
  notification initialize listTools ping toolCall unknown : Control

control : Bool → Control → Bool
control true (permission sdk declared) = sdk and declared
control true unknown = false
control true _ = true
control false _ = false

-- Frame indices count completed blocks. Payload decoding, schema name
-- lookup and final tool JSON parsing produce malformedFrame on failure.
data Piece : Set where
  proseBlock thinking hidden tool : Piece
data Delta : Set where
  characters reasoning signature json : Delta
data Input : Set where
  beginMessage finishMessage closeMessage malformedFrame : Input
  beginBlock : Nat → Piece → Input
  appendBlock : Nat → Delta → Input
  closeBlock : Nat → Input

data Stream : Set where
  waiting ended broken complete : Stream
  gap : Nat → Stream
  writing : Nat → Piece → Stream

fits : Piece → Delta → Bool
fits proseBlock characters = true
fits thinking reasoning = true
fits thinking signature = true
fits tool json = true
fits _ _ = false

feed : Stream → Input → Stream
feed waiting beginMessage = gap 0
feed (gap i) (beginBlock j k) = choose (i == j) (writing i k) broken
feed (writing i k) (appendBlock j d) =
  choose ((i == j) and fits k d) (writing i k) broken
feed (writing i k) (closeBlock j) = choose (i == j) (gap (suc i)) broken
feed (gap (suc i)) finishMessage = ended
feed ended closeMessage = complete
feed _ _ = broken

run : Stream → List Input → Stream
run s [] = s
run s (x ∷ xs) = run (feed s x) xs

no-recovery : ∀ xs → run broken xs ≡ broken
no-recovery [] = refl
no-recovery (x ∷ xs) = no-recovery xs

index-mismatch : ∀ i j k xs → (i == j) ≡ false →
  run (writing i k) (closeBlock j ∷ xs) ≡ broken
index-mismatch i j k xs diff rewrite diff = no-recovery xs

data Output : Set where
  buffer emit jsonReply streamError : Output
  httpError : Nat → Output

render : Bool → Stream → Stream → Nat → Output
render true waiting broken status = httpError status
render true _ broken _ = streamError
render true _ _ _ = emit
render false _ broken status = httpError status
render false _ complete _ = jsonReply
render false _ _ _ = buffer

json-requires-stop : ∀ old s status → render false old s status ≡ jsonReply → s ≡ complete
json-requires-stop old complete status refl = refl

-- Non-streaming response after EOF, including premature termination.
streamStatus : Stream → Nat
streamStatus complete = 200
streamStatus _ = 502

success-complete : ∀ s → streamStatus s ≡ 200 → s ≡ complete
success-complete complete refl = refl
