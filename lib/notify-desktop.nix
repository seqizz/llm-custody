# Default notify hook of the request broker (lib/notify-desktop.sh): a desktop
# notification when an agent starts waiting on a package, mount or domain
# request, closed again when the request is settled. notify-send and gdbus
# (which sends the close call) are baked in because the broker runs the hook
# with the runner's environment, which need not have either on PATH.
{ pkgs }:
pkgs.writeShellApplication {
  name = "llm-custody-notify-desktop";
  runtimeInputs = [ pkgs.libnotify pkgs.glib ];
  text = builtins.readFile ./notify-desktop.sh;
}
