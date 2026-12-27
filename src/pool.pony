use "backpressure"
use "collections"
use "json"
use "duplex"
use "time"

// A single actor serializes checkout, CLI events, disconnects and expiry.
// Stable worker IDs route stdout. A fresh lease identifies each HTTP turn.
actor Pool
  let config: Config
  let workers: Map[String, Worker] = Map[String, Worker]
  let idle: Array[String] = Array[String]
  let timers: Timers = Timers
  let cache: CacheStats = CacheStats
  var stopped: Bool = false

  new create(config': Config) => config = config'

  be stats(conn: Connection, conversation: String) =>
    conn.write(MessagesHTTP.json("200 OK", cache.get(conversation)))
    conn.dispose()

  be request(lease: String, conn: Connection, req: MessagesRequest) =>
    if stopped then conn.dispose(); return end
    let response = MessagesResponse(conn, req)
    for (i, id) in idle.pairs() do
      try
        let w = workers(id)?
        if w.matches(req) then
          idle.remove(i, 1)
          try w.checkout(lease, response)? else retire(id) end
          if workers.contains(id) then arm(id, w, config.settings.request) end
          return
        end
      end
    end
    if workers.size() >= config.settings.workers then
      try retire(idle(0)?) else
        conn.write(MessagesHTTP.failure("503 Service Unavailable"))
        conn.dispose()
        return
      end
    end
    let env = config.child_env
    let path = config.executable.path
    (let argv, let envp) = recover val
      let args: Array[String] =
        [path; "-p"; "--verbose"; "--output-format"; "stream-json"
         "--include-partial-messages"]
      let vars = Array[String]
      for entry in env.values() do
        if not (entry.at("ENABLE_TOOL_SEARCH=") or
          entry.at("CLAUDE_CODE_MAX_OUTPUT_TOKENS=")) then vars.push(entry) end
      end
      req.configure(args, vars)
      (args, vars)
    end
    let root = config.env.root
    let child = ProcessMonitor(StartProcessAuth(root),
      ApplyReleaseBackpressureAuth(root), WorkerNotify(this, lease),
      config.executable, argv, envp)
    let worker = Worker(lease, response, child)
    workers(lease) = worker
    arm(lease, worker, config.settings.request)
    child.write(req.prompt())

  fun ref arm(id: String, w: Worker, seconds: U64) =>
    try timers.cancel(w.timer as Timer tag) end
    let timer = Timer(Expiry(this, id), seconds * 1_000_000_000)
    w.timer = timer
    timers(consume timer)

  be output(id: String, data: Array[U8] iso) =>
    try
      let w = workers(id)?
      let was_idle = w.response.complete
      try w.feed(consume data, cache)? else retire(id); return end
      if was_idle then return end
      if w.response.complete then
        let wait = if w.awaiting_tools then config.settings.tool else config.settings.idle end
        if wait == 0 then retire(id); return end
        arm(id, w, wait)
        idle.push(id)
      else
        arm(id, w, config.settings.request)
      end
    end

  be expire(id: String, timer: Timer tag) =>
    try
      let w = workers(id)?
      if w.timer is timer then retire(id, "504 Gateway Timeout") end
    end

  be cancel(lease: String, conn: Connection) =>
    for (id, w) in workers.pairs() do
      if (w.lease == lease) and (w.response.conn is conn) and
        not w.response.complete then retire(id); return end
    end

  be exited(id: String) => retire(id)

  fun ref retire(id: String, status: String = "502 Bad Gateway") =>
    try
      let w = workers.remove(id)?._2
      try timers.cancel(w.timer as Timer tag) end
      try idle.delete(idle.find(id)?)? end
      w.response.abort(status)
      w.child.dispose()
    end

  be shutdown() =>
    stopped = true
    for w in workers.values() do
      w.response.abort()
      w.child.dispose()
    end
    workers.clear()
    idle.clear()
    timers.dispose()

class Expiry is TimerNotify
  let pool: Pool
  let id: String
  new iso create(pool': Pool, id': String) =>
    pool = pool'
    id = id'

  fun ref apply(timer: Timer, count: U64): Bool =>
    pool.expire(id, timer)
    false

class WorkerNotify is ProcessNotify
  let pool: Pool
  let id: String
  new iso create(pool': Pool, id': String) =>
    pool = pool'
    id = id'

  fun ref stdout(child: ProcessMonitor ref, data: Array[U8] iso) =>
    pool.output(id, consume data)

  fun ref failed(child: ProcessMonitor ref, err: ProcessError) => pool.exited(id)
  fun ref dispose(child: ProcessMonitor ref, status: ProcessExitStatus) => pool.exited(id)

class Worker
  var lease: String
  var response: MessagesResponse
  let child: ProcessMonitor
  let relay: ToolRelay
  let buffer: String ref = String
  var remaining: USize = 8388608
  var timer: (Timer tag | None) = None
  var expected: String = ""
  var awaiting_tools: Bool = false

  new create(lease': String, response': MessagesResponse, child': ProcessMonitor) =>
    lease = lease'
    response = response'
    child = child'
    relay = ToolRelay(child, response.req)

  fun matches(req: MessagesRequest): Bool =>
    if (expected != req.previous) or not response.req.compatible(req) then
      return false
    end
    if awaiting_tools then
      try
        for item in (req.latest as JsonArray).values() do
          if ((item as JsonObject)("type")? as String) != "tool_result" then
            return false
          end
        end
      else return false
      end
    end
    true

  fun ref checkout(next: String, res: MessagesResponse) ? =>
    lease = next
    response = res
    remaining = 8388608
    expected = ""
    if awaiting_tools then
      awaiting_tools = false
      relay.resume(res.req.latest as JsonArray)?
    else
      child.write(History.envelope(res.req.latest))
    end

  fun ref feed(data: Array[U8] iso, cache: CacheStats) ? =>
    if data.size() > remaining then error end
    remaining = remaining - data.size()
    let offset = buffer.size()
    buffer.append(consume data)
    var start: ISize = 0
    var cursor = offset.isize()
    while true do
      let pos = try buffer.find("\n", cursor)? else break end
      if pos > start then
        let line: String = buffer.substring(start, pos)
        let obj = JsonParser.parse(line) as JsonObject
        match obj("type")?
        | "control_request" => relay.control(obj)?
        | "stream_event" =>
          if response.complete then error end
          response.event(obj("event")? as JsonObject)?
          if response.complete then
            cache.record(response.req.conversation, response.message("usage")? as JsonObject)
            let msg = response.message.update("content", response.content)
            expected = Encode(response.req.history.push(History.normalize(msg)?))
            awaiting_tools = (msg("stop_reason")? as String) == "tool_use"
          end
        | "result" =>
          if (obj.get_or_else("is_error", false) as Bool) or awaiting_tools then
            error
          end
        end
      end
      start = pos + 1
      cursor = start
    end
    if start > 0 then buffer.cut_in_place(0, start) end
