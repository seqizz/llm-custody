# Default notify hook of the request broker (lib/notify-desktop.sh): a desktop
# notification when an agent starts waiting on a package, mount, domain or host command
# request, closed again when the request is settled, and leading back to the
# session's terminal when clicked. notify-send, gdbus (which sends the close
# call) and base64 (which encodes the terminal user variable) are baked in
# because the broker runs the hook with the runner's environment, which need
# not have any of them on PATH.
{ pkgs }:
pkgs.writeShellApplication {
  name = "llm-custody-notify-desktop";
  runtimeInputs = [
    pkgs.libnotify
    pkgs.glib
    pkgs.coreutils
  ];
  text = builtins.readFile ./notify-desktop.sh;
}
