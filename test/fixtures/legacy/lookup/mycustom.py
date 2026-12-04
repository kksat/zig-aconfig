from __future__ import annotations


DOCUMENTATION = r"""
    name: mycustom
    short_description: legacy lookup plugin
    description:
      - Lives in a configured plugin path (legacy, non-internal).
    options:
      leg_opt:
        description: Legacy option.
        type: string
        default: legacy-default
        env:
          - name: ANSIBLE_ACONFIG_LEGACY
      leg_path:
        description: Relative path resolves against the cwd for env values.
        type: path
        default: leg-rel
"""


from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
