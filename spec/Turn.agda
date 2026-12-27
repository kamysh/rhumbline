{-# OPTIONS --safe --without-K #-}
module Turn where

open import Agda.Builtin.Equality
open import Agda.Builtin.Nat using (Nat; zero; suc; _+_)

-- A legacy turn starts after authentication and validation. Only the CLI produces
-- output. The bridge observes bytes and lifecycle events, never tool calls.
data State : Set where
  running : Nat → State  -- remaining stdout byte budget
  closed : State

data Event : Set where
  output : Nat → Event
  disconnect failure success : Event

data Effect : Set where
  forward cancel abort finish ignore : Effect

record Step : Set where
  constructor step
  field
    next : State
    effect : Effect
open Step

-- Reserve the whole chunk before forwarding it.
reserve : Nat → Nat → Step
reserve budget zero = step (running budget) forward
reserve zero (suc n) = step closed cancel
reserve (suc budget) (suc n) = reserve budget n

advance : State → Event → Step
advance closed _ = step closed ignore
advance (running budget) (output n) = reserve budget n
advance (running _) disconnect = step closed cancel
advance (running _) failure = step closed abort
advance (running _) success = step closed finish

closed-inert : ∀ event → advance closed event ≡ step closed ignore
closed-inert event = refl

disconnect-cancels : ∀ b → advance (running b) disconnect ≡ step closed cancel
disconnect-cancels b = refl

-- Every forwarded byte costs exactly one unit of the remaining budget.

accounting : ∀ b n r → reserve b n ≡ step (running r) forward → n + r ≡ b
accounting b zero .b refl = refl
accounting zero (suc n) r ()
accounting (suc b) (suc n) r eq rewrite accounting b n r eq = refl

over-limit : ∀ b n → reserve b (b + suc n) ≡ step closed cancel
over-limit zero n = refl
over-limit (suc b) n = over-limit b n

-- One slot per canonical session UUID. Fresh IDs are allocated before
-- admission. Each connection has a distinct owner, even across retries.
data Mode : Set where
  fresh resume : Mode

data Slot : Set where
  idle : Slot
  active : Nat → Slot

data Action : Set where
  launch : Mode → Action
  conflict terminate release skip : Action

record Decision : Set where
  constructor decide
  field
    slot : Slot
    action : Action
open Decision

admit : Slot → Nat → Mode → Decision
admit idle owner mode = decide (active owner) (launch mode)
admit (active owner) _ _ = decide (active owner) conflict

data Signal : Set where
  lost-client child-stopped : Signal

-- Identity is checked even on close: a late disconnect must not stop
-- the next turn. The process owns its slot until exit or launch failure.
open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Nat using (_==_)

observe : Slot → Nat → Signal → Decision
observe idle _ _ = decide idle skip
observe (active owner) sender event with owner == sender
... | false = decide (active owner) skip
... | true with event
...   | lost-client = decide (active owner) terminate
...   | child-stopped = decide idle release

same-owner : ∀ n → (n == n) ≡ true
same-owner zero = refl
same-owner (suc n) = same-owner n

exclusive : ∀ owner other mode →
  admit (active owner) other mode ≡ decide (active owner) conflict
exclusive owner other mode = refl

cancel-keeps-slot : ∀ owner →
  observe (active owner) owner lost-client ≡ decide (active owner) terminate
cancel-keeps-slot owner rewrite same-owner owner = refl

stale-signal : ∀ owner sender event → (owner == sender) ≡ false →
  observe (active owner) sender event ≡ decide (active owner) skip
stale-signal owner sender event different rewrite different = refl

resumable-after-exit : ∀ owner other →
  admit (slot (observe (active owner) owner child-stopped)) other resume
    ≡ decide (active other) (launch resume)
resumable-after-exit owner other rewrite same-owner owner = refl

-- A Unix listener is admitted only in an owner-private directory with
-- an owner-only socket. TCP always requires a matching local token.
data Transport : Set where
  loopback unix : Transport
  https : Bool → Transport  -- TLS handshake completed

authorize : Transport → Bool → Bool → Bool
authorize loopback tokenMatches _ = tokenMatches
authorize unix _ privateSocket = privateSocket
authorize (https false) _ _ = false
authorize (https true) tokenMatches _ = tokenMatches

https-requires-handshake : ∀ token privateSocket →
  authorize (https false) token privateSocket ≡ false
https-requires-handshake token privateSocket = refl

https-requires-token : ∀ handshake privateSocket →
  authorize (https handshake) false privateSocket ≡ false
https-requires-token false privateSocket = refl
https-requires-token true privateSocket = refl

tcp-requires-token : ∀ privateSocket → authorize loopback false privateSocket ≡ false
tcp-requires-token privateSocket = refl

unix-requires-private-path : ∀ token → authorize unix token false ≡ false
unix-requires-private-path token = refl

private-local-access : authorize unix false true ≡ true
private-local-access = refl

-- POST /v1/messages is stateless on the wire. Each validated history is submitted once.
-- IDs stand for distinct strings interned within the request.
open import Agda.Builtin.List using (List; []; _∷_)

data History : List Nat → Set where
  empty : History []
  text : History [] → History []
  call : ∀ {ids} (id : Nat) → History ids → History (id ∷ ids)
  result : ∀ {ids} (id : Nat) → History (id ∷ ids) → History ids
  reorder : ∀ {a b ids} → History (a ∷ b ∷ ids) → History (b ∷ a ∷ ids)

data Request : Set where
  submit : History [] → Request

-- The client executes calls. No CLI tool execution action exists here.
data Kind : Set where
  prose invocation : Kind

data Phase : Set where
  ready done : Phase
  between ending : Nat → Phase
  inside : Nat → Kind → Phase

-- Both renderers consume the same ordered blocks. Only SSE exposes deltas.
data Frame : Phase → Phase → Set where
  message-start : Frame ready (between zero)
  block-start : ∀ {i} k → Frame (between i) (inside i k)
  text-delta : ∀ {i} → Frame (inside i prose) (inside i prose)
  json-delta : ∀ {i} → Frame (inside i invocation) (inside i invocation)
  block-stop : ∀ {i k} → Frame (inside i k) (between (suc i))
  message-delta : ∀ {i} → Frame (between (suc i)) (ending (suc i))
  message-stop : ∀ {i} → Frame (ending i) done

data Impossible : Set where

terminal : ∀ {p} → Frame done p → Impossible
terminal ()

no-truncated-block : ∀ {i k n} → Frame (inside i k) (ending n) → Impossible
no-truncated-block ()

-- Each process serves one conversation at a time. A key represents the
-- complete normalized history and all CLI settings. A lease identifies a turn.
data Worker : Set where
  busy : Nat → Worker
  warm : Nat → Nat → Worker
  retired : Worker

data PoolEvent : Set where
  checkout : Nat → Nat → PoolEvent
  completed : Nat → Nat → PoolEvent
  expire abandon : Nat → PoolEvent
  exited : PoolEvent

transition : Worker → PoolEvent → Worker
transition _ exited = retired
transition (busy lease) (completed owner key) with lease == owner
... | true = warm lease key
... | false = busy lease
transition (busy lease) (abandon owner) with lease == owner
... | true = retired
... | false = busy lease
transition (warm lease key) (checkout nextLease wanted) with key == wanted
... | true = busy nextLease
... | false = warm lease key
transition (warm lease key) (expire owner) with lease == owner
... | true = retired
... | false = warm lease key
transition w _ = w

exclusive-worker : ∀ l n k → transition (busy l) (checkout n k) ≡ busy l
exclusive-worker l n k = refl

isolated-history : ∀ l k n other → (k == other) ≡ false →
  transition (warm l k) (checkout n other) ≡ warm l k
isolated-history l k n other diff rewrite diff = refl

late-timeout : ∀ l n → transition (busy l) (expire n) ≡ busy l
late-timeout l n = refl

idle-expiry : ∀ l k → transition (warm l k) (expire l) ≡ retired
idle-expiry l k rewrite same-owner l = refl

-- Cache samples use final message usage. TTL buckets subdivide writes.
record Usage : Set where
  constructor tokens
  field
    freshInput readInput writtenInput : Nat
open Usage

denominator : Usage → Nat
denominator (tokens f r w) = r + (f + w)

data Sample : Set where
  partial : Sample
  finalUsage : Usage → Sample

account : Usage → Sample → Usage
account total partial = total
account (tokens f r w) (finalUsage (tokens a b c)) =
  tokens (f + a) (r + b) (w + c)

-- Cache hit fraction is readInput / denominator, undefined for zero input.
data _≤_ : Nat → Nat → Set where
  z≤n : ∀ {n} → zero ≤ n
  s≤s : ∀ {m n} → m ≤ n → suc m ≤ suc n

plus-bound : ∀ m n → m ≤ (m + n)
plus-bound zero n = z≤n
plus-bound (suc m) n = s≤s (plus-bound m n)

read-bound : ∀ u → readInput u ≤ denominator u
read-bound (tokens f r w) = plus-bound r (f + w)

partial-inert : ∀ u → account u partial ≡ u
partial-inert u = refl

completed-reads : ∀ u v →
  readInput (account u (finalUsage v)) ≡ readInput u + readInput v
completed-reads (tokens f r w) (tokens a b c) = refl

-- Timers carry a fresh identity on every phase change or activity reset.
-- The four durations are read once when the server starts.
record Timeouts : Set where
  constructor limits
  field readWait requestWait idleWait toolWait : Nat

data Waiting : Set where
  reading generating available toolResult : Waiting

seconds : Timeouts → Waiting → Nat
seconds (limits r q i t) reading = r
seconds (limits r q i t) generating = q
seconds (limits r q i t) available = i
seconds (limits r q i t) toolResult = t

data Deadline : Set where
  disarmed : Deadline
  armed : Waiting → Nat → Deadline

due : Deadline → Nat → Bool
due disarmed _ = false
due (armed _ current) fired = current == fired

stale-timeout : ∀ phase current fired → (current == fired) ≡ false →
  due (armed phase current) fired ≡ false
stale-timeout phase current fired different = different

activity-renews : ∀ ticket →
  due (armed generating (suc ticket)) ticket ≡ false
activity-renews zero = refl
activity-renews (suc n) = activity-renews n

-- Each listener has its own dispatcher. A private socket only
-- authenticates requests that actually arrived over that socket.
record Endpoints : Set where
  constructor endpoints
  field httpOn httpsOn unixOn : Bool

admitted : Endpoints → Transport → Bool → Bool → Bool
admitted (endpoints true _ _) loopback t p = authorize loopback t p
admitted (endpoints _ true _) (https h) t p = authorize (https h) t p
admitted (endpoints _ _ true) unix t p = authorize unix t p
admitted _ _ _ _ = false

mixed-http-private : ∀ tls → admitted (endpoints true tls true) loopback false true ≡ false
mixed-http-private tls = refl

mixed-https-private : ∀ plain h →
  admitted (endpoints plain true true) (https h) false true ≡ false
mixed-https-private false false = refl
mixed-https-private false true = refl
mixed-https-private true false = refl
mixed-https-private true true = refl

-- Worker identities, conversation counters and saved session IDs are
-- scoped by listener. Only a completed TLS handshake reaches dispatch.
data Listener : Set where
  plainHTTP secureHTTP socketOnly : Listener

mayResume : Listener → Listener → Bool
mayResume plainHTTP plainHTTP = true
mayResume secureHTTP secureHTTP = true
mayResume socketOnly socketOnly = true
mayResume _ _ = false

same-listener : ∀ a b → mayResume a b ≡ true → a ≡ b
same-listener plainHTTP plainHTTP refl = refl
same-listener secureHTTP secureHTTP refl = refl
same-listener socketOnly socketOnly refl = refl

-- No explicit listener configuration enables only the private socket.
defaultEndpoints : Endpoints
defaultEndpoints = endpoints false false true

default-no-http : ∀ token → admitted defaultEndpoints loopback token true ≡ false
default-no-http token = refl

default-no-https : ∀ handshake token →
  admitted defaultEndpoints (https handshake) token true ≡ false
default-no-https handshake token = refl

default-local : admitted defaultEndpoints unix false true ≡ true
default-local = refl

-- Explicit Claude paths are authoritative, including when invalid.
data Candidate : Set where
  unspecified runnable invalid : Candidate

data Resolution : Set where
  fromArgument fromConfig searchPath rejectPath : Resolution

resolve : Candidate → Candidate → Resolution
resolve runnable _ = fromArgument
resolve invalid _ = rejectPath
resolve unspecified runnable = fromConfig
resolve unspecified invalid = rejectPath
resolve unspecified unspecified = searchPath

invalid-config-no-fallback : resolve unspecified invalid ≡ rejectPath
invalid-config-no-fallback = refl

argument-wins : ∀ c → resolve runnable c ≡ fromArgument
argument-wins c = refl
