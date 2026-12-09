ansible-playbooks
=================
Playbooks which setup NVIDIA-based workstations at the Douglas CIC

It is important to run ./initial.sh first, as password-based ansible is flaky, so setup all keys and passwordless sudo first.

## Vault password

`group_vars/all/vault.yml`, `group_vars/all/vault_mail.yml` and `vars/secrets.yml`
are vault-encrypted. `ansible.cfg`
reads the password from `./.vault_pass`, which is gitignored and therefore missing
after a fresh clone — create it before running playbooks directly:

```sh
$ printf '%s' 'the-vault-password' > .vault_pass && chmod 600 .vault_pass
```

`bin/initial.sh` prompts for the password if the file is absent.

## Dependencies

```sh
$ ansible-galaxy role install bodsch.snapd mambaorg.micromamba
```

## Mail

The `mail` role installs postfix on each host. A host first tries the RTSS
relay and, if that gives no answer, the lab relay; `group_vars/all/mail.yml`
gives the reasons and the form of the `From:` addresses. The role stops before
it changes a host if a script there calls `msmtp` by name, and it names the
files: change them to call `/usr/sbin/sendmail`, then run the play again.

## Servers

`servers.yml` gives the hosts in `inventory-servers` their mail setup (postfix),
logcheck with the lab ignore rules, the daily logwatch report, and the BMC
configuration (see [BMC](#bmc)). They get nothing else from this repository:
the `common` role is for NIS and NFS clients.

`localadmin` needs a sudo password on most servers, so give `-K`. Do a check run
first; it changes nothing and shows each file change:

```sh
$ ansible-playbook -i inventory-servers servers.yml -K --limit dnpus01 --check --diff
$ ansible-playbook -i inventory-servers servers.yml -K --limit dnpus01
```

Two servers have a system Python older than 3.9 (group `old_python`), which the
installed ansible-core cannot manage. The play skips them with a message. Run
them with ansible-core 2.16, which `uv` supplies:

```sh
$ bin/ansible-playbook-2.16 -i inventory-servers servers.yml -K --limit old_python --check --diff
$ bin/ansible-playbook-2.16 -i inventory-servers servers.yml -K --limit old_python
```

ansible-core 2.16 can also manage the other servers, so this one command does
all of them:

```sh
$ bin/ansible-playbook-2.16 -i inventory-servers servers.yml -K
```

cicvmhost01 is the fallback mail relay of all hosts. For a first run, do it
alone and last, and look at the `--diff` of `/etc/postfix/main.cf` before the
real run: the only setting that changes is `mynetworks`.

## BMC

The `ipmi` role is in `site.yml` for the compute nodes and in `servers.yml`. A
host that has a BMC has the device `/dev/ipmi0`; a host that does not have it
gets nothing from the role. The role installs `ipmitool` and gives the BMC the
lab configuration from the host, so it needs no network path to the BMC:

- One administrator account, `ADMIN`. Each other user slot is closed, where
  the firmware permits it.
- The password of `ADMIN`, if `vault_ipmi_admin_password` has a value.
- IPMI 1.5 sessions with MD5 authentication only, and IPMI 2.0 sessions with
  one cipher suite only: suite 17 (SHA-256 with AES-128) on firmware that
  offers it, and suite 3 (SHA-1 with AES-128) on the other firmware. If the
  role cannot tell which letter of the privilege string is for suite 17, it
  changes nothing and shows a note. A firmware update can change the suites
  that a BMC offers, so run the role again after an update. A client on the
  network must use the suite that the BMC permits: in our tests, ipmitool
  1.8.19 selected it with no `-C` option; a client that does not select it
  needs `-C 17` or `-C 3`.
- A BMC in `ipmi_lan_hosts` (`group_vars/all/ipmi.yml`) stays on the management
  network, with encryption for serial-over-LAN. Each other BMC gets no IPMI
  sessions on the LAN, no serial-over-LAN and no address.
- The BMC uses only its own management port, not a port of the host.
- The host starts when the mains power comes back.
- The BMC clock gets the time of the host, as UTC. Supermicro firmware in NTP
  mode ignores a new time; if the clock of such a BMC is wrong, the role sets
  NTP off and the time zone +0000 first.
- A copy of each BMC event log goes to `logs/ipmi-sel/` on the control host.
  The role then clears a log that is more than 80 % full.

A check run changes nothing and shows each setting that a real run changes:

```sh
$ ansible-playbook site.yml --limit computenodes --tags ipmi --check
$ ansible-playbook -i inventory-servers servers.yml -K --tags ipmi --limit cicus03 --check
```

The role reads each setting again after a change. If a setting does not show
the new value, the role still does the password and the event log, and then
the run fails for that host with a `FAILED` line for the setting. A line that
starts with `NOTE` is a setting that the firmware of that board does not
permit.

To give the BMCs a new password, put it in the vault and run the role:

```sh
$ ansible-vault edit group_vars/all/vault_ipmi.yml    # "create" the first time
vault_ipmi_admin_password: "12 to 16 characters"
```

After a BMC firmware update, run the role again: an update can put settings
back to the factory values.

To use a BMC that is on the management network, give the password in the
environment (`-E`). With `-P`, each user of the host can read it in the
process list:

```sh
$ read -rs IPMI_PASSWORD && export IPMI_PASSWORD
$ ipmitool -I lanplus -H ipmi-cs07 -U ADMIN -E chassis power status
```

### logcheck rules

The rules are in `roles/logcheck/templates/local-dnp.j2`. After a change, run

```sh
$ roles/logcheck/tests/check-rules.sh
```

It checks the rules against example lines that logcheck must ignore
(`ignore.log`) and lines that it must mail (`keep.log`). Add the line that you
write a rule for to `ignore.log`, and a line that the rule must not hide to
`keep.log`.
