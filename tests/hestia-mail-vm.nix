# VM test of the mail module (modules/server/hosting/mail.nix): one node boots
# PostgreSQL and Stalwart exactly as hestia configures them and proves the things
# only a running Stalwart can prove. tests/hestia-mail.nix is the evaluation half
# (it asserts how the pieces are wired together); this one asserts that Stalwart
# agrees with the settings that module writes.
#
# The twelve things reports/slice-b1.md asked for, in its priority order:
#
#   1. the configuration parses - the service serves, and the only Stalwart events
#      of error level in the journal are the first start's four ASN downloads (see
#      below); no configuration parse, build or macro error is among them, which is
#      what validates every setting the module took from the 0.15.5 source;
#   2. the `memory` directory works end to end - IMAP login on 993 with a password
#      that only exists as a systemd credential, and a message submitted on 587 is
#      delivered to the mailbox and can be read back;
#   3. PostgreSQL over the unix socket under the sandbox nixpkgs' module applies
#      (ProtectSystem=strict) - Stalwart's tables exist in its own database and its
#      connections are socket connections of its own role;
#   4. the submission policy - 587 offers no password mechanism before STARTTLS and
#      refuses AUTH PLAIN outright, offers PLAIN and LOGIN after it, refuses a wrong
#      password, and an unauthenticated session on 25 may deliver to a real mailbox
#      of the domain but not relay away from it;
#   5. no domain-wide catch-all (owner decision Q19, slice C1): an address nothing
#      claims is refused at RCPT with a 5xx, by the SMTP reply code and not just a
#      failure, while an exact address and sub-addressing still land in the mailbox
#      the module intends;
#   6. must-match-sender - the submission account may use another local address as
#      its envelope sender and an ordinary mailbox may not;
#   7. DKIM - the generated record is the public half of the generated key, and a
#      submitted message comes out signed by this domain and selector;
#   8. the secrets - no password in the rendered configuration, the runtime copies
#      are 0400 and have the trailing newline of the 1Password field removed (the
#      mailbox whose password file ends in a newline logs in with the trimmed one),
#      and the pre-start script refuses to start without a credential;
#   9. restart survival - two restarts in a row, the DKIM key unchanged and the
#      delivered mail still there, which is the regression test for the pre-start
#      script that could not run twice;
#  10. the certificate export - a hand-written ACME store in Traefik's shape is
#      exported, the pair Stalwart actually serves on 993 is the one in it, a second
#      export of the same store restarts nothing, and a renewed store does;
#  12. the firewall, from a second machine with nothing on it: the three ports the
#      module opens answer and the management interface and PostgreSQL do not, and
#      a real SMTP session from off-host is accepted for the domain and refused for
#      anyone else's.
#
#  11 (the relay) is the one that is not here. reports/slice-b3.md says why: it needs
#  `hosting.mail.relay` set, which is not the configuration hosts/servers/hestia.nix
#  runs, and Stalwart verifies an outbound certificate against compiled-in webpki
#  roots only (crates/utils/src/lib.rs), so a VM cannot test the half that matters.
#
# The real module is imported. Stubbed, because their own modules need Tailscale,
# opnix and 1Password: `hosting.traefik.public` (an option set, with the ACME store
# at the path the real module defaults to) and opnix's `secrets`/`secretPaths`,
# whose "1Password" values are files in the store. Traefik itself is not run - a
# hand-written acme.json is cheaper and gives the renewal a second certificate.
#
# No assertion ends a pipeline in `grep -q`: the driver runs every command with
# `set -euo pipefail`, so a matching `grep -q` kills its producer with EPIPE and the
# pipeline reports that instead (which also makes `machine.fail("… | grep -q …")`
# pass whether or not the pattern is there). Output goes to a file and the greps
# read the file, or awk drains it.
#
# Every address, port and path below comes from the module's own settings, so a
# changed port or selector still has to be consistent everywhere.
#
# Readiness is the listeners, never `wait_for_unit`: stalwart.service is
# Type=simple, so systemd calls it active the moment the process is forked, and
# on a first start the binary then spends another ~20 seconds creating its
# tables and importing the spam filter's rules into PostgreSQL before it logs
# anything at all. The first version of this test asserted on the journal in that
# window and found it empty - which is how the five error-level events per start
# that run 1 did find (the ASN/Geo downloads and pyzor, both now switched off in
# the module) were nearly missed. The four ASN ones survive the very first start
# of an empty data store, because Stalwart's spam-filter import overwrites the
# configuration file for that one start; assertion 1 allows exactly those and
# nothing else, and the restart assertion allows nothing new at all.
#
# Needs KVM and about ten minutes:
#   nix build --no-link -L .#checks.x86_64-linux.hestia-mail-vm
{
  pkgs,
  lib,
  tools,
}:
let
  domain = "vanwaaijproductions.com";
  hostName = "mail.${domain}";

  # What 1Password's fields hold in this test. `bounce`'s file ends in a newline
  # on purpose: systemd does not trim a credential and Stalwart compares the
  # file's bytes with the password as typed, so the module's pre-start script
  # trims it - and this is the only way to prove that it does.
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

  # A self-signed pair for the mail host, and an ACME store in the shape Traefik
  # 3.7 writes (pkg/provider/acme/store.go, pkg/types/domains.go): the PEM pair
  # base64-encoded beside `domain.main`/`domain.sans`. A second entry, for
  # another host and with a *different* pair, is in it so that exporting the
  # wrong one would be visible.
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

  # Generation 1 is in place before the first start; generation 2 is copied over
  # it later, which is what a renewal looks like to the path unit.
  acme1 = acmeStore "1";
  acme2 = acmeStore "2";

  # One client for everything the test talks to Stalwart with. It prints a JSON
  # object and exits 0 even when the server refuses something, so the driver
  # asserts on the reply (the exit status alone would not say which code came
  # back); only `find --expect` exits non-zero, so it can be waited on.
  # The ports come from the module's settings, through the environment, so this
  # script holds no port number of its own.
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

    # The mail host. Loopback unless the caller is on another machine, which is
    # how the firewall assertions reach it.
    HOST = os.environ.get("MAIL_HOST", "127.0.0.1")
    SMTP_PORT = int(os.environ["MAIL_SMTP_PORT"])
    SUBMISSION_PORT = int(os.environ["MAIL_SUBMISSION_PORT"])
    IMAPS_PORT = int(os.environ["MAIL_IMAPS_PORT"])
    # Named, not taken from socket.getfqdn(): the VM's own host name has no dot
    # in it, and upstream's `session.ehlo.reject-non-fqdn` is true on port 25
    # (crates/common/src/config/smtp/session.rs), which would answer every EHLO
    # there with "550 5.5.0 Invalid EHLO domain".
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
        """Log in over implicit TLS and return every message in INBOX.

        Every message is fetched and filtered here rather than with an IMAP
        SEARCH, so the assertions do not depend on the full-text index.
        """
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
        """What AUTH submission offers and accepts before and after STARTTLS.

        One session: EHLO, read the mechanisms, try AUTH PLAIN with the real
        password, then STARTTLS and read the mechanisms again.
        """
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
        add("rcpt", cmd_rcpt, "--sender", "--rcpt")
        add("send-25", cmd_send_25, "--sender", "--rcpt", "--subject")
        cert = add("server-cert", cmd_server_cert)
        cert.add_argument("--port", type=int, default=IMAPS_PORT)

        args = parser.parse_args()
        try:
            out = args.handler(args)
        except Exception as err:
            # Printed rather than raised: the driver asserts on the reply, and a
            # traceback on stderr would be lost behind "command failed".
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
    inherit tools;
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
    # process that PostgreSQL is not already keeping, and hestia's own MemoryHigh
    # for it is 384M.
    virtualisation.cores = 2;
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    # Referenced by the test script only, so it has to be put in the VM's store.
    virtualisation.additionalPaths = [ acme2 ];

    hosting.traefik.public.enable = true;
    hosting.mail = {
      enable = true;
      inherit domain hostName;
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
    ];
  };

  # A second machine with nothing on it, to see the mail host's firewall from
  # the outside - which is the only place the difference between "bound on
  # 127.0.0.1" and "bound everywhere but filtered" is visible. Not named
  # `probe`: the driver puts every node name in the script's namespace, and
  # `probe()` is this test's own helper.
  nodes.outside = {
    virtualisation.memorySize = 512;
    # Nothing of ours is behind it, and it must not get in the way of its own
    # outgoing probes.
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
      set = host.services.stalwart.settings;
      unit = host.systemd.services.stalwart.serviceConfig;
      bindOf = id: lib.head set.server.listener.${id}.bind;
      portOf = id: lib.last (lib.splitString ":" (bindOf id));
      addrOf = id: lib.concatStringsSep ":" (lib.init (lib.splitString ":" (bindOf id)));
      # The store file nixpkgs' module renders and points --config at, and our
      # pre-start script beside its own mkdir.
      configFile = lib.last (lib.splitString "--config=" (lib.last unit.ExecStart));
      prepareScript = lib.head (
        lib.filter (lib.hasInfix "stalwart-prepare") (lib.toList unit.ExecStartPre)
      );
      dataDir = host.services.stalwart.dataDir;
      selector = host.hosting.mail.dkim.selector;
      dkimKey = "${dataDir}/dkim/${selector}.key";
      dkimDns = "${dataDir}/dkim/${selector}.dns";
      tlsCert = "${dataDir}/tls/cert.pem";
      tlsKey = "${dataDir}/tls/key.pem";
      secretsDir = "/run/stalwart/secrets";
      database = set.store.db.database;
      role = set.store.db.user;
      socketDir = set.store.db.host;
      maxConnections = toString set.store.db.pool.max-connections;
      probe = lib.concatStringsSep " " [
        "MAIL_SMTP_PORT=${portOf "smtp"}"
        "MAIL_SUBMISSION_PORT=${portOf "submission"}"
        "MAIL_IMAPS_PORT=${portOf "imaps"}"
        "mailprobe"
      ];
    in
    ''
      import base64
      import hashlib
      import json
      import ssl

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
      }
      PUBLIC_PORTS = [${
        lib.concatStringsSep ", " (
          map portOf [
            "smtp"
            "submission"
            "imaps"
          ]
        )
      }]
      HTTP_PORT = ${portOf "http"}


      def diagnose(why: str) -> None:
          """Everything needed to read a failure of the next assertion."""
          print(f"--- {why} ---")
          print("rendered configuration: ${configFile}")
          print(machine.execute("systemctl status stalwart --no-pager -l")[1])
          print(machine.execute("systemctl status stalwart-tls --no-pager -l")[1])
          print(machine.execute("ss -ltnp")[1])
          print(machine.execute(
              "ls -la ${dataDir} ${dataDir}/tls ${dataDir}/dkim ${secretsDir} 2>&1 || true"
          )[1])
          print(machine.execute("journalctl -u stalwart --no-pager | tail -120")[1])


      def probe_on(node, arguments: str, mail_host: str = "127.0.0.1") -> dict:
          """Run the mail client on `node` and return what it printed."""
          out = node.succeed(f"MAIL_HOST={mail_host} " + PROBE + " " + arguments)
          print(out)
          return json.loads(out)


      def probe(arguments: str) -> dict:
          """Run the mail client on the mail host itself."""
          return probe_on(machine, arguments)


      def port_up(port: int) -> str:
          """A command that is true exactly when something listens on `port`.

          awk drains ss's output, so there is no early exit for pipefail to trip
          over, and `$4` is ss's local address:port column.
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
          """Wait until Stalwart is actually serving.

          `wait_for_unit` proves nothing here: the unit is Type=simple, so
          systemd calls it active the moment the process is forked, and on a
          first start the binary then spends another ~20 seconds creating its
          tables and importing the spam filter's rules into PostgreSQL before it
          logs its first line. The listeners are the readiness signal, and
          waiting for them is also what makes `stalwart_errors()` below a real
          assertion rather than a look at an empty journal.
          """
          try:
              for port in PUBLIC_PORTS + [HTTP_PORT]:
                  machine.wait_until_succeeds(port_up(port), timeout=timeout)
          except Exception:
              diagnose("a listener never appeared")
              raise


      def stalwart_errors() -> list:
          """Every event Stalwart logged at error level.

          Level::Error is journald's err priority (0.15.5,
          crates/common/src/telemetry/tracers/journald.rs), and the
          configuration parse, build and macro errors are all of that level
          (crates/trc/src/event/level.rs), so an empty list is assertion 1.
          """
          return [
              line
              for line in machine.succeed(
                  "journalctl -u stalwart -p err --no-pager -o cat -q"
              ).splitlines()
              if line.strip() and line.strip() != "-- No entries --"
          ]


      def psql(query: str) -> str:
          """Run a query as PostgreSQL's superuser over the same unix socket.

          The statement travels base64-encoded, so none of its quotes has to
          survive this script, the driver's shell, `su` and psql in turn.
          """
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
          machine.wait_for_unit("stalwart.service")
      except Exception:
          diagnose("stalwart never became active")
          raise

      with subtest("the configuration parses and Stalwart logs no error"):
          wait_until_ready()
          diagnose("after the first start")
          assert machine.succeed("systemctl is-active stalwart").strip() == "active"
          # The first start with an empty data store is the one exception, and
          # it is upstream's: Stalwart imports the spam filter resource into the
          # live configuration with `insert`, not `or_insert`
          # (crates/common/src/manager/boot.rs), so for that one start the
          # resource's `asn.type = "resource"` overwrites the module's
          # `asn.type = "disable"` and Stalwart tries to fetch four CSV files
          # that this VM has no network for. From the second start on the
          # configuration file wins - which is what the restart subtest below
          # asserts, with an empty list. So: nothing but the ASN fetch may
          # complain here, and no configuration error may be among it.
          first_start = stalwart_errors()
          print(f"error-level events at the first start: {first_start}")
          assert all(line.strip() == "Resource error" for line in first_start), first_start
          machine.succeed(SAVE_JOURNAL)
          for fatal in (
              "Configuration parse error",
              "Configuration build error",
              "Configuration macro error",
          ):
              machine.fail(f"grep -F '{fatal}' {JOURNAL}")
          # Expected, and documented in docs/mail.md: one per key this module
          # sets that Stalwart would rather keep in its database.
          local_keys = machine.succeed(
              f"grep -c 'Database key defined in local configuration' {JOURNAL} || true"
          ).strip()
          print(f"keys declared in the configuration file rather than the database: {local_keys}")

      with subtest("the certificate Traefik obtained is the one Stalwart serves"):
          try:
              machine.wait_until_succeeds("test -s ${tlsCert} && test -s ${tlsKey}", timeout=60)
          except Exception:
              diagnose("the certificate was never exported")
              raise
          assert machine.succeed("systemctl show -p Result --value stalwart-tls").strip() == "success"
          # The pair in the store, not the other host's pair that is beside it.
          machine.succeed("cmp ${tlsCert} ${acme1}/cert.pem")
          machine.succeed("cmp ${tlsKey} ${acme1}/key.pem")
          machine.fail("cmp -s ${tlsCert} ${acme1}/other.${domain}.cert.pem")
          modes = machine.succeed("stat -c '%n %U %G %a' ${tlsCert} ${tlsKey}")
          print(modes)
          assert modes.splitlines()[0].endswith("${host.services.stalwart.user} ${host.services.stalwart.group} 444")
          assert modes.splitlines()[1].endswith("${host.services.stalwart.user} ${host.services.stalwart.group} 400")
          # And it is the pair the implicit-TLS listener hands out, which is the
          # whole point of the export.
          served = probe("server-cert --port ${portOf "imaps"}")
          assert served.get("sha256") == der_sha256("${acme1}/cert.pem"), served

      with subtest("the memory directory: IMAP login and delivery"):
          # Every listener is where the module binds it, and the management
          # interface is only reachable from the machine itself.
          bound = listeners()
          for port in PUBLIC_PORTS:
              assert port in bound, bound
              assert any(
                  address in ("*", "0.0.0.0", "::") for address in bound[port]
              ), f"{port} is not bound on a public address: {bound}"
          assert bound.get(HTTP_PORT) == ["${addrOf "http"}"], bound
          for address in bound[HTTP_PORT]:
              assert address in ("127.0.0.1", "::1"), bound
          # And the database the mail is in is not reachable from anywhere else.
          for address in bound.get(5432, []):
              assert address in ("127.0.0.1", "::1"), bound

          # The password only exists as a systemd credential and a tmpfs copy.
          session = probe(f"login --login catchall --password '{PW['catchall']}'")
          assert session.get("login") == "OK", session
          assert session.get("select") == "OK", session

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
          tables = psql(
              "select tablename from pg_tables where schemaname = 'public' order by 1"
          )
          print(tables)
          assert [t for t in tables.splitlines() if t.strip()] != [], tables
          # Stalwart's own connections, authenticated by peer over the socket:
          # client_addr is null exactly for a unix-socket backend, so this is
          # what shows that ProtectSystem=strict does not block the socket.
          connections = psql(
              "select count(*) from pg_stat_activity"
              " where datname = '${database}' and usename = '${role}'"
              " and client_addr is null"
          ).strip()
          print(f"socket connections of ${role} to ${database}: {connections}")
          assert 0 < int(connections) <= ${maxConnections}, connections
          # And the directory the store setting names really is the socket's.
          machine.succeed("test -S ${socketDir}/.s.PGSQL.5432")

      with subtest("the secrets: not in the store, trimmed, and fail-closed"):
          for password in PW.values():
              machine.fail(f"grep -F '{password}' ${configFile}")
          machine.fail("grep -F '${passwords.admin}' ${configFile}")
          machine.succeed("grep -F '%{file:${secretsDir}/mailAccountOdoo}%' ${configFile}")
          print(machine.succeed("stat -c '%n %U %G %a %s' ${secretsDir}/*"))
          for secret, password in (
              ("mailAccountCatchall", PW["catchall"]),
              ("mailAccountBounce", PW["bounce"]),
              ("mailAccountOdoo", PW["odoo"]),
          ):
              assert machine.succeed(f"stat -c %a ${secretsDir}/{secret}").strip() == "400"
              machine.succeed(
                  f"printf '%s' '{password}' > /tmp/want-{secret}"
                  f" && cmp /tmp/want-{secret} ${secretsDir}/{secret}"
              )
          # bounce's "1Password field" ends in a newline; the copy Stalwart reads
          # is exactly one byte shorter, and the mailbox logs in with the
          # trimmed password - which is what the extra copy exists for.
          machine.succeed(
              "test $(stat -c %s ${secretFiles.mailAccountBounce})"
              " -eq $(( $(stat -c %s ${secretsDir}/mailAccountBounce) + 1 ))"
          )
          trimmed = probe(f"login --login bounce --password '{PW['bounce']}'")
          assert trimmed.get("login") == "OK", trimmed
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
          # The principal keeps the id it was given in the data store, so its
          # mailbox is still its own after a restart.
          survived = probe(
              f"find --login catchall --password '{PW['catchall']}' --subject probe-delivery-first"
          )
          assert survived.get("count") == 1, survived
          # Two more starts and not one new event of error level. The journal
          # covers the whole boot, so this is a comparison with the first
          # start's list rather than an empty one - and it is the proof that
          # `asn.type = "disable"` in the configuration file wins once the spam
          # filter resource is in the data store: no download at a restart, and
          # none on the daily refresh either, because the refresh task is only
          # spawned when the type is still "resource".
          added = [line for line in stalwart_errors() if line not in first_start]
          assert stalwart_errors() == first_start, added

      with subtest("the submission policy on 587 and the open relay on 25"):
          # Upstream's `session.auth.mechanisms` has two branches: PLAIN and
          # LOGIN only under `local_port != 25 && is_tls`, and the two OAuth
          # mechanisms under `local_port != 25` alone. So 587 does advertise
          # AUTH before STARTTLS - with the OAuth mechanisms, which this host
          # has no issuer for - and a password mechanism is refused outright.
          # Run 3 of this test is where that came from: the first version
          # asserted that AUTH is not advertised at all, and Stalwart said
          # "554 5.7.8 Authentication mechanism not supported" instead.
          mechanisms = probe(f"auth-mechanisms --login odoo --password '{PW['odoo']}'")
          assert "starttls" in mechanisms.get("features", []), mechanisms
          before = mechanisms.get("mechanisms_before_tls", "").lower()
          after = mechanisms.get("mechanisms_after_tls", "").lower()
          assert "plain" not in before and "login" not in before, mechanisms
          assert "plain" in after and "login" in after, mechanisms
          assert mechanisms.get("auth_code") == 554, mechanisms
          assert "5.7.8" in mechanisms.get("auth_reply", ""), mechanisms
          wrong = probe("bad-password --login odoo --password not-the-password")
          assert wrong.get("accepted") is False, wrong
          assert wrong.get("code") == 535, wrong
          # Unauthenticated on 25: a real mailbox of the domain is taken,
          # another domain's is not (no open relay). An address nothing
          # claims is its own subtest below (Q19: no domain-wide catch-all).
          local = probe(f"rcpt --sender outsider@example.org --rcpt bounce@{DOMAIN}")
          assert local.get("mail_code") == 250, local
          assert local.get("rcpt_code") == 250, local
          relay = probe("rcpt --sender outsider@example.org --rcpt someone@example.net")
          assert relay.get("mail_code") == 250, relay
          assert 500 <= relay.get("rcpt_code", 0) < 600, relay

      with subtest(
          "an address nobody claims is refused at RCPT with a 5xx; exact addresses and sub-addressing still deliver"
      ):
          # Q19 (slice C1): Odoo's default addressing has no domain-wide
          # catch-all, so spam to an invented local part must be refused, not
          # silently accepted and dropped. Checked on both channels an
          # unclaimed address could arrive on: unauthenticated on 25 (how real
          # spam arrives) and authenticated submission on 587 (the same
          # directory lookup - crates/smtp/src/inbound/rcpt.rs runs it before
          # any relay/authentication check - so the channel must not matter).
          unclaimed_25 = probe(f"rcpt --sender outsider@example.org --rcpt nobody-at-all@{DOMAIN}")
          assert unclaimed_25.get("mail_code") == 250, unclaimed_25
          assert unclaimed_25.get("rcpt_code") == 550, unclaimed_25
          assert "5.1.2" in unclaimed_25.get("rcpt_reply", ""), unclaimed_25

          unclaimed_submit = probe(
              f"submit --login odoo --password '{PW['odoo']}'"
              f" --sender odoo@{DOMAIN} --rcpt nobody-at-all@{DOMAIN} --subject probe-unclaimed"
          )
          assert unclaimed_submit.get("sent") is False, unclaimed_submit
          refused = unclaimed_submit.get("refused", {})
          assert f"nobody-at-all@{DOMAIN}" in refused, unclaimed_submit
          refused_code, refused_reply = refused[f"nobody-at-all@{DOMAIN}"]
          assert refused_code == 550, unclaimed_submit
          assert "5.1.2" in refused_reply, unclaimed_submit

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
          # Sub-addressing lands in the plain mailbox and nowhere else.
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
          machine.succeed(
              "openssl pkey -in ${dkimKey} -pubout -outform PEM"
              " | grep -v -- ----- | tr -d '\\n' > /tmp/dkim-public.b64"
          )
          machine.succeed(
              "sed 's/^v=DKIM1; k=rsa; p=//' ${dkimDns} | tr -d '\\n' > /tmp/dkim-record.b64"
          )
          machine.succeed("cmp /tmp/dkim-public.b64 /tmp/dkim-record.b64")
          print(machine.succeed("cat ${dkimDns}"))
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

      with subtest("the certificate export is idempotent, and a renewal restarts once"):
          started = stalwart_started()
          machine.succeed("systemctl start stalwart-tls")
          assert machine.succeed("systemctl show -p Result --value stalwart-tls").strip() == "success"
          # The regression test for the missing `cmp`: an unchanged store must
          # not restart the mail server.
          assert stalwart_started() == started, "an unchanged ACME store restarted Stalwart"
          machine.succeed("cp ${acme2}/acme.json ${acmeStorage}")
          try:
              machine.wait_until_succeeds("cmp ${tlsCert} ${acme2}/cert.pem", timeout=60)
          except Exception:
              diagnose("the renewed certificate was not exported")
              raise
          machine.wait_for_unit("stalwart.service")
          wait_until_ready()
          assert stalwart_started() != started, "the renewal did not restart Stalwart"
          renewed = probe("server-cert --port ${portOf "imaps"}")
          assert renewed.get("sha256") == der_sha256("${acme2}/cert.pem"), renewed
          # Four starts of Stalwart and a full round of mail later, and still
          # nothing new at error level.
          added = [line for line in stalwart_errors() if line not in first_start]
          assert stalwart_errors() == first_start, added

      with subtest("the firewall, seen from another machine"):
          outside.start()
          outside.wait_for_unit("multi-user.target")
          # Exactly the three ports the module opens answer from off-host, and
          # the two that must not be reachable are not: the management
          # interface, which is bound on loopback, and PostgreSQL, which holds
          # the mail. `nc -z` with a timeout, because a blocked port is dropped
          # rather than refused, so the failure is a timeout.
          for port in PUBLIC_PORTS:
              outside.succeed(f"nc -z -w 5 machine {port}")
          for port in [HTTP_PORT, 5432]:
              outside.fail(f"nc -z -w 5 machine {port}")
          # And a real SMTP session from another machine, not just an open
          # port: a real mailbox is accepted, an address nothing claims and a
          # foreign recipient are both refused - which is how mail from the
          # internet will arrive once the MX record exists.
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
          remote_relay = probe_on(
              outside,
              "rcpt --sender outsider@example.org --rcpt someone@example.net",
              mail_host="machine",
          )
          assert 500 <= remote_relay.get("rcpt_code", 0) < 600, remote_relay

      with subtest("what a message from the internet does on 25"):
          # Informational, and deliberately last: an unauthenticated message has
          # no SPF, DKIM or DMARC to show in a VM with no DNS, so the spam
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
          print(machine.succeed("systemctl show stalwart -p MemoryPeak -p MemoryCurrent -p MemoryHigh"))
          # Printed, not asserted: a DNSBL or SPF lookup for an unauthenticated
          # message has nowhere to go in this VM.
          print(f"error-level events after the unauthenticated message: {stalwart_errors()}")
          machine.succeed(SAVE_JOURNAL)
          print(machine.succeed(f"tail -40 {JOURNAL}"))
    '';
}
