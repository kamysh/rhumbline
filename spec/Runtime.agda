{-# OPTIONS --safe --without-K #-}
module Runtime where
open import Messages public

-- Exact equality of interned normalized values. Streaming is per response.
record Key : Set where
  constructor key
  field chatID modelID instructions limit toolsID prefix : Nat

matches : Key → Key → Bool
matches (key c m s n t h) (key c′ m′ s′ n′ t′ h′) =
  (c == c′) and (m == m′) and (s == s′) and (n == n′) and
  (t == t′) and (h == h′)

same-key : ∀ k → matches k k ≡ true
same-key (key c m s n t h) rewrite same-owner c | same-owner m |
  same-owner s | same-owner n | same-owner t | same-owner h = refl

record Idle : Set where
  constructor saved
  field worker : Nat
        expected : Key
        awaiting : Bool

eligible : Idle → Key → Bool → Bool
eligible (saved w k tools) wanted results =
  matches k wanted and choose tools results true

firstMatch : List Idle → Key → Bool → Maybe Nat
firstMatch [] k results = nothing
firstMatch (w ∷ ws) k results = choose (eligible w k results)
  (just (Idle.worker w)) (firstMatch ws k results)

data Allocation : Set where
  reuse replace : Nat → Allocation
  spawn saturated offline : Allocation

allocate : Bool → Nat → Nat → List Idle → Key → Bool → Allocation
allocate true _ _ _ _ _ = offline
allocate false used cap ws k results with firstMatch ws k results
... | just id = reuse id
... | nothing with used < cap
...   | true = spawn
...   | false with ws
...     | [] = saturated
...     | w ∷ _ = replace (Idle.worker w)

data Hit (key′ : Key) (results : Bool) (id : Nat) : List Idle → Set where
  here : ∀ {k t ws} → eligible (saved id k t) key′ results ≡ true →
    Hit key′ results id (saved id k t ∷ ws)
  later : ∀ {w ws} → eligible w key′ results ≡ false →
    Hit key′ results id ws → Hit key′ results id (w ∷ ws)

first-eligible : ∀ ws k r id → firstMatch ws k r ≡ just id → Hit k r id ws
first-eligible [] k r id ()
first-eligible (w ∷ ws) k r id eq with eligible w k r in matchEq
... | false = later matchEq (first-eligible ws k r id eq)
... | true with eq
...   | refl = here matchEq

-- The timer ticket is independent of both the worker ID and lease.
data Life : Set where
  live : Nat → Nat → Nat → Nat → Life  -- lease, connection, ticket, bytes left
  reusable : Nat → Waiting → Life
  gone : Life

data Notice : Set where
  progressBytes : Nat → Nat → Notice
  answeredTurn : Bool → Nat → Notice
  timed : Nat → Notice
  lost : Nat → Nat → Notice
  failed shutdown : Notice

keep : Timeouts → Waiting → Nat → Life
keep cfg phase t = choose (seconds cfg phase == 0) gone (reusable t phase)

react : Timeouts → Life → Notice → Life
react cfg _ shutdown = gone
react cfg _ failed = gone
react cfg (live l c t b) (timed i) = choose (t == i) gone (live l c t b)
react cfg (reusable t p) (timed i) = choose (t == i) gone (reusable t p)
react cfg (live l c t b) (lost i j) = choose ((l == i) and (c == j)) gone (live l c t b)
react cfg (live l c t b) (progressBytes n freshTicket) =
  choose (b < n) gone (live l c freshTicket (b - n))
react cfg (live l c t b) (answeredTurn tools nextTicket) =
  keep cfg (choose tools toolResult available) nextTicket
react cfg w _ = w

expired : ∀ cfg l c t b → react cfg (live l c t b) (timed t) ≡ gone
expired cfg l c t b rewrite same-owner t = refl

other-connection : ∀ cfg l c t b i j → (c == j) ≡ false →
  react cfg (live l c t b) (lost i j) ≡ live l c t b
other-connection cfg l c t b i j diff rewrite diff with l == i
... | true = refl
... | false = refl

no-revival : ∀ cfg e → react cfg gone e ≡ gone
no-revival cfg (progressBytes n t) = refl
no-revival cfg (answeredTurn x t) = refl
no-revival cfg (timed t) = refl
no-revival cfg (lost i j) = refl
no-revival cfg failed = refl
no-revival cfg shutdown = refl

-- Legacy output and failure are observable even when HTTP headers were sent.
data Wire : Set where
  quiet chunk terminalChunk truncated gateway : Wire

legacyWire : Bool → Nat → Event → Wire
legacyWire started b (output zero) = quiet
legacyWire started b (output (suc n)) =
  choose (b < suc n) (choose started truncated gateway) chunk
legacyWire started b failure = choose started truncated gateway
legacyWire started b success = terminalChunk
legacyWire started b disconnect = quiet

no-false-success : ∀ started b → legacyWire started b failure ≡ terminalChunk → Impossible
no-false-success true b ()
no-false-success false b ()

-- Decoded counters are nonnegative. A missing creation total inherits
-- the sum of its TTL fields. Overspecified TTL details are discarded.
record Counters : Set where
  constructor counts
  field turns uncached reads written short long : Nat
open Counters

emptyCounts : Counters
emptyCounts = counts 0 0 0 0 0 0

sample : Nat → Nat → Maybe Nat → Nat → Nat → Counters
sample f r nothing a b = counts 1 f r (a + b) a b
sample f r (just w) a b =
  choose (w < (a + b)) (counts 1 f r w 0 0) (counts 1 f r w a b)

combine : Counters → Counters → Counters
combine (counts n f r w s l) (counts m a b c d e) =
  counts (n + m) (f + a) (r + b) (w + c) (s + d) (l + e)

unclassified : Counters → Nat
unclassified u = written u - (short u + long u)

fraction : Counters → Maybe (List Nat)
fraction u with reads u + (uncached u + written u)
... | zero = nothing
... | suc n = just (reads u ∷ suc n ∷ [])

bad-ttl : ∀ f r w a b → (w < (a + b)) ≡ true →
  unclassified (sample f r (just w) a b) ≡ w
bad-ttl f r w a b eq rewrite eq = refl

-- Most recently used first. Zero chat ID denotes the unscoped aggregate.
data Entry : Set where
  entry : Nat → Counters → Entry

lookup : Nat → List Entry → Counters
lookup i [] = emptyCounts
lookup i (entry j u ∷ xs) = choose (i == j) u (lookup i xs)

prune : Nat → List Entry → List Entry
prune i [] = []
prune i (entry j u ∷ xs) = choose (i == j) xs (entry j u ∷ prune i xs)

take : Nat → List Entry → List Entry
take 0 xs = []
take (suc n) [] = []
take (suc n) (x ∷ xs) = x ∷ take n xs

record Cache : Set where
  constructor cache
  field total : Counters
        chats : List Entry

recordUsage : Nat → Counters → Cache → Cache
recordUsage zero u (cache total xs) = cache (combine total u) xs
recordUsage (suc i) u (cache total xs) = cache (combine total u)
  (entry (suc i) (combine (lookup (suc i) xs) u) ∷ take 255 (prune (suc i) xs))

recorded : ∀ i u total xs →
  lookup (suc i) (Cache.chats (recordUsage (suc i) u (cache total xs))) ≡
  combine (lookup (suc i) xs) u
recorded i u total xs rewrite same-owner i = refl

len : List Entry → Nat
len [] = 0
len (x ∷ xs) = suc (len xs)

bounded : ∀ n xs → len (take n xs) ≤ n
bounded zero xs = z≤n
bounded (suc n) [] = z≤n
bounded (suc n) (x ∷ xs) = s≤s (bounded n xs)

cache-cap : ∀ i u total xs →
  len (Cache.chats (recordUsage (suc i) u (cache total xs))) ≤ 256
cache-cap i u total xs = s≤s (bounded 255 (prune (suc i) xs))
