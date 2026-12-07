# VM test of the Odoo module (modules/server/hosting/odoo.nix, odoo/addons.nix
# and odoo/oteny.nix): one node boots PostgreSQL and Odoo with a throwaway admin
# password file, lets the module's own autoInit create the database, and then
# proves the things only a running Odoo can prove:
#
#   - /web/login answers 200 on the configured port and the database manager says it
#     is disabled;
#   - every listening socket on the machine is on a loopback address, and the two
#     addresses the module configures (http_interface with http_port and gevent_port)
#     are among them, with two HTTP workers. Odoo 19's prefork server spawns the
#     gevent/websocket process *after* its HTTP workers and that process imports Odoo
#     all over again, so it arrives seconds after /web/login first answers: every
#     listener is waited for, never sampled once;
#   - the admin password is in the running process's environment and in no file the
#     module renders into the store, and Odoo's effective configuration really takes
#     `admin_passwd` from ODOO_ADMIN_PASSWD (dumped with --save and a sentinel);
#   - the wrapper refuses to start without the credential instead of falling back to
#     Odoo's default password;
#   - the addons are *found*: Odoo logs no skipped addons directory (which is what
#     nixpkgs' shell-quoted addons_path causes), and `auth_oidc` and
#     `l10n_nl_tax_statement` install without error, pulling in report_xlsx;
#   - the chosen limit_memory_* do not recycle workers, and what a worker's address
#     space really is (printed, so the module's estimate can be replaced);
#   - wkhtmltopdf renders a PDF under the unit's seccomp filter (the invoices depend
#     on it, and a syscall filter is the one piece of the hardening that could break
#     it silently);
#   - the six Oteny community modules install without error, and the SCSS they add
#     to web.assets_backend (oteny_color_scheme, oteny_audit) actually compiles,
#     not merely sits on disk: the bundle route is public, so this is fetched the
#     way a logged-out visitor's /web/login would trigger it.
#
# The real modules are imported. Stubbed, because their modules are not part of this
# test: `hosting.traefik.public` (an option set; traefik.nix needs Tailscale and
# opnix) and opnix's secrets, whose "1Password" value is a file in the store.
#
# No assertion here ends a pipeline in `grep -q`. The driver runs every command with
# `set -euo pipefail`, and a `grep -q` that matches exits before its producer has
# finished writing, so the producer dies of EPIPE and the pipeline reports *that*:
# `curl … | grep -q` then fails on a match, and `machine.fail("journalctl … | grep
# -q …")` passes whether or not the pattern is there. Output goes to a file and the
# greps read the file, or awk (which drains its input) does the matching.
#
# Needs KVM and a few minutes:
#   nix build --no-link -L .#checks.x86_64-linux.hestia-odoo-vm
{
  pkgs,
  lib,
  tools,
}:
let
  adminPassword = "test-odoo-admin-password-6f3a1c";
  # A different value, to show the environment wins over the config file.
  sentinel = "sentinel-admin-9f3b7d";
in
{
  name = "hestia-odoo-vm";

  # The Odoo module sets nixpkgs.config.permittedInsecurePackages (odoo19 imports
  # PyPDF2), which the test framework makes read-only as soon as it hands the nodes a
  # ready-made nixpkgs. So let the node build its own.
  node.pkgsReadOnly = false;

  node.specialArgs = {
    inherit tools;
    hostPlatform = {
      isLinux = true;
      isDarwin = false;
      isServer = true;
    };
  };

  nodes.machine =
    { config, ... }:
    {
      imports = [
        ../modules/server/hosting/odoo.nix
        ../modules/server/hosting/odoo/addons.nix
        ../modules/server/hosting/odoo/oteny.nix
        # homelab.access.<app> is plain data the Odoo module fills in.
        ../modules/server/homelab/access-option.nix
        {
          options = {
            hosting.traefik.public = {
              enable = lib.mkEnableOption "the stub of this host's public Traefik";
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

      # hestia's shape: two cores, and enough memory for a 2 G cgroup plus PostgreSQL.
      virtualisation.cores = 2;
      virtualisation.memorySize = 3072;
      virtualisation.diskSize = 6144;

      hosting.traefik.public.enable = true;
      hosting.odoo.enable = true;
      services.onepassword-secrets.secretPaths.odooAdminPassword = "${pkgs.writeText "odoo-admin-password" adminPassword}";

      environment.systemPackages = [
        pkgs.curl
        pkgs.iproute2
        # For the sandbox check below; Odoo itself finds it through its own wrapper.
        pkgs.wkhtmltopdf
      ];
    };

  testScript =
    { nodes, ... }:
    let
      package = nodes.machine.hosting.odoo.package;
      unit = nodes.machine.systemd.services.odoo.serviceConfig;
      # Every address and port below comes from the module's own settings, so the
      # test keeps asserting a relationship when they change.
      opt = nodes.machine.services.odoo.settings.options;
      # The store file nixpkgs' module renders and points ODOO_RC at.
      odooRc = lib.removePrefix "ODOO_RC=" (
        lib.head (lib.filter (lib.hasPrefix "ODOO_RC=") (lib.toList unit.Environment))
      );
      wrapper = unit.ExecStart;
      ocaModules = "auth_oidc,l10n_nl_tax_statement";
      otenyModuleNames = lib.map (p: p.moduleName) nodes.machine.hosting.odoo.otenyAddons;
      otenyModules = lib.concatStringsSep "," otenyModuleNames;
      otenyModuleNamesSql = lib.concatMapStringsSep "," (n: "'${n}'") otenyModuleNames;
      otenyExpectedStates = lib.concatMapStringsSep ", " (n: ''"${n}=installed"'') otenyModuleNames;
      odooUrl = "http://${opt.http_interface}:${toString opt.http_port}";
    in
    ''
      import json

      # The addresses Odoo is configured to listen on, and nothing else.
      odoo_listeners = [
          "${opt.http_interface}:${toString opt.http_port}",
          "${opt.http_interface}:${toString opt.gevent_port}",
      ]
      journal = "/tmp/odoo-journal.txt"
      # A shell command that writes that file; `&&`-joined, so it can go into
      # wait_until_succeeds together with the grep that reads it.
      save_journal = f"journalctl -u odoo --no-pager > {journal}"


      def diagnose(why: str) -> None:
          """Everything needed to read a failure of the next assertion."""
          print(f"--- {why} ---")
          print(machine.execute("ss -ltnp")[1])
          print(machine.execute("ps -eo pid,ppid,etime,vsz,rss,args | grep -i odoo | grep -v grep")[1])
          print(machine.execute("journalctl -u odoo --no-pager | tail -80")[1])


      def listener_up(address: str) -> str:
          """A command that is true exactly when something listens on `address`.

          awk drains ss's output, so there is no early exit for pipefail to trip
          over, and `$4` is ss's local address:port column.
          """
          return (
              "ss -Hltn | awk -v want='" + address + "'"
              " '$4 == want { found = 1 } END { exit !found }'"
          )


      machine.start()
      machine.wait_for_unit("postgresql.target")
      # The first start creates the database and installs base (autoInit).
      machine.wait_for_unit("odoo.service")
      machine.wait_for_open_port(${toString opt.http_port})

      with subtest("the service and its state"):
          print(machine.succeed("systemctl show odoo -p User -p DynamicUser -p MemoryMax -p OOMScoreAdjust -p Restart"))
          print(machine.succeed("stat -c '%n %U %a' /var/lib/private/odoo /var/lib/private/odoo/data"))

      with subtest("/web/login answers, the database manager does not"):
          status = machine.succeed(
              "curl -s -o /dev/null -w '%{http_code}' ${odooUrl}/web/login"
          ).strip()
          assert status == "200", f"/web/login answered {status}"
          machine.succeed(
              "curl -s -o /tmp/database-manager.html ${odooUrl}/web/database/manager",
              "grep -q 'database manager has been disabled' /tmp/database-manager.html",
          )

      with subtest("every listener is on loopback, and both of Odoo's are up"):
          # The prefork master binds http_port before it forks anything, but the
          # gevent process is a fresh interpreter that imports Odoo again - it is
          # seconds behind the first answered request, so wait for each listener.
          diagnose("before the listener assertions")
          try:
              for listener in odoo_listeners:
                  machine.wait_until_succeeds(listener_up(listener), timeout=90)
          except Exception:
              diagnose("a listener never appeared")
              raise

          # And nothing on this machine listens anywhere but on loopback.
          listening = machine.succeed("ss -Hltn")
          print(listening)
          sockets = [line.split()[3] for line in listening.splitlines() if line.strip()]
          for socket in sockets:
              address = socket.rsplit(":", 1)[0].strip("[]")
              assert address in ("127.0.0.1", "::1"), f"{socket} is not on loopback: {sockets}"
          for listener in odoo_listeners:
              assert listener in sockets, f"{listener} is gone again: {sockets}"

          # The gevent process says which address it serves, which is what the
          # /websocket route in the module sends traffic to.
          machine.wait_until_succeeds(
              save_journal
              + " && grep -Fq 'Evented Service (longpolling) running on"
              " ${opt.http_interface}:${toString opt.gevent_port}' "
              + journal,
              timeout=90,
          )
          # One HTTP worker per `workers`, and `grep -c` reads all of the file.
          machine.wait_until_succeeds(
              save_journal
              + f" && test \"$(grep -c 'Worker WorkerHTTP ([[:digit:]]*) alive' {journal} || true)\""
              " -ge ${toString opt.workers}"
          )

      with subtest("the addons are found, not skipped"):
          # What a shell-quoted addons_path looks like in the log (nixpkgs' default).
          machine.succeed(save_journal)
          machine.fail(f"grep -q 'no such directory' {journal}")
          machine.fail(f"grep -q 'invalid addons directory' {journal}")

      with subtest("the admin password is in the process, not in the store"):
          machine.fail("grep -q '${adminPassword}' ${odooRc}")
          machine.succeed("systemctl cat odoo > /tmp/odoo-unit.txt")
          machine.fail("grep -q '${adminPassword}' /tmp/odoo-unit.txt")
          machine.fail("grep -q '${adminPassword}' ${wrapper}")
          pid = machine.succeed("systemctl show -p MainPID --value odoo").strip()
          machine.succeed(
              f"tr '\\0' '\\n' < /proc/{pid}/environ > /tmp/odoo-environ.txt",
              "grep -qx 'ODOO_ADMIN_PASSWD=${adminPassword}' /tmp/odoo-environ.txt",
          )

      with subtest("ODOO_ADMIN_PASSWD becomes Odoo's admin_passwd"):
          machine.succeed("install -m 0600 ${odooRc} /tmp/effective.conf")
          # --save writes the effective configuration while it parses, before any
          # database work, so the exit status of the rest does not matter here.
          machine.execute(
              "ODOO_RC=/tmp/effective.conf ODOO_ADMIN_PASSWD=${sentinel} "
              "${package}/bin/odoo --save --stop-after-init --no-http"
          )
          machine.succeed("grep -Eq '^admin_passwd = ${sentinel}$' /tmp/effective.conf")
          # and the three addon directories survived Odoo's own check of addons_path
          machine.succeed("grep -Eq '^addons_path = .*odoo19-addons-auth-oidc' /tmp/effective.conf")
          machine.succeed("grep -Eq '^addons_path = .*odoo19-addons-l10n-nl-tax-statement' /tmp/effective.conf")
          machine.succeed("grep -Eq '^addons_path = .*odoo19-addons-report-xlsx' /tmp/effective.conf")

      with subtest("no credential, no start"):
          machine.succeed("mkdir -p /tmp/empty-creds && : > /tmp/empty-creds/adminPassword")
          machine.fail("CREDENTIALS_DIRECTORY=/tmp/empty-creds ${wrapper} --version")

      with subtest("memory: the limits do not recycle workers"):
          # vsz is what limit_memory_soft/_hard are compared against, so these are
          # the numbers the module's estimate has to beat. Printed, not asserted:
          # the soft limit above them is the assertion.
          print(machine.succeed("ps -eo pid,user,vsz,rss,comm,args | grep -F odoo | grep -v grep"))
          print(machine.succeed("systemctl show odoo -p MemoryCurrent -p MemoryPeak || true"))
          machine.succeed(save_journal)
          machine.fail(f"grep -qi 'memory limit' {journal}")
          machine.fail(f"grep -qi 'triggering massive restart' {journal}")

      with subtest("wkhtmltopdf renders under the unit's syscall filter"):
          machine.succeed("grep -q wkhtmltopdf ${package}/bin/odoo")
          machine.succeed(
              "printf '%s' '<html><body><h1>invoice</h1>"
              "<script>document.write(1+1)</script></body></html>' > /tmp/invoice.html"
          )
          machine.succeed(
              "systemd-run --wait --collect --pipe "
              "--property=SystemCallFilter=@system-service "
              "--property=SystemCallArchitectures=native "
              "--property=NoNewPrivileges=yes --property=PrivateDevices=yes "
              "--property=RestrictNamespaces=yes --property=LockPersonality=yes "
              "--property=RestrictRealtime=yes "
              "wkhtmltopdf --disable-smart-shrinking /tmp/invoice.html /tmp/invoice.pdf"
          )
          machine.succeed(
              "test -s /tmp/invoice.pdf",
              "test \"$(head -c 4 /tmp/invoice.pdf)\" = '%PDF'",
          )

      with subtest("the two OCA modules install"):
          machine.succeed("systemctl stop odoo")
          # The service's filestore belongs to the user systemd gave it, which may be
          # a dynamic one; install from a data directory of our own, against the same
          # database and the same addons_path. The `odoo` role is reached by peer
          # authentication, so the command runs as the `odoo` user.
          machine.succeed("mkdir -p /tmp/install-data && chown odoo /tmp/install-data")
          machine.succeed(
              "sed 's|^data_dir=.*|data_dir=/tmp/install-data|' ${odooRc} > /tmp/install.conf"
              " && chmod 0644 /tmp/install.conf"
          )
          print(machine.succeed(
              "su -s /bin/sh odoo -c 'ODOO_RC=/tmp/install.conf HOME=/tmp/install-data "
              "${package}/bin/odoo -d odoo -i ${ocaModules} --stop-after-init --no-http' 2>&1 | tail -30"
          ))
          installed = machine.succeed(
              "su -s /bin/sh postgres -c \"psql -At -d odoo -c \\\"select name || '=' || state "
              "from ir_module_module where name in ('auth_oidc','l10n_nl_tax_statement','report_xlsx') "
              "order by name\\\"\""
          )
          print(installed)
          for m in ("auth_oidc=installed", "l10n_nl_tax_statement=installed", "report_xlsx=installed"):
              assert m in installed, installed

      with subtest("and Odoo still serves afterwards"):
          machine.succeed("systemctl start odoo")
          for listener in odoo_listeners:
              machine.wait_until_succeeds(listener_up(listener), timeout=90)
          status = machine.succeed(
              "curl -s -o /dev/null -w '%{http_code}' ${odooUrl}/web/login"
          ).strip()
          assert status == "200", f"/web/login answered {status} after installing the addons"
          # The heaviest state this test reaches: the OCA modules and everything
          # they depend on are in the registry. The address space of a worker here
          # is the one limit_memory_soft has to sit above.
          print(machine.succeed("ps -eo pid,user,vsz,rss,args | grep -F odoo | grep -v grep"))
          machine.succeed(save_journal)
          machine.fail(f"grep -qi 'memory limit' {journal}")

      with subtest("the six Oteny modules install, and their backend assets compile"):
          machine.succeed("systemctl stop odoo")
          # A data directory of our own again (see "the two OCA modules install"
          # above): the running service's filestore belongs to whatever user
          # systemd gave it, and this install runs as the `odoo` role directly.
          machine.succeed("mkdir -p /tmp/install-data-oteny && chown odoo /tmp/install-data-oteny")
          machine.succeed(
              "sed 's|^data_dir=.*|data_dir=/tmp/install-data-oteny|' ${odooRc} > /tmp/install-oteny.conf"
              " && chmod 0644 /tmp/install-oteny.conf"
          )
          print(machine.succeed(
              "su -s /bin/sh odoo -c 'ODOO_RC=/tmp/install-oteny.conf HOME=/tmp/install-data-oteny "
              "${package}/bin/odoo -d odoo -i ${otenyModules} --stop-after-init --no-http' 2>&1 | tail -40"
          ))
          installed = machine.succeed(
              "su -s /bin/sh postgres -c \"psql -At -d odoo -c \\\"select name || '=' || state "
              "from ir_module_module where name in (${otenyModuleNamesSql}) "
              "order by name\\\"\""
          )
          print(installed)
          for m in (${otenyExpectedStates}):
              assert m in installed, installed

          machine.succeed("systemctl start odoo")
          for listener in odoo_listeners:
              machine.wait_until_succeeds(listener_up(listener), timeout=90)
          status = machine.succeed(
              "curl -s -o /dev/null -w '%{http_code}' ${odooUrl}/web/login"
          ).strip()
          assert status == "200", f"/web/login answered {status} after installing the Oteny modules"

          # The backend asset bundle: a public route (every logged-out visitor's
          # login page needs web.assets_backend too), so this proves the SCSS of
          # oteny_color_scheme and oteny_audit really compiles rather than just
          # sitting on disk. curl -f turns a 500 from a broken bundle into a
          # failed assertion instead of a 200 with nothing useful in it.
          bundle = json.loads(machine.succeed("curl -s ${odooUrl}/web/bundle/web.assets_backend"))
          css_srcs = [e["src"] for e in bundle if e.get("type") == "link" and e.get("src")]
          assert css_srcs, f"no css entries in the web.assets_backend bundle: {bundle}"
          for src in css_srcs:
              machine.succeed(f"curl -sf ${odooUrl}{src} -o /tmp/oteny-bundle.css")
              machine.succeed("test -s /tmp/oteny-bundle.css")
    '';
}
