"""Compare decoded Agda decisions with the actual bridge and a local fake CLI."""
import http.client
import itertools
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time


def normal_forms(spec, expressions):
    path = json.dumps(str(spec.resolve()))
    commands = [f"Cmd_load {path} []"] + [
        "Cmd_compute_toplevel DefaultCompute " + json.dumps(e, ensure_ascii=False)
        for e in expressions
    ]
    result = subprocess.run(
        ["agda", "--no-libraries", "--interaction-json"], cwd=spec.parent,
        input="".join(f"IOTCM {path} None Indirect ({cmd})\n" for cmd in commands),
        text=True, capture_output=True, timeout=120,
    )
    values = []
    checked = False
    try:
        for line in result.stdout.splitlines():
            line = line.removeprefix("JSON> ").strip()
            if not line:
                continue
            event = json.loads(line)
            info = event.get("info", {})
            if info.get("kind") == "Error" or event.get("interactionPoints"):
                raise RuntimeError(event)
            if event.get("status", {}).get("checked"):
                checked = True
            if info.get("kind") == "NormalForm":
                values.append(info["expr"])
        if result.returncode or not checked or len(values) != len(expressions):
            raise RuntimeError("Incomplete Agda output")
    except Exception:
        print(result.stdout, result.stderr, file=sys.stderr)
        raise
    return values


def seq(items):
    return "(" + " ∷ ".join([*items, "[]"]) + ")"


def compare(spec, cases):
    expected = normal_forms(spec, [expr for expr, actual in cases])
    for (expr, actual), want in zip(cases, expected, strict=True):
        if want != str(actual):
            raise AssertionError(f"{expr}: expected {want}, observed {actual}")
    print(f"{len(cases)} executable observations agree with Agda")


def request(path, route, headers, body=b""):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(8)
        client.connect(str(path))
        head = route + " HTTP/1.1\r\n" + "".join(h + "\r\n" for h in headers) + "\r\n"
        client.sendall(head.encode() + body)
        with http.client.HTTPResponse(client) as response:
            response.begin()
            return response.status, response.read()


def exercise(path, cases):
    for route, tag, data in [
        ("POST /turn", "(just legacy)", b"x"),
        ("GET /v1/cache/stats", "(just stats)", b""),
        ("POST /v1/messages", "(just messages)", b""),
        ("GET /unknown", "nothing", b""),
    ]:
        for header, model in [
            ("Content-Length: 0", "size 0"),
            ("Content-Length: 4194305", "size 4194305"),
            ("Transfer-Encoding: chunked", "transfer"),
            ("Expect: unknown", "expect false"),
            ("Rhumbline-Session: bad", "session false"),
            ("Rhumbline-Conversation: " + "a" * 129, "chat 129"),
            ("Foo: " + "x" * 8192, "other"),
            ("X-Unused: z", "other"),
        ]:
            n = len(route) + len(header) + len(" HTTP/1.1\r\n\r\n\r\n")
            status, _ = request(path, route, [header], data)
            cases.append((f"http {n} {tag} unix {seq([model])} {len(data)}", status))

    for digit in "89ab":
        session = "12345678-1234-4000-" + digit + "000-123456789abc"
        status, _ = request(path, "POST /turn", [
            "Content-Length: 1", "Rhumbline-Session: " + session
        ], b"x")
        cases.append((f"choose (belongs socketOnly {int(digit, 16)}) 200 404", status))

    def post(payload, chat="test"):
        body = json.dumps(payload).encode()
        return request(path, "POST /v1/messages", [
            f"Content-Length: {len(body)}", f"Rhumbline-Conversation: {chat}"
        ], body)

    def message(role, content):
        return {"role": role, "content": content}

    def block(tag):
        if tag == "plain":
            return {"type": "text", "text": "question"}
        kind, i = tag.split()
        if kind == "invoke":
            return {"type": "tool_use", "id": i, "name": "f", "input": {}}
        return {"type": "tool_result", "tool_use_id": i, "content": "answer"}

    base = {"model": "sonnet", "max_tokens": 128}
    histories = [[], [("assistant", ["plain"])], [("user", ["invoke 1"])]]
    for calls, results in itertools.product(
        [[], ["invoke 1"], ["invoke 1", "invoke 1"], ["invoke 1", "invoke 2"]],
        [[], ["plain"], ["answer 1"], ["answer 2", "answer 1"], ["answer 1", "answer 1"]]
    ):
        histories.append([("assistant", calls), ("user", results)])
    for history in histories:
        turns = [message(role, [block(b) for b in bs]) for role, bs in history]
        term = seq([f"say {role} {seq(bs)}" for role, bs in history])
        status, _ = post(dict(base, messages=turns))
        cases.append((f"choose (valid {term}) 200 400", status))

    for name in ["a", "", "a.b", "-opt", "a_2-3", "x"*128, "y"*129]:
        for limit in [0, 1]:
            status, _ = post(dict(model=name, max_tokens=limit, messages=[message("user", "x")]))
            dash = str(name.startswith("-")).lower()
            chars = str("." not in name).lower()
            expr = f"validate (payload true {len(name)} {dash} {chars} {limit} 0 2 [] auto (say user (plain ∷ []) ∷ []))"
            cases.append((f"choose ({expr}) 200 400", status))

    for names in [[], ["lookup"], ["lookup", "lookup"]]:
        tools = [dict(name=name, input_schema={"type": "object"}) for name in names]
        ids = seq(["1" for _ in names])
        for choice, policy in [
            (dict(type="auto"), "auto"), (dict(type="none"), "disable"),
            (dict(type="any"), "any"), (dict(type="tool", name="lookup"), "(named 1)"),
            (dict(type="tool", name="absent"), "(named 2)"),
        ]:
            status, _ = post(dict(base, tools=tools, tool_choice=choice,
                                  messages=[message("user", "choice")]))
            cases.append((f"choose (options 128 0 2 {ids} {policy}) 200 400", status))

    # A live worker must deliver the client's reply to the original CLI
    # request. The CLI includes its PID and the observed result in its reply.
    question = message("user", "relay")
    tools = [dict(name="lookup", input_schema={"type": "object"})]
    status, body = post(dict(base, tools=tools, messages=[question]), "relay")
    call = json.loads(body)["content"]
    first_pid = call[0]["id"]
    answer = dict(type="tool_result", tool_use_id=first_pid, content="delivered")
    turns = [question, message("assistant", call), message("user", [answer])]
    status, body = post(dict(base, tools=tools, messages=turns), "relay")
    text = json.loads(body)["content"][0]["text"]
    cases.append(("choose (delivered (exchange true 7 1)) 1 0", int(text == first_pid + ":delivered")))

    for event, term in [
        ("valid", ["beginBlock 0 proseBlock", "closeBlock 0"]),
        ("wrongIndex", ["beginBlock 1 proseBlock", "closeBlock 0"]),
        ("early", []),
        ("wrongKind", ["beginBlock 0 proseBlock", "appendBlock 0 json", "closeBlock 0"]),
        ("missingStop", ["beginBlock 0 proseBlock"]),
    ]:
        status, _ = post(dict(base, messages=[message("user", event)]), "frames")
        inputs = seq(["beginMessage", *term, "finishMessage", "closeMessage"])
        cases.append((f"streamStatus (run waiting {inputs})", status))

    # Observe reuse through the process ID supplied by the fake CLI.
    first = message("user", "first")
    status, data = post(dict(base, messages=[first]), "pair")
    reply = json.loads(data)
    pid = reply["content"][0]["text"]
    history = [first, message("assistant", reply["content"]), message("user", "next")]
    for chat, model, sysmsg, limit, edited in [
        ("other", "sonnet", "", 128, False), ("pair", "opus", "", 128, False),
        ("pair", "sonnet", "different", 128, False), ("pair", "sonnet", "", 64, False),
        ("pair", "sonnet", "", 128, True), ("pair", "sonnet", "", 128, False),
    ]:
        turns = [message("user", "edited"), *history[1:]] if edited else history
        status, body = post(dict(model=model, system=sysmsg, max_tokens=limit, messages=turns), chat)
        same = json.loads(body)["content"][0]["text"] == pid
        candidate = f"key {int(chat != 'pair')} {int(model != 'sonnet')} {int(bool(sysmsg))} {limit} 0 {int(edited)}"
        cases.append((f"choose (matches (key 0 0 0 128 0 0) ({candidate})) 1 0", int(same)))

    for chat, count in [("frames", 1), ("pair", 6), ("other", 1)]:
        status, body = request(path, "GET /v1/cache/stats", ["Rhumbline-Conversation: " + chat])
        usage = json.loads(body)
        total = "emptyCounts"
        for _ in range(count):
            total = f"(combine {total} (sample 3 7 (just 6) 2 1))"
        for field, key in [("turns", "completed_messages"), ("written", "cache_creation_input_tokens"),
                           ("reads", "cache_read_input_tokens")]:
            cases.append((f"Counters.{field} {total}", usage[key]))
        cases.append((f"unclassified {total}", usage["cache_creation"]["unknown_ttl_input_tokens"]))


def fake():
    if "RHUMBLINE_TOKEN" in os.environ:
        raise RuntimeError("bridge exposed token")

    def emit(name, **attrs):
        print(json.dumps({"type": "stream_event", "event": dict(type=name, **attrs)}), flush=True)

    if "--input-format" not in sys.argv:
        sys.stdout.write(sys.stdin.read())
        return
    for line in sys.stdin:
        envelope = json.loads(line)
        if envelope["type"] == "control_request":
            continue
        if envelope["type"] == "control_response":
            response = envelope["response"]["response"]["mcp_response"]
            if response["id"] != 7:
                raise ValueError(response)
            value = "delivered"
            text = str(os.getpid()) + ":" + response["result"]["content"][0]["text"]
        else:
            value = envelope["message"]["content"]
            text = str(os.getpid())
        if value == "hold":
            Path(__file__).with_name("busy").touch()
            time.sleep(10)
        if value == "relay":
            params = {"_meta": {"claudecode/toolUseId": text}, "name": "lookup"}
            msg = {"id": 7, "method": "tools/call", "params": params}
            req = {"subtype": "mcp_message", "server_name": "rhumbline", "message": msg}
            print(json.dumps(dict(type="control_request", request_id="req", request=req)), flush=True)
        usage = dict(input_tokens=3, cache_read_input_tokens=7, cache_creation_input_tokens=6,
                     cache_creation=dict(ephemeral_5m_input_tokens=2, ephemeral_1h_input_tokens=1))
        emit("message_start", message=dict(role="assistant", usage=usage))
        if value == "relay":
            emit("content_block_start", index=0, content_block=dict(
                type="tool_use", id=text, name="mcp__rhumbline__lookup", input={}))
            emit("content_block_stop", index=0)
            emit("message_delta", delta=dict(stop_reason="tool_use"), usage={})
            emit("message_stop")
            continue
        if value != "early":
            emit("content_block_start", index=int(value == "wrongIndex"),
                 content_block=dict(type="text", text=text))
            if value == "wrongKind":
                emit("content_block_delta", index=0, delta=dict(type="input_json_delta", partial_json="{}"))
            if value != "missingStop":
                emit("content_block_stop", index=0)
        emit("message_delta", delta=dict(stop_reason="end_turn"), usage={})
        emit("message_stop")


def launch_cases(binary, cli, config, path, env, cases):
    for setting, expression in [
        *((f"max_workers = {n}", f"capacity {n}") for n in (0, 1, 256, 257)),
        *((f'timeouts.{name} = "{n}h"', f"timeout {phase} hours {n}")
          for name, phase in [("idle", "available"), ("request", "generating"),
                              ("tool", "toolResult"), ("read", "reading")]
          for n in (0, 24, 25)),
        ("http.port = 65536", "port 65536"),
        ('unix.path = "relative"', "filePath true false 8"),
        ('timeouts.invalid = 1', "badSetting"),
    ]:
        config.write_text(setting + "\n")
        with subprocess.Popen([binary, "--config", config, cli, "--socket", path], env=env) as server:
            try:
                for _ in range(400):
                    if path.is_socket() or server.poll() is not None:
                        break
                    time.sleep(.01)
                else:
                    raise TimeoutError(setting)
                if path.is_socket():
                    status, _ = request(path, "GET /v1/cache/stats", [])
                    if setting == "max_workers = 1":
                        busy_case(path, cases)
                    if status != 200:
                        raise AssertionError(setting)
            finally:
                if server.poll() is None:
                    server.terminate()
                server.wait(timeout=10)
            cases.append((f"choose (settingOK ({expression})) 0 2", server.returncode))
            if path.exists():
                raise RuntimeError("listener survived shutdown")


def busy_case(path, cases):
    payload = json.dumps(dict(model="sonnet", max_tokens=128, messages=[
        dict(role="user", content="hold")])).encode()
    header = f"POST /v1/messages HTTP/1.1\r\nContent-Length: {len(payload)}\r\n\r\n"
    with socket.socket(socket.AF_UNIX) as pending:
        pending.connect(str(path))
        pending.sendall(header.encode() + payload)
        for _ in range(300):
            if path.with_name("busy").exists():
                break
            time.sleep(.01)
        else:
            raise TimeoutError("worker did not start")
        status, _ = request(path, "POST /v1/messages", [f"Content-Length: {len(payload)}"], payload)
        cases.append(("allocationCode (allocate false 1 1 [] (key 0 0 0 128 0 0) false)", status))


def main(binary, spec):
    cases = []
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        path = root / "s"
        cli = root / "claude"
        cli.write_text("#!" + sys.executable + "\n" + Path(__file__).read_text())
        cli.chmod(0o700)
        config = root / "test.toml"

        env = dict(os.environ, HOME=directory, RHUMBLINE_TOKEN="test-only")
        env.pop("RHUMBLINE_IDLE_SECONDS", None)
        launch_cases(binary, cli, config, path, env, cases)
        config.write_text("max_workers = 32\n")
        with subprocess.Popen([binary, "--config", config, cli, "--socket", path], env=env) as server:
            try:
                for _ in range(300):
                    if path.is_socket():
                        break
                    if server.poll() is not None:
                        raise RuntimeError("startup failed")
                    time.sleep(.01)
                exercise(path, cases)
            finally:
                server.terminate()
                server.wait(timeout=10)
        if server.returncode or path.exists():
            raise RuntimeError("unclean shutdown")
    compare(Path(spec), cases)


if __name__ == "__main__":
    if sys.argv[1] == "-p":
        fake()
    else:
        main(*sys.argv[1:])
