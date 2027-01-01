{
  writers,
  inputs,
  cacert,
  e2fsprogs,
  openssh,
  socat,
  icm,
  defaultOpRef ? "op://Employee/luna-sandbox-sa/credential",
}:
let
  runner = inputs.self.nixosConfigurations.luna-sandbox.config.microvm.runner.vfkit;
in
writers.writePython3Bin "luna-vm"
  {
    doCheck = false;
  }
  ''
    import asyncio
    import fcntl
    import http.client
    import ipaddress
    import json
    import os
    import re
    import secrets
    import shlex
    import shutil
    import signal
    import socket
    import sqlite3
    import stat
    import subprocess
    import sys
    import tempfile
    import time

    CA_BUNDLE = "${cacert}/etc/ssl/certs/ca-bundle.crt"
    MKFS_EXT4 = "${e2fsprogs}/bin/mkfs.ext4"
    SSH = "${openssh}/bin/ssh"
    SSH_KEYGEN = "${openssh}/bin/ssh-keygen"
    SOCAT = "${socat}/bin/socat"
    DEFAULT_ICM = "${icm}/bin/icm"
    DEFAULT_OP_REF = "${defaultOpRef}"
    DEFAULT_METRICS_HOST = "vm.tail09d5b.ts.net"
    DEFAULT_COMPUTE_HOST = "luna-compute.tail09d5b.ts.net"
    DEFAULT_COMPUTE_PORT = 22
    DEFAULT_COMPUTE_OP_REF = "op://Employee/luna-compute-ssh/private key"
    MICROVM_RUN = "${runner}/bin/microvm-run"
    PROXY_GUEST_PORT = 18080
    REMOTE_OPENCODE_PORT = 4096
    REMOTE_PROXY_DEFAULT_ALLOW = {
        "api.anthropic.com": False,
        "api.typesafe.ai": False,
        "llm.tail09d5b.ts.net": True,
        "cache.nixos.org": False,
        "cache.t4t.net": True,
        "models.dev": False,
        "opencode.ai": False,
        "api.opencode.ai": False,
        "huggingface.co": False,
        "cas-bridge.xethub.hf.co": False,
        "cdn-lfs.hf.co": False,
        "cdn-lfs-us-1.hf.co": False,
    }

    # guest ends of th forwarded icm, metrics, nd compute sockets (dirs made 0700 luna by tmpfiles in luna-sandbox.nix)
    ICM_GUEST_SOCK = "/run/luna-icm/server.sock"
    ICM_GUEST_PROXY = "/run/current-system/sw/bin/luna-icm-mcp"
    METRICS_GUEST_SOCK = "/run/luna-metrics/vm.sock"
    COMPUTE_GUEST_SOCK = "/run/luna-compute/ssh.sock"
    VOICE_REMINDER_GUEST = "/run/current-system/sw/bin/luna-voice-reminder"
    VOICE_LINT_GUEST = "/run/current-system/sw/bin/luna-voice-lint"
    VOICE_AGY_GUEST = "/run/current-system/sw/bin/luna-voice-agy"
    # non-login ssh shells skip /etc/profile nd shellInit, so load host-staged env + /usr/bin (needed by agy _EXEBOX)
    ENV_PREFIX = '[ -r /run/luna-meta/env ] && . /run/luna-meta/env; export PATH="$PATH:/usr/bin:/bin"; '

    USAGE = """\
    Usage: luna-vm [command] [options] [-- agent-args...]

    Boot an isolated NixOS microVM (vfkit) with a persistent ext4 volume and
    mount the active repo/directory at /workspace inside the VM.

    Commands:
      up                         Boot the VM in the background (with icm + metrics bridges)
      down                       Stop a running background VM cleanly
      status                     Show running VM state, workspace, shares, and bridges

    Options:
      --herdr                    Attach to herdr inside the VM (auto-starts daemon if needed)
      --shell                    Drop into an interactive bash shell instead of claude
      --agy                      Launch antigravity-cli (agy) instead of claude
      --codex                    Launch codex instead of claude
      --opencode                 Launch opencode instead of claude
      --pi                       Launch pi (pi.dev) instead of claude
      --attach                   Attach an interactive shell (or -- cmd...) to a running luna-vm
      --workspace <dir>          Share <dir> as /workspace (default: jj/git root or $PWD)
      --share <dir>[:dest][:ro]  Share an extra folder at /workspaces/<name> or <dest>
                                 (repeatable; alias: --add-dir)
      --size <size>              Initial size for persist.img if creating it (default: 20G)
      --remote                   Stripped remote profile: no host shares/bridges, VM-local workspace copy,
                                 one-way memory snapshot, no NIC, egress only via host HTTPS proxy,
                                 runs opencode serve on loopback (use with --opencode or `up`)
      --fresh                    With --remote: replace existing remote workspace copy
      -h, --help                 Show this help"""

    RESERVED_MOUNT_EXACT = {
        "/",
        "/workspace",
        "/workspaces",
        "/persist",
        "/nix",
        "/run",
        "/etc",
        "/proc",
        "/sys",
        "/dev",
        "/home",
        "/home/luna",
        "/bin",
        "/usr",
        "/lib",
        "/var",
        "/root",
    }
    RESERVED_MOUNT_PREFIXES = (
        "/workspace/",
        "/persist/",
        "/nix/",
        "/run/luna-meta",
        "/run/luna-memory",
        "/run/luna-icm",
        "/run/luna-metrics",
        "/run/luna-compute",
        "/run/rosetta",
        "/proc/",
        "/sys/",
        "/dev/",
    )


    def parse_args(argv):
        mode = "claude"
        workdir = ""
        share_specs = []
        persist_size = "20G"
        extra_args = []
        supervise_spec = ""
        remote = False
        fresh = False
        i = 0

        if argv and argv[0] in ("up", "down", "status"):
            mode = argv[0]
            i = 1

        while i < len(argv):
            arg = argv[i]
            if arg == "--_supervise":
                if i + 1 >= len(argv):
                    sys.exit("luna-vm: --_supervise requires a spec path")
                mode = "_supervise"
                supervise_spec = argv[i + 1]
                i += 2
            elif arg == "--herdr":
                mode = "herdr"
                i += 1
            elif arg == "--shell":
                mode = "shell"
                i += 1
            elif arg == "--agy":
                mode = "agy"
                i += 1
            elif arg == "--codex":
                mode = "codex"
                i += 1
            elif arg == "--opencode":
                mode = "opencode"
                i += 1
            elif arg == "--pi":
                mode = "pi"
                i += 1
            elif arg == "--attach":
                mode = "attach"
                i += 1
            elif arg == "--workspace":
                if i + 1 >= len(argv):
                    sys.exit("luna-vm: --workspace requires an argument")
                workdir = argv[i + 1]
                i += 2
            elif arg.startswith("--workspace="):
                workdir = arg.split("=", 1)[1]
                i += 1
            elif arg in ("--share", "--add-dir"):
                if i + 1 >= len(argv):
                    sys.exit(f"luna-vm: {arg} requires an argument")
                share_specs.append(argv[i + 1])
                i += 2
            elif arg.startswith("--share="):
                share_specs.append(arg.split("=", 1)[1])
                i += 1
            elif arg.startswith("--add-dir="):
                share_specs.append(arg.split("=", 1)[1])
                i += 1
            elif arg == "--size":
                if i + 1 >= len(argv):
                    sys.exit("luna-vm: --size requires an argument")
                persist_size = argv[i + 1]
                i += 2
            elif arg.startswith("--size="):
                persist_size = arg.split("=", 1)[1]
                i += 1
            elif arg == "--remote":
                remote = True
                i += 1
            elif arg == "--fresh":
                fresh = True
                i += 1
            elif arg in ("-h", "--help"):
                print(USAGE)
                sys.exit(0)
            elif arg == "--":
                extra_args.extend(argv[i + 1:])
                break
            else:
                extra_args.append(arg)
                i += 1
        return mode, workdir, share_specs, persist_size, extra_args, supervise_spec, remote, fresh


    def parse_size(spec):
        units = {"K": 1024, "M": 1024**2, "G": 1024**3, "T": 1024**4}
        if spec and spec[-1].upper() in units:
            return int(spec[:-1]) * units[spec[-1].upper()]
        return int(spec)


    def detect_workdir(workdir):
        if not workdir:
            for cmd in (["jj", "root"], ["git", "rev-parse", "--show-toplevel"]):
                try:
                    res = subprocess.run(
                        cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=True
                    )
                    out = res.stdout.strip()
                    if out:
                        workdir = out
                        break
                except (FileNotFoundError, subprocess.CalledProcessError):
                    pass
            if not workdir:
                workdir = os.getcwd()
        resolved = os.path.realpath(os.path.expanduser(workdir))
        if not os.path.isdir(resolved):
            sys.exit(f"luna-vm: workspace directory does not exist: {workdir}")
        return resolved


    def parse_share_spec(spec):
        if not spec:
            sys.exit("luna-vm: --share requires a non-empty directory path")

        read_only = False
        dest_part = None
        if os.path.isdir(os.path.expanduser(spec)):
            path_part = spec
        else:
            rest = spec
            if rest.endswith(":ro"):
                read_only = True
                rest = rest[:-3]
            elif rest.endswith(":rw"):
                rest = rest[:-3]

            if not rest:
                sys.exit(f"luna-vm: --share requires a directory path (got {spec!r})")

            if os.path.isdir(os.path.expanduser(rest)):
                path_part = rest
            elif ":" in rest:
                path_part, dest_part = rest.rsplit(":", 1)
            else:
                path_part = rest

        if not path_part:
            sys.exit(f"luna-vm: --share requires a directory path (got {spec!r})")

        host_path = os.path.realpath(os.path.expanduser(path_part))
        if not os.path.isdir(host_path):
            sys.exit(f"luna-vm: shared directory does not exist (or is not a directory): {path_part}")
        if "," in host_path:
            sys.exit(f"luna-vm: shared directory path cannot contain commas (vfkit limitation): {host_path}")

        if dest_part is None:
            name = os.path.basename(host_path)
            if not name:
                sys.exit(f"luna-vm: cannot derive mount name for {host_path}; specify <dir>:<name>")
            mount_point = f"/workspaces/{name}"
        elif dest_part.startswith("/"):
            mount_point = os.path.normpath(dest_part)
        else:
            if "/" in dest_part or dest_part in ("", ".", ".."):
                sys.exit(
                    f"luna-vm: invalid share destination {dest_part!r}; "
                    "use a plain name (mounted at /workspaces/<name>) or an absolute path"
                )
            mount_point = f"/workspaces/{dest_part}"

        if mount_point in RESERVED_MOUNT_EXACT or mount_point.startswith(RESERVED_MOUNT_PREFIXES):
            sys.exit(f"luna-vm: cannot mount extra share at reserved guest path: {mount_point}")

        return {
            "hostPath": host_path,
            "mountPoint": mount_point,
            "readOnly": read_only,
        }


    def resolve_shares(share_specs):
        shares = []
        by_mount = {}
        for index, spec in enumerate(share_specs):
            share = parse_share_spec(spec)
            mount_point = share["mountPoint"]
            if mount_point in by_mount:
                sys.exit(
                    f"luna-vm: duplicate mount point {mount_point} "
                    f"(from {by_mount[mount_point]} and {share['hostPath']}); "
                    "pass <dir>:<name> to disambiguate"
                )
            for existing_mp in by_mount:
                if mount_point.startswith(existing_mp + "/") or existing_mp.startswith(mount_point + "/"):
                    sys.exit(
                        f"luna-vm: nested share mount points are not allowed: "
                        f"{existing_mp} and {mount_point}"
                    )
            by_mount[mount_point] = share["hostPath"]
            share["tag"] = f"extra{index}"
            shares.append(share)
        return shares


    def quote_in_bash_c(arg):
        """Quote a single argument for placement inside microvm-run's outer single-quoted `bash -c '...'`."""
        return shlex.quote(arg).replace("'", "'\\'" + "'")


    def detect_vcs_identity(cwd):
        """Ask host jj (falling back to git) for user.name and user.email in cwd."""
        for cmd_name, cmd_email in (
            (["jj", "config", "get", "user.name"], ["jj", "config", "get", "user.email"]),
            (["git", "config", "--get", "user.name"], ["git", "config", "--get", "user.email"]),
        ):
            try:
                name = subprocess.check_output(
                    cmd_name, cwd=cwd, stderr=subprocess.DEVNULL, text=True
                ).strip()
                email = subprocess.check_output(
                    cmd_email, cwd=cwd, stderr=subprocess.DEVNULL, text=True
                ).strip()
                if name and email:
                    return name, email
            except (FileNotFoundError, subprocess.CalledProcessError):
                continue
        return None, None


    def stage_vcs_config(meta_dir, workdir, extra_shares, neutral=False):
        home = os.path.expanduser("~")
        if neutral:
            primary_name, primary_email = "luna", "362112044+luna-t4t[bot]@users.noreply.github.com"
        else:
            primary_name, primary_email = detect_vcs_identity(workdir)
            if not (primary_name and primary_email):
                primary_name, primary_email = detect_vcs_identity(home)
            if not (primary_name and primary_email):
                primary_name, primary_email = "luna", "362112044+luna-t4t[bot]@users.noreply.github.com"

        for label, value in (("user.name", primary_name), ("user.email", primary_email)):
            if any(ch in value for ch in ("\r", "\n", "\0")):
                sys.exit(f"luna-vm: refusing unsupported control characters in VCS identity {label}: {value!r}")

        with open(os.path.join(meta_dir, "gitconfig"), "w", encoding="utf-8") as f:
            f.write("[user]\n")
            f.write(f"\tname = {primary_name}\n")
            f.write(f"\temail = {primary_email}\n")

        jj_lines = [
            "[user]",
            f"name = {json.dumps(primary_name)}",
            f"email = {json.dumps(primary_email)}",
        ]
        for share in extra_shares:
            s_name, s_email = detect_vcs_identity(share["hostPath"])
            if s_name and s_email and (s_name, s_email) != (primary_name, primary_email):
                jj_lines.extend([
                    "",
                    "[[--scope]]",
                    f"--when.repositories = [{json.dumps(share['mountPoint'])}]",
                    "[--scope.user]",
                    f"name = {json.dumps(s_name)}",
                    f"email = {json.dumps(s_email)}",
                ])
        jj_lines.append("")
        with open(os.path.join(meta_dir, "jj-config.toml"), "w", encoding="utf-8") as f:
            f.write("\n".join(jj_lines))


    def stage_meta(meta_dir, workdir, extra_shares):
        home = os.path.expanduser("~")
        claude_md = os.path.join(home, ".claude", "CLAUDE.md")
        if os.path.isfile(claude_md):
            os.makedirs(os.path.join(meta_dir, "claude"), exist_ok=True)
            shutil.copyfile(claude_md, os.path.join(meta_dir, "claude", "CLAUDE.md"))

        gemini_md = os.path.join(home, ".gemini", "GEMINI.md")
        if os.path.isfile(gemini_md):
            os.makedirs(os.path.join(meta_dir, "gemini"), exist_ok=True)
            shutil.copyfile(gemini_md, os.path.join(meta_dir, "gemini", "GEMINI.md"))

        gemini_cfg = os.path.join(home, ".gemini", "config")
        if os.path.isdir(gemini_cfg):
            shutil.copytree(gemini_cfg, os.path.join(meta_dir, "gemini-config"), symlinks=False)

        title_sh = os.path.join(home, ".gemini", "antigravity-cli", "title.sh")
        if os.path.isfile(title_sh):
            shutil.copyfile(title_sh, os.path.join(meta_dir, "gemini-title.sh"))

        xdg_cfg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(home, ".config")
        halogen_key = os.path.join(xdg_cfg, "halogen", "api-key")
        if os.path.isfile(halogen_key):
            dst = os.path.join(meta_dir, "halogen-api-key")
            shutil.copyfile(halogen_key, dst)
            os.chmod(dst, 0o600)

        stage_compute_key(meta_dir, xdg_cfg)

        trusted_workspaces = ["/workspace", *(s["mountPoint"] for s in extra_shares)]
        settings_json = os.path.join(home, ".gemini", "antigravity-cli", "settings.json")
        if os.path.isfile(settings_json):
            with open(settings_json, "r", encoding="utf-8") as f:
                data = f.read().replace(home, "/home/luna")
            with open(os.path.join(meta_dir, "gemini-settings.json"), "w", encoding="utf-8") as f:
                f.write(data)
            with open(os.path.join(meta_dir, "merge-settings.jq"), "w", encoding="utf-8") as f:
                f.write(
                    "($host[0] * $cur)\n"
                    "| .title = ($host[0].title // $cur.title)\n"
                    "| .enableTerminalSandbox = false\n"
                    f"| .trustedWorkspaces = (((.trustedWorkspaces // []) + {json.dumps(trusted_workspaces)}) | unique)\n"
                )

        if extra_shares:
            with open(os.path.join(meta_dir, "extra-shares.json"), "w", encoding="utf-8") as f:
                json.dump(extra_shares, f, indent=2)
            lines = [
                f"extra host folders mounted live in this session (primary `/workspace` is `{workdir}`):",
                *(
                    f"- `{s['mountPoint']}` (from `{s['hostPath']}`, {'ro' if s['readOnly'] else 'rw'})"
                    for s in extra_shares
                ),
                "",
            ]
            with open(os.path.join(meta_dir, "extra-shares-context.md"), "w", encoding="utf-8") as f:
                f.write("\n".join(lines))

        stage_vcs_config(meta_dir, workdir, extra_shares)


    def remote_proxy_allowlist():
        allow = dict(REMOTE_PROXY_DEFAULT_ALLOW)
        extra = os.environ.get("LUNA_VM_REMOTE_ALLOW", "")
        for host in extra.split(","):
            host = host.strip().lower().rstrip(".")
            if host:
                allow[host] = allow.get(host, False)
        return allow


    def find_free_port():
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()
        return port


    def is_blocked_proxy_ip(ip, allow_private):
        if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
            ip = ip.ipv4_mapped
        if (
            ip.is_loopback
            or ip.is_link_local
            or ip.is_multicast
            or ip.is_unspecified
            or ip.is_reserved
        ):
            return True
        if isinstance(ip, ipaddress.IPv4Address):
            if ip in ipaddress.ip_network("0.0.0.0/8"):
                return True
            if allow_private and ip in ipaddress.ip_network("100.64.0.0/10"):
                return False
        if isinstance(ip, ipaddress.IPv6Address) and allow_private:
            if ip in ipaddress.ip_network("fd7a:115c:a1e0::/48"):
                return False
        return not ip.is_global


    def proxy_log(log_path, line):
        try:
            with open(log_path, "a", encoding="utf-8") as f:
                f.write(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {line}\n")
        except OSError:
            pass


    async def handle_proxy_client(reader, writer, allow, log_path):
        async def send_error(code, text):
            try:
                writer.write(f"HTTP/1.1 {code} {text}\r\nConnection: close\r\n\r\n".encode())
                await writer.drain()
            except Exception:
                pass
            try:
                writer.close()
                await writer.wait_closed()
            except Exception:
                pass

        try:
            header = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=10)
            first = header.decode("latin-1").split("\r\n", 1)[0]
            if "\r" in first or "\n" in first:
                raise ValueError("bad request line")
            method, target, _version = first.split(" ", 2)
        except Exception:
            await send_error(400, "Bad Request")
            return
        if method != "CONNECT":
            proxy_log(log_path, f"DENY method={method!r} target={target!r}")
            await send_error(405, "Method Not Allowed")
            return
        host = ""
        sep = ""
        port_s = ""
        if target.startswith("["):
            host, sep, rest = target[1:].partition("]")
            if rest.startswith(":"):
                port_s = rest[1:]
        else:
            host, sep, port_s = target.rpartition(":")
        host = host.lower().rstrip(".")
        if not sep or not host or port_s != "443":
            proxy_log(log_path, f"DENY target={target!r}")
            await send_error(403, "Forbidden")
            return
        try:
            ipaddress.ip_address(host)
            is_ip_literal = True
        except ValueError:
            is_ip_literal = False
        if is_ip_literal or host not in allow:
            proxy_log(log_path, f"DENY host={host!r} port={port_s!r}")
            await send_error(403, "Forbidden")
            return
        allow_private = bool(allow.get(host))
        loop = asyncio.get_running_loop()
        try:
            infos = await asyncio.wait_for(
                loop.getaddrinfo(host, 443, type=socket.SOCK_STREAM), timeout=10
            )
        except Exception as exc:
            proxy_log(log_path, f"DENY host={host!r} resolve-failed {exc}")
            await send_error(502, "Bad Gateway")
            return
        candidates = []
        for _family, _socktype, _proto, _canon, sockaddr in infos:
            try:
                ip = ipaddress.ip_address(sockaddr[0].split("%", 1)[0])
            except ValueError:
                continue
            if is_blocked_proxy_ip(ip, allow_private):
                proxy_log(log_path, f"DENY host={host!r} blocked-ip={ip}")
                await send_error(403, "Forbidden")
                return
            candidates.append(sockaddr)
        if not candidates:
            proxy_log(log_path, f"DENY host={host!r} no-addrs")
            await send_error(502, "Bad Gateway")
            return
        target_reader = None
        target_writer = None
        connect_deadline = loop.time() + 10
        for sockaddr in candidates:
            remaining = connect_deadline - loop.time()
            if remaining <= 0:
                break
            try:
                target_reader, target_writer = await asyncio.wait_for(
                    asyncio.open_connection(sockaddr[0], 443), timeout=remaining
                )
                break
            except Exception:
                continue
        if target_writer is None:
            proxy_log(log_path, f"DENY host={host!r} connect-failed")
            await send_error(502, "Bad Gateway")
            return
        try:
            writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            await writer.drain()
        except Exception:
            target_writer.close()
            try:
                writer.close()
            except Exception:
                pass
            return
        proxy_log(log_path, f"ALLOW host={host!r} port={port_s!r}")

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
                        return True
                    dst.write(data)
                    await dst.drain()
            except Exception:
                return False

        t1 = asyncio.create_task(pipe(reader, target_writer))
        t2 = asyncio.create_task(pipe(target_reader, writer))
        pending = {t1, t2}
        try:
            while pending:
                done, pending = await asyncio.wait(pending, return_when=asyncio.FIRST_COMPLETED)
                failed = False
                for t in done:
                    if t.cancelled() or t.exception() is not None or t.result() is False:
                        failed = True
                if failed:
                    for t in pending:
                        t.cancel()
                    await asyncio.gather(*pending, return_exceptions=True)
                    break
        finally:
            for t in (t1, t2):
                if not t.done():
                    t.cancel()
            for w in (target_writer, writer):
                try:
                    w.close()
                    await w.wait_closed()
                except Exception:
                    pass


    def run_proxy(port, allow_file, log_path, ready_file=""):
        with open(allow_file, "r", encoding="utf-8") as f:
            allow = json.load(f)
        sem = asyncio.Semaphore(64)

        async def main_loop():
            async def handle(r, w):
                async with sem:
                    await handle_proxy_client(r, w, allow, log_path)

            server = await asyncio.start_server(handle, "127.0.0.1", port, limit=65536)
            if ready_file:
                actual_port = server.sockets[0].getsockname()[1]
                tmp = ready_file + ".tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    f.write(str(actual_port) + "\n")
                os.replace(tmp, ready_file)
            async with server:
                await server.serve_forever()

        try:
            asyncio.run(main_loop())
        except KeyboardInterrupt:
            pass


    def get_remote_opencode_password(state_dir):
        os.makedirs(state_dir, exist_ok=True)
        pw_file = os.path.join(state_dir, "remote-opencode-password")
        pw = os.environ.get("LUNA_VM_OPENCODE_PASSWORD", "").strip()
        if not pw:
            if os.path.isfile(pw_file):
                try:
                    with open(pw_file, "r", encoding="utf-8") as f:
                        pw = f.read().strip()
                except OSError:
                    pw = ""
            if not pw:
                pw = secrets.token_urlsafe(32)
        fd = os.open(pw_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, (pw + "\n").encode())
        finally:
            os.close(fd)
        os.chmod(pw_file, 0o600)
        return pw, pw_file


    def stage_remote_meta(meta_dir, workdir, password):
        home = os.path.expanduser("~")
        os.makedirs(meta_dir, exist_ok=True)
        open(os.path.join(meta_dir, "remote-mode"), "w", encoding="utf-8").close()

        claude_md = os.path.join(home, ".claude", "CLAUDE.md")
        if os.path.isfile(claude_md):
            os.makedirs(os.path.join(meta_dir, "claude"), exist_ok=True)
            shutil.copyfile(claude_md, os.path.join(meta_dir, "claude", "CLAUDE.md"))

        proxy_url = f"http://127.0.0.1:{PROXY_GUEST_PORT}"
        env_lines = [
            f"export HTTP_PROXY={proxy_url}",
            f"export http_proxy={proxy_url}",
            f"export HTTPS_PROXY={proxy_url}",
            f"export https_proxy={proxy_url}",
            "export NO_PROXY=127.0.0.1,localhost,::1",
            "export no_proxy=127.0.0.1,localhost,::1",
            "export OPENCODE_DISABLE_AUTOUPDATE=1",
            "export GIT_TERMINAL_PROMPT=0",
        ]
        for var in (
            "ANTHROPIC_API_KEY",
            "ANTHROPIC_MODEL",
            "ANTHROPIC_SMALL_FAST_MODEL",
            "ANTHROPIC_DEFAULT_OPUS_MODEL",
            "ANTHROPIC_DEFAULT_SONNET_MODEL",
            "ANTHROPIC_DEFAULT_HAIKU_MODEL",
        ):
            val = os.environ.get(var, "")
            if val:
                env_lines.append(f"export {var}={shlex.quote(val)}")
        env_path = os.path.join(meta_dir, "env")
        with open(env_path, "w", encoding="utf-8") as f:
            f.write("\n".join(env_lines) + "\n")
        os.chmod(env_path, 0o600)

        serve_env_path = os.path.join(meta_dir, "opencode-serve.env")
        with open(serve_env_path, "w", encoding="utf-8") as f:
            f.write(f"export OPENCODE_PASSWORD={shlex.quote(password)}\n")
            f.write(f"export OPENCODE_SERVER_PASSWORD={shlex.quote(password)}\n")
        os.chmod(serve_env_path, 0o600)

        with open(os.path.join(meta_dir, "remote-context.md"), "w", encoding="utf-8") as f:
            f.write(
                "\n# luna-sandbox remote profile note\n\n"
                "you're in stripped `--remote` mode inside th terrarium.\n\n"
                f"- `/workspace` is a VM-local copy of a snapshot of ellie's `{workdir}`; edits here do NOT land on her mac nd don't auto-export back.\n"
                "- there is no host virtiofs share of th real workspace, no `/run/luna-memory` mount, no host icm socket/bridge, no metrics bridge, no rex/rex-inbox, nd no NIC.\n"
                "- icm nd project memories r one-way snapshots from th host at boot. recall works, writes stay local nd r never merged back.\n"
                "- outbound network only goes through th host filtering HTTPS proxy (loopback tunnel). arbitrary internet/tailnet/LAN hosts won't work, nd denied hosts r logged host-side.\n"
                "- opencode runs as a password-protected loopback server; normal guardrails/asks apply, no --auto.\n"
                "- luna has no general sudo in remote mode (only exact poweroff).\n"
            )

        xdg_cfg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(home, ".config")
        halogen_key = os.path.join(xdg_cfg, "halogen", "api-key")
        if os.path.isfile(halogen_key):
            dst = os.path.join(meta_dir, "halogen-api-key")
            shutil.copyfile(halogen_key, dst)
            os.chmod(dst, 0o600)

        xdg_data = os.environ.get("XDG_DATA_HOME") or os.path.join(home, ".local", "share")
        host_auth = os.path.join(xdg_data, "opencode", "auth.json")
        if not os.path.isfile(host_auth):
            host_auth = os.path.join(home, "Library", "Application Support", "opencode", "auth.json")
        if os.path.isfile(host_auth):
            try:
                with open(host_auth, "r", encoding="utf-8") as f:
                    auth = json.load(f)
                if isinstance(auth, dict):
                    allowed = {
                        k: v for k, v in auth.items() if k in ("anthropic", "opencode", "typesafe")
                    }
                    if allowed:
                        dst = os.path.join(meta_dir, "opencode-auth.json")
                        with open(dst, "w", encoding="utf-8") as f:
                            json.dump(allowed, f)
                        os.chmod(dst, 0o600)
            except (OSError, ValueError) as exc:
                print(f"luna-vm: warning: could not read host opencode auth: {exc}", file=sys.stderr)

        stage_vcs_config(meta_dir, workdir, [], neutral=True)

        icm_src = os.environ.get("LUNA_VM_ICM_DB", "").strip()
        if not icm_src:
            for cand in (
                os.path.join(home, "Library", "Application Support", "dev.icm.icm", "memories.db"),
                os.path.join(home, ".local", "share", "icm", "memories.db"),
            ):
                if os.path.isfile(cand):
                    icm_src = cand
                    break
        if icm_src and os.path.isfile(icm_src):
            try:
                icm_dir = os.path.join(meta_dir, "icm")
                os.makedirs(icm_dir, exist_ok=True)
                dst = os.path.join(icm_dir, "memories.db")
                src_conn = sqlite3.connect(icm_src, timeout=10)
                try:
                    dst_conn = sqlite3.connect(dst)
                    try:
                        src_conn.backup(dst_conn)
                    finally:
                        dst_conn.close()
                finally:
                    src_conn.close()
                os.chmod(dst, 0o600)
            except sqlite3.Error as exc:
                print(f"luna-vm: warning: icm snapshot failed ({icm_src}): {exc}", file=sys.stderr)
        else:
            print("luna-vm: warning: host icm db not found, starting without memory snapshot", file=sys.stderr)

        project_slug = workdir.replace("/", "-")
        mem_dir = os.path.join(home, ".claude", "projects", project_slug, "memory")
        if os.path.isdir(mem_dir):
            shutil.copytree(
                mem_dir,
                os.path.join(meta_dir, "memory-snapshot"),
                symlinks=True,
                ignore_dangling_symlinks=True,
            )


    SYNC_CMD = r"""
      [ -r /run/luna-meta/env ] && . /run/luna-meta/env
      mkdir -p ~/.claude ~/.gemini ~/.gemini/config ~/.codex ~/.pi/agent/extensions ~/.config/opencode/plugins
      if [ -f /run/luna-meta/claude/CLAUDE.md ]; then
        cp -f /run/luna-meta/claude/CLAUDE.md ~/.claude/CLAUDE.md
      else
        : > ~/.claude/CLAUDE.md
      fi
      if [ -r /etc/luna-sandbox-context.md ]; then
        printf "\n" >> ~/.claude/CLAUDE.md
        cat /etc/luna-sandbox-context.md >> ~/.claude/CLAUDE.md
      fi
      if [ -r /run/luna-meta/extra-shares-context.md ]; then
        printf "\n" >> ~/.claude/CLAUDE.md
        cat /run/luna-meta/extra-shares-context.md >> ~/.claude/CLAUDE.md
      fi
      # same brain 4 codex: ~/.codex/AGENTS.md is its global instructions. project_doc_max_bytes
      # only caps project AGENTS.md files, so th whole thing loads (codex just warns abt th size)
      cp -f ~/.claude/CLAUDE.md ~/.codex/AGENTS.md
      # same brain 4 pi: ~/.pi/agent/AGENTS.md is its global context file
      cp -f ~/.claude/CLAUDE.md ~/.pi/agent/AGENTS.md
      # same brain 4 opencode: ~/.config/opencode/AGENTS.md is its global context file
      cp -f ~/.claude/CLAUDE.md ~/.config/opencode/AGENTS.md
      pi_subagents=/etc/luna-sandbox/pi-packages/pi-subagents
      if [ -d "$pi_subagents" ]; then
        pi_settings="$HOME/.pi/agent/settings.json"
        existing=$(cat "$pi_settings" 2>/dev/null || echo "{}")
        if printf '%s\n' "$existing" | jq -e --arg pkg "$pi_subagents" '
          type == "object" and
          ((.packages // []) | map(if type == "object" then .source else . end) | index($pkg) == null)
        ' >/dev/null 2>&1; then
          printf '%s\n' "$existing" | jq --arg pkg "$pi_subagents" \
            '.packages = ((.packages // []) + [$pkg])' > "$pi_settings.tmp" &&
            mv -f "$pi_settings.tmp" "$pi_settings"
        fi
      fi
      if [ -d /run/luna-memory ] && ! grep -qs luna-memory ~/.codex/config.toml; then
        {
          printf "%s\n" "# luna-vm: let codex save memories" \
            "sandbox_workspace_write.writable_roots = [\"/run/luna-memory\"]" ""
          cat ~/.codex/config.toml 2>/dev/null || true
        } > ~/.codex/config.toml.new
        mv -f ~/.codex/config.toml.new ~/.codex/config.toml
      fi
      if [ -d /run/luna-memory ]; then
        mkdir -p ~/.claude/projects/-workspace
        if [ -d ~/.claude/projects/-workspace/memory ] && [ ! -L ~/.claude/projects/-workspace/memory ]; then
          rm -rf ~/.claude/projects/-workspace/memory
        fi
        ln -sfn /run/luna-memory ~/.claude/projects/-workspace/memory
      fi
      : > ~/.gemini/GEMINI.md
      if [ -r /etc/luna-sandbox-context.md ]; then
        cat /etc/luna-sandbox-context.md >> ~/.gemini/GEMINI.md
        printf "\n" >> ~/.gemini/GEMINI.md
      fi
      if [ -r /run/luna-meta/extra-shares-context.md ]; then
        cat /run/luna-meta/extra-shares-context.md >> ~/.gemini/GEMINI.md
        printf "\n" >> ~/.gemini/GEMINI.md
      fi
      if [ -f /run/luna-meta/gemini/GEMINI.md ]; then
        cat /run/luna-meta/gemini/GEMINI.md >> ~/.gemini/GEMINI.md
      fi
      if [ -d /run/luna-meta/gemini-config ]; then
        cp -rf /run/luna-meta/gemini-config/. ~/.gemini/config/
      fi
      if [ -f /run/luna-meta/gemini-title.sh ]; then
        mkdir -p ~/.gemini/antigravity-cli
        cp -f /run/luna-meta/gemini-title.sh ~/.gemini/antigravity-cli/title.sh
        chmod +x ~/.gemini/antigravity-cli/title.sh
      fi
      if [ -f /run/luna-meta/gemini-settings.json ]; then
        mkdir -p ~/.gemini/antigravity-cli
        existing=$(cat ~/.gemini/antigravity-cli/settings.json 2>/dev/null || echo "{}")
        jq -n --argjson cur "$existing" --slurpfile host /run/luna-meta/gemini-settings.json \
          -f /run/luna-meta/merge-settings.jq > ~/.gemini/antigravity-cli/settings.json.tmp
        mv ~/.gemini/antigravity-cli/settings.json.tmp ~/.gemini/antigravity-cli/settings.json
      fi
      # wire guest agents 2 th host-forwarded icm stdio bridge (replaces any copied macos store path)
      icm_proxy=""" + shlex.quote(ICM_GUEST_PROXY) + r"""
      if [ -x "$icm_proxy" ]; then
        claude_json="$HOME/.claude.json"
        existing=$(cat "$claude_json" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq --arg cmd "$icm_proxy" \
          '.mcpServers = ((.mcpServers // {}) + { icm: { type: "stdio", command: $cmd, args: [] } })' \
          > "$claude_json.tmp" && mv -f "$claude_json.tmp" "$claude_json"

        agy_mcp="$HOME/.gemini/config/mcp_config.json"
        existing=$(cat "$agy_mcp" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq --arg cmd "$icm_proxy" \
          '.mcpServers = ((.mcpServers // {}) + { icm: { command: $cmd, args: [], disabled: false } })' \
          > "$agy_mcp.tmp" && mv -f "$agy_mcp.tmp" "$agy_mcp"

        python3 -c 'import os, sys, tomlkit; p, c = sys.argv[1:3]; d = tomlkit.parse(open(p, encoding="utf-8").read()) if os.path.exists(p) else tomlkit.document(); s = d.setdefault("mcp_servers", tomlkit.table(is_super_table=True)); e = tomlkit.table(); e["command"] = c; e["args"] = []; s["icm"] = e; open(p + ".tmp", "w", encoding="utf-8").write(tomlkit.dumps(d)); os.replace(p + ".tmp", p)' "$HOME/.codex/config.toml" "$icm_proxy"

        oc_json="$HOME/.config/opencode/opencode.json"
        existing=$(cat "$oc_json" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq --arg cmd "$icm_proxy" \
          '.mcp = ((.mcp // {}) | .servers = ((.servers // {}) + { icm: { type: "local", protocol: "legacy", command: [$cmd] } }))' \
          > "$oc_json.tmp" && mv -f "$oc_json.tmp" "$oc_json"
      fi
      # wire host-staged halogen api key nd opencode halogen provider wen available
      if [ -r /run/luna-meta/halogen-api-key ]; then
        install -Dm600 /run/luna-meta/halogen-api-key "$HOME/.config/halogen/api-key"
        oc_json="$HOME/.config/opencode/opencode.json"
        existing=$(cat "$oc_json" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq '
          .providers = ((.providers // {}) + {
            halogen: {
              name: "Halogen",
              package: "@ai-sdk/openai-compatible",
              settings: {
                baseURL: "https://llm.tail09d5b.ts.net/v1",
                apiKey: "{file:~/.config/halogen/api-key}"
              },
              models: {
                "qwen3.8-flash-next": {
                  name: "Qwen 3.8 Flash Next (Halogen)",
                  limit: { context: 262144, output: 16384 },
                  capabilities: {
                    tools: true,
                    input: ["text", "image"],
                    output: ["text"],
                    reasoning: { supported: true }
                  }
                }
              }
            }
          })' > "$oc_json.tmp" && mv -f "$oc_json.tmp" "$oc_json"
      fi
      # clean up stale rex-inbox runtime artifacts left over from older boots
      rm -rf ~/.claude/skills/rex-inbox ~/.codex/skills/rex-inbox ~/.gemini/config/skills/rex-inbox ~/.config/opencode/skills/rex-inbox
      for _hfile in ~/.codex/hooks.json ~/.claude/settings.json; do
        [ -s "$_hfile" ] || continue
        if jq '
          if .hooks then
            .hooks = (.hooks
              | with_entries(.value = ((.value // []) | map(select(((.hooks // []) | any((.command // "") | test("rex-inbox|rex __internal"))) | not))))
              | with_entries(select(.value | length > 0)))
          else . end
        ' "$_hfile" > "$_hfile.tmp" 2>/dev/null; then
          mv -f "$_hfile.tmp" "$_hfile"
        else
          rm -f "$_hfile.tmp"
        fi
      done
      # install herdr integrations idempotently (after copying gemini-config nd codex hooks so nothing gets clobbered)
      if command -v herdr >/dev/null 2>&1; then
        for _agent in claude codex antigravity-cli pi opencode; do
          herdr integration install "$_agent" >/dev/null 2>&1 || true
        done
      fi
      # wire guest voice hooks 4 opencode, agy, nd claude code (replaces any copied macos store path, keeps herdr intact)
      if [ -r /etc/luna-sandbox/opencode-voice-plugin.js ]; then
        mkdir -p ~/.config/opencode/plugins
        cp -f /etc/luna-sandbox/opencode-voice-plugin.js ~/.config/opencode/plugins/luna-voice.js
      fi
      if [ -r /etc/luna-sandbox/opencode-guardrails-plugin.js ]; then
        mkdir -p ~/.config/opencode/plugins
        cp -f /etc/luna-sandbox/opencode-guardrails-plugin.js ~/.config/opencode/plugins/luna-guardrails.js
      fi
      if [ -r /etc/luna-sandbox/opencode-guardrails-tui-plugin.js ]; then
        mkdir -p ~/.config/opencode/luna-guardrails-tui
        cp -f /etc/luna-sandbox/opencode-guardrails-tui-plugin.js ~/.config/opencode/luna-guardrails-tui/tui.js
      fi
      cli_json="$HOME/.config/opencode/cli.json"
      mkdir -p "$(dirname "$cli_json")"
      existing=$(cat "$cli_json" 2>/dev/null || echo "{}")
      [ -n "$existing" ] || existing="{}"
      printf '%s\n' "$existing" | jq '.plugins = ((.plugins // []) | if index("./luna-guardrails-tui") then . else . + ["./luna-guardrails-tui"] end)' > "$cli_json.tmp" 2>/dev/null && mv -f "$cli_json.tmp" "$cli_json" || rm -f "$cli_json.tmp"
      voice_agy=""" + shlex.quote(VOICE_AGY_GUEST) + r"""
      if [ -x "$voice_agy" ]; then
        agy_hooks="$HOME/.gemini/config/hooks.json"
        existing=$(cat "$agy_hooks" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq --arg cmd "$voice_agy" \
          '. + { "luna-voice": { PreInvocation: [{ type: "command", command: $cmd, timeout: 10 }] } }' \
          > "$agy_hooks.tmp" && mv -f "$agy_hooks.tmp" "$agy_hooks"
      fi
      voice_reminder=""" + shlex.quote(VOICE_REMINDER_GUEST) + r"""
      voice_lint=""" + shlex.quote(VOICE_LINT_GUEST) + r"""
      if [ -x "$voice_reminder" ] && [ -x "$voice_lint" ]; then
        claude_settings="$HOME/.claude/settings.json"
        existing=$(cat "$claude_settings" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq --arg rem "$voice_reminder" --arg lint "$voice_lint" '
          .hooks = ((.hooks // {})
            | .UserPromptSubmit = (
                [(.UserPromptSubmit // [])[] | select(((.hooks // []) | any((.command // "") | contains("luna-voice-reminder"))) | not)]
                + [{ hooks: [{ type: "command", command: $rem, timeout: 5 }] }]
              )
            | .Stop = (
                [(.Stop // [])[] | select(((.hooks // []) | any((.command // "") | contains("luna-voice-lint"))) | not)]
                + [{ hooks: [{ type: "command", command: $lint, async: true }] }]
              )
          )' > "$claude_settings.tmp" && mv -f "$claude_settings.tmp" "$claude_settings"
      fi
      export PATH="$PATH:/usr/bin:/bin"
    """


    SYNC_REMOTE_CMD = r"""
      [ -r /run/luna-meta/env ] && . /run/luna-meta/env
      export PATH="/run/current-system/sw/bin:$PATH:/usr/bin:/bin"
      mkdir -p ~/.config/opencode/plugins ~/.local/share/opencode ~/.config/icm ~/.local/share/icm ~/.claude/projects/-workspace /workspace
      if [ -f /run/luna-meta/claude/CLAUDE.md ]; then
        cp -f /run/luna-meta/claude/CLAUDE.md ~/.claude/CLAUDE.md
      else
        : > ~/.claude/CLAUDE.md
      fi
      if [ -r /run/luna-meta/remote-context.md ]; then
        printf "\n" >> ~/.claude/CLAUDE.md
        cat /run/luna-meta/remote-context.md >> ~/.claude/CLAUDE.md
      fi
      cp -f ~/.claude/CLAUDE.md ~/.config/opencode/AGENTS.md
      rm -rf ~/.claude/projects/-workspace/memory
      mkdir -p ~/.claude/projects/-workspace
      if [ -d /run/luna-meta/memory-snapshot ]; then
        cp -a /run/luna-meta/memory-snapshot ~/.claude/projects/-workspace/memory
      else
        mkdir -p ~/.claude/projects/-workspace/memory
      fi
      rm -f ~/.local/share/icm/memories.db ~/.local/share/icm/memories.db-wal ~/.local/share/icm/memories.db-shm
      if [ -r /run/luna-meta/icm/memories.db ]; then
        install -Dm600 /run/luna-meta/icm/memories.db ~/.local/share/icm/memories.db
      fi
      printf '%s\n' '[embeddings]' 'enabled = true' "" '[extraction.summarizer]' 'provider = "auto"' > ~/.config/icm/config.toml
      if [ -r /run/luna-meta/opencode-auth.json ]; then
        install -Dm600 /run/luna-meta/opencode-auth.json ~/.local/share/opencode/auth.json
      else
        rm -f ~/.local/share/opencode/auth.json
      fi
      if [ -r /run/luna-meta/halogen-api-key ]; then
        install -Dm600 /run/luna-meta/halogen-api-key ~/.config/halogen/api-key
      else
        rm -f ~/.config/halogen/api-key
      fi
      oc_json="$HOME/.config/opencode/opencode.json"
      existing=$(cat "$oc_json" 2>/dev/null || echo "{}")
      [ -n "$existing" ] || existing="{}"
      printf '%s\n' "$existing" | jq --arg icm /run/current-system/sw/bin/icm \
        '.mcp = ((.mcp // {}) | .servers = ((.servers // {}) + { icm: { type: "local", protocol: "legacy", command: [$icm, "serve"] } }))' \
        > "$oc_json.tmp" && mv -f "$oc_json.tmp" "$oc_json"
      if [ -r /run/luna-meta/halogen-api-key ]; then
        existing=$(cat "$oc_json" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq '
          .providers = ((.providers // {}) + {
            halogen: {
              name: "Halogen",
              package: "@ai-sdk/openai-compatible",
              settings: {
                baseURL: "https://llm.tail09d5b.ts.net/v1",
                apiKey: "{file:~/.config/halogen/api-key}"
              },
              models: {
                "qwen3.8-flash-next": {
                  name: "Qwen 3.8 Flash Next (Halogen)",
                  limit: { context: 262144, output: 16384 },
                  capabilities: {
                    tools: true,
                    input: ["text", "image"],
                    output: ["text"],
                    reasoning: { supported: true }
                  }
                }
              }
            }
          })' > "$oc_json.tmp" && mv -f "$oc_json.tmp" "$oc_json"
      fi
      if [ -r /etc/luna-sandbox/opencode-voice-plugin.js ]; then
        mkdir -p ~/.config/opencode/plugins
        cp -f /etc/luna-sandbox/opencode-voice-plugin.js ~/.config/opencode/plugins/luna-voice.js
      fi
      if [ -r /etc/luna-sandbox/opencode-guardrails-plugin.js ]; then
        mkdir -p ~/.config/opencode/plugins
        cp -f /etc/luna-sandbox/opencode-guardrails-plugin.js ~/.config/opencode/plugins/luna-guardrails.js
      fi
      if [ -r /etc/luna-sandbox/opencode-guardrails-tui-plugin.js ]; then
        mkdir -p ~/.config/opencode/luna-guardrails-tui
        cp -f /etc/luna-sandbox/opencode-guardrails-tui-plugin.js ~/.config/opencode/luna-guardrails-tui/tui.js
      fi
      cli_json="$HOME/.config/opencode/cli.json"
      mkdir -p "$(dirname "$cli_json")"
      existing=$(cat "$cli_json" 2>/dev/null || echo "{}")
      [ -n "$existing" ] || existing="{}"
      printf '%s\n' "$existing" | jq '.plugins = ((.plugins // []) | if index("./luna-guardrails-tui") then . else . + ["./luna-guardrails-tui"] end)' > "$cli_json.tmp" 2>/dev/null && mv -f "$cli_json.tmp" "$cli_json" || rm -f "$cli_json.tmp"
      export PATH="$PATH:/usr/bin:/bin"
    """


    def make_ssh_opts(ssh_sock, ssh_key):
        return [
            "-i", ssh_key,
            "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", f"ProxyCommand={shlex.quote(SOCAT)} STDIO UNIX-CONNECT:{shlex.quote(ssh_sock)}",
        ]


    def pid_alive(pid):
        if not pid or pid <= 0:
            return False
        try:
            os.kill(pid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True


    def load_running_state(state_dir):
        state_file = os.path.join(state_dir, "state.json")
        if os.path.isfile(state_file):
            try:
                with open(state_file, "r", encoding="utf-8") as f:
                    data = json.load(f)
                runtime_dir = data.get("runtime_dir", "")
                if (
                    pid_alive(data.get("pid"))
                    and runtime_dir
                    and os.path.exists(os.path.join(runtime_dir, "ssh.sock"))
                    and os.path.isfile(os.path.join(runtime_dir, "id_ed25519"))
                ):
                    return data
            except (OSError, ValueError):
                pass
        return None


    def is_safe_runtime_dir(path):
        try:
            st = os.lstat(path)
        except OSError:
            return False
        return (
            stat.S_ISDIR(st.st_mode)
            and st.st_uid == os.getuid()
            and (st.st_mode & 0o077) == 0
        )


    def find_running_runtime_dir(state_dir):
        state = load_running_state(state_dir)
        if state:
            return state["runtime_dir"]
        marker = os.path.join(state_dir, "runtime_dir")
        if os.path.isfile(marker):
            with open(marker, "r", encoding="utf-8") as f:
                cand = f.read().strip()
            if (
                cand
                and os.path.exists(os.path.join(cand, "ssh.sock"))
                and os.path.isfile(os.path.join(cand, "id_ed25519"))
            ):
                return cand
        tmpdir = tempfile.gettempdir()
        candidates = []
        for name in os.listdir(tmpdir):
            if name.startswith(("luna-vm.", "luna-vm-remote.")):
                cand = os.path.join(tmpdir, name)
                if not is_safe_runtime_dir(cand):
                    continue
                sock = os.path.join(cand, "ssh.sock")
                key = os.path.join(cand, "id_ed25519")
                try:
                    if os.path.exists(sock) and os.path.isfile(key):
                        candidates.append((os.path.getmtime(sock), cand))
                except OSError:
                    continue
        if candidates:
            candidates.sort(reverse=True)
            return candidates[0][1]
        return ""


    def write_ssh_config(state_dir, ssh_sock, ssh_key, profile="normal"):
        cfg_name = "ssh_config-remote" if profile == "remote" else "ssh_config"
        cfg_path = os.path.join(state_dir, cfg_name)
        content = (
            "# managed by luna-vm while luna-sandbox is running\n"
            "Host luna-sandbox\n"
            "  HostName localhost\n"
            "  User luna\n"
            f"  IdentityFile {ssh_key}\n"
            "  IdentitiesOnly yes\n"
            "  IdentityAgent none\n"
            "  StrictHostKeyChecking no\n"
            "  UserKnownHostsFile /dev/null\n"
            "  LogLevel ERROR\n"
            f"  ProxyCommand {shlex.quote(SOCAT)} STDIO UNIX-CONNECT:{shlex.quote(ssh_sock)}\n"
        )
        tmp_path = cfg_path + ".tmp"
        with open(tmp_path, "w", encoding="utf-8") as f:
            f.write(content)
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, cfg_path)


    def map_host_path_to_guest(host_path, state):
        host_real = os.path.realpath(host_path)
        ws = os.path.realpath(state["workdir"])
        if host_real == ws:
            return "/workspace"
        if host_real.startswith(ws + os.sep):
            return "/workspace/" + os.path.relpath(host_real, ws).replace(os.sep, "/")
        for share in state.get("extra_shares", []):
            sp = os.path.realpath(share["hostPath"])
            if host_real == sp:
                return share["mountPoint"]
            if host_real.startswith(sp + os.sep):
                return share["mountPoint"] + "/" + os.path.relpath(host_real, sp).replace(os.sep, "/")
        return None


    def build_agent_cmd(mode, guest_cwd, extra_shares, meta_dir, claude_args, include_sync=False):
        prefix = f"{SYNC_CMD}\n" if include_sync else ENV_PREFIX
        if mode == "shell":
            return f"{prefix}cd {shlex.quote(guest_cwd)} && exec bash -l"
        if mode == "herdr":
            remote_args = " ".join(shlex.quote(a) for a in claude_args)
            cmd = f"herdr {remote_args}".strip()
            return f"{prefix}cd {shlex.quote(guest_cwd)} && exec {cmd}"

        args = list(claude_args)
        target_bin = {"agy": "agy", "codex": "codex", "opencode": "opencode", "pi": "pi"}.get(mode, "claude")
        if mode == "agy":
            has_settings = any(a == "--settings" or a.startswith("--settings=") for a in args)
            if not has_settings:
                args = ["--settings", '{"enableTerminalSandbox": false}', *args]
            has_agent = any(a == "--agent" or a.startswith("--agent=") for a in args)
            has_resume = any(
                a in ("-c", "--continue", "--conversation") or a.startswith("--conversation=")
                for a in args
            )
            if (
                not has_agent
                and not has_resume
                and os.path.isfile(os.path.join(meta_dir, "gemini-config", "agents", "luna.md"))
            ):
                args = ["--agent", "luna", *args]
        if extra_shares and mode not in ("pi", "opencode"):
            add_dir_args = [f"--add-dir={s['mountPoint']}" for s in extra_shares]
            args = [*add_dir_args, *args]
        remote_args = " ".join(shlex.quote(a) for a in args)
        return f"{prefix}cd {shlex.quote(guest_cwd)} && exec {target_bin} {remote_args}".rstrip()


    def attach_vm(state_dir, extra_args, remote=False):
        state = load_running_state(state_dir)
        if not state:
            sys.exit("luna-vm: no running luna-vm found")
        prof = state.get("profile", "normal")
        if prof == "remote" and not remote:
            sys.exit("luna-vm: running VM is remote profile; use luna-vm --remote --attach (host-only debugging)")
        if prof != "remote" and remote:
            sys.exit("luna-vm: no remote VM running")
        runtime_dir = state["runtime_dir"]
        ssh_sock = os.path.join(runtime_dir, "ssh.sock")
        ssh_key = os.path.join(runtime_dir, "id_ed25519")
        ssh_opts = make_ssh_opts(ssh_sock, ssh_key)
        if extra_args:
            remote_cmd = ENV_PREFIX + "cd /workspace && " + " ".join(shlex.quote(a) for a in extra_args)
        else:
            remote_cmd = "cd /workspace && exec bash -l"
        os.execvp(SSH, [SSH, "-t", *ssh_opts, "luna@localhost", remote_cmd])


    def attach_mode_to_running(state, mode, requested_workdir, share_specs, claude_args):
        if share_specs:
            sys.exit(
                f"luna-vm: VM is already running on {state['workdir']}; "
                "--share requires a fresh boot (run 'luna-vm down' first)"
            )
        if requested_workdir:
            target_host = detect_workdir(requested_workdir)
            guest_cwd = map_host_path_to_guest(target_host, state)
            if guest_cwd is None:
                sys.exit(
                    f"luna-vm: running VM is mounted on {state['workdir']}, not {target_host}.\n"
                    "Run 'luna-vm down' to switch workspaces, or 'luna-vm --attach' to enter it anyway."
                )
        else:
            guest_cwd = map_host_path_to_guest(os.getcwd(), state)
            if guest_cwd is None:
                if mode == "herdr":
                    guest_cwd = "/workspace"
                else:
                    detected = detect_workdir("")
                    guest_cwd = map_host_path_to_guest(detected, state)
                    if guest_cwd is None:
                        sys.exit(
                            f"luna-vm: running VM is mounted on {state['workdir']}, not {detected}.\n"
                            "Run 'luna-vm down' to switch workspaces, or 'luna-vm --attach' to enter it anyway."
                        )

        runtime_dir = state["runtime_dir"]
        ssh_sock = os.path.join(runtime_dir, "ssh.sock")
        ssh_key = os.path.join(runtime_dir, "id_ed25519")
        meta_dir = os.path.join(runtime_dir, "meta")
        ssh_opts = make_ssh_opts(ssh_sock, ssh_key)
        remote_cmd = build_agent_cmd(
            mode, guest_cwd, state.get("extra_shares", []), meta_dir, claude_args, include_sync=False
        )
        os.execvp(SSH, [SSH, "-t", *ssh_opts, "luna@localhost", remote_cmd])


    def resolve_icm_bin():
        flag = os.environ.get("LUNA_VM_ICM", "1").strip().lower()
        if flag in ("0", "false", "none", "no"):
            return ""
        cand = os.environ.get("LUNA_VM_ICM_BIN", DEFAULT_ICM).strip()
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
        return shutil.which("icm") or ""


    def resolve_metrics_target():
        flag = os.environ.get("LUNA_VM_METRICS", "1").strip().lower()
        if flag in ("0", "false", "none", "no"):
            return "", 0
        host = os.environ.get("LUNA_VM_METRICS_HOST", DEFAULT_METRICS_HOST).strip()
        if not host:
            return "", 0
        if ":" in host:
            h, p = host.rsplit(":", 1)
            return h, int(p)
        return host, 443


    def resolve_compute_target():
        flag = os.environ.get("LUNA_VM_COMPUTE", "1").strip().lower()
        if flag in ("0", "false", "none", "no"):
            return "", 0
        raw = os.environ.get("LUNA_VM_COMPUTE_HOST", DEFAULT_COMPUTE_HOST).strip()
        if not raw:
            return "", 0
        if ":" in raw:
            host, port_s = raw.rsplit(":", 1)
            try:
                port = int(port_s)
            except ValueError:
                print(f"luna-vm: warning: invalid LUNA_VM_COMPUTE_HOST port in {raw!r}", file=sys.stderr)
                return "", 0
        else:
            host, port = raw, DEFAULT_COMPUTE_PORT
        if not re.fullmatch(r"[A-Za-z0-9._-]+", host) or not (1 <= port <= 65535):
            print(f"luna-vm: warning: refusing unsafe LUNA_VM_COMPUTE_HOST {raw!r}", file=sys.stderr)
            return "", 0
        return host, port


    def stage_compute_key(meta_dir, xdg_cfg):
        flag = os.environ.get("LUNA_VM_COMPUTE", "1").strip().lower()
        if flag in ("0", "false", "none", "no"):
            return
        dst = os.path.join(meta_dir, "compute-ssh-key")
        key_file = os.environ.get("LUNA_VM_COMPUTE_KEY_FILE", "").strip()
        if key_file:
            key_file = os.path.expanduser(key_file)
            if os.path.isfile(key_file):
                shutil.copyfile(key_file, dst)
                os.chmod(dst, 0o600)
                return
            print(f"luna-vm: warning: LUNA_VM_COMPUTE_KEY_FILE not found: {key_file}", file=sys.stderr)
            return
        default_key = os.path.join(xdg_cfg, "luna-compute", "id_ed25519")
        if os.path.isfile(default_key):
            shutil.copyfile(default_key, dst)
            os.chmod(dst, 0o600)
            return
        explicit_ref = "LUNA_VM_COMPUTE_OP_REF" in os.environ
        op_ref = os.environ.get("LUNA_VM_COMPUTE_OP_REF", DEFAULT_COMPUTE_OP_REF).strip()
        if not op_ref or op_ref.lower() in ("none", "0", "false"):
            return
        try:
            key_val = subprocess.check_output(
                ["op", "read", op_ref], text=True, stderr=subprocess.PIPE
            )
            if key_val.strip():
                if not key_val.endswith("\n"):
                    key_val += "\n"
                fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                try:
                    os.write(fd, key_val.encode("utf-8"))
                finally:
                    os.close(fd)
                os.chmod(dst, 0o600)
        except (FileNotFoundError, subprocess.CalledProcessError) as exc:
            if explicit_ref:
                print(f"luna-vm: warning: could not read {op_ref} via op: {exc}", file=sys.stderr)


    def terminate_proc(proc, timeout=5):
        if proc is None or proc.poll() is not None:
            return
        proc.terminate()
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


    def run_vm_supervisor(
        state_dir,
        workdir,
        extra_shares,
        persist_size,
        daemon,
        on_ready=None,
        ready_file="",
        profile="normal",
        fresh=False,
    ):
        is_remote = profile == "remote"
        persist_img = os.path.join(state_dir, "persist-remote.img" if is_remote else "persist.img")
        lock_file = os.path.join(state_dir, "vm.lock")
        state_file = os.path.join(state_dir, "state.json")
        ssh_cfg_file = os.path.join(state_dir, "ssh_config-remote" if is_remote else "ssh_config")
        runtime_marker = os.path.join(state_dir, "runtime_dir")
        os.makedirs(state_dir, exist_ok=True)

        def report_ready(msg):
            if ready_file:
                tmp = ready_file + ".tmp"
                try:
                    with open(tmp, "w", encoding="utf-8") as f:
                        f.write(msg + "\n")
                    os.replace(tmp, ready_file)
                except OSError:
                    pass

        lock_fd = open(lock_file, "w")
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            err = f"luna-vm: another luna-vm session is already holding {persist_img}"
            report_ready(f"err:{err}")
            sys.exit(err)

        if not os.path.exists(persist_img):
            print(f"luna-vm: creating {persist_size} ext4 volume at {persist_img}...", file=sys.stderr)
            with open(persist_img, "wb") as f:
                f.truncate(parse_size(persist_size))
            subprocess.run([MKFS_EXT4, "-q", "-F", "-L", "luna-persist", persist_img], check=True)

        runtime_dir = tempfile.mkdtemp(prefix="luna-vm.")
        meta_dir = os.path.join(runtime_dir, "meta")
        ssh_sock = os.path.join(runtime_dir, "ssh.sock")
        ssh_key = os.path.join(runtime_dir, "id_ed25519")
        icm_host_sock = os.path.join(runtime_dir, "icm.sock")
        metrics_host_sock = os.path.join(runtime_dir, "vm.sock")
        compute_host_sock = os.path.join(runtime_dir, "compute.sock")
        os.makedirs(meta_dir, exist_ok=True)
        with open(runtime_marker, "w", encoding="utf-8") as f:
            f.write(runtime_dir)

        vm_proc = None
        icm_proc = None
        metrics_proc = None
        compute_proc = None
        proxy_proc = None
        bridge_proc = None
        proxy_port = 0
        opencode_host_port = 0
        opencode_password_file = ""
        shutting_down = False
        ssh_opts = make_ssh_opts(ssh_sock, ssh_key)

        def cleanup():
            nonlocal shutting_down
            if shutting_down:
                return
            shutting_down = True
            terminate_proc(bridge_proc, timeout=3)
            terminate_proc(compute_proc, timeout=3)
            terminate_proc(metrics_proc, timeout=3)
            terminate_proc(icm_proc, timeout=3)
            terminate_proc(proxy_proc, timeout=3)
            if vm_proc is not None and vm_proc.poll() is None:
                if os.path.exists(ssh_sock):
                    subprocess.run(
                        [
                            SSH,
                            *ssh_opts,
                            "-o",
                            "ConnectTimeout=2",
                            "luna@localhost",
                            "sudo /run/current-system/sw/bin/poweroff",
                        ],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                for _ in range(30):
                    if vm_proc.poll() is not None:
                        break
                    time.sleep(0.2)
                terminate_proc(vm_proc, timeout=5)
            for path in (
                runtime_marker,
                state_file,
                os.path.join(state_dir, "ssh_config"),
                os.path.join(state_dir, "ssh_config-remote"),
            ):
                if os.path.isfile(path):
                    try:
                        with open(path, "r", encoding="utf-8") as f:
                            text = f.read()
                        if runtime_dir in text:
                            os.unlink(path)
                    except OSError:
                        pass
            shutil.rmtree(runtime_dir, ignore_errors=True)

        def on_signal(signum, _frame):
            cleanup()
            sys.exit(0 if daemon and signum in (signal.SIGTERM, signal.SIGINT) else 128 + signum)

        signal.signal(signal.SIGTERM, on_signal)
        signal.signal(signal.SIGHUP, on_signal)
        if daemon:
            signal.signal(signal.SIGINT, on_signal)

        try:
            subprocess.run(
                [SSH_KEYGEN, "-q", "-t", "ed25519", "-N", "", "-f", ssh_key],
                stdout=subprocess.DEVNULL,
                check=True,
            )
            shutil.copyfile(f"{ssh_key}.pub", os.path.join(meta_dir, "authorized_keys"))
            os.chmod(os.path.join(meta_dir, "authorized_keys"), 0o644)

            icm_bin = ""
            icm_forward = False
            metrics_forward = False
            compute_forward = False
            proxy_log_path = os.path.join(runtime_dir, "egress-proxy.log")
            bridge_forward_opts = []
            if not is_remote:
                # host-side icm stdio MCP bridge: each guest connection forks a real `icm serve` on th mac
                icm_bin = resolve_icm_bin()
                if icm_bin:
                    icm_log = open(os.path.join(runtime_dir, "icm-bridge.log"), "wb")
                    icm_proc = subprocess.Popen(
                        [SOCAT, f"UNIX-LISTEN:{icm_host_sock},mode=0600,fork,max-children=16", f"EXEC:{icm_bin} serve"],
                        stdin=subprocess.DEVNULL,
                        stdout=icm_log,
                        stderr=subprocess.STDOUT,
                    )
                    icm_log.close()
                    for _ in range(40):
                        if os.path.exists(icm_host_sock):
                            icm_forward = True
                            break
                        if icm_proc.poll() is not None:
                            break
                        time.sleep(0.05)
                    if not icm_forward:
                        print("luna-vm: warning: host icm socat bridge failed to start", file=sys.stderr)
                        terminate_proc(icm_proc, timeout=2)
                        icm_proc = None

                # host-side socat TLS bridge 2 tailnet vmauth (read-only enforced server-side by vmauth)
                metrics_host, metrics_port = resolve_metrics_target()
                if metrics_host:
                    metrics_log = open(os.path.join(runtime_dir, "metrics-bridge.log"), "wb")
                    metrics_proc = subprocess.Popen(
                        [
                            SOCAT,
                            f"UNIX-LISTEN:{metrics_host_sock},mode=0600,fork,max-children=16",
                            f"OPENSSL:{metrics_host}:{metrics_port},cafile={CA_BUNDLE},snihost={metrics_host}",
                        ],
                        stdin=subprocess.DEVNULL,
                        stdout=metrics_log,
                        stderr=subprocess.STDOUT,
                    )
                    metrics_log.close()
                    for _ in range(40):
                        if os.path.exists(metrics_host_sock):
                            metrics_forward = True
                            break
                        if metrics_proc.poll() is not None:
                            break
                        time.sleep(0.05)
                    if not metrics_forward:
                        print("luna-vm: warning: host metrics socat bridge failed to start", file=sys.stderr)
                        terminate_proc(metrics_proc, timeout=2)
                        metrics_proc = None

                # host-side socat TCP bridge 2 isolated tailnet luna-compute microVM (SSH)
                compute_host, compute_port = resolve_compute_target()
                if compute_host:
                    compute_log = open(os.path.join(runtime_dir, "compute-bridge.log"), "wb")
                    compute_proc = subprocess.Popen(
                        [
                            SOCAT,
                            f"UNIX-LISTEN:{compute_host_sock},mode=0600,fork,max-children=16",
                            f"TCP:{compute_host}:{compute_port}",
                        ],
                        stdin=subprocess.DEVNULL,
                        stdout=compute_log,
                        stderr=subprocess.STDOUT,
                    )
                    compute_log.close()
                    for _ in range(40):
                        if os.path.exists(compute_host_sock):
                            compute_forward = True
                            break
                        if compute_proc.poll() is not None:
                            break
                        time.sleep(0.05)
                    if not compute_forward:
                        print("luna-vm: warning: host compute socat bridge failed to start", file=sys.stderr)
                        terminate_proc(compute_proc, timeout=2)
                        compute_proc = None
            else:
                password, opencode_password_file = get_remote_opencode_password(state_dir)
                stage_remote_meta(meta_dir, workdir, password)
                allow = remote_proxy_allowlist()
                allow_path = os.path.join(runtime_dir, "proxy-allow.json")
                with open(allow_path, "w", encoding="utf-8") as f:
                    json.dump(allow, f)
                proxy_ready_file = os.path.join(runtime_dir, "proxy.ready")
                proxy_logf = open(proxy_log_path, "ab")
                proxy_proc = subprocess.Popen(
                    [
                        sys.executable,
                        sys.argv[0],
                        "--_proxy",
                        "0",
                        allow_path,
                        proxy_log_path,
                        proxy_ready_file,
                    ],
                    stdin=subprocess.DEVNULL,
                    stdout=proxy_logf,
                    stderr=subprocess.STDOUT,
                )
                proxy_logf.close()
                proxy_ok = False
                for _ in range(80):
                    if proxy_proc.poll() is not None:
                        break
                    if os.path.isfile(proxy_ready_file):
                        try:
                            with open(proxy_ready_file, "r", encoding="utf-8") as f:
                                proxy_port = int(f.read().strip())
                            proxy_ok = True
                            break
                        except (OSError, ValueError):
                            pass
                    time.sleep(0.1)
                if not proxy_ok or proxy_port <= 0:
                    msg = "luna-vm: remote egress proxy failed to start"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
                bridge_forward_opts += [
                    "-R",
                    f"127.0.0.1:{PROXY_GUEST_PORT}:127.0.0.1:{proxy_port}",
                ]
            if icm_forward:
                bridge_forward_opts += ["-R", f"{ICM_GUEST_SOCK}:{icm_host_sock}"]
            if metrics_forward:
                bridge_forward_opts += ["-R", f"{METRICS_GUEST_SOCK}:{metrics_host_sock}"]
            if compute_forward:
                bridge_forward_opts += ["-R", f"{COMPUTE_GUEST_SOCK}:{compute_host_sock}"]

            if not is_remote:
                env_path = os.path.join(meta_dir, "env")
                with open(env_path, "w", encoding="utf-8") as f:
                    for var in (
                        "ANTHROPIC_API_KEY",
                        "OP_SERVICE_ACCOUNT_TOKEN",
                        "ANTHROPIC_MODEL",
                        "ANTHROPIC_SMALL_FAST_MODEL",
                        "ANTHROPIC_DEFAULT_OPUS_MODEL",
                        "ANTHROPIC_DEFAULT_SONNET_MODEL",
                        "ANTHROPIC_DEFAULT_HAIKU_MODEL",
                    ):
                        val = os.environ.get(var, "")
                        if val:
                            f.write(f"export {var}={shlex.quote(val)}\n")
                    if not os.environ.get("OP_SERVICE_ACCOUNT_TOKEN"):
                        op_ref = os.environ.get("LUNA_VM_OP_REF", DEFAULT_OP_REF).strip()
                        if op_ref and op_ref.lower() not in ("none", "0", "false"):
                            try:
                                op_val = subprocess.check_output(
                                    ["op", "read", op_ref], text=True, stderr=subprocess.PIPE
                                ).strip()
                                if op_val:
                                    f.write(f"export OP_SERVICE_ACCOUNT_TOKEN={shlex.quote(op_val)}\n")
                            except (FileNotFoundError, subprocess.CalledProcessError) as exc:
                                print(f"luna-vm: warning: could not read {op_ref} via op: {exc}", file=sys.stderr)
                os.chmod(env_path, 0o600)
                stage_meta(meta_dir, workdir, extra_shares)

            home = os.path.expanduser("~")
            project_slug = workdir.replace("/", "-")
            if is_remote:
                dummy_workspace_dir = os.path.join(runtime_dir, "empty-workspace")
                dummy_memory_dir = os.path.join(runtime_dir, "empty-memory")
                os.makedirs(dummy_workspace_dir, exist_ok=True)
                os.makedirs(dummy_memory_dir, exist_ok=True)
                runner_workspace = dummy_workspace_dir
                runner_memory = dummy_memory_dir
            else:
                memory_dir = os.path.join(home, ".claude", "projects", project_slug, "memory")
                os.makedirs(memory_dir, exist_ok=True)
                memory_dir = os.path.realpath(memory_dir)
                runner_workspace = workdir
                runner_memory = memory_dir

            runner_script = os.path.join(runtime_dir, "run-vm")
            with open(MICROVM_RUN, "r", encoding="utf-8") as f:
                runner_text = f.read()
            raw_q = "'\\'" + "'"
            runner_text = (
                runner_text.replace(
                    raw_q + "virtio-blk,path=/var/empty/luna-vm-persist.img" + raw_q,
                    quote_in_bash_c(f"virtio-blk,path={persist_img}"),
                )
                .replace(
                    raw_q + "virtio-fs,sharedDir=/var/empty/luna-vm-workspace,mountTag=workspace" + raw_q,
                    quote_in_bash_c(f"virtio-fs,sharedDir={runner_workspace},mountTag=workspace"),
                )
                .replace(
                    raw_q + "virtio-fs,sharedDir=/var/empty/luna-vm-meta,mountTag=lunameta" + raw_q,
                    quote_in_bash_c(f"virtio-fs,sharedDir={meta_dir},mountTag=lunameta"),
                )
                .replace(
                    raw_q + "virtio-fs,sharedDir=/var/empty/luna-vm-memory,mountTag=lunamemory" + raw_q,
                    quote_in_bash_c(f"virtio-fs,sharedDir={runner_memory},mountTag=lunamemory"),
                )
                .replace(
                    "virtio-serial,stdio",
                    quote_in_bash_c(f"virtio-serial,logFilePath={runtime_dir}/console.log"),
                )
            )
            if is_remote:
                before_net = runner_text
                runner_text = re.sub(
                    r"--device \x27\\\x27\x27virtio-net[^\x27]*\x27\\\x27\x27\s*",
                    "",
                    runner_text,
                )
                if runner_text == before_net or "virtio-net" in runner_text:
                    msg = "luna-vm: failed to strip virtio-net from remote runner; refusing to boot"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
            extra_vfkit_devices = [
                f"--device {quote_in_bash_c(f'virtio-vsock,port=2222,socketURL={ssh_sock},connect')}",
            ]
            for share in extra_shares:
                dev_spec = f"virtio-fs,sharedDir={share['hostPath']},mountTag={share['tag']}"
                extra_vfkit_devices.append(f"--device {quote_in_bash_c(dev_spec)}")
            extra_vfkit_str = " ".join(extra_vfkit_devices)
            runner_text = re.sub(
                r"(bin/vfkit)",
                lambda match: f"{match.group(1)} {extra_vfkit_str}",
                runner_text,
                count=1,
            )
            with open(runner_script, "w", encoding="utf-8") as f:
                f.write(runner_text)
            os.chmod(runner_script, 0o755)

            if not daemon:
                if extra_shares:
                    extras_desc = ", ".join(
                        f"{s['mountPoint']}={s['hostPath']}" + (":ro" if s["readOnly"] else "")
                        for s in extra_shares
                    )
                    print(
                        f"luna-vm: booting microvm (workspace: {workdir}; extra: {extras_desc})...",
                        file=sys.stderr,
                    )
                else:
                    print(f"luna-vm: booting microvm (workspace: {workdir})...", file=sys.stderr)

            vfkit_log_path = os.path.join(runtime_dir, "vfkit.log")
            console_log_path = os.path.join(runtime_dir, "console.log")
            with open(vfkit_log_path, "wb") as vflog:
                vm_proc = subprocess.Popen(
                    [runner_script],
                    cwd=runtime_dir,
                    stdin=subprocess.DEVNULL,
                    stdout=vflog,
                    stderr=subprocess.STDOUT,
                )

            ready = False
            for _ in range(150):
                if vm_proc.poll() is not None:
                    msg = "luna-vm: vfkit exited unexpectedly."
                    with open(vfkit_log_path, "r", encoding="utf-8", errors="replace") as f:
                        msg += "\n" + f.read()
                    if os.path.isfile(console_log_path):
                        with open(console_log_path, "r", encoding="utf-8", errors="replace") as f:
                            msg += "".join(f.readlines()[-40:])
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
                if os.path.exists(ssh_sock):
                    probe = subprocess.run(
                        [SSH, *ssh_opts, "-o", "ConnectTimeout=1", "luna@localhost", "true"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                    if probe.returncode == 0:
                        ready = True
                        break
                time.sleep(0.2)

            if not ready:
                msg = "luna-vm: timed out waiting for ssh over vsock."
                with open(vfkit_log_path, "r", encoding="utf-8", errors="replace") as f:
                    msg += "\n" + f.read()
                if os.path.isfile(console_log_path):
                    with open(console_log_path, "r", encoding="utf-8", errors="replace") as f:
                        msg += "".join(f.readlines()[-40:])
                report_ready(f"err:{msg}")
                sys.exit(msg)

            if is_remote:
                env_host_port = os.environ.get("LUNA_VM_REMOTE_OPENCODE_PORT", "").strip()
                opencode_host_port = int(env_host_port) if env_host_port else find_free_port()
                bridge_forward_opts += [
                    "-L",
                    f"127.0.0.1:{opencode_host_port}:127.0.0.1:{REMOTE_OPENCODE_PORT}",
                ]

            def start_bridge():
                if not bridge_forward_opts:
                    return None
                bridge_log = open(os.path.join(runtime_dir, "ssh-bridge.log"), "ab")
                proc = subprocess.Popen(
                    [
                        SSH,
                        "-N",
                        "-o", "ExitOnForwardFailure=yes",
                        "-o", "ServerAliveInterval=15",
                        "-o", "ServerAliveCountMax=3",
                        *ssh_opts,
                        *bridge_forward_opts,
                        "luna@localhost",
                    ],
                    stdin=subprocess.DEVNULL,
                    stdout=bridge_log,
                    stderr=subprocess.STDOUT,
                )
                bridge_log.close()
                return proc

            bridge_proc = start_bridge()

            def guest_run(cmd):
                return subprocess.run(
                    [SSH, *ssh_opts, "luna@localhost", cmd],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                )

            if is_remote:
                bridge_ready = False
                bridge_deadline = time.time() + 5
                while time.time() < bridge_deadline:
                    if bridge_proc is None or bridge_proc.poll() is not None:
                        break
                    try:
                        probe = socket.create_connection(("127.0.0.1", opencode_host_port), 0.2)
                        probe.close()
                        bridge_ready = True
                        break
                    except OSError:
                        time.sleep(0.1)
                if not bridge_ready:
                    bridge_err = ""
                    bpath = os.path.join(runtime_dir, "ssh-bridge.log")
                    if os.path.isfile(bpath):
                        with open(bpath, "r", encoding="utf-8", errors="replace") as f:
                            bridge_err = f.read()
                    msg = f"luna-vm: remote ssh bridge failed to start:\n{bridge_err}"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
                ws_check = guest_run("find /persist/workspace -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null")
                if ws_check.returncode != 0:
                    msg = f"luna-vm: remote workspace check failed:\n{ws_check.stdout}"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
                if ws_check.stdout.strip():
                    if fresh:
                        clr = guest_run("find /persist/workspace -mindepth 1 -delete")
                        if clr.returncode != 0:
                            msg = f"luna-vm: could not clear remote workspace:\n{clr.stdout}"
                            report_ready(f"err:{msg}")
                            sys.exit(msg)
                    else:
                        msg = "luna-vm: remote workspace copy already exists at /persist/workspace; pass --fresh to replace it"
                        report_ready(f"err:{msg}")
                        sys.exit(msg)
                tar_env = dict(os.environ)
                tar_env["COPYFILE_DISABLE"] = "1"
                tar_stderr_path = os.path.join(runtime_dir, "tar-stderr.log")
                with open(tar_stderr_path, "wb") as tar_stderr_f:
                    tar_proc = subprocess.Popen(
                        ["tar", "--no-xattrs", "--no-mac-metadata", "-C", workdir, "-cf", "-", "."],
                        stdout=subprocess.PIPE,
                        stderr=tar_stderr_f,
                        env=tar_env,
                    )
                extract = subprocess.run(
                    [SSH, *ssh_opts, "luna@localhost", "tar -C /workspace -xf -"],
                    stdin=tar_proc.stdout,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                )
                tar_proc.stdout.close()
                tar_rc = tar_proc.wait()
                try:
                    with open(tar_stderr_path, "r", encoding="utf-8", errors="replace") as f:
                        tar_stderr = f.read()
                except OSError:
                    tar_stderr = ""
                if tar_rc != 0 or extract.returncode != 0:
                    msg = f"luna-vm: remote workspace copy failed (tar {tar_rc}, extract {extract.returncode}): {tar_stderr}{extract.stdout}"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
                sync_res = guest_run(SYNC_REMOTE_CMD)
                if sync_res.returncode != 0:
                    msg = f"luna-vm: remote guest sync failed:\n{sync_res.stdout}"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
                guest_run(
                    "[ -r /run/luna-meta/env ] && . /run/luna-meta/env; "
                    "nohup setsid timeout 180 /run/current-system/sw/bin/icm recall warmup --limit 1 "
                    ">/tmp/icm-warmup.log 2>&1 < /dev/null &"
                )
                serve_cmd = (
                    "export PATH=/run/current-system/sw/bin:$PATH:/usr/bin:/bin; "
                    "cd /workspace; "
                    "[ -r /run/luna-meta/env ] && . /run/luna-meta/env; "
                    ". /run/luna-meta/opencode-serve.env || exit 1; "
                    "rm -f /tmp/opencode-serve.pid; "
                    "nohup setsid opencode serve --hostname 127.0.0.1 --port "
                    + str(REMOTE_OPENCODE_PORT)
                    + " > /tmp/opencode-serve.log 2>&1 < /dev/null & pid=$!; echo $pid > /tmp/opencode-serve.pid"
                )
                serve_res = guest_run(serve_cmd)
                if serve_res.returncode != 0:
                    msg = f"luna-vm: failed to launch opencode serve:\n{serve_res.stdout}"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
                ready_opencode = False
                unauth_opencode = False
                deadline = time.time() + 30
                while time.time() < deadline:
                    try:
                        conn = http.client.HTTPConnection("127.0.0.1", opencode_host_port, timeout=1)
                        conn.request("GET", "/api/session")
                        resp = conn.getresponse()
                        status = resp.status
                        resp.read(1)
                        conn.close()
                        if status == 401:
                            ready_opencode = True
                            break
                        if status == 200:
                            unauth_opencode = True
                            break
                    except Exception:
                        time.sleep(0.2)
                if unauth_opencode:
                    msg = "luna-vm: opencode serve came up without password auth; refusing"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
                if not ready_opencode:
                    log_res = guest_run("tail -40 /tmp/opencode-serve.log 2>/dev/null")
                    msg = f"luna-vm: opencode serve did not come up:\n{log_res.stdout}"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
            else:
                sync_res = subprocess.run(
                    [SSH, *ssh_opts, "luna@localhost", SYNC_CMD],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                )
                if sync_res.returncode != 0:
                    msg = f"luna-vm: guest sync failed:\n{sync_res.stdout}"
                    report_ready(f"err:{msg}")
                    sys.exit(msg)

            write_ssh_config(state_dir, ssh_sock, ssh_key, profile=profile)
            state_data = {
                "pid": os.getpid(),
                "vm_pid": vm_proc.pid,
                "runtime_dir": runtime_dir,
                "workdir": workdir,
                "extra_shares": extra_shares,
                "daemon": daemon,
                "profile": profile,
                "icm_forward": icm_forward,
                "metrics_forward": metrics_forward,
                "compute_forward": compute_forward,
                "proxy_port": proxy_port,
                "proxy_log": proxy_log_path if is_remote else "",
                "opencode_host_port": opencode_host_port,
                "opencode_password_file": opencode_password_file,
            }
            tmp_state = state_file + ".tmp"
            with open(tmp_state, "w", encoding="utf-8") as f:
                json.dump(state_data, f, indent=2)
            os.replace(tmp_state, state_file)

            report_ready("ok")

            if daemon:
                while vm_proc.poll() is None:
                    if proxy_proc is not None and proxy_proc.poll() is not None:
                        print("luna-vm: remote egress proxy exited; shutting down", file=sys.stderr)
                        break
                    if bridge_forward_opts and (bridge_proc is None or bridge_proc.poll() is not None):
                        bridge_proc = start_bridge()
                    time.sleep(1.0)
                return 0

            if on_ready is not None:
                return on_ready(state_data, ssh_opts, meta_dir)
            return 0
        finally:
            cleanup()


    def start_daemon(state_dir, workdir, extra_shares, persist_size, profile="normal", fresh=False):
        existing = load_running_state(state_dir)
        if existing:
            existing_profile = existing.get("profile", "normal")
            if existing_profile != profile:
                sys.exit(
                    f"luna-vm: a {existing_profile} luna-vm is already running; run 'luna-vm down' first"
                )
            if os.path.realpath(existing["workdir"]) != os.path.realpath(workdir):
                sys.exit(
                    f"luna-vm: already running on {existing['workdir']} (requested {workdir}).\n"
                    "Run 'luna-vm down' first to switch workspaces."
                )
            if profile == "remote" and fresh:
                sys.exit("luna-vm: remote VM is already running; run 'luna-vm down' before --fresh")
            return existing, False

        os.makedirs(state_dir, exist_ok=True)
        spec_dir = tempfile.mkdtemp(prefix="luna-vm-boot.")
        spec_path = os.path.join(spec_dir, "spec.json")
        ready_file = os.path.join(spec_dir, "ready")
        log_path = os.path.join(state_dir, "daemon.log")
        with open(spec_path, "w", encoding="utf-8") as f:
            json.dump(
                {
                    "workdir": workdir,
                    "extra_shares": extra_shares,
                    "persist_size": persist_size,
                    "ready_file": ready_file,
                    "profile": profile,
                    "fresh": fresh,
                },
                f,
            )

        if extra_shares:
            extras_desc = ", ".join(
                f"{s['mountPoint']}={s['hostPath']}" + (":ro" if s["readOnly"] else "")
                for s in extra_shares
            )
            print(
                f"luna-vm: booting background microvm (workspace: {workdir}; extra: {extras_desc})...",
                file=sys.stderr,
            )
        else:
            print(f"luna-vm: booting background microvm (workspace: {workdir})...", file=sys.stderr)

        with open(log_path, "wb") as logf:
            proc = subprocess.Popen(
                [sys.executable, sys.argv[0], "--_supervise", spec_path],
                stdin=subprocess.DEVNULL,
                stdout=logf,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )

        try:
            wait_loops = 900 if profile == "remote" else 300
            for _ in range(wait_loops):
                if os.path.isfile(ready_file):
                    with open(ready_file, "r", encoding="utf-8") as f:
                        status = f.read().strip()
                    if status == "ok":
                        state = load_running_state(state_dir)
                        if state:
                            return state, True
                        sys.exit("luna-vm: daemon reported ready but state.json is missing")
                    if status.startswith("err:"):
                        sys.exit(status[4:])
                if proc.poll() is not None:
                    with open(log_path, "r", encoding="utf-8", errors="replace") as f:
                        sys.exit(f"luna-vm: background daemon exited unexpectedly:\n{f.read()}")
                time.sleep(0.2)
            sys.exit(f"luna-vm: timed out waiting for background daemon (see {log_path})")
        finally:
            shutil.rmtree(spec_dir, ignore_errors=True)


    def stop_daemon(state_dir):
        state = load_running_state(state_dir)
        if not state:
            print("luna-vm: not running", file=sys.stderr)
            return
        pid = state["pid"]
        print(f"luna-vm: stopping microvm (pid {pid}, workspace {state['workdir']})...", file=sys.stderr)
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            return
        for _ in range(100):
            if not pid_alive(pid):
                print("luna-vm: stopped", file=sys.stderr)
                return
            time.sleep(0.2)
        sys.exit(f"luna-vm: timed out waiting for pid {pid} to exit")


    def print_status(state_dir):
        state = load_running_state(state_dir)
        if not state:
            print("luna-vm: not running")
            sys.exit(1)
        prof = state.get("profile", "normal")
        bridges = []
        if state.get("icm_forward"):
            bridges.append("icm")
        if state.get("metrics_forward"):
            bridges.append("metrics")
        if state.get("compute_forward"):
            bridges.append("compute")
        mode_str = "daemon" if state.get("daemon") else "foreground"
        print(f"luna-vm: running ({mode_str}, profile {prof}, pid {state['pid']})")
        if prof == "remote":
            print(f"  workspace:  /workspace (VM-local copy of {state['workdir']})")
            print(f"  opencode:   http://127.0.0.1:{state.get('opencode_host_port')} (password file: {state.get('opencode_password_file')})")
            print(f"  egress:     host proxy 127.0.0.1:{state.get('proxy_port')} (log: {state.get('proxy_log')})")
            print(f"  ssh config: {os.path.join(state_dir, 'ssh_config-remote')} (Host luna-sandbox, host-only debug)")
        else:
            print(f"  workspace:  {state['workdir']}")
            for s in state.get("extra_shares", []):
                ro = ":ro" if s.get("readOnly") else ""
                print(f"  share:      {s['mountPoint']} -> {s['hostPath']}{ro}")
            print(f"  bridges:    {', '.join(bridges) if bridges else 'none'}")
            print(f"  ssh config: {os.path.join(state_dir, 'ssh_config')} (Host luna-sandbox)")


    def main():
        if len(sys.argv) >= 2 and sys.argv[1] == "--_proxy":
            if len(sys.argv) != 6:
                sys.exit("luna-vm: --_proxy requires port allowlist log ready_file")
            run_proxy(int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5])
            sys.exit(0)

        (
            mode,
            workdir,
            share_specs,
            persist_size,
            claude_args,
            supervise_spec,
            remote,
            fresh,
        ) = parse_args(sys.argv[1:])
        profile = "remote" if remote else "normal"

        if fresh and not remote:
            sys.exit("luna-vm: --fresh is only valid with --remote")
        if remote and mode not in ("opencode", "up", "attach", "down", "status"):
            sys.exit("luna-vm: --remote only supports --opencode, up, attach, status, or down")
        if remote and share_specs:
            sys.exit("luna-vm: --remote cannot be combined with --share/--add-dir")

        xdg_data = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
        state_dir = os.path.join(xdg_data, "luna-vm")

        if mode == "_supervise":
            with open(supervise_spec, "r", encoding="utf-8") as f:
                spec = json.load(f)
            rc = run_vm_supervisor(
                state_dir=state_dir,
                workdir=spec["workdir"],
                extra_shares=spec["extra_shares"],
                persist_size=spec["persist_size"],
                daemon=True,
                ready_file=spec["ready_file"],
                profile=spec.get("profile", "normal"),
                fresh=bool(spec.get("fresh", False)),
            )
            sys.exit(rc)

        if mode == "status":
            print_status(state_dir)
            sys.exit(0)

        if mode == "down":
            stop_daemon(state_dir)
            sys.exit(0)

        if mode == "attach":
            if share_specs:
                sys.exit("luna-vm: --share cannot be used with --attach (shares must be attached at VM boot)")
            attach_vm(state_dir, claude_args, remote=remote)
            sys.exit(0)

        if mode == "up" or (remote and mode == "opencode"):
            resolved_workdir = detect_workdir(workdir)
            extra_shares = resolve_shares(share_specs)
            state, started = start_daemon(
                state_dir,
                resolved_workdir,
                extra_shares,
                persist_size,
                profile=profile,
                fresh=fresh,
            )
            if not started:
                print(f"luna-vm: already running on {state['workdir']}", file=sys.stderr)
            print_status(state_dir)
            sys.exit(0)

        running = load_running_state(state_dir)
        if running is not None:
            running_profile = running.get("profile", "normal")
            if running_profile != profile:
                sys.exit(
                    f"luna-vm: a {running_profile} luna-vm is already running; run 'luna-vm down' first"
                )
            attach_mode_to_running(running, mode, workdir, share_specs, claude_args)

        resolved_workdir = detect_workdir(workdir)
        extra_shares = resolve_shares(share_specs)

        if mode == "herdr":
            state, _ = start_daemon(state_dir, resolved_workdir, extra_shares, persist_size)
            attach_mode_to_running(state, "herdr", "", [], claude_args)

        def run_foreground(_state_data, ssh_opts, meta_dir):
            remote_cmd = build_agent_cmd(
                mode, "/workspace", extra_shares, meta_dir, claude_args, include_sync=False
            )
            return subprocess.run([SSH, "-t", *ssh_opts, "luna@localhost", remote_cmd]).returncode

        rc = run_vm_supervisor(
            state_dir=state_dir,
            workdir=resolved_workdir,
            extra_shares=extra_shares,
            persist_size=persist_size,
            daemon=False,
            on_ready=run_foreground,
        )
        sys.exit(rc)


    if __name__ == "__main__":
        main()
  ''
