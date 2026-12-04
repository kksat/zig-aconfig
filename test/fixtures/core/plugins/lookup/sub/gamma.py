from __future__ import annotations


DOCUMENTATION = r"""
    name: gamma
    short_description: lookup in a package subdirectory
    options:
      gamma_opt:
        description: Gamma option.
        type: int
        default: 9
"""

from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
