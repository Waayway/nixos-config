# Alerts on the monitor VM (`homelab.monitoring.server.enable` and
# `server.healthchecks.enable`): Grafana-managed rules, one Healthchecks.io check per
# rule, so the phone gets one notification per kind of problem (docs/plans/
# 2026-10-22-monitoring-design.md, section G).
#
# - `checks` below is the one list: every entry with an `expr` becomes an alert rule
#   (label `hc`), a webhook contact point on `https://hc-ping.com/$HC_PING_KEY/<slug>`
#   (Grafana fills in the env var from the ping-key env file, systemd's EnvironmentFile
#   of grafana.service), a route in the notification policy, and a Healthchecks check
#   (`healthchecks-sync`). The watchdog always fires and pings every minute; the
#   `truenas` check has no rule: TrueNAS' own alert service posts to its ping URL.
# - A rule's query returns series only while the condition holds (a comparison), so the
#   condition is "any value" and no data means fine. Webhook bodies carry
#   `"status":"firing"` / `"status":"resolved"`, which the checks filter on
#   (healthchecks-sync.sh).
# - Provisioning files interpolate `$VAR`, so no rule text uses a Grafana `$labels`
#   template; the summaries are plain text.
# - An alert without an `hc` label (none exists) would go to the root receiver, the
#   host-down check: a visible failure instead of a lost alert.
{
  config,
  lib,
  pkgs,
  hostPlatform,
  ...
}:
let
  cfg = config.homelab.monitoring.server;
  enabled = cfg.enable && cfg.healthchecks.enable;
  year = 31536000;

  # hc = check name without the `homelab-` prefix. grace is the check's grace (seconds).
  # `keywords` = the check only reacts to these words in the request body (failure wins;
  # comma-separated lists); null = every request is a plain ping.
  grafanaKeywords = {
    failure = ''"status":"firing"'';
    success = ''"status":"resolved"'';
  };
  checks = [
    {
      hc = "host-down";
      name = "Host down";
      expr = ''up{job="node"} == 0'';
      for = "3m";
      summary = "A host's node exporter has been unreachable for 3 minutes";
    }
    {
      hc = "vm-down";
      name = "VM down";
      expr = ''pve_up{id=~"qemu/.*"} == 0 and on(id) pve_onboot_status == 1'';
      for = "5m";
      summary = "A VM that starts on boot is not running";
    }
    {
      hc = "disk-full";
      name = "Disk almost full";
      expr = ''(1 - node_filesystem_avail_bytes{fstype!~"tmpfs|nfs.*"} / node_filesystem_size_bytes > 0.85) or (pve_disk_usage_bytes{id=~"storage/.*"} / pve_disk_size_bytes{id=~"storage/.*"} > 0.85)'';
      for = "10m";
      summary = "A filesystem or Proxmox storage is more than 85% full";
    }
    {
      hc = "failed-unit";
      name = "Failed unit";
      expr = ''node_systemd_unit_state{state="failed"} == 1'';
      for = "5m";
      summary = "A systemd unit has been failed for 5 minutes";
    }
    {
      hc = "route-down";
      name = "Route down";
      # The front-door routes only; public sites have `public-site` and the mail ports
      # have `mail-port`, so one outage pages once.
      expr = ''probe_success{job="blackbox"} == 0'';
      for = "3m";
      summary = "A route does not answer the blackbox probe";
    }
    {
      hc = "public-site";
      name = "Public site down or certificate expiring";
      # hosting.traefik.public sites (hestia), probed by their public names: down for 5
      # minutes, or the served certificate expires within 14 days (Let's Encrypt renews at
      # 30, so this means renewal has failed for two weeks).
      expr = ''(probe_success{job="public"} == 0) or ((probe_ssl_earliest_cert_expiry{job="public"} - time()) < 14 * 86400)'';
      for = "5m";
      summary = "A public site does not answer, or its certificate expires within 14 days";
    }
    {
      hc = "mail-port";
      name = "Mail port closed or certificate expiring";
      # hosting.mail's public ports (hestia: 25, 587, 993), and the certificate Stalwart
      # itself serves on the implicit-TLS one - which is exported from Traefik's ACME
      # store by a unit of its own, so it can go stale while the web sites are fine.
      # Ten minutes, not five: the export restarts Stalwart when the certificate is
      # renewed, and that must not page.
      expr = ''(probe_success{job=~"mail|mail-tls"} == 0) or ((probe_ssl_earliest_cert_expiry{job="mail-tls"} - time()) < 14 * 86400)'';
      for = "10m";
      summary = "A mail port does not accept connections, or the mail certificate expires within 14 days";
    }
    {
      hc = "truenas-pool";
      name = "TrueNAS pool";
      expr = "truenas_pool_healthy == 0";
      for = "1m";
      summary = "A TrueNAS pool is not healthy";
    }
    {
      hc = "log-budget";
      name = "Log budget hit";
      expr = "loki_budget_exceeded == 1";
      for = "0s";
      summary = "A host used up its daily log budget; its logs are dropped";
    }
    {
      hc = "memory";
      name = "Memory pressure";
      expr = "node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes < 0.10";
      for = "15m";
      summary = "A host has less than 10% memory available";
    }
    {
      hc = "software-behind";
      name = "Software behind upstream";
      expr = "lodestar_software_up_to_date == 0";
      for = "7d";
      summary = "A host has run an older version of tracked software than upstream for more than 7 days";
    }
    {
      hc = "updater-failed";
      name = "Updater failed";
      expr = ''lodestar_update_last_result{result=~"build-failed|push-failed|eval-failed"} == 1'';
      for = "0s";
      summary = "The flake input updater's last run failed (eval, build or push)";
    }
    {
      hc = "upstream-stale";
      name = "Upstream check stale";
      # Stale once the last success is a day old, or while checks fail and none succeeded
      # since the server started.
      expr = "(time() - lodestar_software_latest_checked_timestamp_seconds > 86400) or (lodestar_software_latest_check_errors_total > 0 unless on(software) lodestar_software_latest_checked_timestamp_seconds)";
      for = "1h";
      summary = "Lodestar has not checked upstream versions successfully for more than a day";
    }
    {
      hc = "updater-stale";
      name = "Updater not running";
      expr = "time() - lodestar_update_last_run_timestamp_seconds > 2 * 86400";
      for = "1h";
      summary = "The flake input updater has not finished a run for more than two days";
    }
    {
      hc = "build-failed";
      name = "Build failed";
      expr = ''lodestar_build_last_result{result="failed"} == 1'';
      for = "0s";
      summary = "A Lodestar build on the cache VM failed";
    }
    {
      hc = "watchdog";
      name = "Watchdog";
      expr = "vector(1)";
      for = "0s";
      summary = "Always firing: if the pings stop, the monitor or its network is down";
      timeout = 300;
      grace = 300;
      keywords = null;
      repeat = "1m";
    }
    {
      hc = "hestia-backup";
      name = "Backup (hestia)";
      # No rule: restic-hestia.service pings this check itself (/start, then its exit
      # status and log) through the ping URL in 1Password `healthchecks-hestia-backup`
      # (modules/server/hosting/backup.nix, docs/hestia-restore.md). Nightly, so a day
      # plus two hours for the random delay and the run itself; a backup that silently
      # stops running is the failure this catches and a Prometheus rule could not.
      timeout = 86400;
      grace = 7200;
      keywords = null;
    }
    {
      hc = "themis-backup";
      name = "Backup (themis)";
      # The same as hestia's: no rule, restic-themis.service pings it through the URL in
      # 1Password `healthchecks-themis-backup` (hosts/servers/themis.nix).
      timeout = 86400;
      grace = 7200;
      keywords = null;
    }
    {
      hc = "truenas";
      name = "TrueNAS alerts";
      # TrueNAS' Slack-type alert service sends one message per change
      # (`format_alerts` in middlewared/alert/base.py): "New alert(s):", "The following
      # alert has been cleared:" / "These alerts have been cleared:", then "Current
      # alerts:" while any remain. So: anything new or still active is down, a message
      # that only clears is up. Its "This is a test alert" matches neither (ignored).
      keywords = {
        failure = "New alert,Current alerts:";
        success = "been cleared";
      };
    }
  ];

  withDefaults =
    c:
    {
      timeout = year;
      grace = 60;
      keywords = grafanaKeywords;
      repeat = "4h";
    }
    // c;
  all = map withDefaults checks;
  rules = lib.filter (c: c ? expr) all;
  slug = c: "homelab-${c.hc}";

  syncChecks = map (c: {
    slug = slug c;
    inherit (c) timeout grace keywords;
    name = "Homelab: ${c.name}";
  }) all;
  syncJson = builtins.toJSON syncChecks;

  rule = c: {
    uid = "homelab-${c.hc}";
    title = c.name;
    condition = "C";
    data = [
      {
        refId = "A";
        relativeTimeRange = {
          from = 600;
          to = 0;
        };
        datasourceUid = "prometheus";
        model = {
          refId = "A";
          expr = c.expr;
          instant = true;
          intervalMs = 1000;
          maxDataPoints = 43200;
        };
      }
      {
        refId = "B";
        datasourceUid = "__expr__";
        model = {
          refId = "B";
          type = "reduce";
          expression = "A";
          reducer = "last";
          settings.mode = "dropNN";
        };
      }
      {
        refId = "C";
        datasourceUid = "__expr__";
        model = {
          refId = "C";
          type = "threshold";
          expression = "B";
          conditions = [
            {
              evaluator = {
                type = "gt";
                params = [ (-1) ];
              };
            }
          ];
        };
      }
    ];
    noDataState = "OK";
    # The watchdog must stop pinging when its query fails (Prometheus down silences every
    # other rule, so the missing pings are the alarm); "Error" would raise a
    # DatasourceError alert that inherits hc=watchdog and keep pinging.
    execErrState = if c.hc == "watchdog" then "OK" else "KeepLast";
    "for" = c.for;
    labels.hc = c.hc;
    annotations.summary = c.summary;
    isPaused = false;
  };

  contactPoint = c: {
    orgId = 1;
    name = slug c;
    receivers = [
      {
        uid = slug c;
        type = "webhook";
        disableResolveMessage = false;
        settings = {
          url = "https://hc-ping.com/$HC_PING_KEY/${slug c}";
          httpMethod = "POST";
        };
      }
    ];
  };

  route = c: {
    receiver = slug c;
    object_matchers = [
      [
        "hc"
        "="
        c.hc
      ]
    ];
    group_interval = "1m";
    repeat_interval = c.repeat;
  };

  syncScript = pkgs.writeShellApplication {
    name = "healthchecks-sync";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
      pkgs.coreutils
    ];
    text = builtins.readFile ./healthchecks-sync.sh;
  };
in
lib.optionalAttrs hostPlatform.isLinux {
  config = lib.mkIf enabled {
    services.grafana.provision.alerting = {
      rules.settings = {
        apiVersion = 1;
        groups = [
          {
            orgId = 1;
            name = "homelab";
            folder = "Homelab";
            interval = "1m";
            rules = map rule rules;
          }
        ];
      };
      contactPoints.settings = {
        apiVersion = 1;
        contactPoints = map contactPoint rules;
      };
      policies.settings = {
        apiVersion = 1;
        policies = [
          {
            orgId = 1;
            receiver = slug (lib.head rules);
            group_by = [
              "alertname"
              "host"
            ];
            group_wait = "10s";
            group_interval = "1m";
            repeat_interval = "4h";
            routes = map route rules;
          }
        ];
      };
    };

    systemd.services.grafana.serviceConfig.EnvironmentFile = cfg.secrets.healthchecksPingEnv;

    systemd.services.healthchecks-sync = {
      description = "Create and update the Healthchecks.io checks of the alerts";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      restartTriggers = [ syncJson ];
      # A transient network/DNS failure at boot recovers; a 403 does not loop forever.
      startLimitBurst = 3;
      startLimitIntervalSec = 3600;
      environment = {
        HC_API_KEY_FILE = cfg.secrets.healthchecksApiKey;
        CHECKS = syncJson;
        # The project's Discord integration for homelab alerts, by its exact name in
        # Healthchecks (not "*": the project has other integrations, e.g. Raika's).
        HC_CHANNELS = "VWP BACKUP";
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = "5min";
        ExecStart = lib.getExe syncScript;
      };
    };
  };
}
