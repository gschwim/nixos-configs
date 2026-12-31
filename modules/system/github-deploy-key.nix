# Read-only GitHub deploy key for pulling gschwim/nixos-configs over SSH.
#
# Once the repo is private, anonymous https/github: fetches fail. Each host
# that has an encrypted deploy key in the repo gets it decrypted by agenix at
# activation to /run/agenix/github-deploy (root 0400), and root's ssh uses it
# for github.com. Pull/rebuild as root with:
#
#   sudo nixos-rebuild switch \
#     --flake git+ssh://git@github.com/gschwim/nixos-configs#<host>
#
# The key file is secrets/github-deploy-<hostname>.age, encrypted to that
# host's agenix identity plus the editor recipients (secrets/secrets.nix).
# A host without that file (no agenix identity registered yet) gets none of
# this and behaves exactly as before. Public keys are registered on GitHub as
# read-only deploy keys titled "<host> nixos-configs (read-only)".
{ config, lib, inputs, ... }:
let
  hostName = config.networking.hostName;
  keyFile  = ../../secrets + "/github-deploy-${hostName}.age";
  haveKey  = builtins.pathExists keyFile;
in
{
  imports = [ inputs.agenix.nixosModules.default ];

  # web01 and grokhq01 have no bootstrap age key; like mail01, they decrypt
  # with their own SSH host key.
  age.identityPaths = lib.mkIf (haveKey && builtins.elem hostName [ "web01" "grokhq01" ])
    (lib.mkDefault [ "/etc/ssh/ssh_host_ed25519_key" ]);

  age.secrets.github-deploy = lib.mkIf haveKey {
    file  = keyFile;
    path  = "/run/agenix/github-deploy";
    owner = "root";
    group = "root";
    mode  = "0400";
  };

  # GitHub's published SSH host keys (https://api.github.com/meta, ssh_keys),
  # so root's non-interactive fetch never stops on an unknown host key.
  programs.ssh.knownHosts = {
    "github.com-ed25519" = {
      hostNames = [ "github.com" ];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
    };
    "github.com-ecdsa" = {
      hostNames = [ "github.com" ];
      publicKey = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=";
    };
    "github.com-rsa" = {
      hostNames = [ "github.com" ];
      publicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=";
    };
  };

  # Only root, and only for github.com. Other users' ssh and the
  # github-allys alias (web01's site deploy key) are untouched.
  programs.ssh.extraConfig = lib.mkIf haveKey ''
    Match localuser root host github.com
      User git
      IdentityFile /run/agenix/github-deploy
      IdentitiesOnly yes
  '';
}
