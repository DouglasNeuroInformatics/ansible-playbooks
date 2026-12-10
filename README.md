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
logcheck with the lab ignore rules, the daily logwatch report, and the
per-host SSH server configuration (`server-ssh` role, tag `ssh`, configured in
`group_vars/all/server_ssh.yml`). They get nothing else from this repository:
the `common` role is for NIS and NFS clients.

On `cicus03`, the `server-ssh` bastion `PermitOpen` allowlist is generated as a
snapshot from `[workstations]` in `inventory` plus `cicss05`. When a new
workstation is added to `inventory` outside the existing `cicws[01:50]` /
`dnpws[01:50]` ranges (or a new target host is added to `allow_hosts`), re-run
`servers.yml` on `cicus03` so users can jump to it through the bastion:

```sh
$ ansible-playbook -i inventory-servers servers.yml -K --tags ssh --limit cicus03
```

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

### logcheck rules

The rules are in `roles/logcheck/templates/local-dnp.j2`. After a change, run

```sh
$ roles/logcheck/tests/check-rules.sh
```

It checks the rules against example lines that logcheck must ignore
(`ignore.log`) and lines that it must mail (`keep.log`). Add the line that you
write a rule for to `ignore.log`, and a line that the rule must not hide to
`keep.log`.
