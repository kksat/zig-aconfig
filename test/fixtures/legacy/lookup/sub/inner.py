from __future__ import annotations


DOCUMENTATION = r"""
    name: inner
    short_description: lookup in a subdirectory of a configured path
    description:
      - Found via the one-level-deep subdirectory scan of config paths.
    options:
      inner_opt:
        description: Inner option.
        type: int
        default: 5
"""


from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
