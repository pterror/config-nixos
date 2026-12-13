{ pkgs }:
let
  # Git runs core.sshCommand from inside the repository, so the repo's own
  # user.name decides which key authenticates; repos without it use ssh's
  # default identity.
  sshByRepoUser = pkgs.writeShellScript "git-ssh-by-repo-user" ''
    if [ "$(${pkgs.git}/bin/git config --local user.name 2>/dev/null)" = pterror ]; then
      exec ${pkgs.openssh}/bin/ssh -i "$HOME/.ssh/pterror_id_ed25519" -o IdentitiesOnly=yes "$@"
    fi
    exec ${pkgs.openssh}/bin/ssh "$@"
  '';
in
{
  enable = true;
  config.core.sshCommand = "${sshByRepoUser}";
}
