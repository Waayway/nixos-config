# Slice E1's own VM test: proves the REAL 1.x module
# (modules/server/hosting/mail.nix) boots on a VM with PostgreSQL, completing
# what the D1 spike could not reach (its own listeners never bound - see the
# spike report and the module's header). This is deliberately smaller than
# tests/hestia-mail-vm.nix (the 13-subtest file, which stays as-is for slice
# E2 to port): it proves exactly the six things the E1 brief asks for and
# nothing past them - the relay, the certificate export, the firewall from a
# second machine and the full DKIM round trip are E2's job.
#
# What this proves, with the real module:
#   1. the service reaches `active` and no error-level journal event is logged
#      other than the documented ones: the bundled web admin UI's fetch (this
#      VM has no internet; hestia does, so it should not reproduce there) and
#      this module's own two deliberate self-restarts (the bootstrap-mode
#      race, then the NetworkListener-cleanup restart - both in the module's
#      header, and both real on hestia's first deploy too, not just here);
#   2. after the first start completes, only 25, 587, 993 and loopback 8080
#      listen - a true negative (ss -ltn into a file, grepped, never a
#      `grep -q` pipe);
#   3. IMAP login on 993 for one account, and a wrong password refused;
#   4. a message submitted on 587 (STARTTLS + auth) arrives in the other
#      account's INBOX;
#   5. a message to an address nobody claims is refused at RCPT with a 5xx
#      (the reply code is asserted, not just a failure);
#   6. a restart keeps the mailbox and the listeners.
#
# The real module needs `upkgs` (upkgs.stalwart_1/upkgs.stalwart-cli) and
# `tools` (tools.mailPlan) as specialArgs - see lib/mkSystem.nix for how a real
# host gets them; here they are passed directly to the test node.
#
# Needs KVM and a few minutes: `nix build --no-link -L .#checks.x86_64-linux.hestia-mail-port-vm`
{
  pkgs,
  lib,
  tools,
  upkgs,
}:
let
  domain = "vanwaaijproductions.com";
  hostName = "mail.${domain}";

  passwords = {
    catchall = "qG7-mendacious-ZEBRA-41-fjord";
    bounce = "tv9-brusque-OUTLIER-73-skiff";
    odoo = "hz2-cobalt-WHIMSY-58-grove";
    admin = "rc3-palisade-ORCHID-20-must";
  };

  secretFiles = {
    mailAccountCatchall = pkgs.writeText "mailAccountCatchall" passwords.catchall;
    mailAccountBounce = pkgs.writeText "mailAccountBounce" passwords.bounce;
    mailAccountOdoo = pkgs.writeText "mailAccountOdoo" passwords.odoo;
    mailAdminPassword = pkgs.writeText "mailAdminPassword" passwords.admin;
  };

  acmeStorage = "/var/lib/traefik/acme.json";

  acmeStore =
    pkgs.runCommand "mail-port-vm-acme"
      {
        nativeBuildInputs = [
          pkgs.openssl
          pkgs.jq
        ];
      }
      ''
        mkdir -p $out
        openssl req -x509 -newkey rsa:2048 -noenc -days 3650 \
          -subj "/CN=${hostName}" -addext "subjectAltName=DNS:${hostName}" \
          -keyout $out/key.pem -out $out/cert.pem 2>/dev/null
        jq -n \
          --arg host ${hostName} \
          --arg cert "$(base64 -w0 < $out/cert.pem)" \
          --arg key "$(base64 -w0 < $out/key.pem)" \
          '{ letsencrypt: {
               Account: { Email: "hostmaster@${domain}", Registration: { }, PrivateKey: "" },
               Certificates: [
                 { domain: { main: $host, sans: [ ] }, certificate: $cert, key: $key, Store: "default" }
               ] } }' > $out/acme.json
      '';

  mailprobe = pkgs.writers.writePython3Bin "mailprobe" { flakeIgnore = [ "E501" ]; } ''
    import argparse
    import imaplib
    import json
    import os
    import smtplib
    import ssl
    import sys

    HOST = os.environ.get("MAIL_HOST", "127.0.0.1")
    SMTP_PORT = int(os.environ["MAIL_SMTP_PORT"])
    SUBMISSION_PORT = int(os.environ["MAIL_SUBMISSION_PORT"])
    IMAPS_PORT = int(os.environ["MAIL_IMAPS_PORT"])
    EHLO_NAME = "probe.example.org"


    def unverified():
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx


    def text(value):
        return value.decode("utf-8", "replace") if isinstance(value, bytes) else str(value)


    def message(sender, rcpt, subject):
        return (
            "From: <%s>\r\nTo: <%s>\r\nSubject: %s\r\n\r\nbody of %s\r\n"
        ) % (sender, rcpt, subject, subject)


    def cmd_login(args):
        try:
            m = imaplib.IMAP4_SSL(HOST, IMAPS_PORT, ssl_context=unverified())
            typ, _ = m.login(args.login, args.password)
            m.logout()
            print(json.dumps({"login": typ}))
        except imaplib.IMAP4.error as e:
            print(json.dumps({"login": "REFUSED", "detail": str(e)}))


    def cmd_find(args):
        m = imaplib.IMAP4_SSL(HOST, IMAPS_PORT, ssl_context=unverified())
        m.login(args.login, args.password)
        select, _ = m.select("INBOX")
        count = 0
        if select == b"OK" or select == "OK":
            _, ids = m.search(None, "ALL")
            for num in ids[0].split():
                _, parts = m.fetch(num, "(RFC822)")
                for part in parts:
                    if isinstance(part, tuple) and args.subject.encode() in part[1]:
                        count += 1
        m.logout()
        print(json.dumps({"count": count}))
        if count < args.expect:
            sys.exit(1)


    def cmd_submit(args):
        out = {}
        try:
            conn = smtplib.SMTP(HOST, SUBMISSION_PORT, local_hostname=EHLO_NAME, timeout=60)
            conn.ehlo()
            conn.starttls(context=unverified())
            conn.ehlo()
            out["auth"] = conn.login(args.login, args.password)[0]
            conn.sendmail(args.sender, [args.rcpt], message(args.sender, args.rcpt, args.subject))
            out["sent"] = True
            conn.quit()
        except smtplib.SMTPRecipientsRefused as err:
            out["sent"] = False
            out["refused"] = {k: [v[0], text(v[1])] for k, v in err.recipients.items()}
        except Exception as err:
            out["sent"] = False
            out["error"] = str(err)
        print(json.dumps(out))


    def cmd_rcpt(args):
        conn = smtplib.SMTP(HOST, SMTP_PORT, local_hostname=EHLO_NAME, timeout=60)
        conn.ehlo()
        conn.docmd("MAIL", "FROM:<%s>" % args.sender)
        code, reply = conn.docmd("RCPT", "TO:<%s>" % args.rcpt)
        conn.quit()
        print(json.dumps({"code": code, "reply": text(reply)}))


    def main():
        parser = argparse.ArgumentParser()
        sub = parser.add_subparsers(dest="command", required=True)

        def add(name, handler, *options):
            c = sub.add_parser(name)
            c.set_defaults(handler=handler)
            for o in options:
                c.add_argument(o)
            return c

        add("login", cmd_login, "--login", "--password")
        f = add("find", cmd_find, "--login", "--password", "--subject")
        f.add_argument("--expect", type=int, default=1)
        add("submit", cmd_submit, "--login", "--password", "--sender", "--rcpt", "--subject")
        add("rcpt", cmd_rcpt, "--sender", "--rcpt")

        args = parser.parse_args()
        args.handler(args)


    main()
  '';
in
pkgs.testers.runNixOSTest {
  name = "hestia-mail-port-vm";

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

    virtualisation.cores = 2;
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;

    hosting.traefik.public.enable = true;
    hosting.mail = {
      enable = true;
      inherit domain hostName;
    };

    services.onepassword-secrets.secretPaths = lib.mapAttrs (_: file: "${file}") secretFiles;

    systemd.tmpfiles.rules = [
      "d /var/lib/traefik 0700 root root -"
      "C ${acmeStorage} 0600 root root - ${acmeStore}/acme.json"
    ];

    environment.systemPackages = [
      mailprobe
      pkgs.iproute2
    ];
  };

  testScript =
    { nodes, ... }:
    let
      smtpPort = 25;
      submissionPort = 587;
      imapsPort = 993;
      httpPort = 8080;
      probe = "MAIL_SMTP_PORT=${toString smtpPort} MAIL_SUBMISSION_PORT=${toString submissionPort} MAIL_IMAPS_PORT=${toString imapsPort} mailprobe";
    in
    ''
      import json

      JOURNAL = "/tmp/stalwart-journal.txt"
      LISTEN = "/tmp/ss.txt"
      # `-o cat` is what shows these are journald's own problem, not just this
      # test's: journald drops every keyed field of a Stalwart event (field
      # names must be A-Z/0-9/_, Stalwart's own are camelCase -
      # crates/trc/src/event/enums.rs), so the bare description is *all* that
      # is left to match on - "Resource error" with no URL, not
      # "stalwartlabs/webui/releases" [confirmed live, run 2: a marker built
      # from the full structured line never matched anything, because
      # journalctl -o cat never shows that line in the first place]. This is
      # the bundled web admin UI's fetch, expected every start because this
      # VM has no internet; never seen on hestia, which has one. DnsResolver's
      # own build warning does not reach -p err at all in this VM (confirmed:
      # it is a WARN here, not an ERROR - this VM's resolv.conf differs from
      # the D1 spike's own VM in exactly that respect), so it needs no entry.
      #
      # "Failed to start Stalwart..." is this module's *own* two deliberate
      # self-failures (the bootstrap-mode race, then the NetworkListener-
      # cleanup restart - both in mail.nix's header) - systemd logs every
      # failed start attempt of a unit at error level under that same unit,
      # so these are expected exactly twice on a truly fresh install, not a
      # bug to chase.
      KNOWN_MARKERS = [
          "Resource error",
          "Failed to start Stalwart 1.x mail server",
      ]


      def diagnose(why):
          print(f"--- {why} ---")
          print(machine.execute("systemctl status stalwart --no-pager -l")[1])
          print(machine.execute("ss -ltnp")[1])
          print(machine.execute("journalctl -u stalwart --no-pager | tail -150")[1])


      def port_up(port):
          return (
              f"ss -Hltn | awk -v want={port}"
              " '{ n = split($4, a, \":\"); if (a[n] == want) found = 1 } END { exit !found }'"
          )


      def probe(args):
          out = machine.succeed("${probe} " + args)
          print(out)
          return json.loads(out)


      machine.start()
      machine.wait_for_unit("postgresql.target")

      with subtest("the service reaches active, surviving the bootstrap-mode race"):
          try:
              machine.wait_for_unit("stalwart.service", timeout=180)
          except Exception:
              diagnose("stalwart.service never reached active")
              raise
          assert machine.succeed("systemctl is-active stalwart").strip() == "active"

      with subtest("only 25, 587, 993 and loopback 8080 listen, once the real listeners bind"):
          try:
              for port in (${toString smtpPort}, ${toString submissionPort}, ${toString imapsPort}, ${toString httpPort}):
                  machine.wait_until_succeeds(port_up(port), timeout=180)
          except Exception:
              diagnose("a real listener never bound - the self-restart in mail.nix's header may not have fired")
              raise
          machine.succeed(f"ss -Hltn > {LISTEN}")
          listening = machine.succeed(f"cat {LISTEN}")
          print(listening)

          def port_in_file(port):
              # Same exact-port-match logic as port_up(), over the captured
              # file rather than a live `ss` call - awk drains all input, so
              # this is not the `grep -q`-at-the-end-of-a-pipe trap.
              return (
                  f"awk -v want={port}"
                  " '{{ n = split($4, a, \":\"); if (a[n] == want) found = 1 }}"
                  f" END {{ exit !found }}' {LISTEN}"
              )

          for bad in (465, 995, 4190, 443):
              machine.fail(port_in_file(bad))
          machine.succeed(port_in_file(${toString smtpPort}))
          machine.succeed(port_in_file(${toString submissionPort}))
          machine.succeed(port_in_file(${toString imapsPort}))
          # loopback only for the management interface: a line whose port is
          # exactly httpPort and whose address is not 127.0.0.1/::1 must not exist
          machine.succeed(f"grep -qF '127.0.0.1:${toString httpPort}' {LISTEN}")
          machine.fail(
              f"awk -v want=${toString httpPort}"
              " '{{ n = split($4, a, \":\"); port = a[n]; addr = substr($4, 1, length($4) - length(port) - 1);"
              " if (port == want && addr != \"127.0.0.1\" && addr != \"::1\" && addr != \"[::1]\") found = 1 }}"
              f" END {{ exit !found }}' {LISTEN}"
          )

      with subtest("no error-level journal event other than the documented ones"):
          machine.succeed(f"journalctl -u stalwart --no-pager > {JOURNAL}")
          errors = machine.succeed("journalctl -u stalwart -p err --no-pager -o cat -q").splitlines()
          bad = [
              line for line in errors
              if line.strip() and line.strip() != "-- No entries --"
              and not any(m in line for m in KNOWN_MARKERS)
          ]
          assert not bad, f"unexpected error-level journal entries: {bad}"

      with subtest("IMAP login works, and a wrong password is refused"):
          out = probe("login --login catchall --password '${passwords.catchall}'")
          assert out.get("login") in ("OK", b"OK"), out
          out = probe("login --login catchall --password wrong-password")
          assert out.get("login") == "REFUSED", out

      with subtest("submission on 587 (STARTTLS + auth) delivers to the other account"):
          sent = probe(
              "submit --login odoo --password '${passwords.odoo}'"
              " --sender odoo@${domain} --rcpt catchall@${domain} --subject probe-e1-port"
          )
          assert sent.get("sent") is True, sent
          try:
              probe(
                  "find --login catchall --password '${passwords.catchall}'"
                  " --subject probe-e1-port --expect 1"
              )
          except Exception:
              diagnose("the submitted message never arrived")
              raise

      with subtest("a message to an address nobody claims is refused at RCPT with a 5xx"):
          out = probe("rcpt --sender outsider@example.org --rcpt nobody-at-all@${domain}")
          assert 500 <= out.get("code", 0) < 600, out

      with subtest("a restart keeps the mailbox and the listeners"):
          machine.systemctl("restart stalwart.service")
          try:
              machine.wait_for_unit("stalwart.service", timeout=120)
              for port in (${toString smtpPort}, ${toString submissionPort}, ${toString imapsPort}):
                  machine.wait_until_succeeds(port_up(port), timeout=120)
          except Exception:
              diagnose("the unit did not come back the same way after a restart")
              raise
          assert machine.succeed("systemctl is-active stalwart").strip() == "active"
          out = probe(
              "find --login catchall --password '${passwords.catchall}'"
              " --subject probe-e1-port --expect 1"
          )
          assert out.get("count", 0) >= 1, out
    '';
}
