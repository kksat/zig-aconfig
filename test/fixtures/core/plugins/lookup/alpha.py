from __future__ import annotations


DOCUMENTATION = r"""
    name: alpha
    short_description: fake builtin lookup with options
    options:
      _terms:
        description: Terms (INTERNAL_DEFS required path).
        required: true
      str_opt:
        description: String option.
        type: string
        default: alpha-default
        env:
          - name: ANSIBLE_ALPHA_STR
        ini:
          - section: alpha
            key: str_opt
      list_opt:
        description: List option.
        type: list
        default: [one, two]
"""

from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
