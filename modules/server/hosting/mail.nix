# Stalwart (upkgs.stalwart_1, 1.2.0 here) as the mail server for
# vanwaaijproductions.com on the app-hosting node, beside Odoo
# (modules/server/hosting/odoo.nix) and the PostgreSQL that Odoo already runs.
# Plan: docs/plans/2026-11-30-odoo-mail-peppol-design.md, port design:
# /var/lib/hermes/workspace/odoo-mail-peppol/plans/stalwart-1x-port-design.md,
# operator's manual: docs/mail.md (still 0.15.5-shaped; E3's job to rewrite).
#
# This replaces nixpkgs' `services.stalwart`, which only renders a TOML
# settings file - 1.x's `--config` argument is a *datastore descriptor*
# (verbatim `config.json`), not a settings file, and everything else is a
# database object reached over JMAP. There is nothing to reuse from that
# nixpkgs module for 1.x beyond its hardening block and dataDir convention,
# both copied below. Four findings shaped this module - the first two are
# read from the 1.2.0/stalwart-cli 2.0.0 source and the live schema
# (`stalwart-cli describe`); the third was found only by actually running a
# standalone 1.2.0 server outside a VM (slice E1 rehearsal) and *contradicts*
# the design doc's own proposed fix, which is why the log is the authority
# here, not the doc; the fourth (slice F1) was found live on hestia itself,
# after the first three had already shipped:
#
#  1. Bootstrap. A blank `config.json` starts the server in bootstrap mode,
#     where the only object reachable is the `Bootstrap` singleton. One
#     `stalwart-cli apply` of it (authenticated as `STALWART_RECOVERY_ADMIN`,
#     the unconditional fallback administrator - the structural analogue of
#     0.15.5's `authentication.fallback-admin`) builds the real PostgreSQL
#     store, writes config.json, and leaves bootstrap mode. Every start after
#     the first answers the same update with "This operation is only allowed
#     in bootstrap mode" - expected, not a failure.
#  2. The main plan (Domain, Certificate, SystemSettings, NetworkListener,
#     MtaStageAuth/Rcpt, Account, DkimSignature, Tracer, and the relay
#     objects) is safe to run on every start: `upsert` matches an existing
#     object on a stable key and only touches it if something differs;
#     `reconcile` makes the given objects the *entire* set of that type,
#     destroying anything else - used for NetworkListener and Certificate,
#     which have no business key of their own (the schema's "label" property
#     for Certificate is read-only, so an explicit `matchOn` is required; see
#     tools/mailPlan.nix). `PasswordCredential.secret` is a plain string, not the
#     `SecretText` File/EnvironmentVariable union every other secret-shaped
#     field here is, so the rendered plan genuinely holds an account's
#     plaintext password for the seconds between the prepare script
#     substituting it in and `apply` reading the file - a real, narrow
#     regression from 0.15.5's "no secret ever touches a rendered file",
#     mitigated the same way 0.15.5 mitigates its own macro-target files:
#     0400, tmpfs, built from a Nix-store *template* that carries a
#     `@@secret:NAME@@` token, substituted by `jq`'s `walk()` immediately
#     before `apply` runs and removed on the next start before being
#     rewritten.
#  3. A `NetworkListener`/`Certificate` change made through `apply` does not
#     take live effect on the running process (confirmed in the port design's
#     own spike, run 4: the registry write succeeded, but the journal never
#     logged a listener bind for the new set - only `insert_safe_defaults`'
#     own defaults, inserted on any start with zero NetworkListener objects,
#     were ever actually bound). So the unit self-restarts once after the
#     first main-plan apply that actually replaces those defaults - detected
#     from `apply --json`'s own NDJSON output, not guessed: a `reconcile`
#     that destroys pre-existing objects emits a second record with
#     `"stage":"cleanup"`, which only happens the one time `insert_safe_defaults`'
#     set is being replaced (every later start matches the existing,
#     unchanged objects by their natural `name` and reports no cleanup at
#     all - re-verified live, E1). Every later config change made through Nix
#     already gets a process restart for free (the unit's ExecStart/config
#     changed, so `nixos-rebuild switch` restarts it), and a certificate
#     renewal already gets one from `stalwart-tls.service` below (unchanged
#     from 0.15.5) - so this is the only place the module has to trigger its
#     own restart.
#
#     The port design doc proposed a *different* fix for a related race
#     (leaving bootstrap mode and the main plan becoming valid is not
#     perfectly atomic: the very next apply can still answer "forbidden: the
#     server is in bootstrap mode"): "a short bounded retry inside the apply
#     script, between the two apply calls". Measured here, repeatedly, over
#     more than 30 seconds in the same process: it does not clear. It only
#     clears on a fresh process start (config.json already exists, so the new
#     process is never in bootstrap mode at all) - exactly the "accident of
#     systemd's restart behaviour" the design doc itself observed and set
#     aside. So this module does not retry that error at all: the apply
#     script treats it as a plain failure, `ExecStartPost` fails, and
#     `Restart=on-failure` gives the unit the fresh process it actually needs.
#     Treat this header note as superseding the design doc's "short bounded
#     retry" line.
#
#  4. (slice F1, found live on hestia 2026-12-07) Point 3 above is only about
#     listeners and certificates; everything else the main plan writes -
#     MtaStageAuth/Rcpt, the relay objects, Tracer, SystemSettings - lives in
#     the running process's `Core`, which `apply` also never rebuilds
#     (crates/common/src/cache/reload.rs: only an explicit reload calls
#     `Core::parse` and swaps `self.inner.shared_core`). A plan change to one
#     of these fields - `MtaStageRcpt.allowRelaying` going from a constant
#     `false` to the authenticated-relay expression, in the incident that
#     found this - applies to the database but not to the live process,
#     because the unit starts Stalwart (which loads whatever Core the
#     database held at that moment) *before* `ExecStartPost` applies the new
#     plan; the process is one version behind until something restarts it.
#     The fresh-install path never showed this: it restarts anyway, for the
#     NetworkListener cleanup in point 3. Fixed by applying a one-op
#     `Action.ReloadSettings` plan (`tools/mailPlan.nix`'s `mkReloadPlan`) as
#     its own call, after the main plan and after point 3's own
#     cleanup-triggered restart check - see the call site in `apply` below.
#
# Webmail (slice E3b, owner decision 2026-12-01/02): Bulwark Lite, served by Stalwart
# itself as an `Application` at urlPrefix "/webmail" - no Node process, no container, no
# CORS (same origin as JMAP). The zip is `fetchurl`'d into the Nix store at eval/build
# time (pinned release + sha256, cfg.bulwark below) and mounted from a `file://` path -
# nothing downloaded at runtime. `tools/mailPlan.nix`'s `mkWebmailPlan` turns this into
# the `Application` + `Action/UpdateApps` ops (the two-step shape LITE-README.md's own
# install recipe documents: creating the Application alone mounts nothing) - applied by
# its own `stalwart-cli apply` call below, deliberately never folded into the main plan.
# Found live (E3b run 1): `Action/UpdateApps` re-fetches *every* registered Application,
# not just this one - including Stalwart's own built-in web admin UI default, still
# fetched from GitHub (see "Not done in this slice" below) - and in a VM with no
# internet that unrelated fetch blocked Stalwart's own JMAP handler long enough that
# this call's own request to it timed out, reporting the whole op as failed despite
# this `Application` itself (a `file://` path, nothing to fetch) having applied
# cleanly. Mixed into the main, no-`--continue-on-error` plan, that would have
# crash-looped mail delivery over a resource that has nothing to do with it - so this
# call's own failure is only logged, never fails the unit.
#
# Not done in this slice: the same `file://` pinning for Stalwart's own bundled web
# admin UI (`upkgs.stalwart_1.webui` builds a `webui.zip` in the right shape), which
# would stop every start from trying to fetch it from GitHub (see above - now a closer
# source of a real delay in a no-internet VM, not just a cosmetic journal line). Still
# open because the *existing* Application object `insert_safe_defaults` inserts for it
# has an unknown matchOn key (not checked live - would need its own VM run just to read
# back with `stalwart-cli query Application`, which this slice's 3-run budget does not
# have room for alongside Bulwark itself). hestia has internet, so the fetch itself
# should succeed quickly there; the VM test still whitelists the failure/delay it causes
# with no network, same precedent as 0.15.5's one-time ASN download.
#
# Memory on hestia (3.8 GB shared with ~0.75 GB of base system, PostgreSQL and
# Odoo's 2 G cgroup): `MemoryHigh` only, no `MemoryMax` - the stores are in
# PostgreSQL, not in Stalwart's own process. Slice E3b measured the cgroup's
# own memory.stat for the first time: `anon`+`shmem` (Stalwart's real,
# non-reclaimable footprint) was ~113 MiB with both Applications mounted and
# an empty mailstore, up from 0.15.5's own measured floor of ~38 MiB - the
# Applications' own resources (Bulwark Lite's bundle, the spam filter) are
# the likely growth, not a leak. `MemoryPeak` looked much higher (close to
# whatever MemoryHigh was set to, moving targets be it 384M or 448M when
# this slice tried raising it) because it also counts the Applications'
# files as *reclaimable page cache* - which `MemoryHigh` is specifically
# meant to reclaim under pressure, not a reason to raise the ceiling. 256M
# is a little over double the measured anon+shmem; re-measure again once
# this runs for real, with a real mailbox in actual use.
#
# Owner decision 2026-12-02: `accounts.<name>.description` is dropped
# entirely (E1 kept it as a documented no-op; 1.x's Account has no field for
# free text at all, so the option bought nothing).
{
  config,
  lib,
  pkgs,
  upkgs,
  hostPlatform,
  tools,
  ...
}:
let
  cfg = config.hosting.mail;
  secretPaths = config.services.onepassword-secrets.secretPaths;
  plan = tools.mailPlan { inherit lib; };

  stalwartPkg = upkgs.stalwart_1;
  stalwartCli = upkgs.stalwart-cli;

  # The PostgreSQL database and role. Equal to the service user on purpose:
  # peer authentication over the unix socket maps the one to the other, and
  # `ensureDBOwnership` requires the database to be named after its owner.
  database = "stalwart";
  stalwartUser = "stalwart";
  stalwartGroup = "stalwart";
  # DataStore.PostgreSql.poolMaxConnections, same value and reasoning as
  # 0.15.5's `store.db.pool.max-connections`: against Odoo's db_maxconn and
  # PostgreSQL's max_connections (the eval check holds the three together).
  pgPoolMaxConnections = 8;

  # Listeners. Unchanged from 0.15.5: 25 takes mail from the internet, 587 is
  # submission (authenticated over STARTTLS), 993 is IMAP over implicit TLS.
  # No 465, no plain 143, no POP3, no ManageSieve. The management interface,
  # JMAP and the web interface share one HTTP listener on loopback.
  smtpPort = 25;
  submissionPort = 587;
  imapsPort = 993;
  httpPort = 8080;
  publicPorts = [
    smtpPort
    submissionPort
    imapsPort
  ];

  dataDir = "/var/lib/stalwart";
  configFile = "${dataDir}/config.json";
  tlsDir = "${dataDir}/tls";
  dkimDir = "${dataDir}/dkim";
  # tmpfs, created and removed with the unit.
  secretsDir = "/run/stalwart/secrets";
  runtimeDir = "/run/stalwart";

  # opnix secret names must be camelCase, so derive them once and let the
  # definition, the credential, the plan template and the test share the
  # derivation.
  camel =
    s:
    lib.concatMapStrings (w: lib.toUpper (builtins.substring 0 1 w) + builtins.substring 1 (-1) w) (
      lib.splitString "-" s
    );
  accountSecret = login: "mailAccount${camel login}";
  adminSecret = "mailAdminPassword";
  relaySecret = "mailRelayPassword";

  # Every secret this host hands to Stalwart, as opnix name -> opnix path.
  credentials =
    lib.mapAttrs' (
      login: _: lib.nameValuePair (accountSecret login) secretPaths.${accountSecret login}
    ) cfg.accounts
    // {
      ${adminSecret} = secretPaths.${adminSecret};
    }
    // lib.optionalAttrs (cfg.relay != null) { ${relaySecret} = secretPaths.${relaySecret}; };

  # The Bulwark Lite zip, fetched into the store at build time (nothing downloaded by
  # Stalwart at runtime) - only realised when actually referenced, i.e. when
  # cfg.webmail == "bulwark". To bump: pick the new release tag from
  # github.com/bulwarkmail/webmail/releases (tags carry no "v" prefix), download
  # bulwark-lite-stalwart.zip and its .sha256 file from that tag, confirm `sha256sum`
  # matches the .sha256 file, convert to SRI (`nix hash convert --hash-algo sha256
  # --to sri <hex>`), update both options below, and have the owner approve the new
  # hash (docs/hestia-odoo-mail-owner-tasks.md) before this module is ever applied with
  # it - Stalwart itself checks no hash or signature when it reads a file:// resource.
  bulwarkZip = pkgs.fetchurl {
    url = "https://github.com/bulwarkmail/webmail/releases/download/${cfg.bulwark.version}/bulwark-lite-stalwart.zip";
    hash = cfg.bulwark.hash;
  };
  webmailApp =
    if cfg.webmail == "bulwark" then
      {
        description = "Bulwark Webmail";
        resourceUrl = "file://${bulwarkZip}";
        urlPrefix = "/webmail";
      }
    else
      null;

  # Exactly what a browser running Bulwark Lite needs from this origin, confirmed
  # against the real Bulwark docs (deployment/stalwart-app.md, "Choosing the prefix";
  # getting-started/lite.md's CORS note) rather than guessed: `/webmail` (the app
  # itself, including its locale-prefixed sub-paths and `manifest.json`), the JMAP
  # discovery/session/upload/download endpoints Stalwart reserves under `/jmap` and
  # `/.well-known/jmap`, and the password sign-in endpoints under `/api/auth` and
  # `/auth` (Stalwart's own OAuth2 token issuance, `/auth/token`, plus
  # `/auth/register` for the client auto-registration Stalwart 1.x does on first
  # sign-in). `auth` and `jmap` are first-path-segments Stalwart reserves to itself
  # (LITE-README.md "Choosing the prefix"), so allowing the whole prefix exposes
  # nothing beyond Stalwart's own authentication/JMAP surface - never `/api` as a
  # whole, which also holds the admin-only management API.
  webmailPublicPathPrefixes = [
    "/webmail"
    "/.well-known/jmap"
    "/jmap"
    "/api/auth"
    "/auth"
  ];

  # The logins that may use any address of the domain as the envelope sender.
  planAccounts = lib.mapAttrsToList (login: a: {
    inherit login;
    secretName = accountSecret login;
    aliases = a.aliases;
    sendAsAnyLocalAddress = a.sendAsAnyLocalAddress;
    admin = a.admin;
  }) cfg.accounts;

  bootstrapPlanFile = pkgs.writeText "stalwart-bootstrap-plan.ndjson" (
    lib.concatMapStringsSep "\n" builtins.toJSON (
      plan.mkBootstrapPlan {
        hostName = cfg.hostName;
        domain = cfg.domain;
        pgSocketDir = "/run/postgresql";
        pgDatabase = database;
        pgUser = database;
        inherit pgPoolMaxConnections;
      }
    )
    + "\n"
  );

  # Holds `@@secret:mailAccount<Login>@@` tokens: substituted for the real
  # password at runtime by the prepare script, into a file under /run that is
  # never in the Nix store (see the module header for why this one field,
  # unlike every other secret here, cannot be a `{"@type":"File",...}`
  # reference).
  mainPlanTemplateFile = pkgs.writeText "stalwart-main-plan.ndjson.in" (
    lib.concatMapStringsSep "\n" builtins.toJSON (
      plan.mkMainPlan {
        domain = cfg.domain;
        accounts = planAccounts;
        inherit smtpPort submissionPort imapsPort;
        httpBind = "127.0.0.1:${toString httpPort}";
        certFile = "${tlsDir}/cert.pem";
        keyFile = "${tlsDir}/key.pem";
        dkimSelector = cfg.dkim.selector;
        dkimKeyFile = "${dkimDir}/${cfg.dkim.selector}.key";
        relay =
          if cfg.relay == null then
            null
          else
            {
              inherit (cfg.relay) host port username;
              authSecretFile = "${secretsDir}/${relaySecret}";
            };
        inherit (cfg) dnsServers;
      }
    )
    + "\n"
  );

  # Applied by its own, separate `stalwart-cli apply` call (see
  # tools/mailPlan.nix's own comment on `mkWebmailPlan` for why it must not share
  # the main plan's file or its pass/fail signal). No secret of any kind, so -
  # unlike the main and bootstrap plans - this one needs no runtime templating: a
  # plain Nix-store file is fine.
  webmailPlanFile = pkgs.writeText "stalwart-webmail-plan.ndjson" (
    lib.concatMapStringsSep "\n" builtins.toJSON (plan.mkWebmailPlan { inherit webmailApp; }) + "\n"
  );

  # Applied by its own call, after the main plan (see the call site in `apply`
  # below for why this is not folded into the main plan file itself - slice
  # F1, same reasoning as mkWebmailPlan's own separation: a shared file must
  # not let one op's failure policy gate another's).
  reloadPlanFile = pkgs.writeText "stalwart-reload-plan.ndjson" (
    lib.concatMapStringsSep "\n" builtins.toJSON plan.mkReloadPlan + "\n"
  );

  # A unit's PATH is whatever systemd's default is, so every script below sets
  # its own; the tools that matter are named with their store path anyway.
  scriptPath = lib.makeBinPath [
    pkgs.coreutils
    pkgs.diffutils
    pkgs.gnugrep
    pkgs.jq
    pkgs.curl
    pkgs.openssl
    config.systemd.package
  ];

  cli = lib.getExe' stalwartCli "stalwart-cli";

  prepare = pkgs.writeShellScript "stalwart-prepare" ''
    set -euo pipefail
    export PATH=${scriptPath}
    umask 0077

    install -d -m 0700 ${secretsDir}

    # Every file this script writes is removed first: it then gives them a
    # mode that does not allow writing, and a second start (the runtime
    # directory survives a reload, the state directory survives everything)
    # would otherwise fail to truncate its own output and take the unit down
    # with it.
    write_private() {
      rm -f "$1"
      cat > "$1"
      chmod "$2" "$1"
    }

    copy_secret() {
      src="$CREDENTIALS_DIRECTORY/$1"
      if [ ! -s "$src" ]; then
        echo "mail: credential $1 is missing or empty; refusing to start with an unset password" >&2
        exit 1
      fi
      # $(cat) drops the trailing newline a secret manager may have added:
      # Stalwart compares the file's bytes with the password as typed.
      printf '%s' "$(cat "$src")" | write_private ${secretsDir}/"$1" 0400
    }

    ${lib.concatMapStringsSep "\n" (n: "copy_secret ${lib.escapeShellArg n}") (
      lib.attrNames credentials
    )}

    rm -f ${runtimeDir}/env
    printf 'STALWART_RECOVERY_ADMIN=admin:%s\n' "$(cat ${secretsDir}/${adminSecret})" \
      > ${runtimeDir}/env
    chmod 0400 ${runtimeDir}/env

    # The DKIM key, generated here rather than in the store (a store path is
    # world-readable) and persisting in the state directory, so the published
    # record stays valid across rebuilds - unchanged mechanism from 0.15.5.
    # Stalwart's DkimSignature.privateKey accepts both the PKCS#1 and the
    # PKCS#8 encoding, so whichever `openssl genrsa` writes is fine. No
    # `chown` afterwards: this script already runs as ${stalwartUser} (the
    # unit's own User=), and `chown` itself needs a capability the unit's
    # SystemCallFilter refuses - every earlier run crashed here with SIGSYS
    # [E1, run 1] before this was removed.
    install -d -m 0700 ${dkimDir}
    key=${dkimDir}/${cfg.dkim.selector}.key
    if [ ! -s "$key" ]; then
      openssl genrsa -out "$key" ${toString cfg.dkim.keyBits}
      chmod 0400 "$key"
      echo "mail: generated a DKIM key in $key; read its DNS record with: ${cli} --url http://127.0.0.1:${toString httpPort} --user admin --password <recovery admin password> get DkimSignature <id> (id from 'query DkimSignature'); docs/mail.md (E3)" >&2
    fi

    # The main plan template, with every @@secret:...@@ token replaced by the
    # real byte, JSON-escaped by jq's walk() so the substitution is safe
    # whatever characters the password contains. Built fresh every start,
    # 0400, under RuntimeDirectory (tmpfs, destroyed with the unit).
    rm -f ${runtimeDir}/plan-main.ndjson
    cp ${mainPlanTemplateFile} ${runtimeDir}/plan-main.ndjson.tmp
    chmod 0600 ${runtimeDir}/plan-main.ndjson.tmp
    ${lib.concatMapStringsSep "\n" (login: ''
      value=$(cat ${secretsDir}/${accountSecret login})
      jq -c --arg token ${lib.escapeShellArg "@@secret:${accountSecret login}@@"} --arg val "$value" \
        'walk(if type == "string" and . == $token then $val else . end)' \
        ${runtimeDir}/plan-main.ndjson.tmp > ${runtimeDir}/plan-main.ndjson.tmp2
      mv ${runtimeDir}/plan-main.ndjson.tmp2 ${runtimeDir}/plan-main.ndjson.tmp
    '') (lib.attrNames cfg.accounts)}
    mv ${runtimeDir}/plan-main.ndjson.tmp ${runtimeDir}/plan-main.ndjson
    chmod 0400 ${runtimeDir}/plan-main.ndjson
  '';

  # Run once as ExecStartPost, after Stalwart's own HTTP listener answers.
  # Exits non-zero on any real failure, which is what makes `Restart=on-failure`
  # give the unit the fresh process it needs for the bootstrap race in the
  # header above - deliberately: a plan that stops applying correctly should
  # stop the service looking healthy, not silently leave it half-configured.
  apply = pkgs.writeShellScript "stalwart-apply" ''
    set -euo pipefail
    export PATH=${scriptPath}
    export STALWART_URL=http://127.0.0.1:${toString httpPort}
    export STALWART_USER=admin
    export STALWART_PASSWORD="$(cat ${secretsDir}/${adminSecret})"
    export HOME=${runtimeDir}/cli-home
    install -d -m 0700 "$HOME"

    for i in $(seq 1 60); do
      if curl -s -o /dev/null http://127.0.0.1:${toString httpPort}/; then
        break
      fi
      sleep 1
    done

    # Leaves bootstrap mode on the very first start only. config.json is
    # written the moment that completes, so its existence - checked locally,
    # not by parsing stalwart-cli's error text - is what this script uses to
    # skip the bootstrap apply on every later start: running it anyway when
    # the registry is no longer "ephemeral" always fails with "This
    # operation is only allowed in bootstrap mode", which is harmless to the
    # unit (continue-on-error) but logs an error-level event on every single
    # start forever [E1, run 1] for no reason, once this file exists.
    if [ ! -s ${configFile} ]; then
      ${cli} --no-color apply --file ${bootstrapPlanFile} --continue-on-error || true

      for i in $(seq 1 60); do
        if curl -s -o /dev/null http://127.0.0.1:${toString httpPort}/; then
          break
        fi
        sleep 1
      done
    fi

    out=${runtimeDir}/apply-main.json
    rm -f "$out"
    # Deliberately no --continue-on-error: an account whose password
    # Authentication.minPasswordStrength refuses (zxcvbn; 1Password-generated
    # passwords should clear it, a short hand-typed one during manual testing
    # might not) must fail the unit loudly, not silently skip that account.
    # stalwart-cli's own error already names the plan-local key
    # (`acct-<login>`, never the password), which is why this script adds
    # nothing more for that case.
    if ! ${cli} --no-color apply --file ${runtimeDir}/plan-main.ndjson --json > "$out"; then
      echo "mail: the main plan failed to apply; see the lines above and $out" >&2
      cat "$out" >&2
      exit 1
    fi
    cat "$out"

    # The one case the module restarts itself for: a `reconcile` that just
    # destroyed insert_safe_defaults' own listener set (the only time this
    # happens - see the module header). Detected from apply's own NDJSON, not
    # guessed.
    #
    # This runs as the unprivileged ${stalwartUser} user (ExecStartPost
    # inherits the unit's User=), so it cannot ask systemd for a restart
    # directly: `systemd-run ... systemctl try-restart` fails outright
    # ("Access denied") without polkit/D-Bus privilege [E1, run 1] - and
    # calling it from *inside* this unit's own still-running start
    # transaction would deadlock even with privilege. So instead this script
    # exits non-zero on purpose: the unit is already `Restart=on-failure`
    # (needed for the bootstrap-mode race above), and a nonzero ExecStartPost
    # fails the unit exactly the same way that race does, giving it the fresh
    # process that actually binds the real listeners. The next start's apply
    # is then a true no-op (nothing left to reconcile), so this converges in
    # one extra restart, not a loop.
    if grep -q '"stage":"cleanup"' "$out" && grep -q '"object":"NetworkListener"' "$out"; then
      echo "mail: NetworkListener's defaults were just replaced; failing this start on purpose so Restart=on-failure gives the real listeners a fresh process" >&2
      exit 1
    fi

    # Makes the plan just applied above take live effect (slice F1, found on
    # hestia 2026-12-07): `stalwart-cli apply` only writes registry objects,
    # it does not rebuild the running process's `Core` - the running Stalwart
    # kept refusing relay for a signed-in account after a rebuild that had
    # already changed MtaStageRcpt.allowRelaying in the database, because
    # this unit starts the process first (it loads whatever Core the database
    # held at boot), then applies the plan; without this call the running
    # process stays one version behind until the next restart. Not needed
    # when the branch above already exits 1: that always restarts the
    # process, and a fresh process parses Core straight from the database it
    # just applied to, same as a reload would. Its own call, its own output
    # file (tools/mailPlan.nix's own comment on mkReloadPlan says why), and a
    # failure here is only logged, never fatal: leaving the old Core in place
    # is better than crash-looping mail delivery over a reload that cannot
    # apply.
    reload_out=${runtimeDir}/apply-reload.json
    rm -f "$reload_out"
    if ! ${cli} --no-color apply --file ${reloadPlanFile} --json > "$reload_out"; then
      echo "mail: the reload action failed to apply; the running process may still be serving stale settings - see $reload_out" >&2
      cat "$reload_out" >&2
    fi

    ${lib.optionalString (cfg.webmail != null) ''
      # Its own call, never folded into the main plan above (tools/mailPlan.nix's
      # own comment on mkWebmailPlan says why: Action/UpdateApps also re-fetches
      # Stalwart's own built-in web admin UI default, still from GitHub - found
      # live, E3b run 1, to block long enough on a host with no working network
      # path to github.com that it failed this call outright and, folded into the
      # main plan, would have crash-looped mail delivery over it). A failure here
      # is only logged, never fatal: Bulwark not (re)mounting this one start is
      # far better than the mailbox-critical half going down with it.
      webmail_out=${runtimeDir}/apply-webmail.json
      rm -f "$webmail_out"
      if ! ${cli} --no-color apply --file ${webmailPlanFile} --json > "$webmail_out"; then
        echo "mail: the webmail plan (Bulwark's Application/UpdateApps) failed to apply; mail itself is unaffected - see $webmail_out" >&2
        cat "$webmail_out" >&2
      fi
    ''}
  '';

  # Traefik owns 80 and 443 on this host, so Stalwart cannot answer an HTTP-01
  # or TLS-ALPN-01 challenge itself, and DNS-01 is out because the zone is
  # edited by hand. Unchanged from 0.15.5: Traefik gets the certificate for the
  # mail host (the public site below is what makes its resolver ask for the
  # name) and this unit copies the pair out of Traefik's ACME store - see
  # docs/mail.md for the full reasoning and failure modes, still accurate for
  # 1.x (only the *destination* of the copy feeds a different object model
  # now: a Certificate object's File-pointer fields, reconciled by the main
  # plan above, rather than a `%{file:...}%` macro in a TOML file).
  acmeStore = config.hosting.traefik.public.acme.storage;
  exportTls = pkgs.writeShellScript "stalwart-tls-export" ''
    set -euo pipefail
    export PATH=${scriptPath}
    umask 0077

    if [ ! -s ${acmeStore} ]; then
      echo "mail: ${acmeStore} does not exist yet; Traefik has no certificate for ${cfg.hostName}" >&2
      exit 0
    fi

    entry=$(jq -c --arg h ${cfg.hostName} '
      [ .. | objects
        | select((.domain|type) == "object" and has("certificate") and has("key"))
        | select(.domain.main == $h or ((.domain.sans // []) | index($h)))
      ] | last // empty' ${acmeStore})

    if [ -z "$entry" ]; then
      echo "mail: no certificate for ${cfg.hostName} in ${acmeStore} yet" >&2
      exit 0
    fi

    install -d -m 0755 -o ${stalwartUser} -g ${stalwartGroup} ${tlsDir}
    tmp=$(mktemp -d --tmpdir=${tlsDir} .export.XXXXXX)
    trap 'rm -rf "$tmp"' EXIT

    printf '%s' "$entry" | jq -r .certificate | base64 -d > "$tmp"/cert.pem
    printf '%s' "$entry" | jq -r .key | base64 -d > "$tmp"/key.pem
    if [ ! -s "$tmp"/cert.pem ] || [ ! -s "$tmp"/key.pem ]; then
      echo "mail: the entry for ${cfg.hostName} in ${acmeStore} has an empty certificate or key" >&2
      exit 1
    fi

    if cmp -s "$tmp"/cert.pem ${tlsDir}/cert.pem && cmp -s "$tmp"/key.pem ${tlsDir}/key.pem; then
      exit 0
    fi

    chown ${stalwartUser}:${stalwartGroup} "$tmp"/cert.pem "$tmp"/key.pem
    chmod 0444 "$tmp"/cert.pem
    chmod 0400 "$tmp"/key.pem
    mv "$tmp"/cert.pem ${tlsDir}/cert.pem
    mv "$tmp"/key.pem ${tlsDir}/key.pem
    echo "mail: exported a new certificate for ${cfg.hostName}" >&2

    # Certificate.certificate/privateKey are File pointers to this same path
    # pair, so the main plan's reconcile never sees a change here (the path
    # didn't change, only the bytes behind it) - the restart is what makes the
    # fresh bytes take effect at all, same as 0.15.5's own reasoning: Stalwart
    # reads a certificate once, at boot, and handles no SIGHUP.
    ${lib.getExe' config.systemd.package "systemctl"} try-restart stalwart.service
  '';

  accountType = lib.types.submodule (
    { name, ... }:
    {
      options = {
        address = lib.mkOption {
          type = lib.types.str;
          default = "${name}@${cfg.domain}";
          defaultText = lib.literalExpression ''"''${name}@''${config.hosting.mail.domain}"'';
          description = ''
            The mailbox's primary address; mail it sends is attributed to it.
            1.x computes this itself as `<login>@<domain>` (`Account.emailAddress`
            is read-only) - this option can no longer point anywhere else, and
            the module asserts that it still agrees with its own default.
          '';
        };
        aliases = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "info@example.org" ];
          description = ''
            Further addresses delivered to this mailbox, which it may also
            send from. This is how an Odoo alias (for example `invoices@`) is
            added once the owner creates it in Odoo: declare it as an alias
            of `catchall`, the mailbox Odoo reads (`docs/mail.md`).
          '';
        };
        sendAsAnyLocalAddress = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Exempt this login from `MtaStageAuth.mustMatchSender`, so it may
            use an envelope sender it does not own. For Odoo, which sends on
            behalf of whatever address an invoice is issued from; a human
            mailbox never needs it.
          '';
        };
        admin = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Give the account the built-in Admin role, so it may sign in to Stalwart's web interface.";
        };
        passwordReference = lib.mkOption {
          type = lib.types.str;
          default = "op://Homelab/stalwart-account-${name}/password";
          defaultText = lib.literalExpression ''"op://Homelab/stalwart-account-''${name}/password"'';
          description = ''
            1Password reference (opnix) of the mailbox password. Fetched to a
            root-only path, handed to the unit as a systemd credential and
            read from a tmpfs copy by the prepare script; never in the store.
            Must clear Stalwart's `Authentication.minPasswordStrength` (zxcvbn)
            - a 1Password-generated password should, a short hand-typed one
            for manual testing might not, and the unit fails loudly (naming
            the login, never the password) if it doesn't.
            `docs/hestia-odoo-mail-secrets.md` lists the items.
          '';
        };
      };
    }
  );

  relayType = lib.types.submodule {
    options = {
      host = lib.mkOption {
        type = lib.types.str;
        example = "smtp.eu.mailgun.org";
        description = "The relay's host name; every message for a non-local domain is handed to it.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 587;
        description = ''
          The relay's submission port. 587 because Hetzner blocks outbound 25
          and 465 on this host (design 3.5, measured 2026-11-30).
        '';
      };
      username = lib.mkOption {
        type = lib.types.str;
        description = "The login Stalwart authenticates to the relay with (not a secret).";
      };
      passwordReference = lib.mkOption {
        type = lib.types.str;
        default = "op://Homelab/stalwart-relay/password";
        description = "1Password reference (opnix) of the relay's password.";
      };
    };
  };
in
lib.optionalAttrs hostPlatform.isLinux {
  options.hosting.mail = {
    enable = lib.mkEnableOption "Stalwart as this host's mail server, with its stores in the local PostgreSQL";

    domain = lib.mkOption {
      type = lib.types.str;
      default = "vanwaaijproductions.com";
      description = ''
        The mail domain: `Domain.name`, which is the DKIM signing domain and
        the domain of the delivery reports Stalwart sends.
      '';
    };

    hostName = lib.mkOption {
      type = lib.types.str;
      default = "mail.vanwaaijproductions.com";
      description = ''
        The mail host's own name: `Bootstrap.defaultHostname` /
        `SystemSettings.defaultHostname` (the EHLO name Stalwart announces
        when it sends and the name in its SMTP greeting) and the name on its
        TLS certificate. Needs an A record to this host, a matching PTR
        record, and it becomes a public Traefik site so that the certificate
        can be obtained at all.
      '';
    };

    accounts = lib.mkOption {
      type = lib.types.attrsOf accountType;
      default = { };
      example = lib.literalExpression ''
        {
          thijs = {
            address = "thijs@vanwaaijproductions.com";
            aliases = [ "info@vanwaaijproductions.com" ];
            admin = true;
          };
        }
      '';
      description = ''
        The mailboxes, by login name. Each becomes an `Account` (`User`) of
        Stalwart's `Internal` directory, matched and updated (`upsert`) on
        every start by `[name, domainId]`.

        Unlike 0.15.5's `memory` directory, this is **not** reconciled: an
        account removed here stops being updated, but is not deleted from
        Stalwart (see tools/mailPlan.nix and the report). This module adds the
        three Odoo needs (`catchall`, `bounce` and the submission account
        `odoo`); `docs/mail.md` shows how to add a human mailbox. The login
        name is also part of an opnix secret name, so keep it to lower-case
        letters, digits and dashes.
      '';
    };

    relay = lib.mkOption {
      type = lib.types.nullOr relayType;
      default = null;
      example = lib.literalExpression ''
        {
          host = "smtp.example.net";
          username = "vanwaaijproductions";
        }
      '';
      description = ''
        Where outgoing mail for other domains goes. When set, every message
        for a domain that is not local is handed to this host with STARTTLS
        required and authentication (`MtaRoute.Relay` + `MtaOutboundStrategy` +
        `MtaTlsStrategy{startTls=Required}`); when null, Stalwart looks up the
        recipient's MX and delivers directly, which does not work from this
        host while Hetzner blocks outbound port 25 (hence the warning). Not
        exercised by any VM test, 0.15.5 or 1.x: a VM relay can only have a
        self-signed certificate, and Stalwart verifies against compiled-in
        webpki roots only.
      '';
    };

    outbound25Open = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        The owner has had Hetzner lift the outbound port 25 limit for this
        host and checked it from hestia itself. Only silences the module's
        "no relay, Hetzner blocks 25" warning when `relay` is null; it does
        not change anything Stalwart is given.
      '';
    };

    dnsServers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "1.1.1.1"
        "9.9.9.9"
      ];
      description = ''
        IP addresses of DNS resolvers Stalwart itself should query over UDP
        port 53 (`DnsResolver.Custom`), instead of its own default (the
        system resolver). Empty (the default, and what every VM test uses)
        keeps the system resolver.

        Found live on hestia (2026-12-07): the system resolver there is
        systemd-resolved's stub (127.0.0.53, search domain from the
        Tailscale netmap) racing a flapping Tailscale DNS (100.100.100.100),
        and every outbound lookup (MX, MTA-STS, TLS-RPT) and inbound
        SPF/DMARC lookup took exactly 15s, with the MX lookup failing
        outright - no mail could leave. Setting this silences that; expect
        a harmless "DNSSEC unavailable, DANE disabled" warning once it is
        set (`DnsResolver.Custom` does not speak DNSSEC), see docs/mail.md.
      '';
    };

    webmail = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "bulwark" ]);
      default = null;
      description = ''
        Which webmail Stalwart itself serves as an `Application` at
        `urlPrefix = "/webmail"` (same origin as JMAP, no CORS), from a
        Nix-store `file://` zip - nothing downloaded at runtime.
        `"bulwark"` (Bulwark Lite, pinned release: `cfg.bulwark` below) or
        `null` (off). The owner dislikes Roundcube; nothing else is wired
        up here on purpose, which is why the type is an enum of exactly
        one value rather than a free-form string.
      '';
    };

    bulwark = {
      version = lib.mkOption {
        type = lib.types.str;
        default = "1.22.1";
        description = ''
          Bulwark Lite's release tag (github.com/bulwarkmail/webmail/releases -
          tags carry no `v` prefix). Only read when `webmail == "bulwark"`.
          See the module's `bulwarkZip` comment for how to bump it.
        '';
      };
      hash = lib.mkOption {
        type = lib.types.str;
        default = "sha256-8XW3zN3KyBkzpv7urIyvJUefLDvjKSJaxLQtMKvQQjA=";
        description = ''
          SRI hash of `bulwark-lite-stalwart.zip` at `version` - verified
          2026-12-02 against the real release: equals both the tag's own
          `bulwark-lite-stalwart.zip.sha256` file and a fresh independent
          download's `sha256sum`. Only read when `webmail == "bulwark"`.
        '';
      };
    };

    memoryHigh = lib.mkOption {
      type = lib.types.str;
      default = "256M";
      description = ''
        `MemoryHigh` of stalwart.service - the point at which the kernel
        starts reclaiming this cgroup hard instead of killing it. No
        `MemoryMax`: a throttled mail server is slow, a killed one loses
        sessions. See the module header for where the number comes from
        (0.15.5's measured floor was ~38 MiB; live, slice E3b, with both
        Applications mounted and an empty mailstore, Stalwart's own
        anonymous memory - `anon`+`shmem` in the cgroup's memory.stat, the
        property that actually matters - was ~113 MiB; `MemoryPeak` looked
        far higher because it also counts the Applications' own files as
        *reclaimable page cache*, which `MemoryHigh` is specifically meant
        to reclaim under pressure rather than refuse, not a sign of
        Stalwart itself growing; re-measure again once this runs
        for real).
      '';
    };

    dkim = {
      selector = lib.mkOption {
        type = lib.types.str;
        default = "mail";
        description = ''
          The DKIM selector, i.e. the `<selector>._domainkey.<domain>` the
          public key is published under (`DkimSignature.selector`). Changing
          it makes the prepare script generate a second key, and the old
          record can go once no mail signed with it is in flight.
        '';
      };
      keyBits = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2048;
        description = ''
          Size of the generated RSA key (`DkimSignature.privateKey`). 2048 is
          the size every verifier is required to support.
        '';
      };
    };

    adminPasswordReference = lib.mkOption {
      type = lib.types.str;
      default = "op://Homelab/stalwart-admin/password";
      description = ''
        1Password reference (opnix) of the password of Stalwart's recovery
        administrator (`STALWART_RECOVERY_ADMIN`, login `admin`) - the
        unconditional fallback login that also doubles as the one identity
        that can complete bootstrap on a blank install. How the queue and the
        logs are reached when no mailbox account can sign in.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.hosting.traefik.public.enable;
        message = ''
          hosting.mail needs hosting.traefik.public.enable: ${cfg.hostName} has
          to be a public site for Traefik's resolver to ask for its
          certificate, which is the certificate Stalwart serves on 587 and 993.
        '';
      }
      {
        assertion = lib.all (login: builtins.match "[a-z0-9-]+" login != null) (lib.attrNames cfg.accounts);
        message = ''
          hosting.mail.accounts: login names must be lower-case letters, digits
          and dashes - they end up in a Stalwart principal name and in an opnix
          secret name (which has to be camelCase). Got:
          ${lib.concatStringsSep ", " (lib.attrNames cfg.accounts)}.
        '';
      }
      {
        # 1.x computes Account.emailAddress as "<login>@<domain>" itself and
        # has no field this module could point elsewhere - unlike 0.15.5,
        # where `principals.<id>.email`'s first entry really was a free-form
        # address. A mismatch here would silently do nothing in Stalwart,
        # which is worse than failing the evaluation.
        assertion = lib.all (login: cfg.accounts.${login}.address == "${login}@${cfg.domain}") (
          lib.attrNames cfg.accounts
        );
        message = ''
          hosting.mail.accounts.*.address can no longer differ from
          "<login>@<domain>": Stalwart 1.x computes an account's primary
          address itself from its login and domain (Account.emailAddress is
          read-only) and has no field this module could set instead. Give the
          mailbox a different login name, or add the address as an alias.
        '';
      }
    ];

    warnings = lib.optional (cfg.relay == null && !cfg.outbound25Open) ''
      hosting.mail.relay is null, so Stalwart delivers to other domains itself,
      over port 25. Hetzner blocks outbound 25 and 465 on hestia (measured
      2026-11-30, design section 3.5), so outgoing mail will sit in the queue
      until it expires. Set hosting.mail.relay (owner decision Q16), or set
      hosting.mail.outbound25Open once Hetzner has actually lifted the limit -
      docs/hestia-odoo-mail-owner-tasks.md.
    '';

    # The mailboxes Odoo needs. They are ordinary accounts on purpose: one
    # mechanism renders all of them, and the owner's own mailbox list (Q14) is
    # added beside them. mkDefault throughout, so a host can redirect any of
    # it without mkForce.
    hosting.mail.accounts = {
      catchall = { };
      bounce = { };
      odoo = {
        sendAsAnyLocalAddress = lib.mkDefault true;
      };
    };

    users.users.${stalwartUser} = {
      isSystemUser = true;
      group = stalwartGroup;
    };
    users.groups.${stalwartGroup} = { };

    systemd.services.stalwart = {
      description = "Stalwart 1.x mail server (declarative via stalwart-cli apply)";
      after = [ "postgresql.target" ];
      requires = [ "postgresql.target" ];
      wants = [ "stalwart-tls.service" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        # Type=notify, not nixpkgs' own "simple": the 1.2.0 binary does call
        # sd_notify(READY=1) once it is actually serving (confirmed by the
        # port design's spike reaching `active` with this Type), matching the
        # upstream-packaged systemd unit's own choice (design doc §1) rather
        # than the 0.15.x-era nixpkgs module's.
        Type = "notify";
        ExecStartPre = "${prepare}";
        ExecStart = "${stalwartPkg}/bin/stalwart --config=${configFile}";
        ExecStartPost = "${apply}";
        # "-": EnvironmentFile is (re-)read before every Exec* of this unit,
        # including the ExecStartPre that creates this very file - it does not
        # exist yet for that first read, and must not fail the unit.
        EnvironmentFile = "-${runtimeDir}/env";
        LoadCredential = map (n: "${n}:${secretPaths.${n}}") (lib.attrNames credentials);

        User = stalwartUser;
        Group = stalwartGroup;
        StateDirectory = "stalwart";
        CacheDirectory = "stalwart"; # the bundled web admin UI's own fetch-and-cache path
        RuntimeDirectory = "stalwart";
        RuntimeDirectoryMode = "0700";

        AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
        CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];

        # The rest of this block is nixpkgs' own `services.stalwart` hardening
        # (`nixos/modules/services/mail/stalwart.nix`), ported as the design
        # doc instructs ("nothing to reuse... beyond copying its hardening
        # block... trivially ported") - unchanged from what that module has
        # applied to Stalwart since 0.12.0.
        KillMode = "process";
        KillSignal = "SIGINT";
        LimitNOFILE = 65536;
        SyslogIdentifier = "stalwart";
        DeviceAllow = [ "" ];
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        PrivateDevices = true;
        PrivateUsers = false; # incompatible with CAP_NET_BIND_SERVICE
        ProcSubset = "pid";
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        ProtectSystem = "strict";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
        UMask = "0077";

        MemoryHigh = cfg.memoryHigh;
        # Between PostgreSQL's -500 and Odoo's +500 (hosting/odoo.nix): the
        # database stays the one the kernel spares, and of the two services on
        # top of it Odoo is the one that grows, so it is reached for first.
        OOMScoreAdjust = 200;

        Restart = "on-failure";
        RestartSec = 2;
        TimeoutStartSec = 120;
      };
      unitConfig = {
        # A first deploy from an empty database legitimately restarts twice
        # on its own (the bootstrap-mode race, then the deliberate
        # NetworkListener-cleanup failure - both in the module header above),
        # plus whatever stalwart-tls.service's own try-restart adds once the
        # certificate is exported for the first time - measured at up to 3-4
        # restarts in a few seconds [E1]. Eight failures in five minutes is
        # still well short of "something restarting will not fix".
        StartLimitBurst = 8;
        StartLimitIntervalSec = 300;
      };
    };

    # Its own database and role in the PostgreSQL this host already runs for
    # Odoo. The version is deliberately *not* set here - see 0.15.5's own
    # reasoning in docs/mail.md, unchanged.
    services.postgresql = {
      enable = true;
      ensureDatabases = [ database ];
      ensureUsers = [
        {
          name = database;
          ensureDBOwnership = true;
        }
      ];
    };

    # Read by PID 1 for the credentials above, hence root-owned.
    services.onepassword-secrets.secrets =
      lib.mapAttrs' (
        login: a:
        lib.nameValuePair (accountSecret login) {
          reference = a.passwordReference;
          mode = "0400";
          owner = "root";
          services = [ "stalwart" ];
        }
      ) cfg.accounts
      // {
        ${adminSecret} = {
          reference = cfg.adminPasswordReference;
          mode = "0400";
          owner = "root";
          services = [ "stalwart" ];
        };
      }
      // lib.optionalAttrs (cfg.relay != null) {
        ${relaySecret} = {
          reference = cfg.relay.passwordReference;
          mode = "0400";
          owner = "root";
          services = [ "stalwart" ];
        };
      };

    # Exactly the ports that face the internet. The HTTP listener is on
    # loopback and stays out. Not `openFirewall` (there is no such option any
    # more - this was always this module's own list, not nixpkgs' module's).
    networking.firewall.allowedTCPPorts = publicPorts;

    systemd.services.stalwart-tls = {
      description = "Export ${cfg.hostName}'s certificate from Traefik to Stalwart";
      after = [ "traefik.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${exportTls}";
      };
    };

    systemd.paths.stalwart-tls = {
      description = "Watch Traefik's ACME store for ${cfg.hostName}'s certificate";
      wantedBy = [ "multi-user.target" ];
      pathConfig = {
        PathChanged = acmeStore;
        Unit = "stalwart-tls.service";
      };
    };

    # The public site exists for the certificate (a `Host(...)` router is what makes
    # Traefik's Let's Encrypt resolver ask for this name, which is the certificate
    # Stalwart serves on 587 and 993) and, once a webmail is chosen, for exactly the
    # paths it needs from a browser - an allow-list (`allowPathPrefixes`), not "deny
    # / with holes": a path not named in `webmailPublicPathPrefixes` answers 403 even
    # though nothing here explicitly denies it. With no webmail, nothing on this site
    # is served to the internet at all, unchanged from before this slice.
    hosting.traefik.public.sites.mail = {
      host = cfg.hostName;
      backend = "http://127.0.0.1:${toString httpPort}";
      allowPathPrefixes = lib.optionals (cfg.webmail != null) webmailPublicPathPrefixes;
      denyPathPrefixes = lib.optional (cfg.webmail == null) "/";
      probePaths = lib.optional (cfg.webmail != null) "/webmail/";
      # Bulwark's own entry document carries a self-referencing CSP meta tag
      # already (script-src/style-src/etc. - LITE-README.md "Security"); this
      # header only adds frame-ancestors, which a <meta> CSP cannot carry at
      # all (CSP spec), plus nosniff - both verified in the VM test not to
      # break the app. No script-src/default-src here, so it cannot collide
      # with the bundle's own policy the way a wholesale replacement would.
      responseHeaders = lib.optionalAttrs (cfg.webmail != null) {
        "Content-Security-Policy" = "frame-ancestors 'none'";
        "X-Content-Type-Options" = "nosniff";
      };
    };
  };
}
