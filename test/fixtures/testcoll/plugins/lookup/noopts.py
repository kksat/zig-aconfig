from __future__ import annotations


DOCUMENTATION = r"""
    name: noopts
    short_description: documented without options
    description:
      - Has DOCUMENTATION but no options key, so no config entries.
"""


from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
