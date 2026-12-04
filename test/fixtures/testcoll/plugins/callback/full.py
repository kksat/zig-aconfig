from __future__ import annotations


DOCUMENTATION = r"""
    name: full
    type: stdout
    short_description: callback with config options
    description:
      - Callback plugin with configuration options.
    options:
      cb_str:
        description: String option.
        type: string
        default: cb-default
        env:
          - name: ANSIBLE_ACONFIG_CB
        ini:
          - section: callback_aconfig
            key: cb_str
      cb_int:
        description: Int option.
        type: integer
        default: 3
"""


from ansible.plugins.callback import CallbackBase


class CallbackModule(CallbackBase):
    pass
