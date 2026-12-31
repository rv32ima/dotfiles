# rex-socket-proxy: bypass ai-sandbox's unix-socket restriction for rex!
# forwards loopback tcp port 3940 -> rex's unix socket, with an HTTP-aware guard
# in front so browsers/websites can't reach the unauthenticated rex server.
#
# NOTE ON AUTH: rex CLI currently has no way to send a custom auth header or
# token (no --header/config/env option), so requiring bearer auth here would
# break `rex -S 127.0.0.1:3940` / `REX_SERVER=http://127.0.0.1:3940` completely.
# until upstream rex gains auth support, we fail closed on browser CSRF and DNS
# rebinding instead: bind only 127.0.0.1, require an allowlisted Host header, and
# reject ANY request that carries an Origin header. WebSocket upgrades pass
# through after that check (rex uses websockets for events/control).

{
  config,
  pkgs,
  ...
}:

let
  user = config.system.primaryUser;
  home = config.users.users.${user}.home;
  proxyPort = 3940;
  logFile = "${home}/Library/Logs/rex-socket-proxy.log";
  proxyScript = pkgs.writeScript "rex-socket-proxy" ''
    #!${pkgs.python3}/bin/python3
    import asyncio
    import sys

    MAX_CONNECTIONS = 64
    MAX_HEADER_BYTES = 65536
    HEADER_TIMEOUT = 5.0


    async def send_error(writer, code, text):
        try:
            body = (text + "\n").encode()
            writer.write(
                (
                    "HTTP/1.1 "
                    + str(code)
                    + " "
                    + text
                    + "\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: "
                    + str(len(body))
                    + "\r\n\r\n"
                ).encode()
                + body
            )
            await writer.drain()
        except Exception:
            pass
        try:
            writer.close()
            await writer.wait_closed()
        except Exception:
            pass


    def parse_request_head(raw, allowed_hosts):
        # returns None when ok, or (code, message) when rejected
        if len(raw) > MAX_HEADER_BYTES:
            return 431, "Request Header Fields Too Large"
        try:
            text = raw.decode("latin-1")
        except Exception:
            return 400, "Bad Request"
        if "\x00" in text:
            return 400, "Bad Request"
        lines = text.split("\r\n")
        if not lines or not lines[0]:
            return 400, "Bad Request"
        parts = lines[0].split(" ")
        if len(parts) != 3 or not parts[2].startswith("HTTP/"):
            return 400, "Bad Request"
        headers = {}
        for line in lines[1:]:
            if not line:
                continue
            if ":" not in line:
                return 400, "Bad Request"
            name, value = line.split(":", 1)
            name = name.strip().lower()
            if not name:
                return 400, "Bad Request"
            headers.setdefault(name, []).append(value.strip())
        # browsers always attach Origin to cross-origin/CSRF requests; rex
        # never sends one, so any Origin is a browser/rebinding attempt
        if "origin" in headers:
            return 403, "Forbidden"
        hosts = headers.get("host", [])
        if len(hosts) != 1 or hosts[0].lower() not in allowed_hosts:
            return 403, "Forbidden"
        return None


    async def handle_client(reader, writer, sock_path, allowed_hosts):
        try:
            try:
                head = await asyncio.wait_for(
                    reader.readuntil(b"\r\n\r\n"), timeout=HEADER_TIMEOUT
                )
            except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError):
                await send_error(writer, 400, "Bad Request")
                return
            err = parse_request_head(head, allowed_hosts)
            if err is not None:
                print("deny " + str(err[0]) + " " + err[1], flush=True)
                await send_error(writer, err[0], err[1])
                return
            try:
                up_reader, up_writer = await asyncio.wait_for(
                    asyncio.open_unix_connection(sock_path, limit=65536), timeout=5.0
                )
            except (OSError, asyncio.TimeoutError):
                await send_error(writer, 502, "Bad Gateway")
                return
            up_writer.write(head)
            await up_writer.drain()

            async def pipe(src, dst):
                try:
                    while True:
                        data = await src.read(65536)
                        if not data:
                            try:
                                if dst.can_write_eof():
                                    dst.write_eof()
                            except Exception:
                                pass
                            return
                        dst.write(data)
                        await dst.drain()
                except Exception:
                    return

            t1 = asyncio.create_task(pipe(reader, up_writer))
            t2 = asyncio.create_task(pipe(up_reader, writer))
            done, pending = await asyncio.wait({t1, t2}, return_when=asyncio.FIRST_COMPLETED)
            for t in pending:
                t.cancel()
            await asyncio.gather(*pending, return_exceptions=True)
            for w in (up_writer, writer):
                try:
                    w.close()
                    await w.wait_closed()
                except Exception:
                    pass
        except Exception:
            try:
                writer.close()
            except Exception:
                pass


    async def main():
        if len(sys.argv) != 3:
            sys.exit("usage: rex-socket-proxy <unix-socket> <port>")
        sock_path = sys.argv[1]
        port = int(sys.argv[2])
        allowed_hosts = {
            "127.0.0.1:" + str(port),
            "localhost:" + str(port),
        }
        sem = asyncio.Semaphore(MAX_CONNECTIONS)

        async def on_client(reader, writer):
            if sem.locked():
                await send_error(writer, 503, "Service Unavailable")
                return
            async with sem:
                await handle_client(reader, writer, sock_path, allowed_hosts)

        server = await asyncio.start_server(
            on_client, "127.0.0.1", port, limit=MAX_HEADER_BYTES, backlog=MAX_CONNECTIONS
        )
        async with server:
            await server.serve_forever()


    if __name__ == "__main__":
        try:
            asyncio.run(main())
        except KeyboardInterrupt:
            pass
  '';
  startScript = pkgs.writeShellScript "start-rex-socket-proxy" ''
    set -euo pipefail

    # th space in "Application Support" is why this is quoted so carefully >,<
    REX_SOCK="$HOME/Library/Application Support/rex/server.sock"

    echo "proxying 127.0.0.1:${toString proxyPort} -> $REX_SOCK (host/origin guarded)"

    exec ${proxyScript} "$REX_SOCK" "${toString proxyPort}"
  '';
in
{
  launchd.user.agents.rex-socket-proxy = {
    serviceConfig = {
      ProgramArguments = [ "${startScript}" ];
      RunAtLoad = true;
      KeepAlive = true;
      StandardOutPath = logFile;
      StandardErrorPath = logFile;
    };
  };
}
