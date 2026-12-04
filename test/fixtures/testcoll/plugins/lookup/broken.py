from __future__ import annotations


DOCUMENTATION = r"""
    name: broken
    description: has an unterminated string below
"""

BROKEN = "never closed

from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
