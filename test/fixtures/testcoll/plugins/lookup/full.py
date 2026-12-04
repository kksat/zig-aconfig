from __future__ import annotations


DOCUMENTATION = r"""
    name: full
    author: aconfig test
    short_description: exercise every config-def code path
    description:
      - A lookup plugin whose DOCUMENTATION options exercise the
        configuration manager.
    options:
      _terms:
        description: Terms of the lookup (internal-def REQUIRED path).
        required: true
      str_opt:
        description: A plain string option.
        type: string
        default: hello
        env:
          - name: ANSIBLE_ACONFIG_STR
        ini:
          - section: defaults
            key: aconfig_str
      bool_opt:
        description: A boolean option.
        type: boolean
        default: true
        env:
          - name: ANSIBLE_ACONFIG_BOOL
        ini:
          - section: aconfig
            key: bool_opt
      int_opt:
        description: An integer option with choices.
        type: int
        default: 42
        choices: [1, 42, 100]
        env:
          - name: ANSIBLE_ACONFIG_INT
      float_opt:
        description: A float option.
        type: float
        default: 1.5
      list_opt:
        description: A list option.
        type: list
        default: [a, b]
        env:
          - name: ANSIBLE_ACONFIG_LIST
      path_opt:
        description: A path option (relative resolves against cwd).
        type: path
        default: ~/aconfig-rel
      pathspec_opt:
        description: A pathspec option.
        type: pathspec
        default: /spec/a:/spec/b
      pathlist_opt:
        description: A pathlist option.
        type: pathlist
        default: /list/x,/list/y
      dict_opt:
        description: A dict option.
        type: dict
        default:
          key: value
      raw_opt:
        description: A raw option (untyped passthrough).
        type: raw
        default: raw-default
      int_str:
        description: An int default with a str type (to_text coercion).
        type: str
        default: 1
      aliased_opt:
        description: An option with an alias.
        aliases: [alias_opt]
        type: string
        default: aliased
      multi_env:
        description: Multiple env entries, last present wins.
        type: string
        default: multi-default
        env:
          - name: ANSIBLE_ACONFIG_MULTI_ONE
          - name: ANSIBLE_ACONFIG_MULTI_TWO
      multi_ini:
        description: Multiple ini entries, last found wins.
        type: string
        default: ini-default
        ini:
          - section: defaults
            key: aconfig_multi_first
          - section: aconfig
            key: multi_ini
      deprecated_opt:
        description: A deprecated option (deprecation noise is stderr only).
        type: string
        default: gone
        deprecated:
          why: testing deprecations
          version: "3.0.0"
          alternatives: use something else
      env_deprecated:
        description: An option whose env source is deprecated.
        type: string
        default: env-dep
        env:
          - name: ANSIBLE_ACONFIG_ENVDEP
            deprecated:
              why: testing env deprecations
              version: "3.0.0"
"""

EXAMPLES = """
- debug: msg="{{ lookup('aconfig_test.testcoll.full') }}"
"""

RETURN = r"""
    _raw:
      description: Raw output.
      type: list
"""


from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):
    pass
