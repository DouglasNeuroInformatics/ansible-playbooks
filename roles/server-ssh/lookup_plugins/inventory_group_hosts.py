from __future__ import annotations

import os

from ansible.errors import AnsibleError
from ansible.inventory.manager import InventoryManager
from ansible.parsing.dataloader import DataLoader
from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    """Expand host names from specified groups in an external Ansible inventory file."""

    def run(self, terms, variables=None, **kwargs):
        inventory_path = kwargs.get("inventory")
        if not inventory_path:
            raise AnsibleError(
                "inventory_group_hosts lookup requires the 'inventory' keyword argument."
            )
        if not os.path.isfile(inventory_path):
            raise AnsibleError(
                f"Inventory file '{inventory_path}' does not exist."
            )

        group_names = []
        for term in terms:
            if isinstance(term, (list, tuple)):
                group_names.extend(term)
            else:
                group_names.append(term)

        loader = DataLoader()
        inv = InventoryManager(loader=loader, sources=[inventory_path])

        hosts = []
        seen = set()
        for group_name in group_names:
            group = inv.groups.get(group_name)
            if group is None:
                raise AnsibleError(
                    f"Group '{group_name}' was not found in inventory '{inventory_path}'."
                )
            for host in group.get_hosts():
                if host.name not in seen:
                    seen.add(host.name)
                    hosts.append(host.name)

        return sorted(hosts)
