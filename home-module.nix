self:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.rhumbline;
  platform = pkgs.stdenv.hostPlatform;
  toml = pkgs.formats.toml { };
  command = [ (lib.getExe cfg.package) ];
  path = lib.concatStringsSep ":" [
    "${lib.getBin cfg.claudePackage}/bin"
    "${config.home.profileDirectory}/bin"
    "/run/current-system/sw/bin"
    "/usr/local/bin"
    "/usr/bin"
    "/bin"
  ];
in {
  options.services.rhumbline = {
    enable = lib.mkEnableOption "the Rhumbline Claude Code bridge";
    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${platform.system}.default;
      description = "Rhumbline package to run.";
    };
    claudePackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.claude-code;
      description = "Package providing the claude executable.";
    };
    workingDirectory = lib.mkOption {
      type = lib.types.str;
      default = config.home.homeDirectory;
      description = "Absolute working directory for Claude sessions.";
    };
    settings = lib.mkOption {
      type = toml.type;
      default = { };
      description = "Optional config.toml settings. Keep secrets out of the Nix store.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ cfg.package cfg.claudePackage ];
    xdg.configFile."rhumbline/config.toml" = lib.mkIf (cfg.settings != { }) {
      source = toml.generate "rhumbline.toml" cfg.settings;
    };

    systemd.user.services.rhumbline = lib.mkIf platform.isLinux {
      Unit.Description = "Rhumbline Claude Code bridge";
      Service = {
        ExecStart = lib.escapeShellArgs command;
        Environment = [ "PATH=${path}" ];
        WorkingDirectory = cfg.workingDirectory;
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    };

    launchd.agents.rhumbline = lib.mkIf platform.isDarwin {
      enable = true;
      config = {
        ProgramArguments = command;
        EnvironmentVariables.PATH = path;
        WorkingDirectory = cfg.workingDirectory;
        KeepAlive = true;
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/rhumbline.log";
      };
    };
  };
}
