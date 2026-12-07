# Full 13-subtest VM test of the mail module (modules/server/hosting/mail.nix),
# now against Stalwart 1.x. Ported from this same file's own 0.15.5 version
# (slice B3; reports/slice-b3.md says what each subtest proved and why; the
# behaviour table in plans/stalwart-1x-port-design.md section 2 is the
# checklist) plus the probe/diagnose helpers slice E1 proved against the real
# 1.x module in tests/hestia-mail-port-vm.nix, which this file now replaces
# outright - E1's own six checks are a strict subset of what is here, so
# nothing stays duplicated.
#
# The 1.x module renders no `services.stalwart.settings` tree at all (there is
# nothing to read back - every setting is a database object reached through
# `stalwart-cli`), so this file can no longer pull ports, paths or names out of
# `nodes.machine`'s evaluated config the way the 0.15.5 version did. Values
# with no option behind them any more (listener ports, `dataDir`, the
# secrets/runtime directories, the PostgreSQL role/database/pool limit) are
# copied from mail.nix's own internal constants instead, the same technique
# tests/hestia-mail-port-vm.nix already used - a change to one has to be
# echoed in the other by hand.
#
# Where this test's assertions differ from the 0.15.5 version's, it is because
# a live 1.x run said something different, not because the assertion was
# weakened to pass (plans/stalwart-1x-port-design.md and reports/slice-e1.md
# are the record of what changed and why); each is called out at the point it
# happens, with where it was measured.
#
# Not re-asserted here, for the same reason as the 0.15.5 version and B3's own
# report: the relay. It needs `hosting.mail.relay` set, which is not the
# configuration hosts/servers/hestia.nix runs, and Stalwart verifies an
# outbound certificate against compiled-in webpki roots only - a VM relay can
# only ever present a self-signed one.
#
# Needs KVM and about ten minutes:
#   nix build --no-link -L .#checks.x86_64-linux.hestia-mail-vm
{
  pkgs,
  lib,
  tools,
  upkgs,
}:
let
  domain = "vanwaaijproductions.com";
  hostName = "mail.${domain}";

  # What 1Password's fields hold in this test. `bounce`'s file ends in a
  # newline on purpose: systemd does not trim a credential and Stalwart
  # compares the file's bytes with the password as typed, so the module's
  # prepare script trims it - and this is the only way to prove that it does.
  passwords = {
    catchall = "catchall-pw-4f2a91";
    bounce = "bounce-pw-7c3e58";
    odoo = "odoo-pw-9b1d04";
    admin = "admin-pw-2e6f73";
  };

  secretFiles = {
    mailAccountCatchall = pkgs.writeText "mailAccountCatchall" passwords.catchall;
    mailAccountBounce = pkgs.writeText "mailAccountBounce" (passwords.bounce + "\n");
    mailAccountOdoo = pkgs.writeText "mailAccountOdoo" passwords.odoo;
    mailAdminPassword = pkgs.writeText "mailAdminPassword" passwords.admin;
  };

  # The path the real hosting.traefik.public defaults to
  # (${config.services.traefik.dataDir}/acme.json), so the export unit and the
  # path unit watch the file they watch in production.
  acmeStorage = "/var/lib/traefik/acme.json";

  # A self-signed pair for the mail host, and an ACME store in the shape
  # Traefik 3.7 writes: the PEM pair base64-encoded beside
  # `domain.main`/`domain.sans`. A second entry, for another host and with a
  # *different* pair, is in it so that exporting the wrong one would be
  # visible.
  acmeStore =
    generation:
    pkgs.runCommand "mail-acme-${generation}"
      {
        nativeBuildInputs = [
          pkgs.openssl
          pkgs.jq
        ];
      }
      ''
        mkdir -p $out
        for name in ${hostName} other.${domain}; do
          openssl req -x509 -newkey rsa:2048 -noenc -days 3650 \
            -subj "/CN=$name" -addext "subjectAltName=DNS:$name" \
            -keyout $out/$name.key.pem -out $out/$name.cert.pem 2>/dev/null
        done
        cp $out/${hostName}.cert.pem $out/cert.pem
        cp $out/${hostName}.key.pem $out/key.pem

        jq -n \
          --arg host ${hostName} \
          --arg cert "$(base64 -w0 < $out/${hostName}.cert.pem)" \
          --arg key "$(base64 -w0 < $out/${hostName}.key.pem)" \
          --arg other other.${domain} \
          --arg othercert "$(base64 -w0 < $out/other.${domain}.cert.pem)" \
          --arg otherkey "$(base64 -w0 < $out/other.${domain}.key.pem)" \
          '{ letsencrypt: {
               Account: { Email: "hostmaster@${domain}", Registration: { }, PrivateKey: "" },
               Certificates: [
                 { domain: { main: $host, sans: [ ] }, certificate: $cert, key: $key, Store: "default" },
                 { domain: { main: $other, sans: [ ] }, certificate: $othercert, key: $otherkey, Store: "default" }
               ] } }' > $out/acme.json
      '';

  # Generation 1 is in place before the first start; generation 2 is copied
  # over it later, which is what a renewal looks like to the path unit.
  acme1 = acmeStore "1";
  acme2 = acmeStore "2";

  # One client for everything the test talks to Stalwart with, unchanged from
  # the 0.15.5 version: it speaks IMAP/SMTP only, which 1.x did not change.
  # It prints a JSON object and exits 0 even when the server refuses
  # something, so the driver asserts on the reply; only `find --expect` exits
  # non-zero, so it can be waited on. Its ports and the mail host come from
  # the environment, set from mail.nix's own constants below, so this script
  # holds no port number of its own.
  mailprobe = pkgs.writers.writePython3Bin "mailprobe" { flakeIgnore = [ "E501" ]; } ''
    import argparse
    import email
    import hashlib
    import imaplib
    import json
    import os
    import smtplib
    import ssl
    import sys
    from base64 import b64encode

    HOST = os.environ.get("MAIL_HOST", "127.0.0.1")
    SMTP_PORT = int(os.environ["MAIL_SMTP_PORT"])
    SUBMISSION_PORT = int(os.environ["MAIL_SUBMISSION_PORT"])
    IMAPS_PORT = int(os.environ["MAIL_IMAPS_PORT"])
    # Named, not taken from socket.getfqdn(): upstream's own
    # `session.ehlo.reject-non-fqdn` is true on port 25, which would answer
    # every EHLO from a dotless VM host name with "550 5.5.0 Invalid EHLO domain".
    EHLO_NAME = "probe.example.org"


    def unverified():
        """A TLS client that accepts the self-signed pair the export unit wrote."""
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        return context


    def text(value):
        if isinstance(value, bytes):
            return value.decode("utf-8", "replace")
        return str(value)


    def message(sender, rcpt, subject):
        return (
            "From: <%s>\r\n"
            "To: <%s>\r\n"
            "Subject: %s\r\n"
            "\r\n"
            "body of %s\r\n"
        ) % (sender, rcpt, subject, subject)


    def inbox(login, password):
        """Log in over implicit TLS and return every message in INBOX."""
        conn = imaplib.IMAP4_SSL(HOST, IMAPS_PORT, ssl_context=unverified())
        status, _ = conn.login(login, password)
        select, data = conn.select("INBOX")
        raws = []
        if select == "OK":
            _, ids = conn.search(None, "ALL")
            for num in ids[0].split():
                _, parts = conn.fetch(num, "(RFC822)")
                for part in parts:
                    if isinstance(part, tuple):
                        raws.append(part[1].decode("utf-8", "replace"))
        conn.logout()
        return status, select, raws


    def subjects(raws):
        return [email.message_from_string(raw).get("Subject") or "" for raw in raws]


    def cmd_login(args):
        status, select, raws = inbox(args.login, args.password)
        return {"login": status, "select": select, "messages": len(raws), "subjects": subjects(raws)}


    def cmd_find(args):
        status, select, raws = inbox(args.login, args.password)
        hits = [raw for raw in raws if args.subject in (email.message_from_string(raw).get("Subject") or "")]
        out = {
            "login": status,
            "select": select,
            "messages": len(raws),
            "count": len(hits),
            "subjects": subjects(raws),
        }
        if args.dump and hits:
            out["raw"] = hits[0]
        return out


    def submission(args):
        conn = smtplib.SMTP(HOST, SUBMISSION_PORT, local_hostname=EHLO_NAME, timeout=60)
        conn.ehlo()
        conn.starttls(context=unverified())
        conn.ehlo()
        return conn


    def cmd_submit(args):
        conn = submission(args)
        out = {}
        try:
            out["auth"] = conn.login(args.login, args.password)[0]
            conn.sendmail(args.sender, [args.rcpt], message(args.sender, args.rcpt, args.subject))
            out["sent"] = True
        except smtplib.SMTPRecipientsRefused as err:
            out["sent"] = False
            out["refused"] = {k: [v[0], text(v[1])] for k, v in err.recipients.items()}
        except smtplib.SMTPResponseException as err:
            out["sent"] = False
            out["code"] = err.smtp_code
            out["reply"] = text(err.smtp_error)
        conn.close()
        return out


    def cmd_auth_mechanisms(args):
        """What AUTH submission offers and accepts before and after STARTTLS."""
        conn = smtplib.SMTP(HOST, SUBMISSION_PORT, local_hostname=EHLO_NAME, timeout=60)
        ehlo, _ = conn.ehlo()
        out = {
            "ehlo": ehlo,
            "features": sorted(conn.esmtp_features.keys()),
            "mechanisms_before_tls": conn.esmtp_features.get("auth", ""),
        }
        token = b64encode(("\0%s\0%s" % (args.login, args.password)).encode()).decode()
        code, reply = conn.docmd("AUTH", "PLAIN " + token)
        out["auth_code"] = code
        out["auth_reply"] = text(reply)
        conn.starttls(context=unverified())
        conn.ehlo()
        out["mechanisms_after_tls"] = conn.esmtp_features.get("auth", "")
        conn.close()
        return out


    def cmd_bad_password(args):
        conn = submission(args)
        out = {}
        try:
            conn.login(args.login, args.password)
            out["accepted"] = True
        except smtplib.SMTPAuthenticationError as err:
            out["accepted"] = False
            out["code"] = err.smtp_code
            out["reply"] = text(err.smtp_error)
        except smtplib.SMTPException as err:
            out["accepted"] = False
            out["exception"] = type(err).__name__
            out["detail"] = text(err)
        conn.close()
        return out


    def cmd_mail_from(args):
        """What MAIL FROM a signed-in account is allowed to use."""
        conn = submission(args)
        out = {"auth": conn.login(args.login, args.password)[0]}
        code, reply = conn.docmd("MAIL", "FROM:<%s>" % args.sender)
        out["code"] = code
        out["reply"] = text(reply)
        conn.close()
        return out


    def cmd_auth_rcpt(args):
        """A signed-in account on 587: does it get to name a recipient at another domain?"""
        conn = submission(args)
        out = {"auth": conn.login(args.login, args.password)[0]}
        mail_code, mail_reply = conn.docmd("MAIL", "FROM:<%s>" % args.sender)
        rcpt_code, rcpt_reply = conn.docmd("RCPT", "TO:<%s>" % args.rcpt)
        out["mail_code"] = mail_code
        out["rcpt_code"] = rcpt_code
        out["rcpt_reply"] = text(rcpt_reply)
        conn.docmd("RSET")
        conn.close()
        return out


    def cmd_rcpt(args):
        """An unauthenticated session on 25: which recipients it accepts."""
        conn = smtplib.SMTP(HOST, SMTP_PORT, local_hostname=EHLO_NAME, timeout=60)
        ehlo, _ = conn.ehlo()
        mail_code, mail_reply = conn.docmd("MAIL", "FROM:<%s>" % args.sender)
        rcpt_code, rcpt_reply = conn.docmd("RCPT", "TO:<%s>" % args.rcpt)
        out = {
            "ehlo": ehlo,
            "features": sorted(conn.esmtp_features.keys()),
            "mail_code": mail_code,
            "mail_reply": text(mail_reply),
            "rcpt_code": rcpt_code,
            "rcpt_reply": text(rcpt_reply),
        }
        conn.close()
        return out


    def cmd_send_25(args):
        conn = smtplib.SMTP(HOST, SMTP_PORT, local_hostname=EHLO_NAME, timeout=60)
        out = {}
        try:
            conn.ehlo()
            conn.sendmail(args.sender, [args.rcpt], message(args.sender, args.rcpt, args.subject))
            out["sent"] = True
        except smtplib.SMTPRecipientsRefused as err:
            out["sent"] = False
            out["refused"] = {k: [v[0], text(v[1])] for k, v in err.recipients.items()}
        except smtplib.SMTPResponseException as err:
            out["sent"] = False
            out["code"] = err.smtp_code
            out["reply"] = text(err.smtp_error)
        conn.close()
        return out


    def cmd_server_cert(args):
        """The certificate the TLS listener actually hands out."""
        pem = ssl.get_server_certificate((HOST, args.port))
        der = ssl.PEM_cert_to_DER_cert(pem)
        return {"sha256": hashlib.sha256(der).hexdigest(), "bytes": len(der)}


    def main():
        parser = argparse.ArgumentParser()
        sub = parser.add_subparsers(dest="command", required=True)

        def add(name, handler, *options):
            command = sub.add_parser(name)
            command.set_defaults(handler=handler)
            for option in options:
                command.add_argument(option)
            return command

        add("login", cmd_login, "--login", "--password")
        find = add("find", cmd_find, "--login", "--password", "--subject")
        find.add_argument("--expect", type=int)
        find.add_argument("--dump", action="store_true")
        add("submit", cmd_submit, "--login", "--password", "--sender", "--rcpt", "--subject")
        add("auth-mechanisms", cmd_auth_mechanisms, "--login", "--password")
        add("bad-password", cmd_bad_password, "--login", "--password")
        add("mail-from", cmd_mail_from, "--login", "--password", "--sender")
        add("auth-rcpt", cmd_auth_rcpt, "--login", "--password", "--sender", "--rcpt")
        add("rcpt", cmd_rcpt, "--sender", "--rcpt")
        add("send-25", cmd_send_25, "--sender", "--rcpt", "--subject")
        cert = add("server-cert", cmd_server_cert)
        cert.add_argument("--port", type=int, default=IMAPS_PORT)

        args = parser.parse_args()
        try:
            out = args.handler(args)
        except Exception as err:
            out = {"exception": type(err).__name__, "detail": text(err)}
        print(json.dumps(out, sort_keys=True))
        if getattr(args, "expect", None) is not None and out.get("count", 0) < args.expect:
            sys.exit(1)


    main()
  '';
in
{
  name = "hestia-mail-vm";

  node.specialArgs = {
    inherit tools upkgs;
    hostPlatform = {
      isLinux = true;
      isDarwin = false;
      isServer = true;
    };
  };

  nodes.machine = {
    imports = [
      ../modules/server/hosting/mail.nix
      {
        options = {
          hosting.traefik.public = {
            enable = lib.mkEnableOption "the stub of this host's public Traefik";
            acme.storage = lib.mkOption {
              type = lib.types.str;
              default = acmeStorage;
            };
            sites = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = { };
            };
          };
          services.onepassword-secrets = {
            secrets = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = { };
            };
            secretPaths = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
            };
          };
        };
      }
    ];

    # Smaller than the Odoo test's node: Stalwart keeps nothing in its own
    # process that PostgreSQL is not already keeping, and hestia's own
    # MemoryHigh for it is 256M (mail.nix's own default, slice E3b).
    virtualisation.cores = 2;
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    # Referenced by the test script only, so it has to be put in the VM's store.
    virtualisation.additionalPaths = [ acme2 ];

    hosting.traefik.public.enable = true;
    hosting.mail = {
      enable = true;
      inherit domain hostName;
      # Matches hosts/servers/hestia.nix as of 2026-12-02: no relay (see the
      # header - a VM relay can only ever present a self-signed certificate),
      # and outbound25Open so the module's own "Hetzner blocks 25" warning
      # does not fire for a reason that no longer applies to hestia. webmail
      # matches hestia too (slice E3b): the real pinned release, really
      # fetched at build time (a fixed-output derivation, so this VM's own
      # closure build needs network once, the same way every other
      # `fetchurl`/`fetchFromGitHub` in this flake does) and really served
      # from the Nix store with no further network access at runtime.
      webmail = "bulwark";
    };

    services.onepassword-secrets.secretPaths = lib.mapAttrs (_: file: "${file}") secretFiles;

    # Traefik is not run; this is its ACME store, in place before the first boot.
    systemd.tmpfiles.rules = [
      "d /var/lib/traefik 0700 root root -"
      "C ${acmeStorage} 0600 root root - ${acme1}/acme.json"
    ];

    environment.systemPackages = [
      mailprobe
      pkgs.openssl
      pkgs.iproute2
      pkgs.curl
      # Reads DKIM back the way an operator would (docs/mail.md, E3): there is
      # no file in the state directory for it any more.
      upkgs.stalwart-cli
    ];
  };

  # A second machine with nothing on it, to see the mail host's firewall from
  # the outside - the only place the difference between "bound on 127.0.0.1"
  # and "bound everywhere but filtered" is visible. Not named `probe`: the
  # driver puts every node name in the script's namespace, and `probe()` is
  # this test's own helper.
  nodes.outside = {
    virtualisation.memorySize = 512;
    networking.firewall.enable = false;
    environment.systemPackages = [
      mailprobe
      pkgs.netcat-gnu
    ];
  };

  testScript =
    { nodes, ... }:
    let
      host = nodes.machine;

      # Mirrored from mail.nix's own `let` block (see this file's header):
      # none of these has an option behind it any more, so there is nothing
      # on `host.*` to read them back from.
      smtpPort = 25;
      submissionPort = 587;
      imapsPort = 993;
      httpPort = 8080;
      dataDir = "/var/lib/stalwart";
      configFile = "${dataDir}/config.json";
      tlsDir = "${dataDir}/tls";
      dkimDir = "${dataDir}/dkim";
      secretsDir = "/run/stalwart/secrets";
      runtimeDir = "/run/stalwart";
      database = "stalwart";
      role = "stalwart";
      socketDir = "/run/postgresql";
      maxConnections = "8";

      # Still real options, unlike the constants above.
      selector = host.hosting.mail.dkim.selector;
      dkimKey = "${dkimDir}/${selector}.key";
      bulwarkVersion = host.hosting.mail.bulwark.version;

      unit = host.systemd.services.stalwart.serviceConfig;
      prepareScript = unit.ExecStartPre;

      probe = lib.concatStringsSep " " [
        "MAIL_SMTP_PORT=${toString smtpPort}"
        "MAIL_SUBMISSION_PORT=${toString submissionPort}"
        "MAIL_IMAPS_PORT=${toString imapsPort}"
        "mailprobe"
      ];
    in
    ''
      import base64
      import hashlib
      import json
      import ssl
      import urllib.parse

      PROBE = "${probe}"
      DOMAIN = "${domain}"
      JOURNAL = "/tmp/stalwart-journal.txt"
      SAVE_JOURNAL = "journalctl -u stalwart --no-pager > " + JOURNAL
      # Every password below exists in this test only; in production they are
      # 1Password fields that never reach the store.
      PW = {
          "catchall": "${passwords.catchall}",
          "bounce": "${passwords.bounce}",
          "odoo": "${passwords.odoo}",
          "admin": "${passwords.admin}",
      }
      PUBLIC_PORTS = [${toString smtpPort}, ${toString submissionPort}, ${toString imapsPort}]
      HTTP_PORT = ${toString httpPort}
      # The default listener set `insert_safe_defaults` inserts on any start
      # with zero NetworkListener objects (plans/stalwart-1x-port-design.md
      # section 1) - must never be reachable from outside, and must not even
      # be bound locally any more once the module's own restart-after-apply
      # step has run.
      DEFAULT_ONLY_PORTS = [465, 995, 4190, 443]
      # The only error-level events this VM may ever log, on the first start
      # or any later restart: the bundled web admin UI's fetch (bare
      # description "Resource error" - this VM has no internet; hestia does,
      # so it should not reproduce there - module header, "Not done in this
      # slice"). Confirmed live (slice E2, run 1) to recur on *every* start,
      # not just the first: mail.nix writes no `Application` object, so
      # `insert_safe_defaults` finds zero of them on every single boot and
      # reinserts its own GitHub-fetching default every time - unlike
      # `NetworkListener`, whose default this module *does* permanently
      # replace after the first successful apply. The module's own two
      # deliberate self-restarts ("Failed to start Stalwart 1.x mail
      # server...") are the other allowed marker, logged exactly at the first
      # install and never again.
      KNOWN_MARKERS = [
          "Resource error",
          "Failed to start Stalwart 1.x mail server",
      ]
      # The recovery administrator, authenticated the same way mail.nix's own
      # apply script authenticates (the module header, point 1) - used here
      # only to read DKIM back the way an operator would.
      CLI = "STALWART_URL=http://127.0.0.1:%d STALWART_USER=admin STALWART_PASSWORD='%s' stalwart-cli --no-color" % (
          HTTP_PORT,
          PW["admin"],
      )


      def diagnose(why: str) -> None:
          """Everything needed to read a failure of the next assertion."""
          print(f"--- {why} ---")
          print("rendered configuration: ${configFile}")
          print(machine.execute("systemctl status stalwart --no-pager -l")[1])
          print(machine.execute("systemctl status stalwart-tls --no-pager -l")[1])
          print(machine.execute("ss -ltnp")[1])
          print(machine.execute(
              "ls -la ${dataDir} ${dataDir}/tls ${dataDir}/dkim ${secretsDir} ${runtimeDir} 2>&1 || true"
          )[1])
          print(machine.execute("journalctl -u stalwart --no-pager | tail -150")[1])


      def probe_on(node, arguments: str, mail_host: str = "127.0.0.1") -> dict:
          """Run the mail client on `node` and return what it printed."""
          out = node.succeed(f"MAIL_HOST={mail_host} " + PROBE + " " + arguments)
          print(out)
          return json.loads(out)


      def probe(arguments: str) -> dict:
          """Run the mail client on the mail host itself."""
          return probe_on(machine, arguments)


      def cli_json(arguments: str):
          """Run stalwart-cli as the recovery administrator and parse its --json output."""
          out = machine.succeed(f"{CLI} " + arguments)
          print(out)
          return json.loads(out)


      def port_up(port: int) -> str:
          """A command that is true exactly when something listens on `port`.

          awk drains ss's output, so there is no early exit for pipefail to
          trip over, and `$4` is ss's local address:port column.
          """
          return (
              f"ss -Hltn | awk -v want={port}"
              " '{ n = split($4, a, \":\"); if (a[n] == want) found = 1 } END { exit !found }'"
          )


      def listeners() -> dict:
          """Every listening socket on the machine, as port -> [address, ...]."""
          out = machine.succeed("ss -Hltn")
          print(out)
          found = {}
          for line in out.splitlines():
              if not line.strip():
                  continue
              socket = line.split()[3]
              address, _, port = socket.rpartition(":")
              found.setdefault(int(port), []).append(address.strip("[]"))
          return found


      def stalwart_started() -> str:
          return machine.succeed(
              "systemctl show -p ExecMainStartTimestampMonotonic --value stalwart"
          ).strip()


      def wait_until_ready(timeout: int = 240) -> None:
          """Wait until Stalwart is actually serving - never `wait_for_unit` for
          this: Type=notify only reports active once the *last* of up to three
          process starts (the bootstrap-mode race, then the deliberate
          NetworkListener-cleanup restart - both expected on a fresh install,
          module header) has applied its plan, but the listeners are the
          stronger, protocol-level readiness signal this test actually needs.
          """
          try:
              for port in PUBLIC_PORTS + [HTTP_PORT]:
                  machine.wait_until_succeeds(port_up(port), timeout=timeout)
          except Exception:
              diagnose("a listener never appeared")
              raise


      def stalwart_errors() -> list:
          """Every event Stalwart logged at error level, from the journal
          tracer (crates/common/src/telemetry/tracers/journald.rs maps
          Stalwart's own levels onto journald priorities - unchanged from
          0.15.5, re-read from the 1.2.0 source)."""
          return [
              line
              for line in machine.succeed(
                  "journalctl -u stalwart -p err --no-pager -o cat -q"
              ).splitlines()
              if line.strip() and line.strip() != "-- No entries --"
          ]


      def psql(query: str) -> str:
          """Run a query as PostgreSQL's superuser over the same unix socket."""
          encoded = base64.b64encode(query.encode()).decode()
          machine.succeed(
              f"echo {encoded} | base64 -d > /tmp/query.sql && chmod 0644 /tmp/query.sql"
          )
          return machine.succeed(
              "su -s /bin/sh postgres -c 'psql -At -d ${database} -f /tmp/query.sql'"
          )


      def der_sha256(path: str) -> str:
          """The fingerprint of a certificate in the host's store, for comparison
          with the one the listener hands out."""
          with open(path) as handle:
              return hashlib.sha256(ssl.PEM_cert_to_DER_cert(handle.read())).hexdigest()


      machine.start()
      machine.wait_for_unit("postgresql.target")
      try:
          machine.wait_for_unit("stalwart.service", timeout=180)
      except Exception:
          diagnose("stalwart never reached active, surviving the bootstrap-mode race")
          raise

      with subtest(
          "the configuration parses; only the documented listeners bind; the journal carries real detail"
      ):
          wait_until_ready()
          assert machine.succeed("systemctl is-active stalwart").strip() == "active"

          bound = listeners()
          for port in PUBLIC_PORTS:
              assert port in bound, bound
              assert any(
                  address in ("*", "0.0.0.0", "::") for address in bound[port]
              ), f"{port} is not bound on a public address: {bound}"
          assert bound.get(HTTP_PORT) == ["127.0.0.1"], bound
          for port in DEFAULT_ONLY_PORTS:
              assert port not in bound, f"a default-only listener ({port}) is still bound: {bound}"

          # Unlike 0.15.5, there is no "database key defined in local
          # configuration" concept to count any more: every setting is a
          # database object now, nothing is "local".
          first_start = stalwart_errors()
          print(f"error-level events at the first start: {first_start}")
          bad = [line for line in first_start if not any(marker in line for marker in KNOWN_MARKERS)]
          assert not bad, f"unexpected error-level journal entries: {bad}"
          machine.succeed(SAVE_JOURNAL)

          # journald drops every keyed field of a Stalwart event (field names
          # must be A-Z/0-9/_, Stalwart's own are camelCase - unchanged from
          # 0.15.5, re-read from the 1.2.0 source), so `-p err -o cat` above
          # shows bare descriptions only. The console tracer mail.nix's main
          # plan reconciles into existence writes the whole line, keys
          # included, to stderr, which systemd also puts in the journal -
          # this is the proof that the Tracer object actually exists (the
          # server's own default is a single tracer to a *file*, never the
          # journal at all - a new requirement 1.x adds that 0.15.5 never had).
          full_journal = machine.succeed(f"cat {JOURNAL}")
          detailed = [
              line
              for line in full_journal.splitlines()
              if ("ERROR" in line or "WARN" in line) and " = " in line
          ]
          assert detailed, "no warning/error event carries a keyed detail - the console tracer may be missing"
          print(f"a detailed event (proves the console tracer is in effect): {detailed[0]}")

      with subtest("the certificate Traefik obtained is the one Stalwart serves"):
          try:
              machine.wait_until_succeeds(
                  "test -s ${tlsDir}/cert.pem && test -s ${tlsDir}/key.pem", timeout=60
              )
          except Exception:
              diagnose("the certificate was never exported")
              raise
          assert machine.succeed("systemctl show -p Result --value stalwart-tls").strip() == "success"
          # The pair in the store, not the other host's pair that is beside it.
          machine.succeed("cmp ${tlsDir}/cert.pem ${acme1}/cert.pem")
          machine.succeed("cmp ${tlsDir}/key.pem ${acme1}/key.pem")
          machine.fail("cmp -s ${tlsDir}/cert.pem ${acme1}/other.${domain}.cert.pem")
          modes = machine.succeed("stat -c '%n %U %G %a' ${tlsDir}/cert.pem ${tlsDir}/key.pem")
          print(modes)
          assert modes.splitlines()[0].endswith("stalwart stalwart 444")
          assert modes.splitlines()[1].endswith("stalwart stalwart 400")
          served = probe("server-cert --port ${toString imapsPort}")
          assert served.get("sha256") == der_sha256("${acme1}/cert.pem"), served

      with subtest("the memory directory: IMAP login and delivery; the Odoo-facing mailboxes exist"):
          session = probe(f"login --login catchall --password '{PW['catchall']}'")
          assert session.get("login") == "OK", session
          assert session.get("select") == "OK", session
          wrong = probe("login --login catchall --password wrong-password")
          assert wrong.get("login") != "OK", wrong

          token = "probe-delivery-first"
          sent = probe(
              f"submit --login odoo --password '{PW['odoo']}'"
              f" --sender odoo@{DOMAIN} --rcpt catchall@{DOMAIN} --subject {token}"
          )
          assert sent.get("auth") == 235, sent
          assert sent.get("sent") is True, sent
          try:
              machine.wait_until_succeeds(
                  PROBE + f" find --login catchall --password '{PW['catchall']}'"
                  f" --subject {token} --expect 1",
                  timeout=120,
              )
          except Exception:
              diagnose("the submitted message never arrived")
              print(probe(f"find --login catchall --password '{PW['catchall']}' --subject {token}"))
              raise
          delivered = probe(
              f"find --login catchall --password '{PW['catchall']}' --subject {token} --dump"
          )
          assert delivered.get("count") == 1, delivered
          assert "body of " + token in delivered.get("raw", ""), delivered

      with subtest("PostgreSQL over the unix socket, under the unit's sandbox"):
          bound = listeners()
          for address in bound.get(5432, []):
              assert address in ("127.0.0.1", "::1"), bound
          tables = psql(
              "select tablename from pg_tables where schemaname = 'public' order by 1"
          )
          print(tables)
          assert [t for t in tables.splitlines() if t.strip()] != [], tables
          connections = psql(
              "select count(*) from pg_stat_activity"
              " where datname = '${database}' and usename = '${role}'"
              " and client_addr is null"
          ).strip()
          print(f"socket connections of ${role} to ${database}: {connections}")
          assert 0 < int(connections) <= ${maxConnections}, connections
          machine.succeed("test -S ${socketDir}/.s.PGSQL.5432")

      with subtest(
          "the secrets: never written to the store, never on a command line, trimmed, and fail-closed"
      ):
          for password in PW.values():
              machine.fail(f"grep -F '{password}' ${configFile}")
          print(machine.succeed("stat -c '%n %U %G %a %s' ${secretsDir}/*"))
          for secret, password in (
              ("mailAccountCatchall", PW["catchall"]),
              ("mailAccountBounce", PW["bounce"]),
              ("mailAccountOdoo", PW["odoo"]),
              ("mailAdminPassword", PW["admin"]),
          ):
              assert machine.succeed(f"stat -c %a ${secretsDir}/{secret}").strip() == "400"
              machine.succeed(
                  f"printf '%s' '{password}' > /tmp/want-{secret}"
                  f" && cmp /tmp/want-{secret} ${secretsDir}/{secret}"
              )
          # bounce's "1Password field" ends in a newline; the copy the prepare
          # script makes is exactly one byte shorter, and that mailbox logs in
          # with the trimmed password - the regression test for the trim.
          machine.succeed(
              "test $(stat -c %s ${secretFiles.mailAccountBounce})"
              " -eq $(( $(stat -c %s ${secretsDir}/mailAccountBounce) + 1 ))"
          )
          trimmed = probe(f"login --login bounce --password '{PW['bounce']}'")
          assert trimmed.get("login") == "OK", trimmed

          # The one secret with no File/EnvironmentVariable indirection at all
          # (module header, point 2 - PasswordCredential.secret is a plain
          # string): the rendered plan under /run genuinely holds it for a
          # while. Mitigated, not eliminated: tmpfs, 0400, never passed as a
          # command-line argument to anything (ExecStartPre/Post only ever
          # read it from this file or from STALWART_PASSWORD in the
          # environment) and never logged.
          assert machine.succeed("stat -c %a ${runtimeDir}/plan-main.ndjson").strip() == "400"
          machine.succeed("ps -eo args > /tmp/ps.txt")
          machine.succeed(SAVE_JOURNAL)
          for password in PW.values():
              machine.fail(f"grep -F '{password}' /tmp/ps.txt")
              machine.fail(f"grep -F '{password}' {JOURNAL}")

          # No credential, no start: the pre-start script refuses before it
          # writes anything, so the running service is untouched.
          machine.succeed("mkdir -p /tmp/empty-creds")
          status, output = machine.execute(
              "CREDENTIALS_DIRECTORY=/tmp/empty-creds ${prepareScript} 2>&1"
          )
          print(output)
          assert status == 1, status
          assert "refusing to start with an unset password" in output, output
          assert machine.succeed("systemctl is-active stalwart").strip() == "active"

      with subtest("two restarts in a row, with the key and the mailbox intact"):
          key_before = machine.succeed("sha256sum ${dkimKey}").split()[0]
          for attempt in (1, 2):
              machine.succeed("systemctl restart stalwart")
              machine.wait_for_unit("stalwart.service")
              wait_until_ready()
              assert machine.succeed("systemctl is-active stalwart").strip() == "active", attempt
          assert machine.succeed("sha256sum ${dkimKey}").split()[0] == key_before
          survived = probe(
              f"find --login catchall --password '{PW['catchall']}' --subject probe-delivery-first"
          )
          assert survived.get("count") == 1, survived
          # A manual restart is not a fresh install: config.json already
          # exists (the bootstrap apply is a harmless no-op) and the main
          # plan already matches the registry (no NetworkListener cleanup to
          # trigger a self-restart), so nothing may appear at error level
          # that is not one of the two markers every start can log (KNOWN_MARKERS).
          added = [line for line in stalwart_errors() if line not in first_start]
          bad = [line for line in added if not any(marker in line for marker in KNOWN_MARKERS)]
          assert not bad, f"unexpected new error-level entries after two restarts: {bad}"

      with subtest(
          "a plan change takes effect in the RUNNING process after a restart, not just the database (slice F1)"
      ):
          # Reproduces hestia's incident directly (found live, 2026-12-07; PR
          # #22, module header point 4): write a registry value straight to
          # the database, with no reload - the same "config.json says X, the
          # running process still does Y" gap that let a stale
          # MtaStageRcpt.allowRelaying survive a rebuild that had already
          # fixed it. A plain `constExpr "false"`, the same shape
          # tools/mailPlan.nix's own `constExpr` helper renders - this is a
          # hand-written plan, not a call into that module.
          bad_relay_plan = (
              json.dumps(
                  {
                      "@type": "update",
                      "object": "MtaStageRcpt",
                      "value": {"allowRelaying": {"match": {}, "else": "false"}},
                  }
              )
              + "\n"
          )
          encoded = base64.b64encode(bad_relay_plan.encode()).decode()
          machine.succeed(f"echo {encoded} | base64 -d > /tmp/bad-relay-plan.ndjson")
          machine.succeed(f"{CLI} apply --file /tmp/bad-relay-plan.ndjson")

          # The restart the fresh process needs to ever see the bad value at
          # all (ExecStart loads Core from whatever the database holds the
          # moment the process starts) - and, with slice F1's fix, also the
          # one call that then corrects it again before this subtest's own
          # assertions run: ExecStartPost re-applies the module's own correct
          # main plan on every start (unchanged) and now reloads Core
          # afterwards too, so the fresh process ends this restart already
          # serving the right value, not next start's.
          machine.succeed("systemctl restart stalwart")
          machine.wait_for_unit("stalwart.service")
          wait_until_ready()
          assert machine.succeed("systemctl is-active stalwart").strip() == "active"

          fixed = probe(
              f"auth-rcpt --login odoo --password '{PW['odoo']}'"
              f" --sender odoo@{DOMAIN} --rcpt someone@example.net"
          )
          assert fixed.get("rcpt_code") == 250, fixed

          # No regression on the half the incident's own fix (PR #22) had to
          # keep closed: still no open relay for a signed-out session.
          unauth = probe("rcpt --sender outsider@example.org --rcpt someone@example.net")
          assert unauth.get("mail_code") == 250, unauth
          assert 500 <= unauth.get("rcpt_code", 0) < 600, unauth

      with subtest("the submission policy on 587 and the open relay on 25"):
          # 0.15.5's `session.auth.mechanisms` had two branches - PLAIN/LOGIN
          # only under `local_port != 25 && is_tls`, the two OAuth mechanisms
          # under `local_port != 25` alone - so 587 still advertised AUTH
          # before STARTTLS (with mechanisms this host has no issuer for) and
          # refused a password mechanism with "554 5.7.8 mechanism not
          # supported". This module sets no mechanism list of its own (never
          # did, 0.15.5 or 1.x - purely upstream's own default), and live
          # (slice E2, run 2) 1.x's default advertises *no* AUTH at all before
          # STARTTLS (no "auth" in the EHLO features), so an AUTH attempt gets
          # "503 5.5.1 AUTH not allowed" instead - a different but equally
          # conclusive refusal. After STARTTLS the result both versions agree
          # on: PLAIN and LOGIN become available.
          mechanisms = probe(f"auth-mechanisms --login odoo --password '{PW['odoo']}'")
          assert "starttls" in mechanisms.get("features", []), mechanisms
          assert "auth" not in [f.lower() for f in mechanisms.get("features", [])], mechanisms
          after = mechanisms.get("mechanisms_after_tls", "").lower()
          assert "plain" in after and "login" in after, mechanisms
          assert mechanisms.get("auth_code") == 503, mechanisms
          assert "5.5.1" in mechanisms.get("auth_reply", ""), mechanisms
          wrong = probe("bad-password --login odoo --password not-the-password")
          assert wrong.get("accepted") is False, wrong
          assert wrong.get("code") == 535, wrong
          # Unauthenticated on 25: a real mailbox of the domain is taken,
          # another domain's is not (no open relay).
          local = probe(f"rcpt --sender outsider@example.org --rcpt bounce@{DOMAIN}")
          assert local.get("mail_code") == 250, local
          assert local.get("rcpt_code") == 250, local
          relay = probe("rcpt --sender outsider@example.org --rcpt someone@example.net")
          assert relay.get("mail_code") == 250, relay
          assert 500 <= relay.get("rcpt_code", 0) < 600, relay
          # ... but a signed-in account may name a recipient at another domain
          # (RCPT only, no DATA: nothing is queued for a delivery this VM cannot
          # make). A constant `allowRelaying = false` refused exactly this on
          # hestia's first real use (a webmail reply and every Odoo mail to a
          # customer), and nothing here caught it because every submission above
          # went to a local mailbox.
          for login in ("odoo", "catchall"):
              out = probe(
                  f"auth-rcpt --login {login} --password '{PW[login]}'"
                  f" --sender {login}@{DOMAIN} --rcpt someone@example.net"
              )
              assert out.get("rcpt_code") == 250, (login, out)

      with subtest(
          "no domain-wide catch-all; the exact address and sub-addressing still deliver"
      ):
          # Domain.catchAllAddress is simply absent (tools/mailPlan.nix),
          # same owner decision as 0.15.5 (Q19). The enhanced status code 1.x
          # gives for an unclaimed recipient differs from 0.15.5's: measured
          # live (reports/slice-e1.md, run 3) as 550 5.1.1 "Mailbox does not
          # exist", not 550 5.1.2 - the log is the authority, so this
          # assertion follows it rather than the 0.15.5-era value.
          unclaimed_25 = probe(f"rcpt --sender outsider@example.org --rcpt nobody-at-all@{DOMAIN}")
          assert unclaimed_25.get("mail_code") == 250, unclaimed_25
          assert unclaimed_25.get("rcpt_code") == 550, unclaimed_25
          assert "5.1.1" in unclaimed_25.get("rcpt_reply", ""), unclaimed_25

          unclaimed_submit = probe(
              f"submit --login odoo --password '{PW['odoo']}'"
              f" --sender odoo@{DOMAIN} --rcpt nobody-at-all@{DOMAIN} --subject probe-unclaimed"
          )
          assert unclaimed_submit.get("sent") is False, unclaimed_submit
          refused = unclaimed_submit.get("refused", {})
          assert f"nobody-at-all@{DOMAIN}" in refused, unclaimed_submit
          refused_code, refused_reply = refused[f"nobody-at-all@{DOMAIN}"]
          assert refused_code == 550, unclaimed_submit
          assert "5.1.1" in refused_reply, unclaimed_submit

          routes = {
              "probe-subaddressed": f"catchall+invoices@{DOMAIN}",
              "probe-exact-bounce": f"bounce@{DOMAIN}",
          }
          for token, rcpt in routes.items():
              sent = probe(
                  f"submit --login odoo --password '{PW['odoo']}'"
                  f" --sender odoo@{DOMAIN} --rcpt {rcpt} --subject {token}"
              )
              assert sent.get("sent") is True, (token, sent)
          for login, token in (
              ("catchall", "probe-subaddressed"),
              ("bounce", "probe-exact-bounce"),
          ):
              machine.wait_until_succeeds(
                  PROBE + f" find --login {login} --password '{PW[login]}'"
                  f" --subject {token} --expect 1",
                  timeout=120,
              )
          wrong_box = probe(
              f"find --login catchall --password '{PW['catchall']}' --subject probe-exact-bounce"
          )
          assert wrong_box.get("count") == 0, wrong_box

      with subtest("must-match-sender: only the submission account is exempt"):
          allowed = probe(
              f"mail-from --login odoo --password '{PW['odoo']}' --sender bounce@{DOMAIN}"
          )
          assert allowed.get("code") == 250, allowed
          refused = probe(
              f"mail-from --login bounce --password '{PW['bounce']}' --sender odoo@{DOMAIN}"
          )
          assert refused.get("code") == 501, refused
          assert "5.5.4" in refused.get("reply", ""), refused

      with subtest("DKIM: the published record is the key, and the mail is signed"):
          want = machine.succeed(
              "openssl pkey -in ${dkimKey} -pubout -outform PEM"
              " | grep -v -- ----- | tr -d '\\n'"
          ).strip()
          # No file to read any more (DKIM is a database object, not a
          # `mail.dns` file - design doc section 1): `stalwart-cli query` for
          # the id, then `get` for the `publicKey` field, same two commands
          # mail.nix's own prepare script tells the operator to run
          # (docs/mail.md, E3).
          try:
              records = cli_json("query DkimSignature --json")
          except Exception:
              diagnose("stalwart-cli could not query DkimSignature")
              raise
          # Found live (run 5): with exactly one match, `query --json` hands
          # back the bare object itself, not a list or an {"items": [...]}
          # wrapper - there is only ever one DkimSignature here, so that is
          # the only shape this has to handle.
          if isinstance(records, list):
              items = records
          elif isinstance(records, dict) and ("items" in records or "data" in records):
              items = records.get("items", records.get("data", []))
          elif isinstance(records, dict) and "id" in records:
              items = [records]
          else:
              items = []
          assert len(items) == 1, records
          dkim_id = items[0].get("id") or items[0].get("Id")
          assert dkim_id, items[0]
          # `publicKey` is absent from a bare `get --json`'s output (found
          # live, run 5: the object came back with every *input* field -
          # domainId, selector, @type, id, stage - but not this read-only,
          # computed one). Tries an explicit `--fields` request first (a
          # computed field may only be resolved when asked for by name);
          # falls back to the human-readable renderer's "Public Key:" line,
          # the recipe the design doc's own live check and mail.nix's own
          # prepare script already point the operator at (docs/mail.md, E3).
          json_attempt = {}
          try:
              json_attempt = cli_json(f"get DkimSignature {dkim_id} --fields publicKey --json")
          except Exception as err:
              print(f"get --fields publicKey --json failed: {err}")
          public_key = json_attempt.get("publicKey") or json_attempt.get("PublicKey")

          text_out = ""
          if not public_key:
              text_out = machine.succeed(f"{CLI} get DkimSignature {dkim_id}")
              print(text_out)
              lines = text_out.splitlines()
              pk_idx = next((i for i, line in enumerate(lines) if "public key" in line.lower()), None)
              if pk_idx is not None:
                  head = lines[pk_idx].split(":", 1)
                  collected = [head[1].strip()] if len(head) > 1 and head[1].strip() else []
                  for line in lines[pk_idx + 1 :]:
                      if not line.strip():
                          break
                      if ":" in line and not line.startswith((" ", "\t")):
                          break
                      collected.append(line.strip())
                  public_key = "".join(collected)

          assert public_key, (json_attempt, text_out)
          assert public_key.replace("\n", "") == want, (public_key, want)

          # The signature name the module declares is the one Stalwart's own
          # default signing expression builds for a local sender domain, so a
          # submitted message comes out signed without any further setting.
          signed = probe(
              f"find --login catchall --password '{PW['catchall']}'"
              f" --subject probe-delivery-first --dump"
          )
          raw = signed.get("raw", "")
          assert "DKIM-Signature:" in raw, raw[:2000]
          assert f"d={DOMAIN}" in raw, raw[:2000]
          assert "s=${selector}" in raw, raw[:2000]

      with subtest(
          "Bulwark Lite: the Application is mounted at /webmail, and JMAP answers a signed-in account on the same origin"
      ):
          BULWARK_VERSION = "${bulwarkVersion}"
          machine.succeed(
              "curl -s -D /tmp/webmail-headers.txt -o /tmp/webmail-index.html"
              " http://127.0.0.1:${toString httpPort}/webmail/"
          )
          headers = machine.succeed("cat /tmp/webmail-headers.txt")
          print(headers)
          assert headers.splitlines()[0].split() == ["HTTP/1.1", "200", "OK"], headers
          assert "content-type: text/html" in headers.lower(), headers
          body = machine.succeed("cat /tmp/webmail-index.html")
          assert BULWARK_VERSION in body, (
              f"served index.html does not carry the pinned Bulwark version {BULWARK_VERSION}"
          )

          # "A request for /webmail is redirected to /webmail/" (LITE-README.md
          # "Choosing the prefix").
          redirect_code = machine.succeed(
              "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:${toString httpPort}/webmail"
          ).strip()
          redirect_to = machine.succeed(
              "curl -s -o /dev/null -w '%{redirect_url}' http://127.0.0.1:${toString httpPort}/webmail"
          ).strip()
          print(f"/webmail -> {redirect_code} {redirect_to}")
          assert redirect_code.startswith("3"), redirect_code
          assert redirect_to.endswith("/webmail/"), redirect_to

          # The JMAP session resource, over HTTP Basic auth directly against
          # the same origin Bulwark Lite talks to - the brief's own fallback
          # ("a plain curl-style JMAP basic-auth request is acceptable if
          # that is what Lite does") for "sign in the way the browser client
          # does it": Bulwark's real token exchange (/api/auth, /auth/token,
          # see below) is Stalwart's own endpoint, undocumented by Bulwark.
          session = machine.succeed(
              "curl -s -u 'catchall:${passwords.catchall}'"
              " http://127.0.0.1:${toString httpPort}/jmap/session"
          )
          print(session)
          session_json = json.loads(session)
          assert "apiUrl" in session_json, session_json

          wrong_code = machine.succeed(
              "curl -s -o /dev/null -w '%{http_code}' -u 'catchall:wrong-password'"
              " http://127.0.0.1:${toString httpPort}/jmap/session"
          ).strip()
          assert wrong_code in ("401", "403"), wrong_code

          # Observational only (not central to the brief's own list, and not
          # otherwise exercised anywhere in this repo): prints what Stalwart
          # actually answers rather than asserting a guessed status code.
          well_known_code = machine.succeed(
              "curl -s -o /dev/null -w '%{http_code}' -u 'catchall:${passwords.catchall}'"
              " http://127.0.0.1:${toString httpPort}/.well-known/jmap"
          ).strip()
          print(f".well-known/jmap -> {well_known_code}")

          # Bulwark's real sign-in path (LITE-README.md "Sign-in": passwords
          # go to Stalwart's own /api/auth) turned out, reading Stalwart's
          # own source (the real 1.2.0 source this VM's own closure already
          # built from - crates/http/src/auth/oauth/auth.rs's `LoginRequest`
          # enum, `#[serde(tag = "type", rename_all = "camelCase")]`), to be
          # the full OAuth2 authorization-code+PKCE flow, not a bare
          # credential check: `authorize_code` validates the embedded OAuth
          # `query` (client_id, redirect_uri, response_type, state, PKCE)
          # *before* ever looking at the password (same file,
          # `validate_login_query` runs first and short-circuits on
          # failure). This host registers no OAuthClient for
          # "bulwark-webmail" (hosting.mail.webmail carries no SSO option),
          # so the honest live answer is a clean `invalid`/`redirect`
          # LoginResponse at the client-resolution step, never reaching the
          # password - the JMAP Basic-auth check above is what already
          # proves the credential itself is good. What matters here, found
          # live (run 3): a body missing the `type` discriminator made
          # Stalwart log a "Bad resource parameters" JSON-deserialization
          # error that then failed the *next* subtest's "no new errors"
          # check - the real shape above must not do that again, checked
          # directly in this subtest rather than hoping the next one stays
          # quiet.
          before_api_auth = stalwart_errors()
          api_auth_query = (
              "client_id=bulwark-webmail"
              "&redirect_uri=" + urllib.parse.quote("https://${hostName}/webmail/", safe="")
              + "&response_type=code&state=e3b-test-state"
              "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
              "&code_challenge_method=S256"
          )
          api_auth_body = json.dumps(
              {
                  "type": "authCode",
                  "accountName": "catchall@${domain}",
                  "accountSecret": "${passwords.catchall}",
                  "query": api_auth_query,
              }
          )
          machine.succeed(
              "cat > /tmp/api-auth-body.json <<'JSONEOF'\n" + api_auth_body + "\nJSONEOF"
          )
          api_auth_code = machine.succeed(
              "curl -s -o /tmp/api-auth.json -w '%{http_code}'"
              " -H 'Content-Type: application/json'"
              " --data-binary @/tmp/api-auth-body.json"
              " http://127.0.0.1:${toString httpPort}/api/auth"
          ).strip()
          api_auth_response = machine.succeed("cat /tmp/api-auth.json")
          print(f"/api/auth -> {api_auth_code}: {api_auth_response}")
          api_auth_json = json.loads(api_auth_response)
          assert "type" in api_auth_json, api_auth_json
          added_by_api_auth = [line for line in stalwart_errors() if line not in before_api_auth]
          assert not added_by_api_auth, (
              f"/api/auth logged a new error-level event: {added_by_api_auth}"
          )

          # Restarting again must not make the Application/Action ops this
          # module now sends on every start (mail.nix header: "cheap enough
          # to run unconditionally on every start") log anything new - the
          # idempotency story the design doc asked for, now covering this
          # object too.
          before_restart = stalwart_errors()
          machine.succeed("systemctl restart stalwart")
          machine.wait_for_unit("stalwart.service")
          wait_until_ready()
          still_mounted = machine.succeed(
              "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:${toString httpPort}/webmail/"
          ).strip()
          assert still_mounted == "200", still_mounted
          added = [line for line in stalwart_errors() if line not in before_restart]
          bad = [line for line in added if not any(marker in line for marker in KNOWN_MARKERS)]
          assert not bad, f"unexpected new error-level entries after re-mounting Bulwark: {bad}"

      with subtest("the certificate export is idempotent, and a renewal restarts once"):
          started = stalwart_started()
          machine.succeed("systemctl start stalwart-tls")
          assert machine.succeed("systemctl show -p Result --value stalwart-tls").strip() == "success"
          assert stalwart_started() == started, "an unchanged ACME store restarted Stalwart"
          machine.succeed("cp ${acme2}/acme.json ${acmeStorage}")
          try:
              machine.wait_until_succeeds("cmp ${tlsDir}/cert.pem ${acme2}/cert.pem", timeout=60)
          except Exception:
              diagnose("the renewed certificate was not exported")
              raise
          machine.wait_for_unit("stalwart.service")
          wait_until_ready()
          assert stalwart_started() != started, "the renewal did not restart Stalwart"
          renewed = probe("server-cert --port ${toString imapsPort}")
          assert renewed.get("sha256") == der_sha256("${acme2}/cert.pem"), renewed
          added = [line for line in stalwart_errors() if line not in first_start]
          bad = [line for line in added if not any(marker in line for marker in KNOWN_MARKERS)]
          assert not bad, f"unexpected new error-level entries after the renewal restart: {bad}"

      with subtest("the firewall, seen from another machine"):
          outside.start()
          outside.wait_for_unit("multi-user.target")
          for port in PUBLIC_PORTS:
              outside.succeed(f"nc -z -w 5 machine {port}")
          for port in [HTTP_PORT, 5432] + DEFAULT_ONLY_PORTS:
              outside.fail(f"nc -z -w 5 machine {port}")
          remote = probe_on(
              outside,
              f"rcpt --sender outsider@example.org --rcpt bounce@{DOMAIN}",
              mail_host="machine",
          )
          assert remote.get("ehlo") == 250, remote
          assert remote.get("rcpt_code") == 250, remote
          remote_unclaimed = probe_on(
              outside,
              f"rcpt --sender outsider@example.org --rcpt nobody-at-all@{DOMAIN}",
              mail_host="machine",
          )
          assert remote_unclaimed.get("rcpt_code") == 550, remote_unclaimed
          assert "5.1.1" in remote_unclaimed.get("rcpt_reply", ""), remote_unclaimed
          remote_relay = probe_on(
              outside,
              "rcpt --sender outsider@example.org --rcpt someone@example.net",
              mail_host="machine",
          )
          assert 500 <= remote_relay.get("rcpt_code", 0) < 600, remote_relay

      with subtest("what a message from the internet does on 25"):
          # Informational, and deliberately last: an unauthenticated message
          # has no SPF, DKIM or DMARC to show in a VM with no DNS, so the spam
          # filter's verdict here says nothing about the real host. What the
          # module owns - that the recipient is accepted - is asserted above.
          inbound = probe(
              f"send-25 --sender outsider@example.org --rcpt catchall@{DOMAIN}"
              " --subject probe-from-the-internet"
          )
          print(f"an unauthenticated message for catchall@: {inbound}")
          if inbound.get("sent") is True:
              machine.wait_until_succeeds(
                  PROBE + f" find --login catchall --password '{PW['catchall']}'"
                  " --subject probe-from-the-internet --expect 1",
                  timeout=120,
              )
          mem = machine.succeed(
              "systemctl show stalwart -p MemoryPeak -p MemoryCurrent -p MemoryHigh"
          )
          print(mem)
          try:
              stats = dict(line.split("=", 1) for line in mem.strip().splitlines())
              peak, current, high = (
                  int(stats["MemoryPeak"]),
                  int(stats["MemoryCurrent"]),
                  int(stats["MemoryHigh"]),
              )
              # MemoryPeak tracks the cgroup's memory.peak, which counts
              # *reclaimable page cache* too (file-backed pages Stalwart's
              # own HTTP server and the two mounted Applications' files sit
              # in) - found live, slice E3b: raising MemoryHigh from 384M to
              # 448M moved MemoryPeak up by almost exactly the same amount,
              # the signature of cache the kernel is willing to grow into
              # whatever room MemoryHigh leaves, then reclaim under
              # pressure, not of Stalwart's own process leaking. The
              # property this unit actually cares about - is Stalwart
              # itself growing unbounded - is its anonymous memory
              # (`anon` + `shmem` in the cgroup's own memory.stat, which
              # excludes reclaimable file cache); that is asserted against
              # MemoryHigh below, instead of chasing Peak with the ceiling.
              cgroup = machine.succeed(
                  "systemctl show -p ControlGroup --value stalwart"
              ).strip()
              memory_stat = machine.succeed(f"cat /sys/fs/cgroup{cgroup}/memory.stat")
              stat_map = dict(line.split(" ", 1) for line in memory_stat.strip().splitlines())
              anon, shmem, file_cache = (
                  int(stat_map["anon"]),
                  int(stat_map["shmem"]),
                  int(stat_map["file"]),
              )
              print(
                  f"MemoryPeak={peak} MemoryCurrent={current} MemoryHigh={high}"
                  f" anon={anon} shmem={shmem} file={file_cache}"
              )
              assert anon + shmem < high, (anon, shmem, high)
              size_units = {"K": 1024, "M": 1024**2, "G": 1024**3, "T": 1024**4}
              option_value = "${unit.MemoryHigh}"
              expected_high = int(option_value[:-1]) * size_units[option_value[-1]]
              assert high == expected_high, (
                  high,
                  expected_high,
                  "MemoryHigh drifted from hosting.mail.memoryHigh",
              )
          except (ValueError, KeyError) as err:
              print(f"MemoryPeak/MemoryHigh not comparable in this VM, printed only: {err}")
          print(f"error-level events after the unauthenticated message: {stalwart_errors()}")
          machine.succeed(SAVE_JOURNAL)
          print(machine.succeed(f"tail -40 {JOURNAL}"))
    '';
}
