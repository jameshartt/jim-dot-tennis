# Post-quantum readiness

Where this software and the author's own site (jim.tennis) stand on
post-quantum cryptography, what was changed, what could not be, and who each
remaining item waits on. Written 2026-12-31. A weekly check
(`scripts/pq-watch.sh`, run by `.github/workflows/pq-watch.yml`) fails when
any of it regresses.

## The short version

- **Key exchange** (what protects a recorded connection from being read
  later) can be post-quantum today, and is: TLS uses the hybrid
  X25519MLKEM768, SSH uses a post-quantum hybrid.
- **Signatures** (what proves who is at the other end) cannot be post-quantum
  yet. Certificate authorities, OpenSSH, passkeys and web push do not offer
  ML-DSA. Until they do, the signature side stops at stopgaps: RSA 3072 or
  more, or the P-384 curve, in place of 256-bit curves (P-256, Ed25519).
  A forged signature needs the attack to exist at the time; it cannot be
  applied to old recordings.

## What every install gets

| Thing | State |
| --- | --- |
| TLS key exchange | Caddy offers X25519MLKEM768 by default and prefers it. Older browsers still fall back to a classical exchange; that is left on so old phones keep working. |
| Site certificate key | P-384 (`key_type p384` in `deploy/Caddyfile`). An existing certificate keeps its old key until its next renewal. |
| Certificate chain | Let's Encrypt's chain above the site certificate is all P-384 or RSA. No P-256 CA key. |
| Passwords, sessions, links, backups | bcrypt, SHA-256, HMAC and random tokens. Not affected. |

## What could not be done, and who it waits on

| Thing | What it uses | Why it stays | Waits on |
| --- | --- | --- | --- |
| Site certificate signature | ECDSA (P-384 chain) | No public CA issues ML-DSA certificates yet. Let's Encrypt was reported to plan them for early 2027. | Let's Encrypt, then Caddy |
| Tournament sign-in tokens | ES256: a P-256 key made by `deploy/init-tournaments.sh` | The algorithm is fixed in CourtHive's identity service and tournament server (`JWT_ASYM_ALG = 'ES256'`). The bundle builds the identity service from upstream unchanged, on purpose. Tokens last four hours. | CourtHive (upstream change to allow ES384), then a new key here with the existing `JWT_PUBLIC_KEY_PREVIOUS` rotation |
| Passkeys | ES256 in almost every authenticator | Apple devices only make ES256 passkeys. Refusing ES256 would lock people out. | Apple, Google, Microsoft and the FIDO standards |
| Web push | P-256, for both the sender's signature (VAPID) and the message encryption | Fixed by the Web Push standards (RFC 8291, RFC 8292). Messages hold a fixture reminder, nothing secret. | IETF and the browser push services |
| Release provenance | GitHub's keyless signing | GitHub's keys, not ours. | GitHub |
| SSH host and login keys | RSA | OpenSSH has no post-quantum signature key type yet. | OpenSSH |
| `mlkem768x25519-sha256` in SSH | Needs OpenSSH 9.9 on the server | Ubuntu 24.04 has 9.6, which offers the other post-quantum hybrid, `sntrup761x25519-sha512`. Good enough; arrives with an OS upgrade. | The next OS upgrade |
| DNSSEC | Off | The DNS host does not offer it. | DigitalOcean (jim.tennis only) |
| Mail | None | The software sends no email, so there is no DKIM key to look after. | Nothing |

Third parties the software or its tooling connects to that refused a
hybrid-only client on 2026-12-31: `github.com`, `api.github.com`, `ghcr.io`,
`acme-v02.api.letsencrypt.org`, `api.open-meteo.com`. Nothing here can change
that. The weekly check reports the day one of them starts accepting it.
Accepting it already: `www.bhplta.co.uk`, Docker Hub, and the Google, Apple
and Mozilla push services.

## The weekly check

```sh
PQ_WATCH_HOST=tennis.example.org scripts/pq-watch.sh
```

It needs OpenSSL 3.5 or later and the OpenSSH client tools, and changes
nothing. It fails when:

- the site stops preferring, or stops accepting, X25519MLKEM768;
- the site certificate key or any CA key in the served chain is a 256-bit
  curve or RSA under 3072 bits, or the certificate is within 14 days of expiry;
- SSH stops using a post-quantum hybrid, accepts a client that has none, or
  offers an Ed25519 or ECDSA host key;
- a date in its list has passed (each one says what to look at);
- a third party on the list above starts accepting the hybrid (good news, but
  the list needs updating).

From your own machine, add `PQ_WATCH_SSH_LOGIN=root@tennis.example.org` and it
also logs in and checks that every key allowed to sign in is RSA 3072 or more.

To run it weekly on GitHub, set the repository variable `PQ_WATCH_HOST`. A
failed run sends the repository owner an email. Without the variable the
workflow does nothing.

The SSH checks describe a server hardened as below. If yours is not, set
`PQ_WATCH_SSH_HOST=none` or expect those lines to fail.

## SSH on the server (not part of the packaged install)

The packaged install does not touch SSH; this is what the author's server
uses, in `/etc/ssh/sshd_config.d/10-post-quantum.conf`:

```
HostKey /etc/ssh/ssh_host_rsa_key
KexAlgorithms sntrup761x25519-sha512@openssh.com
PubkeyAcceptedAlgorithms rsa-sha2-512,rsa-sha2-256
```

Add `mlkem768x25519-sha256` in front once the server has OpenSSH 9.9 or later.
Every client then needs OpenSSH 8.5 or later, and signs in with an RSA key of
3072 bits or more. Check with `sshd -t` and keep a second session open while
you restart it.
