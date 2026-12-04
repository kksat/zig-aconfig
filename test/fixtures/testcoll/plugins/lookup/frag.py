from __future__ import annotations


DOCUMENTATION = r"""
    name: frag
    short_description: fragment-resolving lookup
    description:
      - Pulls options in via extends_documentation_fragment.
    extends_documentation_fragment:
      - aconfig_test.testcoll.fragfrag
      - aconfig_test.testcoll.fragfrag.VARFRAG
    options:
      own_opt:
        description: The plugin's own option.
        type: string
        default: own
"""


from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
