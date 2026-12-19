# PSM for SSH installer for CyberArk PAM

`PSMPINST.sh` installs, upgrades and repairs CyberArk PSM for SSH (PSMP) from the official RPM package: pre-flight checks, package installation, Vault registration and post-install verification in one run. Air-gap friendly: the only network traffic it needs is TCP 1858 to the Vault.

| | |
|---|---|
| OS | RHEL 8, RHEL 9, Rocky Linux 8, SLES 15 (x86_64); anything else only with `--force-os` |
| Flow | CyberArk PAM Self-Hosted 14.6+ / 15.x; the legacy flow for packages older than 14.6 |

## Modes

| Mode | What it does |
|---|---|
| *(no arguments)* | Installation wizard |
| `prereq` | Pre-flight checks and OS preparation only (NSCD, SELinux, packages) |
| `install` | Clean installation: `rpm -i`, `createcredfile`, `psmp_setup.sh --finalize` |
| `upgrade` | Upgrade of an existing installation (`rpm -Uvh` and registration again) |
| `repair` | Reinstall of the same build (`rpm -Uvh --force` and registration again) |
| `finalize` | Vault registration only |
| `verify` | Post-checks: services, Vault link, sshd_config, nsswitch, SELinux |
| `collect` | Log archive for a vendor case (credential files are left out) |
| `uninstall` | Package removal, with confirmation and a configuration backup |

## Highlights

- **The password never shows up.** The Vault password is typed once, masked, and fed to `createcredfile` through a pseudo-terminal driver. It travels in the environment of the child process, not in argv, so it is not visible in `ps` or in the execve audit log. After registration the script offers to shred `user.cred`, as the vendor recommends.
- **Vault user names that pass the first time.** `psmp_setup.sh` refuses names longer than 28 characters or containing `\ / : * ? " < > | .`, which is what the vendor defaults become on a domain-joined machine with an FQDN hostname. The script validates all three names (App, GW, AD Bridge) before rpm and before the password prompt, and lets you keep the defaults, add a suffix, replace the base name or type the names yourself (useful for several PSMP instances on one Vault).
- **A pre-flight that blocks only on real problems.** Required tooling, the OS support matrix, CPU/RAM/disk, hostname resolution, OpenSSH version (7.7+), local ports 18923/19923, Vault TCP 1858, NSCD disabled, SELinux and `policycoreutils-python-utils`.
- **Air-gapped servers.** Prerequisites install from `<pkg-dir>/prereq/*.rpm`. The only optional network call (yum) asks first and times out after 240 seconds.
- **Safe by default.** RPM signature check against `RPM-GPG-KEY-CyberArk`; backup of `sshd_config`, `nsswitch.conf`, `pam.d/sshd`, `vault.ini` and `/etc/opt/CARKpsmp` before any change; `--dry-run`; `sshd -t` before an sshd restart; a guard against Cyrillic look-alike characters in arguments.
- **Clear diagnostics.** A failed registration is explained: rejected parameter values, Vault users that already exist (with the ways out), licence messages, and the last lines of `psmp_setup.log` and `EnvManager.log`.
- **Post-install verification.** `psmpsrv` and `sshd` active, "up and working with Vault" in `PSMPConsole.log`, `psmp` in nsswitch, the PSMP block in sshd_config, SELinux AVC denials.

## Usage

Extract the vendor package (`CARKpsmp-*.rpm`, `psmpparms.sample`, `RPM-GPG-KEY-CyberArk`) and run as root:

```bash
bash ./PSMPINST.sh                                   # wizard
bash ./PSMPINST.sh prereq  -d /opt/install/psmp
bash ./PSMPINST.sh install -d /opt/install/psmp --vault-ip 10.0.0.10 \
     --vault-user Administrator --adbridge no --rest yes -y
bash ./PSMPINST.sh install -d . --vault-ip 10.0.0.10 --vault-user Administrator --suffix 3
bash ./PSMPINST.sh upgrade -d /opt/install/psmp-14.6.4
bash ./PSMPINST.sh verify
bash ./PSMPINST.sh collect
```

`bash ./PSMPINST.sh --help` lists every option. The log goes to `/var/tmp/PSMPINST-<timestamp>.log`.

## Notes

- Rocky Linux 9 is not on the PSMP support list; the script runs there only with `--force-os` (lab use).
- Test in a lab before production. Provided as-is, without warranty. License: MIT, see [LICENSE](LICENSE).
- Not affiliated with or endorsed by CyberArk.
