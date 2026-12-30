# mail01

Named Incus guest breed: `nixosConfigurations.mail01`. Native Stalwart 1.x,
Elasticsearch, a loopback fuzzy-search proxy, and Bulwark webmail. No Docker.

`lib/mkGuest.nix` already adds `incus-virtual-machine.nix` and
`guests/base.nix` (admins, SSH keys, home-manager CLI, key-only sshd).
This directory is the workload. Docker is turned off the same way as web01.

## Live instance

Already launched on pleiades as a `nixos-guest` VM:

- address `172.16.6.105/24` on `dmz106`, gateway `172.16.6.254`
- 4 vCPU, 16 GiB RAM, 200 GiB ZFS-backed root
- DNS is the DMZ gateway (`172.16.6.254`); LAN DNS `172.16.1.253` is blocked

Promote in place from grokhq01 with `incus exec pleiades:mail01 -- ...`,
running `nixos-rebuild switch` inside mail01. See
[Upgrading the existing mail01](#upgrading-the-existing-mail01).

## Versions

| Component | nixos-25.11 pin | nixpkgs-unstable pin `c555305` | Used here |
| --- | --- | --- | --- |
| Stalwart | `stalwart-mail` 0.14.1 | `stalwart_1` 1.2.0 | 1.2.0 |
| stalwart-cli | absent | 2.0.1 | 2.0.1 |
| Elasticsearch | 7.17.27 | 7.17.27 | 7.17.27 |
| Node for Bulwark | nodejs_24 | nodejs_24 24.22.3 | 24.22.3 |

25.11's `services.stalwart-mail` writes TOML for 0.14. Stalwart 1.x keeps
only `config.json` (the RocksDB path) on disk and stores listeners, search,
and routing in the data store. This overlay therefore runs `stalwart_1`
under a native systemd unit named `stalwart-mail`, with state in
`/var/lib/stalwart-mail`.

Bulwark 1.26.2 is the official standalone tarball
(`bulwark-standalone-1.26.2-linux-amd64.tar.gz`), run with Node against
`server.js`. A from-source Next.js build is a poorer fit: it needs a 4 GiB
heap, and the unstable pin's `nodejs_26` is 26.14.0, below Bulwark's
26.15.1 floor. `nodejs_24` 24.22.3 meets the floor.

## Services

- Stalwart HTTP/JMAP/CalDAV/CardDAV `:8080`, SMTP `:25`, submission
  `:587` / `:465`, IMAPS `:993`
- Elasticsearch single-node on `127.0.0.1:9200`, heap 1–2 GiB, xpack
  security off, data in `/var/lib/elasticsearch`
- Fuzzy proxy on `127.0.0.1:9201` → `:9200`, injecting
  `fuzziness: AUTO:5,8` and `prefix_length: 0` into `match` clauses
- Timer `es-ngram-apply` installs `st_substr_ngram_*` index templates and
  adds a 3–12 gram `substr_ngram` analyzer on `st_email`, `st_calendar`,
  `st_contact`, `st_file` once those indices exist. Elasticsearch 7.17
  requires `index.max_ngram_diff: 9` for that gram range.
- Bulwark on `:3000`

## Secrets

The Bulwark session secret (>= 32 chars) is agenix-encrypted in
[secrets/mail01-bulwark-session-secret.age](../../../secrets/mail01-bulwark-session-secret.age).
It is decrypted at activation to `/run/agenix/mail01-bulwark-session-secret`
(bulwark 0400, ramfs). It encrypts Bulwark sessions and the encrypted
per-account settings synced to `/var/lib/bulwark/settings`
(`SETTINGS_SYNC_ENABLED=true`). Keep its value stable across rebuilds.

On a new installation, generate the secret with `openssl rand -base64 32`
and store it directly in that agenix file.

`mail01-stalwart-apply` does not use the Stalwart admin password. It
authenticates with a scoped API key (Bearer token) belonging to the service
account `mail01-apply@bitrail.com`, which has the custom role
`Mail01 Apply` (read/create/update on the objects in the plan, plus
`ReloadSettings`; no account, password, or delete permissions). The key is
agenix-encrypted in
[secrets/mail01-stalwart-apply-api-key.age](../../../secrets/mail01-stalwart-apply-api-key.age)
to blushda, pleiades (allAccess), and mail01's SSH host public key. mail01
imports the agenix module and decrypts with
`/etc/ssh/ssh_host_ed25519_key`, placing the key at
`/run/agenix/mail01-stalwart-apply-api-key` (root 0400, tmpfs).

The old plaintext `/var/lib/stalwart-mail/secrets/admin` is no longer
created or read. If an older installation still has it, shred it after
`sudo mail01-stalwart-apply` succeeds:
`shred -u /var/lib/stalwart-mail/secrets/admin`.

To rotate the API key: create a new key on `mail01-apply@bitrail.com`,
re-encrypt with `agenix -e mail01-stalwart-apply-api-key.age` from
`secrets/` (identity `~/.config/sops/age/keys.txt`), rebuild mail01, then
delete the old key in Stalwart.

`bulwark.service` stays down until the session-secret file exists.

## First boot

1. Rebuild mail01.
2. Confirm `bulwark.service` is running with its agenix session secret.
3. Open Stalwart's setup wizard through
   `https://email2.bitrail.com/admin/` (users1 `172.16.1.0/24` only)
   or complete recovery-mode bootstrap.
   `config.json` already points RocksDB at `/var/lib/stalwart-mail/db`.
   web01 proxies `/admin/` and `/account/` only for users1.
4. Run `sudo mail01-stalwart-bootstrap --initialize`. This applies both the
   superuser-only plan and the everyday plan. A fresh server needs this
   because the scoped key cannot grant the permissions in the `User` role.
5. Create the `mail01-apply@bitrail.com` service account with the
   `Mail01 Apply` role and its API key, and make the key available through
   agenix (not needed if the account and key already exist).
6. Run `sudo mail01-stalwart-apply` (uses the agenix-decrypted API key).
   That plan sets the listeners, points SearchStore at
   `http://127.0.0.1:9201`, upserts the local Domains `bitrail.com`,
   `7e7.co`, and `scottsdaleflyingclub.org` (`allowRelaying=true` for
   split delivery with zimbra01, plus custom `-`/`+` sub-addressing),
   reads the client IP from `X-Forwarded-For`
   (`Http.clientIpSource = "xForwardedFor"`), and relays outbound mail
   plus unknown local-domain recipients through `172.16.4.105:25`.
7. After mail is indexed, the ngram timer patches the ES indices.

Listener changes need `systemctl restart stalwart-mail`.

At MX cutover, set `openPublicMailPorts = true` in `default.nix` and
rebuild. Until then, TCP 25 is accepted only from zimbra01.

## Stalwart plans and bootstrap

- `stalwart-plan.ndjson` plus the recipient rules generated by
  `stalwart-plan.nix` form the everyday plan,
  `/etc/stalwart-mail/plan.ndjson`. `mail01-stalwart-apply` applies it with
  the scoped API key. The `Mail01 Apply` role does not have `impersonate`.
- `stalwart-bootstrap.ndjson` is installed as
  `/etc/stalwart-mail/bootstrap.ndjson`. It contains the full-access
  `lan-webui` OAuth client, which only a Stalwart superuser can save.
  The `Application` object that links the web interface to this client does
  not require a superuser and remains in the everyday plan.

Run `sudo mail01-stalwart-bootstrap` after changing `lan-webui`, for example
its callback addresses at MX cutover. The command generates a random
administrator password and writes it under umask 077 to
`/run/mail01-stalwart-bootstrap.env`, with a systemd drop-in in
`/run/systemd/system/stalwart-mail.service.d/`. It restarts `stalwart-mail`,
applies the bootstrap plan, and reloads settings. On success or failure it
removes both files, restarts Stalwart normally, and checks that the running
process has no `STALWART_RECOVERY_*` environment variable. Each run
interrupts mail briefly twice. No administrator password is stored or printed.

Options:

- `--update-apply-role`: also apply the `Mail01 Apply` role from the everyday
  plan. Use this when adding permissions that the key does not already have.
- `--initialize`: apply the bootstrap plan and the entire everyday plan as
  administrator. Use on a fresh server, or when changing another role to grant
  permissions the scoped key does not have.
- `--cleanup`: remove temporary files left if the command was forcibly killed
  (SIGKILL), then restart Stalwart normally.

The command refuses to run if another recovery administrator or bootstrap
run is present, and it leaves unrelated systemd drop-ins alone.

## Upgrading the existing mail01

The apply key cannot grant itself the six recipient and system-Sieve
permissions added in this change. An administrator must update the role first.
From grokhq01, copy the merged configuration into a new directory in mail01:

```sh
T=$(mktemp -d /tmp/mail01-deploy.XXXXXX)
git clone --depth 1 --branch master https://github.com/gschwim/nixos-configs.git "$T/repo"
G=$(incus exec pleiades:mail01 -- mktemp -d /tmp/mail01-deploy.XXXXXX)
git -C "$T/repo" archive HEAD | incus exec pleiades:mail01 -- tar -x -C "$G"
rm -rf "$T"
printf 'Guest directory: %s\n' "$G"
incus exec pleiades:mail01 -- env PATH=/run/current-system/sw/bin:/run/wrappers/bin:/usr/bin:/bin HOME=/root \
  'NIX_CONFIG=experimental-features = nix-command flakes' bash
```

Inside mail01, change to the guest directory printed above. The remaining
steps run there.

1. Before changing anything, an administrator should confirm at
   `https://email2.bitrail.com/admin/` that `MtaStageRcpt` has no existing RCPT
   script to preserve and that all aliases of migrated users exist on mail01.
   Then build without switching and update `Mail01 Apply` as administrator.
   This adds `sysMtaStageRcptGet`, `sysMtaStageRcptUpdate`,
   `sysSieveSystemScriptGet`, `sysSieveSystemScriptQuery`,
   `sysSieveSystemScriptCreate`, and `sysSieveSystemScriptUpdate`, and removes
   `impersonate`:

   ```sh
   nixos-rebuild build --flake "path:$PWD#mail01"
   NEW=$(nix build --no-link --print-out-paths "path:$PWD#nixosConfigurations.mail01.config.system.build.toplevel")
   sudo "$NEW/sw/bin/mail01-stalwart-bootstrap" --update-apply-role
   ```

   If the API key has its own restricted permission set instead of inheriting
   the role, update the key's permissions too.

2. Switch mail01 to the new system:

   ```sh
   nixos-rebuild switch --flake "path:$PWD#mail01"
   ```

3. Apply the everyday plan and confirm it exits 0:

   ```sh
   sudo mail01-stalwart-apply
   ```

4. Check recipients over SMTP without sending a message: connect to port 25,
   send `EHLO`, `MAIL FROM:<check@example.net>`, and the `RCPT TO` commands
   below, then `RSET` and `QUIT` before `DATA`.

   | Recipient | From outside mail01 (for example, through zimbra01) | From mail01 itself |
   | --- | --- | --- |
   | `schwim@bitrail.com` | 250 | 250 |
   | `eschwim@bitrail.com` | 550 5.1.1 | 250 |
   | `nonexistent@bitrail.com` | 550 5.1.1 | 550 5.1.1 |

## Firewall

Default-deny inbound.

- TCP 22 from `172.16.0.0/24`
- TCP 25 from zimbra01 `172.16.4.105`
- TCP 3000 and 8080 from web01 `172.16.0.240`
- Public 25/465/587/993 only when `openPublicMailPorts` is true

Stalwart's `/admin/` and `/account/` are reached through web01 at
`https://email2.bitrail.com/admin/`, restricted to users1 `172.16.1.0/24`.
Run `sudo mail01-stalwart-bootstrap` to register or change the OAuth callbacks for
the existing `lan-webui` client.


## TLS certificate for IMAP/SMTP

Ports 993, 465 and 587 (and STARTTLS on 25) serve a Let's Encrypt certificate
for `email2.bitrail.com` instead of Stalwart's built-in self-signed one.

- NixOS ACME (lego) on mail01 requests and renews it with a DNS-01 challenge
  through Cloudflare. DNS-01 does not depend on where the name resolves, so it
  works while `email2.bitrail.com` and `email.bitrail.com` still point at
  Zimbra publicly. Files: `/var/lib/acme/email2.bitrail.com/fullchain.pem` and
  `key.pem` (group `stalwart-mail`, key 0640).
- Stalwart reads those files through one file-backed `Certificate` object.
  `mail01-stalwart-apply` creates that object if it is missing (matched by
  file path, because `Certificate` has no name field) and runs
  `systemctl reload stalwart-mail`. `query Certificate` does not return file
  paths, so the script reads each object with `get Certificate` to match.
- `systemctl reload stalwart-mail` does not signal Stalwart. Stalwart 1.2
  exits on SIGHUP. `ExecReload` runs `mail01-stalwart-reload-tls`, which calls
  the `ReloadTlsCertificates` action with the apply API key, so Stalwart
  re-reads the certificate files without a restart.
- On renewal, the ACME hook runs `systemctl try-reload-or-restart
  stalwart-mail`. Because `ExecReload` is set, this is a reload, not a
  restart.
- Until Let's Encrypt has issued the certificate, NixOS keeps a self-signed
  placeholder in that directory (no `acme-success` file). The apply step skips
  it, and Stalwart keeps its built-in certificate.
- The apply API key needs `sysCertificateGet`, `sysCertificateQuery`,
  `sysCertificateCreate`, `sysCertificateUpdate` and
  `actionReloadTlsCertificates` on the `Mail01 Apply` role. An existing mail01 needs one
  `sudo mail01-stalwart-bootstrap --update-apply-role` to add them.

The Cloudflare token is the agenix secret
`secrets/mail01-cloudflare-dns-api-token.age`, encrypted to blushda, pleiades
and mail01's SSH host key. It holds only the token. ACME is enabled only when
that file exists in the repo. Create the token in Cloudflare with
**Zone : Read** and **Zone : DNS : Edit**, limited to the `bitrail.com` zone.
Then, from `secrets/`:

```sh
nix --extra-experimental-features 'nix-command flakes' \
    run github:ryantm/agenix -- -i ~/.config/sops/age/keys.txt \
                                -e mail01-cloudflare-dns-api-token.age
```

Paste the token only, save, and commit the `.age` file.

After deploying, run `sudo mail01-stalwart-apply`. Check the result with
`systemctl status acme-order-renew-email2.bitrail.com` and by connecting to
port 993 with SNI `email2.bitrail.com`.

Clients must connect by name, `email2.bitrail.com`, not by IP, or the name
check fails. On the LAN, resolve `email2.bitrail.com` to `172.16.6.105`
(hosts entry or LAN DNS). Public DNS still points it at Zimbra.

At cutover to `email.bitrail.com`, add `"email.bitrail.com"` to
`tlsCertExtraNames` in `default.nix` and rebuild. The certificate is then
reissued with both names.

## Recipient validation during Zimbra coexistence

The installed /etc/stalwart-mail/plan.ndjson is stalwart-plan.ndjson plus
recipient rules generated by stalwart-plan.nix from zimbra-recipients.json.
The domains keep allowRelaying=true so split delivery still works.

At SMTP RCPT TO, Stalwart accepts addresses hosted on mail01, including aliases,
groups, and + and - sub-addresses. Authenticated users (SMTP submission and
Bulwark/JMAP) and unauthenticated senders on mail01 itself may also send to the
addresses and aliases listed in zimbra-recipients.json, which are relayed to
zimbra01. Every other unknown address in a local domain gets
550 5.1.1 Mailbox does not exist. Mail arriving from zimbra01 is treated as
outside mail for this check. Relaying to unrelated external domains is unchanged.

When a mailbox moves to mail01, create it and all of its aliases there first,
then remove its entry from zimbra-recipients.json, rebuild, and run
sudo mail01-stalwart-apply.

Before the first apply of these rules, an administrator must add the recipient
and system-Sieve permissions to the **Mail01 Apply** role, as described in
[Upgrading the existing mail01](#upgrading-the-existing-mail01).

Once no mailboxes remain on Zimbra, set zimbra-recipients.json to {} and set
allowRelaying=false on the three domains.

## Pre-seeded principals and migration service account

Remaining Zimbra mailboxes (`eschwim`, `kschwimer`, `will`, `ally`, `ryan`,
`ellen`, `charlie` on `bitrail.com`; `ted`, `jcorreia`, and group `info` on
`scottsdaleflyingclub.org`) are declared in `stalwart-plan.nix` and applied by
`mail01-stalwart-apply`.

- **Passwords**: omitted from the plan (unset until each user's cutover) so
  nobody can sign in early, no passwords sit in git or on disk, and re-running
  `mail01-stalwart-apply` never overwrites a user's password once set.
- **Coexistence routing**: `MtaOutboundStrategy` routes addresses still listed
  in `zimbra-recipients.json` to `zimbra` before checking `is_local_address`,
  so mail from already-migrated users to pre-seeded users continues to deliver
  to Zimbra until each user is removed from `zimbra-recipients.json` at cutover.
- **Migration service account**: `mail01-migrate@bitrail.com` (role
  `Mail01 Migrate`) has its password in `secrets/mail01-migrate-password.age`
  (`/run/agenix/mail01-migrate-password`, root `0400`) and is provisioned by
  `mail01-stalwart-bootstrap --update-apply-role`. It holds only `authenticate`,
  `impersonate`, `unlimitedRequests`, `unlimitedUploads`, `sysAccountGet`,
  `sysAccountQuery`, `sysCalendarSchedulingGet`, `sysCalendarSchedulingUpdate`,
  `actionReloadSettings`, and `sysActionCreate` — enough for master-user
  IMAP/CalDAV/CardDAV backfill and top-ups without superuser rights or Stalwart
  restarts.
