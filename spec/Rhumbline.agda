{-# OPTIONS --safe --without-K #-}
module Rhumbline where
open import Protocol public

-- External operations supply parsed values or a failure. Identities stand
-- for equality of byte strings, connections, leases and process handles.
data Variable : Set where
  secret legacyIdle maxTokens search inherited : Variable

pass : Route → Variable → Bool
pass _ secret = false
pass _ legacyIdle = false
pass messages maxTokens = false
pass messages search = false
pass _ _ = true

token-isolated : ∀ route → pass route secret ≡ false
token-isolated route = refl

data Peer : Set where
  localPeer : Bool → Bool → Nat → Peer
  tcpPeer : Transport → Peer

acceptPeer : Peer → Bool
acceptPeer (localPeer owned sameUid clients) = owned and sameUid and (clients < 16)
acceptPeer (tcpPeer (https handshake)) = handshake
acceptPeer (tcpPeer loopback) = true
acceptPeer (tcpPeer unix) = false

data Channel : Set where
  openChannel draining : Nat → Channel
  shut : Channel

data Network : Set where
  queue sent : Nat → Network
  dispose fatal : Network

flush : Channel → Network → Channel
flush shut _ = shut
flush _ fatal = shut
flush (openChannel n) (queue m) = openChannel (n + m)
flush (openChannel n) (sent m) = openChannel (n - m)
flush (openChannel zero) dispose = shut
flush (openChannel (suc n)) dispose = draining (suc n)
flush (draining n) (sent m) = choose (m < n) (draining (n - m)) shut
flush (draining n) _ = draining n

drain-no-write : ∀ n m → flush (draining n) (queue m) ≡ draining n
drain-no-write n m = refl

-- A read may end before the header boundary, between body fragments,
-- or after the declared end. Zero status means wait for more bytes.
data Read : Set where
  pendingRead : Nat → Read
  consumed : Nat → Read

receive : Read → Maybe Nat → Maybe Route → Transport → List Header → Nat → Read
receive (consumed n) _ _ _ _ _ = consumed n
receive (pendingRead n) nothing _ _ _ m =
  choose (8192 < (n + m)) (consumed 431) (pendingRead (n + m))
receive (pendingRead n) (just boundary) route t hs m
  with http boundary route t hs ((n + m) - boundary)
... | zero = pendingRead (n + m)
... | suc status = consumed (suc status)

one-request : ∀ n b r t hs m →
  receive (consumed n) b r t hs m ≡ consumed n
one-request n b r t hs m = refl

data Dispatch : Set where
  waitForBytes getCounters newSession resumeSession submitMessages : Dispatch
  errorStatus : Nat → Dispatch

routeOK : Route → Bool → Bool → Bool → Bool → Dispatch
routeOK stats _ _ _ _ = getCounters
routeOK legacy true false _ _ = errorStatus 404
routeOK legacy true true _ true = errorStatus 409
routeOK legacy true true _ false = resumeSession
routeOK legacy false _ _ _ = newSession
routeOK messages _ _ false _ = errorStatus 400
routeOK messages _ _ true _ = submitMessages

dispatch : Nat → Route → Bool → Bool → Bool → Bool → Dispatch
dispatch 0 _ _ _ _ _ = waitForBytes
dispatch n r a b c d = choose (n == 200) (routeOK r a b c d) (errorStatus n)

-- Unavailable entropy affects only requests that require a new ID.
freshID : Route → Bool → Bool → Nat → Nat
freshID stats _ _ status = status
freshID _ false false n = choose (n == 200) 500 n
freshID _ _ _ status = status

record Payload : Set where
  constructor payload
  field
    shapesOK : Bool
    modelBytes : Nat
    firstHyphen alphabetOK : Bool
    maxTokens′ systemSize schemasSize : Nat
    names : List Nat
    policy : Choice
    turns′ : List Message
open Payload

validate : Payload → Bool
validate p = shapesOK p and nameOK 128 (modelBytes p) (firstHyphen p) (alphabetOK p)
  and options (maxTokens′ p) (systemSize p) (schemasSize p) (names p) (policy p)
  and valid (turns′ p)

-- Normalized text and text blocks share an ID; cache hints are erased.
data Content : Set where
  stringText : Nat → Content
  textBlock structured : Nat → Maybe Nat → Content

normalize : Content → Content
normalize (stringText n) = textBlock n nothing
normalize (textBlock n _) = textBlock n nothing
normalize (structured n _) = structured n nothing

stable : ∀ c → normalize (normalize c) ≡ normalize c
stable (stringText n) = refl
stable (textBlock n hint) = refl
stable (structured n hint) = refl

data Prompt : Set where
  envelope replay deliverResults : Prompt

prompt : Bool → Bool → Nat → Prompt
prompt true true _ = deliverResults
prompt true false _ = envelope
prompt false _ 1 = envelope
prompt false _ _ = replay

-- A process sends either a control record, a stream frame, a final
-- result or metadata. Undecodable input is a protocol error.
data Record : Set where
  sdk : Bool → Control → Record
  frame : Input → Record
  resultLine : Bool → Record
  malformedLine metadata : Record

consume : Stream → Bool → Record → Stream
consume s tools (sdk own c) = choose (control own c) s broken
consume s tools (frame f) = feed s f
consume s tools (resultLine true) = broken
consume s true (resultLine false) = broken
consume s false (resultLine false) = s
consume s tools malformedLine = broken
consume s tools metadata = s

-- Transport, cache and ticket state for a single worker and its registry.
record Machine : Set where
  constructor machine
  field
    life : Life
    phase : Stream
    ledger : Cache
open Machine

commitUsage : Stream → Stream → Nat → Counters → Cache → Cache
commitUsage ended complete id u c = recordUsage id u c
commitUsage _ _ _ _ c = c

afterFrame : Timeouts → Life → Stream → Bool → Nat → Life
afterFrame cfg l broken _ _ = gone
afterFrame cfg l complete tools ticket = react cfg l (answeredTurn tools ticket)
afterFrame cfg l _ _ _ = l

outputLine : Timeouts → Machine → Nat → Nat → Record → Bool → Nat → Counters → Machine
outputLine cfg (machine gone p c) _ _ _ _ _ _ = machine gone p c
outputLine cfg (machine (reusable t w) p c) _ _ x tools _ _ =
  let q = consume p tools x in machine (afterFrame cfg (reusable t w) q tools t) q c
outputLine cfg (machine (live l conn t b) p c) bytes′ ticket x tools id u
  with b < bytes′
... | true = machine gone broken c
... | false =
  let q = consume p tools x
      nextLife = afterFrame cfg (live l conn ticket (b - bytes′)) q tools ticket
  in machine nextLife q (commitUsage p q id u c)

overflow-no-accounting : ∀ cfg l conn t b p c n ticket x tools id u → (b < n) ≡ true →
  outputLine cfg (machine (live l conn t b) p c) n ticket x tools id u ≡ machine gone broken c
overflow-no-accounting cfg l conn t b p c n ticket x tools id u over rewrite over = refl

-- Project one listener's registry out of a server. Each update is local.
record Registries : Set where
  constructor registries
  field plainCache secureCache localCache : Cache

get : Listener → Registries → Cache
get plainHTTP (registries a b c) = a
get secureHTTP (registries a b c) = b
get socketOnly (registries a b c) = c

put : Listener → Cache → Registries → Registries
put plainHTTP x (registries a b c) = registries x b c
put secureHTTP x (registries a b c) = registries a x c
put socketOnly x (registries a b c) = registries a b x

isolated : ∀ a b x rs → mayResume a b ≡ false → get b (put a x rs) ≡ get b rs
isolated plainHTTP secureHTTP x rs diff = refl
isolated plainHTTP socketOnly x rs diff = refl
isolated secureHTTP plainHTTP x rs diff = refl
isolated secureHTTP socketOnly x rs diff = refl
isolated socketOnly plainHTTP x rs diff = refl
isolated socketOnly secureHTTP x rs diff = refl

-- From parsed headers to the single request dispatch. The peer must
-- already have passed transport admission. Entropy is needed for fresh IDs.
process : Nat → Route → Transport → List Header → Nat →
  Bool → Bool → Bool → Payload → Dispatch
process boundary r t headers got entropy owner activeID p
  with scan r t (parsed initial) headers
... | refused code = choose (8192 < boundary) (errorStatus 431) (errorStatus code)
... | parsed h =
  let resumeID = Headers.hasSession h
      status = finishHeaders r t (parsed h) got
      decision = dispatch (freshID r resumeID entropy status)
        r resumeID owner (validate p) activeID
  in choose (8192 < boundary) (errorStatus 431) decision

and-right : ∀ a b → (a and b) ≡ true → b ≡ true
and-right true b eq = eq

accepted-history : ∀ p → validate p ≡ true → Complete [] assistant (turns′ p)
accepted-history p ok =
  let name = nameOK 128 (modelBytes p) (firstHyphen p) (alphabetOK p)
      opts = options (maxTokens′ p) (systemSize p) (schemasSize p) (names p) (policy p)
      rest = valid (turns′ p)
      pairOK = and-right (shapesOK p) (name and opts and rest) ok
      tailOK = and-right name (opts and rest) pairOK
  in sound [] assistant (turns′ p) (and-right opts rest tailOK)

submitted-valid : ∀ status a b c p →
  dispatch status messages a b (validate p) c ≡ submitMessages →
  Complete [] assistant (turns′ p)
submitted-valid zero a b c p ()
submitted-valid (suc status) a b c p eq with suc status == 200 | validate p in ok
... | true | true = accepted-history p ok
... | true | false = impossible eq
  where
  impossible : errorStatus 400 ≡ submitMessages → Complete [] assistant (turns′ p)
  impossible ()
... | false | _ = impossible eq
  where
  impossible : errorStatus (suc status) ≡ submitMessages → Complete [] assistant (turns′ p)
  impossible ()

-- Response deadlines and process termination use the same abort path.
-- A completed response can never receive another error or terminal frame.
data Abort : Set where
  noReply : Abort
  report : Output → Abort

abortResponse : Bool → Stream → Bool → Abort
abortResponse streaming complete timedOut = noReply
abortResponse streaming s timedOut =
  report (render streaming s broken (choose timedOut 504 502))

-- Combine all records decoded from the current stdout chunk. Run the
-- byte-budget check once before accepting even the first complete line.
record Decoded : Set where
  constructor decoded
  field line : Record
        awaitingTools : Bool
        counters : Counters

records : Timeouts → Machine → Nat → Nat → List Decoded → Machine
records cfg m ticket id [] = m
records cfg m ticket id (decoded x tools u ∷ xs) =
  records cfg (outputLine cfg m 0 ticket x tools id u) ticket id xs

chunkStep : Timeouts → Machine → Nat → Nat → Nat → List Decoded → Machine
chunkStep cfg (machine (live l c t b) p ledger′) n ticket id xs with b < n
... | true = machine gone broken ledger′
... | false = records cfg (machine (live l c ticket (b - n)) p ledger′) ticket id xs
chunkStep cfg m n ticket id xs = records cfg m ticket id xs

closed-trace : ∀ cfg p cache′ t id xs →
  records cfg (machine gone p cache′) t id xs ≡ machine gone p cache′
closed-trace cfg p cache′ t id [] = refl
closed-trace cfg p cache′ t id (decoded line tools u ∷ xs) =
  closed-trace cfg p cache′ t id xs

-- Process exit and read errors cannot publish a partial cache sample.
failed-inert : ∀ cfg l conn t b p c ticket tools id u →
  ledger (outputLine cfg (machine (live l conn t b) p c) 0 ticket malformedLine tools id u) ≡ c
failed-inert cfg l conn t b waiting c ticket tools id u = refl
failed-inert cfg l conn t b ended c ticket tools id u = refl
failed-inert cfg l conn t b broken c ticket tools id u = refl
failed-inert cfg l conn t b complete c ticket tools id u = refl
failed-inert cfg l conn t b (gap i) c ticket tools id u = refl
failed-inert cfg l conn t b (writing i k) c ticket tools id u = refl

-- Reading, writing and TLS shutdown. The TLS library reports its
-- negotiated version, success of the BIO drain and plaintext lengths.
data TLS : Set where
  handshaking established disconnected : TLS

data TLSInput : Set where
  negotiated : Nat → TLSInput
  plaintext encrypted : Nat → TLSInput
  wantRead closeNotify transportError : TLSInput

record IOResult : Set where
  constructor io
  field connection : TLS
        toParser toWire : Nat

tlsStep : TLS → Bool → TLSInput → IOResult
tlsStep disconnected _ _ = io disconnected 0 0
tlsStep _ false _ = io disconnected 0 0
tlsStep _ true transportError = io disconnected 0 0
tlsStep _ true closeNotify = io disconnected 0 0
tlsStep handshaking true (negotiated minor) =
  io (choose (minor < 2) disconnected established) 0 0
tlsStep established true (plaintext n) = io established n 0
tlsStep s true (encrypted n) = io s 0 n
tlsStep s true _ = io s 0 0

handshake-gate : ∀ drained event →
  IOResult.toParser (tlsStep handshaking drained event) ≡ 0
handshake-gate false e = refl
handshake-gate true (negotiated n) = refl
handshake-gate true (plaintext n) = refl
handshake-gate true (encrypted n) = refl
handshake-gate true wantRead = refl
handshake-gate true closeNotify = refl
handshake-gate true transportError = refl

-- Per-listener scoped session slots. Only the addressed UUID changes.
Sessions : Set
Sessions = Listener → Nat → Slot

updateSession : Sessions → Listener → Nat → Slot → Sessions
updateSession slots l i s target j =
  choose (mayResume l target and (i == j)) s (slots target j)

cross-session : ∀ slots l i s target j → mayResume l target ≡ false →
  updateSession slots l i s target j ≡ slots target j
cross-session slots l i s target j diff rewrite diff = refl

-- A completed response never records a second sample, even when its
-- child continues to emit control messages or a late result.
data Finished : Stream → Set where
  deliveredMessage : Finished complete
  protocolFailure : Finished broken

stays-finished : ∀ p tools x → Finished p → Finished (consume p tools x)
stays-finished p tools (sdk own c) proof with control own c
... | true = proof
... | false = protocolFailure
stays-finished complete tools (frame f) deliveredMessage = protocolFailure
stays-finished broken tools (frame f) protocolFailure = protocolFailure
stays-finished p tools (resultLine true) proof = protocolFailure
stays-finished p true (resultLine false) proof = protocolFailure
stays-finished p false (resultLine false) proof = proof
stays-finished p tools malformedLine proof = protocolFailure
stays-finished p tools metadata proof = proof

no-double-count : ∀ p c ticket id u tools x cfg life′ →
  Finished p →
  ledger (outputLine cfg (machine life′ p c) 0 ticket x tools id u) ≡ c
no-double-count complete c ticket id u tools x cfg (live l conn t b) deliveredMessage = refl
no-double-count broken c ticket id u tools x cfg (live l conn t b) protocolFailure = refl
no-double-count p c ticket id u tools x cfg (reusable t w) proof = refl
no-double-count p c ticket id u tools x cfg gone proof = refl

-- Final usage fields override earlier fields individually.
mergeField : ∀ {A : Set} → A → Maybe A → A
mergeField old nothing = old
mergeField _ (just n) = n

data CounterValue : Set where
  missingField invalidField : CounterValue
  nonnegative : Nat → CounterValue

clamp : CounterValue → Nat
clamp (nonnegative n) = n
clamp _ = 0

creation : CounterValue → Maybe Nat
creation missingField = nothing
creation v = just (clamp v)

usage : CounterValue → CounterValue → CounterValue → CounterValue → CounterValue → Counters
usage f r w a b = sample (clamp f) (clamp r) (creation w) (clamp a) (clamp b)

query : Nat → Cache → Counters
query zero (cache total _) = total
query (suc i) (cache _ xs) = lookup (suc i) xs

global-accounting : ∀ c id u →
  query 0 (recordUsage id u c) ≡ combine (query 0 c) u
global-accounting c zero u = refl
global-accounting c (suc id) u = refl

-- Legacy session output, budget, ownership and termination effects.
data Legacy : Set where
  listening : Nat → Bool → Legacy
  closing released : Legacy

legacyStep : Legacy → Event → Legacy
legacyStep released _ = released
legacyStep closing _ = closing
legacyStep (listening b started′) (output 0) = listening b started′
legacyStep (listening b started′) (output (suc n)) =
  choose (b < suc n) closing (listening (b - suc n) true)
legacyStep (listening _ _) disconnect = closing
legacyStep (listening _ _) failure = closing
legacyStep (listening _ _) success = released

-- Wait failure and launch failure have no later disposal callback.
releaseNow : Bool → Bool → Bool
releaseNow false _ = true
releaseNow true waitFailed = waitFailed

pending-cancellation : ∀ b started′ e →
  legacyStep (legacyStep (listening b started′) disconnect) e ≡ closing
pending-cancellation b started′ e = refl
