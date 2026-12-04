from __future__ import annotations


DOCUMENTATION = r"""
    name: _deprecated
    short_description: deprecated legacy lookup
    description:
      - Non-symlink underscore file: renders as deprecated.
    options:
      dep_opt:
        description: Deprecated option.
        type: string
        default: dep-default
"""


from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
