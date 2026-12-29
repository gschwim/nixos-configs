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

Promote in place (same workflow as web01):

```
nixos-rebuild switch --flake .#mail01 \
  --target-host finn@172.16.6.105 --sudo
```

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

## Secrets (never in git)

Mode 600, outside the Nix store:

```
# Bulwark session secret (>= 32 chars)
install -d -m 0750 -o bulwark -g bulwark /var/lib/bulwark
openssl rand -base64 32 > /var/lib/bulwark/session-secret
chown bulwark:bulwark /var/lib/bulwark/session-secret
chmod 600 /var/lib/bulwark/session-secret
```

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
created or read. After this change is deployed and
`sudo mail01-stalwart-apply` succeeds, shred it:
`shred -u /var/lib/stalwart-mail/secrets/admin`.

To rotate the API key: create a new key on `mail01-apply@bitrail.com`,
re-encrypt with `agenix -e mail01-stalwart-apply-api-key.age` from
`secrets/` (identity `~/.config/sops/age/keys.txt`), rebuild mail01, then
delete the old key in Stalwart.

`bulwark.service` stays down until the session-secret file exists.

## First boot

1. Rebuild mail01.
2. Seed the Bulwark session secret and restart `bulwark`.
3. Open Stalwart's setup wizard through
   `https://email2.bitrail.com/admin/` (users1 `172.16.1.0/24` only)
   or complete recovery-mode bootstrap.
   `config.json` already points RocksDB at `/var/lib/stalwart-mail/db`.
   web01 proxies `/admin/` and `/account/` only for users1.
4. Run `sudo mail01-stalwart-apply` (uses the agenix-decrypted API key).
   That plan sets the listeners, points SearchStore at
   `http://127.0.0.1:9201`, upserts the local Domains `bitrail.com`,
   `7e7.co`, and `scottsdaleflyingclub.org` (`allowRelaying=true` for
   split delivery with zimbra01, plus custom `-`/`+` sub-addressing),
   reads the client IP from `X-Forwarded-For`
   (`Http.clientIpSource = "xForwardedFor"`), and relays outbound mail
   plus unknown local-domain recipients through `172.16.4.105:25`.
5. After mail is indexed, the ngram timer patches the ES indices.

Listener changes need `systemctl restart stalwart-mail`.

At MX cutover, set `openPublicMailPorts = true` in `default.nix` and
rebuild. Until then, TCP 25 is accepted only from zimbra01.

## Firewall

Default-deny inbound.

- TCP 22 from `172.16.0.0/24`
- TCP 25 from zimbra01 `172.16.4.105`
- TCP 3000 and 8080 from web01 `172.16.0.240`
- Public 25/465/587/993 only when `openPublicMailPorts` is true

Stalwart's `/admin/` and `/account/` are reached through web01 at
`https://email2.bitrail.com/admin/`, restricted to users1 `172.16.1.0/24`.
Run `sudo mail01-stalwart-apply` to register the HTTPS OAuth callbacks for
the existing `lan-webui` client.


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

Before the first apply of these rules, an administrator must add the following
permissions to the **Mail01 Apply** role in the Stalwart admin console. The
apply key cannot grant itself permissions it does not already have:
sysMtaStageRcptGet, sysMtaStageRcptUpdate, sysSieveSystemScriptGet,
sysSieveSystemScriptQuery, sysSieveSystemScriptCreate, and
sysSieveSystemScriptUpdate. If the key itself restricts its permissions instead
of inheriting them, allow these permissions on the key too.

Once no mailboxes remain on Zimbra, set zimbra-recipients.json to {} and set
allowRelaying=false on the three domains.
