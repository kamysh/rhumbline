use "net"
use "signals"

// Coordinate startup and shutdown only. Each listener owns a registry.
actor Server is AsioEventNotify
  let config: Config
  let registries: Array[Sessions] = Array[Sessions]
  let tcp: Array[TCPListener] = Array[TCPListener]
  var socket: (UnixListener | None) = None
  let addresses: Array[String] = Array[String]
  let interrupt: AsioEventID
  let terminate: AsioEventID
  var stopped: Bool = false

  new create(config': Config) =>
    config = config'
    interrupt = @pony_asio_event_create(this, 0, AsioEvent.signal(), Sig.int().u64(), false)
    terminate = @pony_asio_event_create(this, 0, AsioEvent.signal(), Sig.term().u64(), false)
    if interrupt.is_null() or terminate.is_null() then
      config.env.exitcode(1)
      shutdown()
      return
    end
    if config.http != "" then listen(config.http, None) end
    if config.https != "" then listen(config.https, config.tls) end
    if config.socket_path != "" then socket = UnixListener(this, config, registry()) end

  fun ref registry(): Sessions =>
    let sessions = Sessions(config)
    registries.push(sessions)
    sessions

  fun ref listen(port: String, tls: (TLSContext | None)) =>
    tcp.push(TCPListener.ip4(TCPListenAuth(config.env.root),
      Listener(this, config, registry(), port, tls), "127.0.0.1", port, 16))

  be ready(address: String) =>
    if stopped then return end
    addresses.push(address)
    let extra: USize = if socket is None then 0 else 1 end
    if addresses.size() == (tcp.size() + extra) then
      for url in addresses.values() do config.env.out.print("Listening on " + url) end
    end

  be failed() =>
    config.env.exitcode(1)
    shutdown()

  be _event_notify(event: AsioEventID, flags: U32, arg: U32) =>
    if AsioEvent.disposable(flags) then @pony_asio_event_destroy(event)
    else shutdown() end

  fun ref shutdown() =>
    if stopped then return end
    stopped = true
    if not interrupt.is_null() then @pony_asio_event_unsubscribe(interrupt) end
    if not terminate.is_null() then @pony_asio_event_unsubscribe(terminate) end
    for listener in tcp.values() do listener.dispose() end
    match socket
    | let local: UnixListener => local.shutdown()
    end
    for sessions in registries.values() do sessions.shutdown() end
