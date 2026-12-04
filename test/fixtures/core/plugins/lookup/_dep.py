from __future__ import annotations


DOCUMENTATION = r"""
    name: _dep
    short_description: deprecated builtin (renders with suffix)
    options:
      dep_opt:
        description: Deprecated option.
        type: string
        default: dep-default
"""

from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
