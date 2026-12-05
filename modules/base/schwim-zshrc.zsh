# Default ~/.zshrc — staged by NixOS modules/base/default.nix via
# systemd-tmpfiles. home-manager intentionally overwrites this file on
# first `home-manager switch`.

# Lines configured by zsh-newuser-install
HISTFILE=~/.histfile
HISTSIZE=1000
SAVEHIST=1000
bindkey -e
# End of lines configured by zsh-newuser-install
# The following lines were added by compinstall
zstyle :compinstall filename '~/.zshrc'

autoload -Uz compinit
compinit
# End of lines added by compinstall

# ── First-login bootstrap ─────────────────────────────────────────────
# On interactive login shells: offer to clone the fleet repos under ~/src/,
# then offer to bootstrap home-manager by running `nix run .#homectl -- switch`
# in ~/src/nix-home-manager. The clone and the first switch prompt default to
# Yes and re-ask on the next login until done. If homectl cannot resolve a
# target (no ROLE in /etc/nixos-host-info, and no hostname or desktop match),
# it fails and this prompt offers `--fallback` separately, defaulting to No. A successful
# homectl run activates HM, which then overwrites this entire file (so this
# block only runs pre-HM).

# The marker lets ephemeral/automated hosts (e.g. the installer ISO) opt out of
# the interactive bootstrap so an early login shell returns a prompt immediately
# — otherwise the `read` below blocks nixos-anywhere's SSH preflight.
if [[ -o login ]] && [[ -t 0 ]] && [[ ! -e /etc/nixos-configs/no-zshrc-bootstrap ]]; then
  __src=$HOME/src
  __repos=(nix-home-manager nixos-configs)
  __hm=$__src/nix-home-manager
  __missing=()
  for r in $__repos; do
    [[ -d "$__src/$r" ]] || __missing+=($r)
  done

  # 1. Clone any missing fleet repos.
  if (( ${#__missing} > 0 )); then
    print
    print "Fleet repos missing in $__src/: ${__missing[*]}"
    print -n "Clone now from github.com/gschwim/? [Y/n] "
    if read __ans && [[ -z "$__ans" || "$__ans" == [Yy]* ]]; then
      mkdir -p "$__src"
      for r in $__missing; do
        git -C "$__src" clone "https://github.com/gschwim/$r.git" \
          || print "  clone of $r failed; will ask again next login"
      done
    else
      print "Skipped. Will ask again next login."
    fi
  fi

  # 2. Offer to bootstrap home-manager (once the repo is present and HM isn't
  #    set up yet). Actually runs it, rather than just printing the command.
  if [[ -d "$__hm" ]] && [[ ! -e "$HOME/.local/state/nix/profiles/home-manager" ]]; then
    print
    print -n "Bootstrap home-manager now (nix run .#homectl -- switch)? [Y/n] "
    if read __ans && [[ -z "$__ans" || "$__ans" == [Yy]* ]]; then
      if ( cd "$__hm" && nix run .#homectl -- switch ); then
        print
        print "home-manager activated. Open a new zsh shell to pick up the changes."
      else
        # homectl already printed the detected values and the fix (declare
        # my.host.role in nixos-configs, or pass --target). The follow-up is
        # an explicit opt-in, default No, so a missing role is not silently
        # papered over.
        print
        print "That failure is a missing host declaration, not a transient error."
        print -n "Run this switch with --fallback (headless linux-x86) anyway? [y/N] "
        if read __ans && [[ "$__ans" == [Yy]* ]]; then
          if ( cd "$__hm" && nix run .#homectl -- switch --fallback ); then
            print
            print "home-manager activated via --fallback. Declare the role in nixos-configs"
            print "so the next host does not need it. Open a new zsh shell."
          else
            print "fallback switch failed. From $__hm:"
            print "  nix run .#homectl -- switch --target linux-x86"
          fi
        else
          print "Skipped. Declare the role and rebuild, or re-run from $__hm:"
          print "  nix run .#homectl -- switch --target linux-x86"
          print "  nix run .#homectl -- switch --fallback"
        fi
      fi
    else
      print "Skipped. Run later:  cd $__hm && nix run .#homectl -- switch"
    fi
  fi

  unset __src __repos __hm __missing __ans r
fi
