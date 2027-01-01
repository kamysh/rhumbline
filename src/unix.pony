use "collections"
use "lib:rhumbunix"
use @rh_listen[I32](path: Pointer[U8] tag, device: Pointer[U64], inode: Pointer[U64])
use @rh_unlink[None](path: Pointer[U8] tag, device: U64, inode: U64)
use @rh_accept[I32](fd: I32)
use @rh_io[ISize](fd: I32, data: Pointer[U8] tag, len: USize, writing: I32)
use @close[I32](fd: I32)
use @pony_asio_event_create[AsioEventID](owner: AsioEventNotify, fd: U32,
  flags: U32, nsec: U64, noisy: Bool)
use @pony_asio_event_unsubscribe[None](event: AsioEventID)
use @pony_asio_event_destroy[None](event: AsioEventID)

actor UnixListener is AsioEventNotify
  let server: Server
  let config: Config
  let sessions: Sessions
  let clients: SetIs[UnixConnection] = SetIs[UnixConnection]
  let fd: I32
  let device: U64
  let inode: U64
  var listener: AsioEventID = AsioEvent.none()
  var stopped: Bool = false

  new create(server': Server, config': Config, sessions': Sessions) =>
    server = server'
    config = config'
    sessions = sessions'
    var dev: U64 = 0
    var ino: U64 = 0
    fd = @rh_listen(config.socket_path.cstring(), addressof dev, addressof ino)
    device = dev
    inode = ino
    if fd < 0 then
      config.env.err.print("Cannot bind " + config.socket_path +
        ". Check for a live listener or a conflicting file in the private directory (0700).")
      server.failed()
      return
    end
    listener = @pony_asio_event_create(this, fd.u32(), AsioEvent.read(), 0, true)
    if listener.is_null() then
      server.failed()
    else
      server.ready("unix:" + config.socket_path)
    end

  be _event_notify(event: AsioEventID, flags: U32, arg: U32) =>
    if AsioEvent.disposable(flags) then
      @pony_asio_event_destroy(event)
    elseif not stopped then
      if AsioEvent.errored(flags) then
        server.failed()
      else
        accept_ready()
      end
    end

  fun ref accept_ready() =>
    while clients.size() < 16 do
      match @rh_accept(fd)
      | -1 => return
      | -2 => continue
      | let peer: I32 =>
        clients.set(UnixConnection(this, peer, config, sessions))
      end
    end

  be finished(conn: UnixConnection) =>
    clients.unset(conn)
    if not stopped then accept_ready() end

  be shutdown() =>
    if stopped or (fd < 0) then return end
    stopped = true
    if not listener.is_null() then @pony_asio_event_unsubscribe(listener) end
    @rh_unlink(config.socket_path.cstring(), device, inode)
    @close(fd)
    for client in clients.values() do client.stop() end

actor UnixConnection is (Connection & AsioEventNotify)
  let owner: UnixListener
  let fd: I32
  let event: AsioEventID
  let client: Client
  let pending: Array[U8] = Array[U8]
  var offset: USize = 0
  var draining: Bool = false
  var closed: Bool = false

  new create(owner': UnixListener, fd': I32, config: Config, sessions: Sessions) =>
    owner = owner'
    fd = fd'
    client = Client(config, sessions, UnixSocket)
    sessions.reading(this)
    event = @pony_asio_event_create(this, fd.u32(), AsioEvent.read_write(), 0, true)
    if event.is_null() then close() end

  be _event_notify(ev: AsioEventID, flags: U32, arg: U32) =>
    if AsioEvent.disposable(flags) then
      @pony_asio_event_destroy(ev)
    elseif AsioEvent.errored(flags) then
      close()
    else
      if AsioEvent.readable(flags) then read_ready() end
      if AsioEvent.writeable(flags) then flush() end
    end

  fun ref read_ready() =>
    while not closed do
      let data = recover iso Array[U8].init(0, 16384) end
      let count = @rh_io(fd, data.cpointer(), data.size(), 0)
      if count == 0 then return end
      if count < 0 then
        close()
        return
      end
      data.truncate(count.usize())
      client.receive(this, consume data)
    end

  be write(data: ByteSeq) =>
    if not (closed or draining) then
      pending.append(data)
      flush()
    end

  fun ref flush() =>
    if closed then return end
    while offset < pending.size() do
      let count = @rh_io(fd, pending.cpointer(offset), pending.size() - offset, 1)
      if count == 0 then return end
      if count < 0 then
        close()
        return
      end
      offset = offset + count.usize()
    end
    offset = 0
    pending.clear()
    if draining then close() end

  be dispose() =>
    draining = true
    flush()

  be stop() => close()

  fun ref close() =>
    if closed then return end
    closed = true
    if not event.is_null() then @pony_asio_event_unsubscribe(event) end
    @close(fd)
    client.disconnected(this)
    owner.finished(this)
