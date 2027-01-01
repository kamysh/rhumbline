{-# OPTIONS --safe --without-K #-}
module Admission where

open import Turn public
open import Agda.Builtin.Bool public
open import Agda.Builtin.Nat public
open import Agda.Builtin.Equality public
open import Agda.Builtin.List public
open import Agda.Builtin.Maybe public

infixr 5 _and_
_and_ : Bool → Bool → Bool
true and x = x
false and _ = false

not : Bool → Bool
not true = false
not false = true

choose : ∀ {A : Set} → Bool → A → A → A
choose true a _ = a
choose false _ b = b

-- Inputs are decoded values. Bad types, duplicate/unknown TOML keys,
-- noncanonical ports and malformed paths are rejected at the decoder.
data Unit : Set where
  secs minutes hours : Unit

duration : Unit → Nat → Nat
duration secs n = n
duration minutes n = n * 60
duration hours n = n * 3600

validWait : Waiting → Nat → Bool
validWait reading zero = false
validWait generating zero = false
validWait _ n = n < 86401

validConfig : Timeouts → Nat → Bool
validConfig (limits r q i t) w = (0 < w) and (w < 257) and
  validWait reading r and validWait generating q and
  validWait available i and validWait toolResult t

effective : Maybe Nat → Nat → Maybe Nat → Nat → Nat → Timeouts
effective override base tool q r =
  let i = pick override base in limits r q i (pick tool i)
  where
  pick : Maybe Nat → Nat → Nat
  pick (just n) _ = n
  pick nothing n = n

tool-inherits-idle : ∀ override base q r →
  seconds (effective override base nothing q r) toolResult ≡
  seconds (effective override base nothing q r) available
tool-inherits-idle override base q r = refl

data Selection : Set where
  configured : Endpoints → Selection
  only : Listener → Selection

listeners : Selection → Endpoints
listeners (configured (endpoints false false false)) = defaultEndpoints
listeners (configured e) = e
listeners (only plainHTTP) = endpoints true false false
listeners (only secureHTTP) = endpoints false true false
listeners (only socketOnly) = defaultEndpoints

ports : Nat → Nat → Bool
ports a b = (a < 65536) and (b < 65536) and
  choose (a == 0) true (not (a == b))

startup : Endpoints → Bool → Bool → Bool → Bool
startup (endpoints false false s) token tls secure = s and secure
startup (endpoints h t s) token tls secure =
  token and choose t tls true and choose s secure true

tcp-token-required : ∀ h t s tls p → h ≡ true →
  startup (endpoints h t s) false tls p ≡ false
tcp-token-required true t s tls p _ = refl

data Service : Set where
  pending : Nat → Service
  serving stopped : Service

signal : Service → Bool → Service
signal _ false = stopped
signal (pending (suc zero)) true = serving
signal (pending (suc (suc n))) true = pending (suc n)
signal s true = s

shutdown-final : ∀ b → signal stopped b ≡ stopped
shutdown-final true = refl
shutdown-final false = refl

-- A stale pathname must never be unlinked on shutdown.
unlink : Bool → Nat → Nat → Nat → Nat → Bool
unlink socket dev inode d i = socket and (dev == d) and (inode == i)

replacement-safe : ∀ socket d i d′ i′ → (i == i′) ≡ false →
  unlink socket d i d′ i′ ≡ false
replacement-safe false d i d′ i′ _ = refl
replacement-safe true d i d′ i′ diff with d == d′
... | false = refl
... | true = diff

-- The private directory lock covers discovery through listen. Eligibility
-- requires a private socket owned by this user at the reserved endpoint.
-- Only ECONNREFUSED counts as refusal. Recheck identity after probing.
data SocketProbe : Set where
  connected connectionRefused uncertain : SocketProbe

reclaim : Bool → Bool → SocketProbe → Nat → Nat → Nat → Nat → Bool
reclaim true true connectionRefused d i d′ i′ = unlink true d i d′ i′
reclaim _ _ _ _ _ _ _ = false

reclaim-requires-refusal : ∀ lock eligible probe d i d′ i′ →
  reclaim lock eligible probe d i d′ i′ ≡ true → probe ≡ connectionRefused
reclaim-requires-refusal false _ _ _ _ _ _ ()
reclaim-requires-refusal true false _ _ _ _ _ ()
reclaim-requires-refusal true true connected _ _ _ _ ()
reclaim-requires-refusal true true uncertain _ _ _ _ ()
reclaim-requires-refusal true true connectionRefused _ _ _ _ _ = refl

reclaim-preserves-replacement : ∀ d i d′ i′ → (i == i′) ≡ false →
  reclaim true true connectionRefused d i d′ i′ ≡ false
reclaim-preserves-replacement = replacement-safe true

reclaim-stale : ∀ d i → reclaim true true connectionRefused d i d i ≡ true
reclaim-stale d i rewrite same-owner d | same-owner i = refl

data Route : Set where
  legacy messages stats : Route

data Header : Set where
  bearer apiKey : Bool → Header
  size chat : Nat → Header
  session : Bool → Header
  expect : Bool → Header
  malformed transfer other : Header

record Headers : Set where
  constructor hdr
  field
    auth hasSize hasChat hasSession continued : Bool
    bytes : Nat
open Headers

initial : Headers
initial = hdr false false false false false 0

data Parse : Set where
  refused : Nat → Parse
  parsed : Headers → Parse

maximum : Route → Nat
maximum legacy = 65536
maximum _ = 4194304

isStats : Route → Bool
isStats stats = true
isStats _ = false
_==ᵇ_ : Bool → Bool → Bool
true ==ᵇ b = b
false ==ᵇ b = not b

add : Route → Transport → Headers → Header → Parse
add r t h malformed = refused 400
add r t h transfer = refused 400
add r unix h (bearer _) = parsed h
add r t h (bearer ok) = choose (ok and not (auth h))
  (parsed (record h { auth = true })) (refused 401)
add legacy t h (apiKey _) = parsed h
add r unix h (apiKey _) = parsed h
add r t h (apiKey b) = choose (b and not (auth h)) (parsed (record h { auth = true })) (refused 401)
add r t h (size n) with hasSize h
... | true = refused 400
... | false with (n == 0) ==ᵇ isStats r
...   | false = refused 400
...   | true = choose (maximum r < n) (refused 413)
  (parsed (record h { hasSize = true ; bytes = n }))
add legacy t h (chat _) = parsed h
add r t h (chat n) = choose (not (hasChat h) and (0 < n) and (n < 129))
  (parsed (record h { hasChat = true })) (refused 400)
add legacy t h (session valid) = choose (valid and not (hasSession h))
  (parsed (record h { hasSession = true })) (refused 400)
add r t h (session _) = refused 400
add messages t h (expect true) = parsed (record h { continued = true })
add r t h (expect _) = refused 417
add r t h other = parsed h

scan : Route → Transport → Parse → List Header → Parse
scan r t p [] = p
scan r t (refused n) (_ ∷ _) = refused n
scan r t (parsed h) (x ∷ xs) = scan r t (add r t h x) xs

body : Nat → Nat → Nat
body n got = choose (got < n) 0 (choose (n < got) 400 200)

finishHeaders : Route → Transport → Parse → Nat → Nat
finishHeaders r t (refused n) _ = n
finishHeaders r t (parsed h) got with authorize t (auth h) true
... | false = 401
... | true with r
...   | stats = body 0 got
...   | _ = choose (hasSize h) (body (bytes h) got) 411

http : Nat → Maybe Route → Transport → List Header → Nat → Nat
http n route t hs got with 8192 < n
... | true = 431
... | false with route
...   | nothing = 404
...   | just r = finishHeaders r t (scan r t (parsed initial) hs) got

first-error : ∀ r t n rest → scan r t (refused n) rest ≡ refused n
first-error r t n [] = refl
first-error r t n (x ∷ xs) = refl

unauthorized : ∀ r t h n → authorize t (auth h) true ≡ false →
  finishHeaders r t (parsed h) n ≡ 401
unauthorized r t h n denied rewrite denied = refl

exact-body : ∀ n → body n n ≡ 200
exact-body zero = refl
exact-body (suc n) = exact-body n
