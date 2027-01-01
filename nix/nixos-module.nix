# SPDX-License-Identifier: Apache-2.0

# NixOS integration for OpenShell. `programs.openshell` installs the CLI and
# `services.openshell` runs the gateway, so either can be enabled on its own or
# together. The service mirrors the packaged systemd layout: it seeds PKI under
# the gateway user's state directory, runs config preflight before startup, and
# publishes a read-only system gateway entry for the CLI.
{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    concatMapStringsSep
    literalExpression
    mkEnableOption
    mkIf
    mkOption
    optional
    types
    unique
    ;

  cfg = config.services.openshell;
  cliCfg = config.programs.openshell;
  system = pkgs.stdenv.hostPlatform.system;
  packages = self.packages.${system};

  toml = pkgs.formats.toml { };

  existingUser =
    if builtins.hasAttr cfg.user config.users.users then config.users.users.${cfg.user} else null;
  # System accounts default to /var/empty. The gateway needs a writable home
  # for its TLS and SQLite state, so fall back to a systemd-managed state
  # directory when the configured account has no usable home.
  gatewayHome =
    if
      cfg.user == "openshell"
      || existingUser == null
      || existingUser.home == null
      || existingUser.home == "/var/empty"
    then
      "/var/lib/openshell"
    else
      existingUser.home;
  stateDir = "${gatewayHome}/.local/state/openshell";
  tlsDir = "${stateDir}/tls";

  # Bundle the local compute drivers and static sandbox runtime by default. The
  # gateway auto-detects Podman or Docker and receives the sandbox path each
  # driver requires when configuring it. Explicit settings override these
  # defaults.
  driverSettings =
    lib.recursiveUpdate
      (lib.optionalAttrs (cfg.drivers != null) {
        openshell.gateway.driver_dir = "${cfg.drivers}/bin";
      })
      (
        lib.optionalAttrs (cfg.sandboxPackage != null) {
          openshell.drivers = {
            docker.sandbox_runtime_path = "${cfg.sandboxPackage}/bin/openshell-sandbox";
            podman.sandbox_runtime_path = "${cfg.sandboxPackage}/bin/openshell-sandbox";
          };
        }
      );

  settingsGateway = lib.attrByPath [ "openshell" "gateway" ] { } cfg.settings;
  # Make the package-generated local TLS bundle explicit in the config so
  # `config preflight` validates the same effective TLS/auth configuration as
  # startup. Leave operator-provided TLS tables and environment overrides alone.
  localTlsSettings =
    lib.optionalAttrs
      (
        !(settingsGateway ? tls)
        && !(settingsGateway.disable_tls or false)
        && !(cfg.environment ? OPENSHELL_DISABLE_TLS)
        && !(cfg.environment ? OPENSHELL_TLS_CERT)
        && !(cfg.environment ? OPENSHELL_TLS_KEY)
        && !(cfg.environment ? OPENSHELL_TLS_CLIENT_CA)
      )
      {
        openshell.gateway.tls = {
          cert_path = "${tlsDir}/server/tls.crt";
          key_path = "${tlsDir}/server/tls.key";
          client_ca_path = "${tlsDir}/ca.crt";
        };
      };

  configFile = toml.generate "openshell-gateway.toml" (
    lib.recursiveUpdate
      (lib.recursiveUpdate (lib.recursiveUpdate driverSettings localTlsSettings) cfg.settings)
      {
        openshell.version = 2;
      }
  );

  # System gateway entries are read-only to the CLI and let a fresh NixOS
  # install run `openshell status` without a manual `gateway add` step.
  gatewayMetadata = pkgs.writeText "openshell-gateway-metadata.json" (
    builtins.toJSON {
      name = "openshell";
      gateway_endpoint = cfg.endpoint;
      is_remote = false;
      gateway_port = 0;
      auth_mode = "mtls";
    }
  );

  certServerSans = [ "host.openshell.internal" ] ++ cfg.serverSans;
  certArgs = concatMapStringsSep " " (san: "--server-san ${lib.escapeShellArg san}") certServerSans;

  supplementaryGroups = unique (
    cfg.extraGroups
    ++ (
      if builtins.hasAttr cfg.user config.users.users then
        config.users.users.${cfg.user}.extraGroups
      else
        [ ]
    )
  );
in
{
  options.programs.openshell = {
    enable = mkEnableOption "the OpenShell CLI";

    package = mkOption {
      type = types.package;
      default = packages.openshell;
      defaultText = literalExpression "self.packages.${system}.openshell";
      description = "The OpenShell CLI package to install.";
    };

    withProver = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Also install the standalone `openshell-prover` package, matching the
        Debian, RPM, Homebrew, and snap packages.
      '';
    };
  };

  options.services.openshell = {
    enable = mkEnableOption "the OpenShell gateway service";

    package = mkOption {
      type = types.package;
      default = packages.openshell-gateway;
      defaultText = literalExpression "self.packages.${system}.openshell-gateway";
      description = "The OpenShell gateway package to run.";
    };

    user = mkOption {
      type = types.str;
      default = "openshell";
      description = ''
        User the gateway runs as. The default `openshell` system user is created
        automatically. To connect with the CLI on the same machine, set this to
        your login user so the generated client certificate lands in that
        user's configuration directory. Accounts whose home is unset or
        `/var/empty` use a systemd-managed `/var/lib/openshell` state directory.
      '';
    };

    group = mkOption {
      type = types.str;
      default = "openshell";
      description = ''
        Group the gateway runs as. The default `openshell` group is created
        automatically. When `user` is an existing user, set this to that user's
        primary group so supplementary group membership stays unchanged.
      '';
    };

    extraGroups = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = literalExpression ''[ "docker" ]'';
      description = ''
        Supplementary groups for the gateway process. Add `docker` (or the
        group that can access the Podman socket) when the gateway manages
        local containers.
      '';
    };

    drivers = mkOption {
      type = types.nullOr types.package;
      default = packages.openshell-drivers or null;
      defaultText = literalExpression "self.packages.${system}.openshell-drivers";
      description = ''
        Package providing the `openshell-driver-docker` and
        `openshell-driver-podman` binaries. The module sets
        `[openshell.gateway].driver_dir` to its `bin` directory. Set to `null`
        to manage `driver_dir` yourself, for example for Kubernetes-only
        deployments.
      '';
    };

    sandboxPackage = mkOption {
      type = types.nullOr types.package;
      default = packages.openshell-sandbox or null;
      defaultText = literalExpression "self.packages.${system}.openshell-sandbox";
      description = ''
        Package providing the static `openshell-sandbox` binary that the Docker
        and Podman drivers copy into workload containers. The module sets
        `sandbox_runtime_path` for both drivers. Set to `null` to manage those
        settings yourself.
      '';
    };

    endpoint = mkOption {
      type = types.str;
      default = "https://127.0.0.1:17670";
      description = ''
        Gateway endpoint published in the read-only system gateway registry
        (`/etc/openshell/gateways/openshell/metadata.json`) for the CLI. Change
        this when `settings` moves the gateway listener away from the default.
      '';
    };

    settings = mkOption {
      type = toml.type;
      default = { };
      example = literalExpression ''
        {
          openshell.gateway.bind_address = "127.0.0.1:17670";
          openshell.gateway.compute_driver = "podman";
          openshell.drivers.podman.socket_path = "/run/user/1000/podman/podman.sock";
        }
      '';
      description = ''
        Gateway configuration written to `/etc/openshell/gateway.toml` and
        passed with `--config`. The module sets `[openshell] version = 2` and,
        unless overridden here, `driver_dir` and each driver's
        `sandbox_runtime_path` from {option}`services.openshell.drivers` and
        {option}`services.openshell.sandboxPackage`. Environment variables in
        {option}`services.openshell.environment` still take precedence over
        these values.
      '';
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = literalExpression ''
        {
          OPENSHELL_SUPERVISOR_IMAGE = "registry.example.com/openshell/supervisor@sha256:<digest>";
          OPENSHELL_SANDBOX_RUNTIME_IMAGE = "registry.example.com/openshell/sandbox@sha256:<digest>";
        }
      '';
      description = "Environment variables for the gateway service.";
    };

    environmentFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = literalExpression ''"/etc/openshell/gateway.env"'';
      description = ''
        Optional environment file loaded by the gateway service. Variables in
        the file override {option}`services.openshell.environment`.
      '';
    };

    serverSans = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = literalExpression ''[ "gateway.example.com" ]'';
      description = "Additional DNS names or IP addresses for the generated TLS server certificate.";
    };
  };

  config = lib.mkMerge [
    (mkIf cliCfg.enable {
      environment.systemPackages = [
        cliCfg.package
      ]
      ++ optional cliCfg.withProver packages.openshell-prover;
    })

    (mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.user == "openshell" || builtins.hasAttr cfg.user config.users.users;
          message = ''
            services.openshell.user is set to "${cfg.user}", which is not defined.
            Create the user or use the default "openshell" user.
          '';
        }
        {
          assertion = cfg.group == "openshell" || builtins.hasAttr cfg.group config.users.groups;
          message = ''
            services.openshell.group is set to "${cfg.group}", which is not defined.
            Create the group or use the default "openshell" group.
          '';
        }
      ];

      users.groups = mkIf (cfg.group == "openshell") {
        openshell = { };
      };

      users.users = mkIf (cfg.user == "openshell") {
        openshell = {
          isSystemUser = true;
          group = cfg.group;
          home = "/var/lib/openshell";
          createHome = true;
          extraGroups = cfg.extraGroups;
        };
      };

      environment.systemPackages = [ cfg.package ];

      environment.etc = {
        "openshell/gateway.toml".source = configFile;
        "openshell/active_gateway".text = "openshell\n";
        "openshell/gateways/openshell/metadata.json".source = gatewayMetadata;
      };

      systemd.services.openshell-gateway = {
        description = "OpenShell gateway";
        documentation = [ "https://github.com/ai-openshell/openshell" ];
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [
          "network-online.target"
        ]
        ++ optional (config.virtualisation.docker.enable or false) "docker.service"
        ++ optional (config.virtualisation.podman.enable or false) "podman.service";

        # Preflight resolves e2fsprogs for VM-backed sandboxes.
        path = [ pkgs.e2fsprogs ];

        environment = {
          HOME = gatewayHome;
          XDG_CONFIG_HOME = "${gatewayHome}/.config";
          XDG_STATE_HOME = "${gatewayHome}/.local/state";
          OPENSHELL_LOCAL_TLS_DIR = tlsDir;
        }
        // cfg.environment;

        serviceConfig = {
          Type = "exec";
          User = cfg.user;
          Group = cfg.group;
          SupplementaryGroups = mkIf (supplementaryGroups != [ ]) supplementaryGroups;
          WorkingDirectory = gatewayHome;
          StateDirectory = mkIf (gatewayHome == "/var/lib/openshell") "openshell";
          StateDirectoryMode = mkIf (gatewayHome == "/var/lib/openshell") "0700";
          EnvironmentFile = mkIf (cfg.environmentFile != null) [ cfg.environmentFile ];

          # Generate local TLS/JWT material before preflight so external
          # isolation backends can validate the discovered signing bundle on
          # first start.
          ExecStartPre = [
            "${cfg.package}/bin/openshell-gateway generate-certs --output-dir ${tlsDir} ${certArgs}"
            "${cfg.package}/bin/openshell-gateway config preflight --path ${configFile}"
          ];
          ExecStart = "${cfg.package}/bin/openshell-gateway --config ${configFile}";

          Restart = "on-failure";
          RestartSec = 5;
          UMask = "0077";

          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "full";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
        };
      };
    })
  ];
}
