# linux-baseline

An Ansible role that takes a fresh Ubuntu server to a hardened baseline and keeps it there. It locks down SSH, turns on a deny-by-default firewall, watches SSH with fail2ban, applies kernel and network settings, enables unattended security upgrades, keeps the clock synced and runs node_exporter so the box can be monitored.

Two things make it more than a pile of tasks:

- It is idempotent. A second run reports `changed=0`.
- It ships `scripts/audit.sh`, a read-only script that prints a pass/fail table for every control. You can run it on a server before you touch it, run it again afterwards, and show the difference. The same script runs inside the Molecule test, so the tests check exactly what the audit checks.

The role is written to be read. Every control below has a short note on why it exists, because the person running it should be able to explain each line.

## What it does

| Area | Control | Why it matters |
| --- | --- | --- |
| Packages | Installs the tools the rest of the role configures: `openssh-server`, `ufw`, `fail2ban`, `unattended-upgrades`, `chrony`, `prometheus-node-exporter`, `sudo`, `python3-systemd` | One list, one place to see what the baseline depends on |
| Users | Creates the admin accounts you list, installs their SSH keys, optionally gives them passwordless sudo through a validated sudoers file | New servers should not be driven by a shared root login. Nothing is created unless you ask for it |
| SSH | Drop-in that disables password and keyboard-interactive login, turns off root login, empty passwords, X11 forwarding, agent forwarding and TCP forwarding, sets `MaxAuthTries 3`, keeps idle sessions from hanging forever and logs at `VERBOSE` | Password login is the door most brute-force attempts use. Key-only login removes the guessable secret. `VERBOSE` logging gives fail2ban and you something to read |
| Firewall | `ufw` with default deny incoming, allow outgoing, SSH allowed with rate limiting, plus any extra rules you declare | A fresh server with no firewall answers on every port that happens to be listening. Deny by default means new services stay closed until you open them on purpose |
| fail2ban | `jail.local` with a 1 hour ban after 5 failures in 10 minutes, `banaction = ufw`, backend `auto`, sshd jail enabled | SSH keys make guessing impractical, but the log noise and the load are real. fail2ban cuts an address off after a few tries, and the ufw banaction means one firewall instead of two |
| sysctl | Drop-in with reverse path filtering, SYN cookies, no ICMP redirects, no source routing, no IPv6 router advertisements, `dmesg_restrict`, `kptr_restrict`, `randomize_va_space`, `sysrq` off, protected hardlinks and symlinks | These are the kernel settings every hardening guide starts with. SYN cookies keep a small box alive under a SYN flood, `rp_filter` drops spoofed source addresses, the rest limit what a local attacker can learn or do |
| Unattended upgrades | Enables the periodic apt tasks, sets reboot and cleanup policy, leaves the security origins from the distribution file alone | Security patches should land without waiting for someone to log in. Reboots stay off by default, because a reboot is a decision the owner makes |
| Time | Sets the timezone, installs a chrony drop-in with `makestep` and `rtcsync`, makes sure only one time daemon is in charge | Logs and TLS both depend on a clock that is roughly right. Two time daemons fighting each other is a common, confusing failure |
| node_exporter | Installs the arguments file with a listen address and any extra flags, keeps the service enabled | A server you cannot see is a server you cannot operate. Binding to `127.0.0.1` by default means metrics are not exposed to the internet by accident |

## Layout

```
.
├── ansible.cfg
├── site.yml                        # the playbook you run
├── inventory/hosts.yml             # example inventory
├── requirements.yml                # community.general, ansible.posix
├── docs/architecture.svg           # the diagram in "How it fits together"
├── roles/linux_baseline/
│   ├── defaults/main.yml           # every knob the role has
│   ├── handlers/main.yml           # service restarts, sysctl --system
│   ├── meta/main.yml
│   ├── tasks/
│   │   ├── main.yml                # imports the task files below, tagged
│   │   ├── packages.yml
│   │   ├── users.yml
│   │   ├── ssh.yml
│   │   ├── ufw.yml
│   │   ├── fail2ban.yml
│   │   ├── sysctl.yml
│   │   ├── unattended-upgrades.yml
│   │   ├── time.yml
│   │   └── node_exporter.yml
│   └── templates/
├── scripts/audit.sh                # read-only pass/fail check of the same controls
├── molecule/default/               # converge, idempotence, assertions
└── .github/workflows/ci.yml        # yamllint, ansible-lint, shellcheck, molecule
```

## How it fits together

![Architecture: the playbook, the role, the nine task files, the files they write, the handlers, the audit script and the Molecule loop](docs/architecture.svg)

`site.yml` checks that the target is Ubuntu 22.04 or 24.04 and hands off to the `linux_baseline` role. `tasks/main.yml` imports the nine task files in a fixed order: packages first, because everything else configures something that has to be installed, then accounts, then the things that face the network, then the kernel settings, then the maintenance pieces.

Each task file changes one file or one state on the host, and notifies a handler only when it actually changed something. That is the whole trick behind `changed=0`: on a second run nothing reports a change, so no handler fires and no service restarts.

`scripts/audit.sh` sits outside that flow on purpose. It reads the host the way an operator would and prints a pass/fail table, so it works before the role as well as after it. The Molecule scenario runs the same role in a systemd container, runs it a second time to prove idempotency, then asserts the state and runs the audit.

## Requirements

- Ansible core 2.15 or newer on the control machine.
- Ubuntu 22.04 or 24.04 on the target. The playbook refuses to run anywhere else.
- A user that can `become: root` on the target.
- Collections: `ansible-galaxy collection install -r requirements.yml`.

Nothing in the role needs a third-party apt repository. `prometheus-node-exporter` is the Ubuntu package, so there is no GPG key to fetch and no external source to trust.

## Quick start

```bash
ansible-galaxy collection install -r requirements.yml
ansible-playbook site.yml --check --diff     # see what would change
ansible-playbook site.yml
```

Run it a second time. The recap should say `changed=0` for every host.

To run only one area:

```bash
ansible-playbook site.yml --tags ssh
ansible-playbook site.yml --tags firewall,sysctl
```

## Checking a server before and after

`scripts/audit.sh` reads the host and prints a table. It changes nothing.

```bash
scp scripts/audit.sh root@server:/tmp/
ssh root@server 'bash /tmp/audit.sh'
```

On a fresh server most lines say FAIL. After `ansible-playbook site.yml`, every line says PASS and the script exits 0, so you can also run it from a pipeline:

```bash
ssh root@server '/usr/local/bin/linux-baseline-audit' || echo "baseline drifted"
```

Sample output from the Molecule test container, after the role converged it (node_exporter is exposed on `0.0.0.0:9100` there, and the firewall also allows 9100 from a monitoring host):

```text
linux-baseline audit
host: ubuntu-2404
date: 2026-12-14 17:23:26 UTC

RESULT CONTROL                                  DETAIL
------ ---------------------------------------- ------------------------------
PASS   sshd_config_valid                        sshd -t accepts the configuration
PASS   sshd_password_auth_disabled              passwordauthentication = no
PASS   sshd_root_login_disabled                 permitrootlogin = no
PASS   sshd_empty_passwords_disabled            permitemptypasswords = no
PASS   sshd_x11_forwarding_disabled             x11forwarding = no
PASS   ufw_active                               Status: active
PASS   ufw_default_deny_incoming                Default: deny (incoming)
PASS   ufw_ssh_allowed                          port 22/tcp has a rule
PASS   fail2ban_active                          service active
PASS   fail2ban_sshd_jail                       jail sshd is running
PASS   sysctl_fs.protected_hardlinks            1
PASS   sysctl_fs.protected_symlinks             1
PASS   sysctl_kernel.dmesg_restrict             1
PASS   sysctl_kernel.kptr_restrict              2
PASS   sysctl_kernel.randomize_va_space         2
PASS   sysctl_kernel.sysrq                      0
PASS   sysctl_net.ipv4.conf.all.accept_redirects 0
PASS   sysctl_net.ipv4.conf.all.accept_source_route 0
PASS   sysctl_net.ipv4.conf.all.rp_filter       1
PASS   sysctl_net.ipv4.conf.all.send_redirects  0
PASS   sysctl_net.ipv4.conf.default.accept_redirects 0
PASS   sysctl_net.ipv4.conf.default.rp_filter   1
PASS   sysctl_net.ipv4.icmp_echo_ignore_broadcasts 1
PASS   sysctl_net.ipv4.icmp_ignore_bogus_error_responses 1
PASS   sysctl_net.ipv4.tcp_syncookies           1
PASS   sysctl_net.ipv6.conf.all.accept_ra       0
PASS   sysctl_net.ipv6.conf.all.accept_redirects 0
PASS   unattended_upgrades_installed            package installed
PASS   unattended_upgrades_enabled              periodic upgrades enabled
PASS   chrony_active                            service active
PASS   node_exporter_active                     service active
PASS   node_exporter_scraping                   metrics reachable on http://127.0.0.1:9100/metrics

32 passed, 0 failed
```

## Tests

The Molecule scenario starts a systemd-enabled Ubuntu 24.04 container, applies the role, runs it a second time and asserts the result:

- `converge` applies the role with a test admin user, an extra firewall rule and node_exporter listening on `0.0.0.0:9100`.
- `idempotence` runs the role again and fails unless the second run reports `changed=0`.
- `verify` reads the running sshd configuration with `sshd -T`, reads `ufw status verbose`, asks `fail2ban-client` for its jails, checks the unattended upgrade settings, scrapes node_exporter over HTTP and confirms the managed services are running. It then runs `scripts/audit.sh` on the converged container and fails if any line in that report is not a PASS. The audit is what compares every sysctl value in the drop-in with the value the running kernel reports, so that comparison is tested in the same run.

```bash
pip install ansible-core ansible-lint molecule "molecule-plugins[docker]"
ansible-galaxy collection install -r requirements.yml
molecule test
```

CI runs the same thing on every push: `yamllint`, `ansible-lint` (production profile), `shellcheck` and `molecule test`.

## Configuration

Everything lives in `roles/linux_baseline/defaults/main.yml`. The knobs people reach for first:

| Variable | Default | Notes |
| --- | --- | --- |
| `linux_baseline_admin_users` | `[]` | Accounts to create, with `groups`, `shell` and `ssh_authorized_keys` |
| `linux_baseline_sudo_nopasswd` | `false` | Leave it false unless you have another way to authenticate |
| `linux_baseline_ssh_port` | `22` | The firewall rule follows this value |
| `linux_baseline_ssh_allow_users` | `[]` | Empty means no `AllowUsers` line |
| `linux_baseline_ufw_extra_rules` | `[]` | `port`, `proto`, `from_ip` |
| `linux_baseline_sysctl` | the dictionary in defaults | Add or remove keys here, not in the template |
| `linux_baseline_timezone` | `Etc/UTC` | Set your own zone if you prefer local logs |
| `linux_baseline_node_exporter_listen_address` | `127.0.0.1:9100` | Set `0.0.0.0:9100` and open 9100 in `linux_baseline_ufw_extra_rules` when a real scraper needs it |
| `linux_baseline_manage_services` | `true` | Set to false when converging an image or a chroot with no systemd |

## Design notes

**Drop-ins instead of editing vendor files.** SSH hardening goes into `/etc/ssh/sshd_config.d/99-baseline-hardening.conf`, sysctl into `/etc/sysctl.d/99-baseline-sysctl.conf`, chrony into `/etc/chrony/conf.d/99-baseline.conf`. The files the packages own stay as shipped, so a package upgrade does not fight the role, and reading `/etc/ssh/sshd_config` still tells you what the vendor defaults are. The `99-` prefix matters: these files load after the vendor ones, and for sshd the first value read for a keyword wins.

**The sysctl handler.** The template notifies a handler that runs `sysctl --system`. Writing the file alone changes nothing until the kernel is told to read it, and the handler only runs when the file actually changed, which is what keeps the second run at `changed=0`.

**Idempotency is the feature.** Every task uses a module that reports the state it found, not the command it ran. `changed=0` on the second run is the proof that the role describes a state rather than a script of steps, and it is the first thing an interviewer will ask about.

**The audit is separate on purpose.** A role that checks its own work proves little. `audit.sh` reads the host the way an operator would: `sshd -T` for the effective SSH config, `ufw status verbose`, `sysctl -n` for each key in the drop-in, `fail2ban-client`, `dpkg-query`. It fails when the drop-in and the running kernel disagree, which is exactly the case where someone applied the file but forgot to load it.

## What this role does not do

- It is not a full CIS benchmark. It covers the controls that matter most on a small Ubuntu server and leaves out auditd rules, AIDE, login banners, PAM policy, AppArmor profiles and filesystem partitioning.
- It does not install a monitoring server. node_exporter is the agent side only.
- It does not manage DNS, mail, or application services.
- It assumes the packages it installs are the ones you want. If you run Docker or another firewall manager on the same host, set the firewall variables deliberately or skip the `firewall` tag.

## License

MIT. See [LICENSE](LICENSE).
