from __future__ import annotations


DOCUMENTATION = r"""
    name: beta_noopts
    short_description: no options, no section
"""

from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
